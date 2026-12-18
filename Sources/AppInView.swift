// In view (plan 4.6): an alert clears after 10 s straight with its pane on screen in the
// focused Ghostty terminal, while Johan is there. Not tmux's `focused` flag: tmux sets it on
// attach and `switch-client` even with no real focus.

import AppKit

extension AppDelegate {
  /// Called every second.
  func pollInView() {
    // Waiting, snoozed or held: all open alerts with a tmux pane.
    let watched = alerts.values.filter { !$0.socket.isEmpty }
    guard !watched.isEmpty else {
      dwellStart = [:]
      return
    }
    guard !polling else {
      return
    }
    // 1. Cheap checks on the main thread.
    let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == ghosttyId
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    let locked = (session?["CGSSessionScreenIsLocked"] as? Bool) ?? false
    let idle = CGEventSource.secondsSinceLastEventType(
      .combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    guard front, !locked, idle < activeWindowSeconds, ghosttyAllowed else {
      cancelAllDwell(
        state: "front=\(front) locked=\(locked) active=\(idle < activeWindowSeconds) ghostty_ok=\(ghosttyAllowed)")
      return
    }
    // 2. On the tmux queue: which pane each client shows. A server that did not answer in
    // time rests for a minute.
    let sockets = Set(watched.map(\.socket)).filter { !tmuxRest.isResting($0) }
    guard !sockets.isEmpty else {
      cancelAllDwell(state: "tmux servers resting")
      return
    }
    polling = true
    tmuxQueue.async {
      var shown: [String: [String: String]] = [:]  // socket -> client tty -> pane
      var failed: [String] = []
      for s in sockets where isValidSocket(s) {
        let r = tmux(s, ["list-clients", "-F", "#{client_tty}\t#{pane_id}"])
        if r.code == -1 && r.err.hasPrefix("killed") {
          failed.append(s)
        }
        for line in r.out.split(separator: "\n") {
          let f = line.split(separator: "\t").map(String.init)
          if f.count == 2, isTty(f[0]), isPaneId(f[1]) {
            shown[s, default: [:]][f[0]] = f[1]
          }
        }
      }
      DispatchQueue.main.async {
        for s in failed {
          self.tmuxRest.failed(s)
          log("inview.rest", ["socket": .s(s), "s": .d(self.tmuxRest.seconds)], level: "warn")
        }
        self.finishInView(shown)
      }
    }
  }

  private func finishInView(_ shown: [String: [String: String]]) {
    polling = false
    // 3. No client shows a pane with an alert: stop before asking Ghostty.
    let candidates = alerts.values.filter { a in
      shown[a.socket]?.values.contains(a.pane) == true
    }
    guard !candidates.isEmpty else {
      cancelAllDwell(state: "no client shows an alert pane")
      return
    }
    guard let tty = ghosttyFocusedTty() else {
      cancelAllDwell(state: "no focused Ghostty terminal")
      return
    }
    setInViewState("focused tty \(tty)")
    // 4. In view: the client on the focused terminal's tty shows the alert's pane.
    let now = Date()
    for a in alerts.values where !a.socket.isEmpty {
      if shown[a.socket]?[tty] == a.pane {
        if let since = dwellStart[a.key] {
          if now.timeIntervalSince(since) >= inViewSeconds {
            log("inview.clear", ["key": .s(a.key)])
            // end, not clear: clear also drops a notify for the pane that tmux is naming now.
            end(a.key, "cleared: in view 10 s")
          }
        } else {
          dwellStart[a.key] = now
          log("inview.start", ["key": .s(a.key)])
        }
      } else if dwellStart[a.key] != nil {
        dwellStart[a.key] = nil
        log("inview.cancel", ["key": .s(a.key), "why": .s("other pane or terminal")])
      }
    }
  }

  private func cancelAllDwell(state: String) {
    setInViewState(state)
    for key in dwellStart.keys {
      log("inview.cancel", ["key": .s(key), "why": .s(state)])
    }
    dwellStart = [:]
  }

  /// Logs the state only when it changes, not every tick.
  private func setInViewState(_ s: String) {
    if s != inViewState {
      inViewState = s
      log("inview.state", ["s": .s(s)])
    }
  }

  /// The tty of the focused terminal in Ghostty's front window. 21-27 ms.
  func ghosttyFocusedTty() -> String? {
    var error: NSDictionary?
    let r = focusScript?.executeAndReturnError(&error)
    if let error {
      let n = error[NSAppleScript.errorNumber] as? Int ?? 0
      if n == -1743 {
        ghosttyAllowed = false  // the self-check turns it on again when allowed
      }
      setInViewState("ghostty error \(n)")
      return nil
    }
    guard let tty = r?.stringValue, isTty(tty) else {
      return nil
    }
    return tty
  }
}
