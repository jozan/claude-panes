// tmux and Ghostty: running tmux, naming a pane, and the jump to a pane (v1's click path).
// tmux runs only on `tmuxQueue`; AppleScript only on the main thread.

import AppKit

let tmuxQueue = DispatchQueue(label: "claude-panes.tmux")

struct RunResult {
  let code: Int32
  let out: String
  let err: String
}

/// Reads what is in the pipe now, without waiting for the pipe to close.
private func readWaiting(_ pipe: Pipe) -> String {
  let fd = pipe.fileHandleForReading.fileDescriptor
  _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
  var data = Data()
  var buf = [UInt8](repeating: 0, count: 4096)
  while true {
    let n = read(fd, &buf, buf.count)
    if n <= 0 {
      break
    }
    data.append(buf, count: n)
  }
  var s = String(decoding: data, as: UTF8.self)
  if s.hasSuffix("\n") {
    s.removeLast()
  }
  return s
}

/// Runs a program with an argv array (never a shell) and kills it after `timeout` seconds.
/// It reads the output after the program quits, without waiting for the pipes to close: a tmux
/// client hands its stdout to the server, so a stuck server keeps them open.
func run(_ path: String, _ args: [String], timeout: Double = 3) -> RunResult {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: path)
  p.arguments = args
  p.standardInput = FileHandle.nullDevice
  let outPipe = Pipe()
  let errPipe = Pipe()
  p.standardOutput = outPipe
  p.standardError = errPipe
  let exited = DispatchSemaphore(value: 0)
  p.terminationHandler = { _ in exited.signal() }
  do {
    try p.run()
  } catch {
    return RunResult(code: -1, out: "", err: "cannot start")
  }
  if exited.wait(timeout: .now() + timeout) == .timedOut {
    if p.isRunning {
      kill(p.processIdentifier, SIGKILL)
    }
    exited.wait()
    log("run.killed", ["after_s": .d(timeout)], level: "warn")
    return RunResult(code: -1, out: "", err: "killed after \(Int(timeout)) s")
  }
  return RunResult(code: p.terminationStatus, out: readWaiting(outPipe), err: readWaiting(errPipe))
}

func tmux(_ socket: String, _ args: [String]) -> RunResult {
  run(tmuxPath, ["-S", socket] + args)
}

/// True if `s` is a socket file (not a link) that we own, in a folder that we own and that no
/// one else can write to. A tmux server can make its client run commands, so we never talk to
/// a server that someone else could have made. (v1 rule.)
func isValidSocket(_ s: String) -> Bool {
  guard isSocketPathShape(s) else {
    return false
  }
  // No links anywhere on the path: the folder checked must be the folder used (audit finding 6).
  guard let real = realpath(s, nil) else {
    return false
  }
  defer { free(real) }
  guard String(cString: real) == s else {
    return false
  }
  let uid = getuid()
  var st = stat()
  guard lstat(s, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK, st.st_uid == uid else {
    return false
  }
  var dir = stat()
  let folder = (s as NSString).deletingLastPathComponent
  guard stat(folder, &dir) == 0, dir.st_uid == uid else {
    return false
  }
  return dir.st_mode & 0o022 == 0
}

struct PaneNames {
  let sessionId: String
  let sessionName: String
  let place: String  // window.pane, as in 1.4
  let title: String  // the Claude name, or the session name if none
}

/// Asks tmux for the session and pane names. Nil if tmux can't name the pane. tmux queue only.
func lookUpPane(socket: String, pane: String) -> PaneNames? {
  guard isValidSocket(socket), isPaneId(pane) else {
    return nil
  }
  // One field per line. Session names and pane titles can't hold a newline; the pane title
  // comes last, cut to 200 characters.
  // Names are capped: any program with tmux access can set a huge one (audit finding 5).
  let format = "#{session_id}\n#{=64:session_name}\n#{window_index}.#{pane_index}\n#{=200:pane_title}"
  let r = tmux(socket, ["display-message", "-p", "-t", pane, format])
  guard r.code == 0 else {
    log("tmux.display", ["pane": .s(pane), "code": .i(Int(r.code))], level: "warn")
    return nil
  }
  let parts = r.out.split(separator: "\n", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
  guard parts.count >= 3, isSessionId(parts[0]) else {
    log("tmux.display", ["pane": .s(pane), "note": .s("odd answer")], level: "warn")
    return nil
  }
  let session = stripInvisible(parts[1])
  // The Claude name: the pane title without its leading glyph.
  let raw = stripInvisible(parts.count == 4 ? parts[3] : "")
  let name = raw.drop { !$0.isLetter && !$0.isNumber }.trimmingCharacters(in: .whitespaces)
  let title = name.isEmpty || name == "Claude Code" ? session : name
  return PaneNames(sessionId: parts[0], sessionName: session, place: parts[2], title: title)
}

/// The tty of the attached client used most recently, or nil. tmux queue only.
func latestClientTty(socket: String) -> String? {
  let r = tmux(socket, ["list-clients", "-F", "#{client_activity} #{client_tty}"])
  var best: (activity: Int, tty: String)?
  for line in r.out.split(separator: "\n") {
    let parts = line.split(separator: " ", maxSplits: 1)
    guard parts.count == 2, let activity = Int(parts[0]), isTty(String(parts[1])) else {
      continue
    }
    if best == nil || activity > best!.activity {
      best = (activity, String(parts[1]))
    }
  }
  return best?.tty
}

/// Moves the most recent tmux client to the pane (or the session if the pane is gone), then
/// focuses the Ghostty terminal that shows it. Nothing happens without a valid target.
func jumpTo(socket: String, pane: String, session: String, why: String) {
  guard isSocketPathShape(socket), isPaneId(pane) else {
    log("jump.no-target", ["why": .s(why)])
    return
  }
  let start = Date()
  tmuxQueue.async {
    guard isValidSocket(socket) else {
      log("jump.no-target", ["why": .s(why), "note": .s("socket check failed")], level: "warn")
      return
    }
    let tty = latestClientTty(socket: socket)
    var code: Int32 = -1
    if let tty {
      code = tmux(socket, ["switch-client", "-c", tty, "-t", pane]).code
      if code != 0, isSessionId(session) {
        code = tmux(socket, ["switch-client", "-c", tty, "-t", session]).code
      }
    }
    DispatchQueue.main.async {
      let focus = focusGhostty(tty: tty)
      log(
        "jump.done",
        [
          "why": .s(why), "pane": .s(pane), "switch": .i(Int(code)), "focus": .s(focus),
          "ms": .i(Int(Date().timeIntervalSince(start) * 1000)),
        ])
    }
  }
}

/// Focuses the Ghostty terminal on `tty`. If that fails, brings Ghostty to the front.
/// Main thread only. Returns what happened, for the log.
func focusGhostty(tty: String?) -> String {
  guard let ghostty = NSRunningApplication.runningApplications(withBundleIdentifier: ghosttyId).first else {
    return "ghostty not running"
  }
  var result = "no tty"
  if let tty, isTty(tty) {
    // tty matched ^/dev/ttys[0-9]+$ just above, so it is safe inside the script source.
    let source = """
      with timeout of 10 seconds
        tell application id "\(ghosttyId)"
          repeat with t in terminals
            if tty of t is "\(tty)" then
              focus t
              return "focused"
            end if
          end repeat
          return "none"
        end tell
      end timeout
      """
    var error: NSDictionary?
    let r = NSAppleScript(source: source)?.executeAndReturnError(&error)
    if let error {
      result = "applescript error \(error[NSAppleScript.errorNumber] ?? "?")"
    } else if r?.stringValue == "focused" {
      return "focused"
    } else {
      result = "no terminal on tty"
    }
  }
  NSApp.yieldActivation(to: ghostty)
  return result + ", activate " + (ghostty.activate() ? "ok" : "failed")
}
