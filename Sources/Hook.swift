// The hook client: `claude-panes hook <event>`. Same binary as the app, no NSApplication.
// Claude Code runs it from the hooks. It must never block Claude and never fail loudly: it
// always exits 0 and prints nothing.

import Foundation

/// Reads at most `max` bytes of standard input.
private func readStdin(max: Int) -> Data {
  var data = Data()
  var buf = [UInt8](repeating: 0, count: 65536)
  while data.count < max {
    let n = read(0, &buf, min(buf.count, max - data.count))
    if n <= 0 {
      break
    }
    data.append(buf, count: n)
  }
  return data
}

enum PromptSource: Equatable {
  case human(String)  // typed, suggestion_accepted, queued, or any other value but system
  case system
  case unknown(String)  // why
}

/// True if `id` is 1 to 64 of hex digits and "-".
func isPromptId(_ id: String) -> Bool {
  !id.isEmpty && id.utf8.count <= 64
    && id.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) || ($0 >= 0x41 && $0 <= 0x46) || $0 == 0x2D }
}

/// True if `path` is a transcript file under ~/.claude/projects/.
func isTranscriptPath(_ path: String) -> Bool {
  path.hasPrefix(projectsDir) && path.hasSuffix(".jsonl") && !path.contains("/../")
    && path.utf8.count <= 1024 && !path.unicodeScalars.contains(where: isControl)
}

/// Finds the prompt's line in the transcript and reads its `promptSource`. At hook time the
/// line is not written yet, so it looks every 150 ms for up to `wait` seconds, in the last
/// 400 KB of the file.
func promptSource(transcript path: String?, promptId id: String?, wait: Double = 3) -> PromptSource {
  guard let path, let id else {
    return .unknown("no transcript path or prompt id")
  }
  guard isTranscriptPath(path) else {
    return .unknown("bad transcript path")
  }
  guard isPromptId(id) else {
    return .unknown("bad prompt id")
  }
  let needle = "\"promptId\":\"\(id)\""
  let start = Date()
  while Date().timeIntervalSince(start) < wait {
    usleep(150_000)
    // A regular file only: opening a FIFO would wait for a writer forever, and a link to
    // /dev/zero would never end. O_NONBLOCK so the open itself can't wait.
    let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else {
      continue
    }
    var st = stat()
    guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
      close(fd)
      return .unknown("transcript is not a file")
    }
    let fh = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    let size = (try? fh.seekToEnd()) ?? 0
    try? fh.seek(toOffset: size > 400_000 ? size - 400_000 : 0)
    let tail = (try? fh.readToEnd()) ?? Data()
    try? fh.close()
    let text = String(decoding: tail, as: UTF8.self)
    for line in text.split(separator: "\n").reversed()
    where line.contains(needle) && line.contains("\"promptSource\"") {
      guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
        o["promptId"] as? String == id, let source = o["promptSource"] as? String
      else {
        continue
      }
      return source == "system" ? .system : .human(String(source.prefix(40)))
    }
  }
  return .unknown("prompt source unknown")
}

/// Runs one hook. Always returns 0.
func runHook(_ event: String) -> Int32 {
  let start = Date()
  // PostToolUse holds the tool's output, and PermissionRequest may hold a whole file: allow
  // 64 MB there, or the hook drops it and the alert stays (audit finding 7). 1 MB elsewhere.
  let input = readStdin(max: event == "permission" || event == "tool-done" ? 64_000_000 : 1_000_000)
  let obj = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] ?? [:]
  let env = ProcessInfo.processInfo.environment
  let socket = env["TMUX"].map { String($0.prefix { $0 != "," }) } ?? ""
  let pane = env["TMUX_PANE"] ?? ""
  let inTmux = isSocketPathShape(socket) && isPaneId(pane)
  var request: Request?
  var note = ""
  var level = "info"
  switch event {
  case "notify":
    request = .notify(
      socket: inTmux ? socket : "", pane: inTmux ? pane : "",
      kind: cleanKind(obj["notification_type"] as? String),
      message: cleanMessage(obj["message"] as? String ?? ""))
  case "prompt":
    guard inTmux else {
      note = "no tmux"
      break
    }
    switch promptSource(transcript: obj["transcript_path"] as? String, promptId: obj["prompt_id"] as? String) {
    case .system:
      note = "system turn"
    case .unknown(let why):
      note = why
      level = "warn"
    case .human(let source):
      note = source
      request = .prompt(socket: socket, pane: pane)
    }
  case "permission", "tool-done":
    guard inTmux else {
      note = "no tmux"
      break
    }
    guard let tool = cleanToolName(obj["tool_name"] as? String) else {
      note = "no tool name"
      break
    }
    let keys = toolKeyHashes(obj["tool_input"])
    request =
      event == "permission"
      ? .permission(socket: socket, pane: pane, tool: tool, keys: keys)
      : .toolDone(socket: socket, pane: pane, tool: tool, keys: keys)
  default:
    note = "unknown event"
    level = "warn"
  }
  var fields: [String: LogValue] = ["event": .s(event)]
  if inTmux {
    fields["pane"] = .s(pane)
  }
  if !note.isEmpty {
    fields["note"] = .s(note)
  }
  if let request {
    if let frame = makeFrame(request) {
      let r = sendFrame(frame, socketPath: socketPath, appPath: appBundlePath)
      fields["launched"] = .b(r.launched)
      fields["ok"] = .b(r.ok)
      if !r.ok {
        fields["error"] = .s(answerCode(r.reply))
        level = "error"
      }
    } else {
      fields["error"] = .s("frame too big")
      level = "error"
    }
  } else {
    fields["sent"] = .b(false)
  }
  fields["ms"] = .i(Int(Date().timeIntervalSince(start) * 1000))
  log("hook", fields, level: level)
  return 0
}

/// The report in the app's answer to `diag`, pretty printed. Nil if there is none, or none JSON
/// can write: a bare value or a number like -1e400 (read as -inf) raises an exception there.
func diagReport(_ reply: String) -> Data? {
  guard let d = reply.data(using: .utf8),
    let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let data = o["data"],
    JSONSerialization.isValidJSONObject(data)
  else {
    return nil
  }
  return try? JSONSerialization.data(
    withJSONObject: data, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
}

/// `claude-panes --diagnostics`: asks the running app for its report and prints it.
/// Does not start the app. Exit 1 if no app answered.
func runDiagnosticsClient() -> Int32 {
  let r = sendFrame(makeFrame(.diag)!, socketPath: socketPath, appPath: nil)
  guard let pretty = diagReport(r.reply) else {
    print("{\"error\":\"Claude Panes is not running or did not answer\"}")
    return 1
  }
  print(String(decoding: pretty, as: UTF8.self))
  return 0
}

/// A call in v1's form, from v1 hooks through `open -n`:
///   --notify --socket S --pane P --message M
///   --clear --socket S --pane P
/// nil: not a v1 call. .some(nil): a v1 call with bad arguments (dropped).
func parseV1Call(_ args: [String]) -> Request?? {
  guard let first = args.first, first == "--notify" || first == "--clear" else {
    return nil
  }
  var values: [String: String] = [:]
  var i = 1
  while i < args.count {
    let key = args[i]
    guard ["--socket", "--pane", "--message"].contains(key), i + 1 < args.count, values[key] == nil
    else {
      return .some(nil)
    }
    values[key] = args[i + 1]
    i += 2
  }
  let socket = values["--socket"] ?? ""
  let pane = values["--pane"] ?? ""
  let inTmux = isSocketPathShape(socket) && isPaneId(pane)
  if first == "--clear" {
    guard inTmux, values["--message"] == nil else {
      return .some(nil)
    }
    return .some(.prompt(socket: socket, pane: pane))
  }
  guard let message = values["--message"] else {
    return .some(nil)
  }
  return .some(
    .notify(
      socket: inTmux ? socket : "", pane: inTmux ? pane : "", kind: "other",
      message: cleanMessage(message)))
}
