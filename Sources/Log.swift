// The JSON-lines log, shared by the app and the hook client.
// Never put message text or titles in here: only ids, names of events, codes and times.

import Foundation

let logPath = NSHomeDirectory() + "/Library/Logs/claude-panes.jsonl"
let logLimit = 1_000_000

/// A value for one log field. Only these types, so nothing big or odd goes in by mistake.
enum LogValue {
  case s(String)
  case i(Int)
  case b(Bool)
  case d(Double)
  case list([String])

  var json: Any {
    switch self {
    case .s(let v): return v
    case .i(let v): return v
    case .b(let v): return v
    // JSONSerialization raises an exception for inf and nan: write those as text.
    case .d(let v): return v.isFinite ? (v * 1000).rounded() / 1000 : String(v)
    case .list(let v): return v
    }
  }
}

private let logLock = NSLock()

private func timestamp(_ d: Date) -> String {
  ISO8601DateFormatter.string(
    from: d, timeZone: .current, formatOptions: [.withInternetDateTime, .withFractionalSeconds])
}

/// Adds one line: `t`, `lvl`, `ev`, `pid` and the fields. Rotates to `.1` past 1 MB.
/// Small `O_APPEND` writes, so the app and hook clients can write at the same time.
func log(_ ev: String, _ fields: [String: LogValue] = [:], level: String = "info") {
  var obj: [String: Any] = ["t": timestamp(Date()), "lvl": level, "ev": ev, "pid": Int(getpid())]
  for (k, v) in fields {
    obj[k] = v.json
  }
  guard
    var line = try? JSONSerialization.data(
      withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
  else {
    return
  }
  line.append(0x0A)
  logLock.lock()
  defer { logLock.unlock() }
  var st = stat()
  if stat(logPath, &st) == 0, st.st_size > logLimit {
    let old = logPath + ".1"
    unlink(old)
    rename(logPath, old)
  }
  let fd = open(logPath, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
  guard fd >= 0 else {
    return
  }
  _ = line.withUnsafeBytes { write(fd, $0.baseAddress, line.count) }
  close(fd)
}

/// The log lines of the current file and `.1`, oldest first.
func readLogLines() -> [String] {
  var lines: [String] = []
  for path in [logPath + ".1", logPath] {
    if let text = try? String(contentsOfFile: path, encoding: .utf8) {
      lines += text.split(separator: "\n").map(String.init)
    }
  }
  return lines
}

/// Parses a log line's time. Nil if the line has none.
func logLineTime(_ line: String) -> Date? {
  guard let r = line.range(of: "\"t\":\"") else {
    return nil
  }
  let rest = line[r.upperBound...]
  guard let end = rest.firstIndex(of: "\"") else {
    return nil
  }
  let f = ISO8601DateFormatter()
  f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
  return f.date(from: String(rest[..<end]))
}
