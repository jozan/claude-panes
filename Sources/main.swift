// Claude Panes: shows Claude Code notifications for tmux panes.
// A click moves the tmux client to the pane and brings its Ghostty window to the front.
//
// Modes:
//   --notify --socket <S> --pane <P> --message <M>   (Notification hook)
//   --clear --socket <S> --pane <P>                  (UserPromptSubmit hook)
//   no arguments                                     (macOS starts the app for a click)

import AppKit
import UserNotifications

let tmuxPath = "/opt/homebrew/bin/tmux"
let ghosttyBundleId = "com.mitchellh.ghostty"
let defaultMessage = "Claude needs your attention"
let noPaneId = "no-pane"

// MARK: - Log

let logPath = NSHomeDirectory() + "/Library/Logs/claude-panes.log"
let logLimit = 1_000_000

/// Adds one line to the log. Never pass message text here: only ids, names and exit codes.
func log(_ text: String) {
  let fm = FileManager.default
  if let size = (try? fm.attributesOfItem(atPath: logPath))?[.size] as? Int, size > logLimit {
    let old = logPath + ".1"
    try? fm.removeItem(atPath: old)
    try? fm.moveItem(atPath: logPath, toPath: old)
  }
  let stamp = ISO8601DateFormatter().string(from: Date())
  // One line, and no control characters (tmux error text goes in here raw).
  var flat = ""
  for u in text.unicodeScalars {
    if u == "\n" {
      flat += " | "
    } else if CharacterSet.controlCharacters.contains(u) {
      flat += "?"
    } else {
      flat.unicodeScalars.append(u)
    }
  }
  let line = "\(stamp) pid \(getpid()) \(flat)\n"
  let fd = open(logPath, O_WRONLY | O_APPEND | O_CREAT, 0o600)
  if fd < 0 {
    return
  }
  _ = line.withCString { write(fd, $0, strlen($0)) }
  close(fd)
}

// MARK: - Input checks

/// True if `s` is `prefix` followed by 1 to 10 ASCII digits.
func isPrefixAndDigits(_ s: String, _ prefix: String) -> Bool {
  guard s.hasPrefix(prefix) else {
    return false
  }
  let digits = s.utf8.dropFirst(prefix.utf8.count)
  return !digits.isEmpty && digits.count <= 10 && digits.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
}

func isValidPane(_ s: String) -> Bool { isPrefixAndDigits(s, "%") }
func isValidSessionId(_ s: String) -> Bool { isPrefixAndDigits(s, "$") }
func isValidTty(_ s: String) -> Bool { isPrefixAndDigits(s, "/dev/ttys") }

/// True if `s` is an absolute path to a socket file (not a link to one) that we own, in a
/// folder that we own and that no one else can write to. A tmux server can make its client
/// run commands, so we must never talk to a server that someone else could have made.
func isValidSocket(_ s: String) -> Bool {
  guard s.hasPrefix("/") else {
    return false
  }
  let fm = FileManager.default
  let uid = Int(getuid())
  guard let sock = try? fm.attributesOfItem(atPath: s),
    sock[.type] as? FileAttributeType == .typeSocket,
    (sock[.ownerAccountID] as? NSNumber)?.intValue == uid
  else {
    return false
  }
  let folder = (s as NSString).deletingLastPathComponent
  guard let dir = try? fm.attributesOfItem(atPath: folder),
    (dir[.ownerAccountID] as? NSNumber)?.intValue == uid,
    let mode = (dir[.posixPermissions] as? NSNumber)?.intValue
  else {
    return false
  }
  return mode & 0o022 == 0
}

// MARK: - Running tmux

struct RunResult {
  let code: Int32
  let out: String
  let err: String
}

/// Reads what is in the pipe now, without waiting for the pipe to close.
func readWaiting(_ pipe: Pipe) -> String {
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

/// Runs a program with an argv array. No shell is involved. Kills it after `timeout` seconds,
/// so a stuck tmux can't keep the app running.
///
/// It reads the output only after the program has quit, and does not wait for the pipes to
/// close: a tmux client hands its stdout and stderr to the server, so a stuck server keeps
/// them open. The output must fit in the pipe (64 KB); tmux output here is far smaller.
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
    return RunResult(code: -1, out: "", err: "cannot start: \(error.localizedDescription)")
  }
  if exited.wait(timeout: .now() + timeout) == .timedOut {
    if p.isRunning {
      kill(p.processIdentifier, SIGKILL)
    }
    exited.wait()
    return RunResult(code: -1, out: "", err: "killed after \(Int(timeout)) s")
  }
  return RunResult(code: p.terminationStatus, out: readWaiting(outPipe), err: readWaiting(errPipe))
}

func tmux(_ socket: String, _ args: [String]) -> RunResult {
  run(tmuxPath, ["-S", socket] + args)
}

func describe(_ r: RunResult) -> String {
  r.code == 0 ? "exit=0" : "exit=\(r.code) \(r.err)"
}

// MARK: - Quit

func quit(after seconds: Double, _ why: String) {
  DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
    log("quit: \(why)")
    NSApp.terminate(nil)
  }
}

// MARK: - Arguments

enum Mode {
  case notify(socket: String, pane: String, message: String)
  case clear(socket: String, pane: String)
  case click
  case bad(String)
}

/// Reads the arguments. Never puts a value into the reason, as one may be the message.
func parseMode(_ args: [String]) -> Mode {
  guard let first = args.first, first == "--notify" || first == "--clear" else {
    return .click
  }
  var values: [String: String] = [:]
  var i = 1
  while i < args.count {
    let key = args[i]
    guard ["--socket", "--pane", "--message"].contains(key), i + 1 < args.count, values[key] == nil
    else {
      return .bad("bad argument at position \(i)")
    }
    values[key] = args[i + 1]
    i += 2
  }
  guard let socket = values["--socket"], let pane = values["--pane"] else {
    return .bad("\(first) needs --socket and --pane")
  }
  if first == "--clear" {
    return values["--message"] == nil ? .clear(socket: socket, pane: pane) : .bad("--clear takes no --message")
  }
  guard let message = values["--message"] else {
    return .bad("--notify needs --message")
  }
  return .notify(socket: socket, pane: pane, message: message)
}

// MARK: - Notify

struct PaneNames {
  let sessionId: String
  let sessionName: String
  let place: String  // window.pane, as in 1.4
  let title: String
}

/// Asks tmux for the session and pane names. Nil if tmux can't name the pane.
func lookUpPane(socket: String, pane: String) -> PaneNames? {
  // One field per line. Session names and pane titles can't hold a newline; the pane title
  // comes last, so it may hold anything else.
  let format = "#{session_id}\n#{session_name}\n#{window_index}.#{pane_index}\n#{=200:pane_title}"
  let r = tmux(socket, ["display-message", "-p", "-t", pane, format])
  log("notify: tmux display -t \(pane) \(describe(r))")
  guard r.code == 0 else {
    return nil
  }
  let parts = r.out.split(separator: "\n", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
  guard parts.count >= 3, isValidSessionId(parts[0]) else {
    log("notify: tmux display gave an odd answer")
    return nil
  }
  return PaneNames(
    sessionId: parts[0], sessionName: parts[1], place: parts[2],
    title: parts.count == 4 ? parts[3] : "")
}

/// The Claude name: the pane title without its leading glyph. The session name if none.
func notificationTitle(_ names: PaneNames) -> String {
  let name = names.title.drop { !$0.isLetter && !$0.isNumber }.trimmingCharacters(in: .whitespaces)
  if name.isEmpty || name == "Claude Code" {
    return names.sessionName
  }
  return name
}

func notify(socket: String, pane: String, message: String) {
  let content = UNMutableNotificationContent()
  content.title = "Claude"
  content.body = message.isEmpty ? defaultMessage : message
  content.threadIdentifier = noPaneId
  var id = noPaneId
  if isValidSocket(socket) && isValidPane(pane) {
    id = "\(socket)|\(pane)"
    if let names = lookUpPane(socket: socket, pane: pane) {
      content.title = notificationTitle(names)
      content.subtitle = "\(names.sessionName):\(names.place)"
      content.threadIdentifier = "\(socket)|\(names.sessionName)"
      content.userInfo = ["socket": socket, "pane": pane, "session": names.sessionId]
    }
  } else {
    log("notify: no valid tmux socket and pane")
  }
  let center = UNUserNotificationCenter.current()
  center.requestAuthorization(options: [.alert]) { granted, error in
    log("notify: allowed=\(granted)\(error.map { " error=\($0.localizedDescription)" } ?? "")")
    guard granted else {
      quit(after: 0, "not allowed")
      return
    }
    let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
    center.add(request) { error in
      // No title here: Claude Code sets the pane title to a summary of the conversation.
      log("notify: posted id=\(id) subtitle=\(content.subtitle)"
        + (error.map { " error=\($0.localizedDescription)" } ?? ""))
      quit(after: 2, "posted")
    }
  }
}

// MARK: - Clear

func clear(socket: String, pane: String) {
  guard isValidSocket(socket) && isValidPane(pane) else {
    log("clear: no valid tmux socket and pane")
    quit(after: 0, "nothing to clear")
    return
  }
  let id = "\(socket)|\(pane)"
  UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
  log("clear: removed id=\(id)")
  quit(after: 1, "cleared")
}

// MARK: - Click

/// The tty of the attached client used most recently, or nil if none is attached.
func latestClientTty(socket: String) -> String? {
  let r = tmux(socket, ["list-clients", "-F", "#{client_activity} #{client_tty}"])
  log("click: list-clients \(describe(r))")
  var best: (activity: Int, tty: String)?
  for line in r.out.split(separator: "\n") {
    let parts = line.split(separator: " ", maxSplits: 1)
    guard parts.count == 2, let activity = Int(parts[0]) else {
      continue
    }
    let tty = String(parts[1])
    guard isValidTty(tty) else {
      log("click: skipped a client with an odd tty")
      continue
    }
    if best == nil || activity > best!.activity {
      best = (activity, tty)
    }
  }
  return best?.tty
}

/// Focuses the Ghostty terminal that shows `tty`. If that fails, brings Ghostty to the front.
func focusGhostty(tty: String?) {
  guard let ghostty = NSRunningApplication.runningApplications(withBundleIdentifier: ghosttyBundleId).first
  else {
    log("click: Ghostty is not running")
    return
  }
  if let tty, isValidTty(tty) {
    // tty matched ^/dev/ttys[0-9]+$ just above, so it is safe inside the script source.
    let source = """
      tell application id "\(ghosttyBundleId)"
        repeat with t in terminals
          if tty of t is "\(tty)" then
            focus t
            return "focused"
          end if
        end repeat
        return "none"
      end tell
      """
    var error: NSDictionary?
    let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
    if let error {
      let number = error[NSAppleScript.errorNumber] ?? "?"
      log("click: AppleScript failed, error \(number)")
    } else if result?.stringValue == "focused" {
      log("click: Ghostty focused the terminal on \(tty)")
      return
    } else {
      log("click: Ghostty has no terminal on \(tty)")
    }
  }
  NSApp.yieldActivation(to: ghostty)
  log("click: activate Ghostty ok=\(ghostty.activate())")
}

func handleClick(_ info: [AnyHashable: Any]) {
  let start = Date()
  guard let socket = info["socket"] as? String, isValidSocket(socket),
    let pane = info["pane"] as? String, isValidPane(pane),
    let session = info["session"] as? String, isValidSessionId(session)
  else {
    log("click: no click target")
    return
  }
  log("click: pane \(pane) session \(session) on \(socket)")
  let tty = latestClientTty(socket: socket)
  if let tty {
    let r = tmux(socket, ["switch-client", "-c", tty, "-t", pane])
    log("click: switch-client -c \(tty) -t \(pane) \(describe(r))")
    if r.code != 0 {
      let r2 = tmux(socket, ["switch-client", "-c", tty, "-t", session])
      log("click: switch-client -c \(tty) -t \(session) \(describe(r2))")
    }
  } else {
    log("click: no tmux client attached")
  }
  focusGhostty(tty: tty)
  log("click: done in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
  func applicationWillFinishLaunching(_ n: Notification) {
    // Set before launch ends, so a click that started the app reaches us.
    UNUserNotificationCenter.current().delegate = self
  }

  func applicationDidFinishLaunching(_ n: Notification) {
    let args = Array(CommandLine.arguments.dropFirst())
    switch parseMode(args) {
    case .notify(let socket, let pane, let message):
      log("start: notify")
      // Last resort only. The first run waits here for Johan to click Allow.
      quit(after: 600, "notify took too long")
      notify(socket: socket, pane: pane, message: message)
    case .clear(let socket, let pane):
      log("start: clear")
      clear(socket: socket, pane: pane)
    case .click:
      log("start: waiting for a click (\(args.count) arguments)")
      quit(after: 10, "no click came")
    case .bad(let reason):
      log("start: \(reason)")
      quit(after: 0, "bad arguments")
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    done([.banner, .list])
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler done: @escaping () -> Void
  ) {
    let info = response.notification.request.content.userInfo
    let isClick = response.actionIdentifier == UNNotificationDefaultActionIdentifier
    DispatchQueue.main.async {
      if isClick {
        handleClick(info)
      } else {
        log("click: ignored action \(response.actionIdentifier)")
      }
      done()
      quit(after: 2, "click handled")
    }
  }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
