// Paths and names used by both the app and the hook client.

import Foundation

let appName = "Claude Panes"
let tmuxPath = "/opt/homebrew/bin/tmux"
let ghosttyId = "com.mitchellh.ghostty"
let signerName = "Apple Development: johan@latehours.net (7H9RFA6Y9K)"
let signerTeam = "A3V562R336"  // the team ID (the certificate's OU), not the ID in its name
/// The app must be signed by Johan's personal certificate, issued by Apple: the name alone would
/// also match a self-signed certificate with that name (audit finding 8).
let signerRequirement =
  "anchor apple generic and certificate leaf[subject.CN] = \"\(signerName)\" and certificate leaf[subject.OU] = \"\(signerTeam)\""
let supportDir = NSHomeDirectory() + "/Library/Application Support/Claude Panes"
let socketPath = supportDir + "/panes.sock"
let lockPath = supportDir + "/app.lock"
let storePath = supportDir + "/history.store"
let settingsPath = NSHomeDirectory() + "/.claude/settings.json"
let projectsDir = NSHomeDirectory() + "/.claude/projects/"
let noPaneKey = "no-pane"
let defaultMessage = "Claude needs your attention"

/// The app bundle this binary is in, or nil when it runs outside one (then nothing is started).
var appBundlePath: String? {
  let p = Bundle.main.bundlePath
  return p.hasSuffix(".app") ? p : nil
}

/// True if a response to an alert shown with record id `sent` is for the pane's open alert
/// `open`, not for an older one it replaced. No id: shown by an older build, so it is.
func isSameAlert(open: UUID, sent: String?) -> Bool {
  sent == nil || sent == open.uuidString
}

/// The error code in an answer line, "ok", or the client's own error text.
func answerCode(_ reply: String) -> String {
  if reply.hasPrefix("{\"ok\":true") {
    return "ok"
  }
  if let r = reply.range(of: "\"error\":\"") {
    return String(reply[r.upperBound...].prefix { $0 != "\"" })
  }
  return reply
}
