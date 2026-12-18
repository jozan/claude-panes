// Claude Panes: a menu bar app that shows Claude Code alerts for tmux panes.
//
// Modes of the one binary:
//   claude-panes hook <event>          hook client (notify, prompt, permission, tool-done)
//   claude-panes --diagnostics         prints the running app's report
//   claude-panes --notify|--clear ...  v1 calls (from v1 hooks), forwarded to the running app
//   claude-panes [--show-history]      the app (one copy only)
// Top-level code lives only in this file.

import AppKit

// A client may leave before the answer. Without this, the write kills the app silently.
signal(SIGPIPE, SIG_IGN)
umask(0o077)
try? FileManager.default.createDirectory(
  atPath: supportDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
chmod(supportDir, 0o700)

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "hook" {
  exit(args.count == 2 ? runHook(args[1]) : 0)
}
if args == ["--diagnostics"] {
  exit(runDiagnosticsClient())
}
let v1Call = parseV1Call(args)
var startRequest: Request?
if case .some(.some(let r)) = v1Call {
  startRequest = r
}

// One copy only. The lock is held for the life of the process.
let lockFD = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
if lockFD < 0 || flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
  // Another copy runs: hand it a v1 call, then quit. It may still be starting: try for 2 s.
  var fields: [String: LogValue] = ["v1": .b(v1Call != nil)]
  if let r = startRequest, let frame = makeFrame(r) {
    var res = sendFrame(frame, socketPath: socketPath, appPath: nil)
    let start = Date()
    while !res.ok && res.reply.hasPrefix("error: connect") && Date().timeIntervalSince(start) < 2 {
      usleep(50_000)
      res = sendFrame(frame, socketPath: socketPath, appPath: nil)
    }
    fields["forwarded"] = .s(r.op)
    fields["ok"] = .b(res.ok)
  }
  log("start.second-copy", fields)
  exit(0)
}
if case .some(.none) = v1Call {
  log("start.bad-v1-call", level: "warn")
}

let app = NSApplication.shared
let delegate = AppDelegate(startRequest: startRequest, showHistory: args.contains("--show-history"))
app.delegate = delegate
app.run()
