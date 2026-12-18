// Self-check and diagnostics (plan 4.13). Neither holds message text or titles.

import AppKit
import ServiceManagement
import UserNotifications

/// The hooks Claude Code must run, by event.
let hookScripts: [(event: String, script: String)] = [
  ("Notification", "notify-pane.sh"),
  ("UserPromptSubmit", "clear-pane.sh"),
  ("PermissionRequest", "permission-pane.sh"),
  ("PostToolUse", "tool-done-pane.sh"),
  // A tool call that fails after Johan approved it ends with PostToolUseFailure, not PostToolUse.
  ("PostToolUseFailure", "tool-done-pane.sh"),
]

/// The hook entries missing from ~/.claude/settings.json (read only).
func missingHooks() -> [String] {
  guard let data = FileManager.default.contents(atPath: settingsPath),
    let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
    let hooks = obj["hooks"] as? [String: Any]
  else {
    return hookScripts.map(\.event)
  }
  return hookScripts.filter { h in
    let groups = hooks[h.event] as? [[String: Any]] ?? []
    let commands = groups.flatMap { ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String } }
    return !commands.contains { $0.contains("/" + h.script) }
  }.map(\.event)
}

/// Hook lines from the past day that could not read the prompt source, for any reason (no
/// line found, no or a bad prompt id, a bad transcript path). Only those prompt lines are warn.
func unknownPromptSources() -> Int {
  let since = Date().addingTimeInterval(-86400)
  return readLogLines().filter {
    $0.contains("\"ev\":\"hook\"") && $0.contains("\"event\":\"prompt\"") && $0.contains("\"lvl\":\"warn\"")
      && (logLineTime($0) ?? .distantPast) > since
  }.count
}

func loginStatus() -> String {
  switch SMAppService.mainApp.status {
  case .notRegistered: return "not registered"
  case .enabled: return "enabled"
  case .requiresApproval: return "needs approval in System Settings"
  case .notFound: return "not found"
  @unknown default: return "unknown"
  }
}

/// The app's signing certificate: signed by the personal one, and when it ends.
func signatureCheck() -> (ok: Bool, ends: Date?) {
  var code: SecStaticCode?
  var req: SecRequirement?
  guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code) == errSecSuccess, let code,
    SecRequirementCreateWithString(signerRequirement as CFString, [], &req)
      == errSecSuccess, let req
  else {
    return (false, nil)
  }
  let ok = SecStaticCodeCheckValidity(code, [], req) == errSecSuccess
  var info: CFDictionary?
  SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
  let certs = (info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate]
  var ends: Date?
  if #available(macOS 15, *), let cert = certs?.first {
    ends = SecCertificateCopyNotValidAfterDate(cert) as Date?
  }
  return (ok, ends)
}

extension AppDelegate {
  func runChecks() {
    lastChecks = Date()
    UNUserNotificationCenter.current().getNotificationSettings { s in
      let allowed = s.authorizationStatus == .authorized
      let persistent = s.alertStyle == .alert
      let style = s.alertStyle == .alert ? "Persistent" : s.alertStyle == .banner ? "Temporary" : "none"
      tmuxQueue.async {
        let tv = run(tmuxPath, ["-V"])
        let missing = missingHooks()
        let unknown = unknownPromptSources()
        DispatchQueue.main.async {
          self.finishChecks(
            allowed: allowed, persistent: persistent, style: style, tmux: tv, missing: missing,
            unknown: unknown)
        }
      }
    }
  }

  private func finishChecks(
    allowed: Bool, persistent: Bool, style: String, tmux tv: RunResult, missing: [String], unknown: Int
  ) {
    var c: [Check] = []
    c.append(
      Check(
        name: "Notifications", red: !allowed,
        note: !allowed ? "not allowed" : persistent ? "allowed, Persistent" : "allowed, style \(style), not Persistent"))
    let target = NSAppleEventDescriptor(bundleIdentifier: ghosttyId)
    let ae = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false)
    ghosttyAllowed = ae != -1743
    let aeNote =
      ae == noErr ? "allowed" : ae == -1743 ? "denied: in-view clearing is off" : ae == -1744
      ? "not asked yet" : ae == -600 ? "Ghostty not running" : "error \(ae)"
    c.append(Check(name: "Control Ghostty", red: ae == -1743, note: aeNote))
    var st = stat()
    let mode = stat(socketPath, &st) == 0 ? Int(st.st_mode & 0o777) : -1
    let socketOk = server?.isListening == true && mode == 0o600
    c.append(
      Check(
        name: "Socket", red: !socketOk,
        note: socketOk ? "listening, mode 600" : mode < 0 ? "missing; \(serverNote)" : String(format: "mode %o; %@", mode, serverNote)))
    c.append(Check(name: "History store", red: store.note != "ok" && store.note != "opening", note: store.note))
    tmuxVersion = tv.code == 0 ? tv.out : "?"
    c.append(Check(name: "tmux", red: tv.code != 0, note: tv.code == 0 ? tv.out : "tmux -V failed"))
    let ghostty = NSWorkspace.shared.urlForApplication(withBundleIdentifier: ghosttyId) != nil
    c.append(Check(name: "Ghostty", red: !ghostty, note: ghostty ? "installed" : "not installed"))
    let sig = signatureCheck()
    var sigNote = sig.ok ? "personal certificate" : "not signed by \(signerName)"
    if let ends = sig.ends {
      let days = Int(ends.timeIntervalSinceNow / 86400)
      sigNote += days < 30 ? ", ends in \(days) days: renew it" : ", ends \(ends.formatted(date: .abbreviated, time: .omitted))"
    }
    c.append(Check(name: "Signature", red: !sig.ok, note: sigNote))
    c.append(
      Check(
        name: "Hooks", red: !missing.isEmpty,
        note: missing.isEmpty ? "all five in settings.json" : "missing: " + missing.joined(separator: ", ")))
    c.append(Check(name: "Start at login", red: false, note: loginStatus()))
    c.append(
      Check(
        name: "Prompt source", red: false,
        note: unknown == 0 ? "ok" : "\(unknown) prompts with an unknown source in the past day"))
    checks = c
    log("checks", ["red": .list(c.filter(\.red).map(\.name))], level: c.contains { $0.red } ? "warn" : "info")
    refresh()
  }

  // MARK: Diagnostics

  func diagnosticsJSON(pretty: Bool) -> Data {
    var ru = rusage()
    getrusage(RUSAGE_SELF, &ru)
    func secs(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
      }
    }
    let iso = ISO8601DateFormatter()
    let lines = readLogLines()
    let dayAgo = Date().addingTimeInterval(-86400)
    let errors = lines.filter { $0.contains("\"lvl\":\"error\"") && (logLineTime($0) ?? .distantPast) > dayAgo }
    let fm = FileManager.default
    let reportsDir = NSHomeDirectory() + "/Library/Logs/DiagnosticReports"
    let twoWeeks = Date().addingTimeInterval(-14 * 86400)
    let crashes = ((try? fm.contentsOfDirectory(atPath: reportsDir)) ?? []).filter { name in
      name.hasPrefix("claude-panes")
        && ((try? fm.attributesOfItem(atPath: reportsDir + "/" + name))?[.modificationDate] as? Date ?? .distantPast)
          > twoWeeks
    }.sorted()
    let storeBytes = ["", "-wal", "-shm"].reduce(0) {
      $0 + (((try? fm.attributesOfItem(atPath: storePath + $1))?[.size] as? Int) ?? 0)
    }
    let ghosttyVersion =
      NSWorkspace.shared.urlForApplication(withBundleIdentifier: ghosttyId).flatMap {
        Bundle(url: $0)?.infoDictionary?["CFBundleShortVersionString"] as? String
      } ?? "?"
    let open = alerts.values.sorted { $0.postedAt < $1.postedAt }
    let obj: [String: Any] = [
      "app": appName,
      "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "?",
      "build": Bundle.main.infoDictionary?["CFBundleVersion"] ?? "?",
      "macos": ProcessInfo.processInfo.operatingSystemVersionString,
      "tmux": tmuxVersion,
      "ghostty": ghosttyVersion,
      "pid": Int(getpid()),
      "uptime_s": Int(Date().timeIntervalSince(startedAt)),
      "cpu_s": secs(ru.ru_utime) + secs(ru.ru_stime),
      "memory_mb": kr == KERN_SUCCESS ? Int(info.resident_size / 1_048_576) : -1,
      "settings": [
        "pause_min": pauseMinutes, "snooze_min": [15, 60], "in_view_s": inViewSeconds,
        "active_window_s": activeWindowSeconds, "recent_h": recentHours, "history_days": historyDays,
        "time_scale": timeScale,
      ],
      "checks": checks.map { ["name": $0.name, "red": $0.red, "note": $0.note] },
      "counts": [
        "waiting": open.filter { $0.snoozedUntil == nil && $0.delivered }.count,
        "held": open.filter { $0.snoozedUntil == nil && !$0.delivered }.count,
        "snoozed": open.filter { $0.snoozedUntil != nil }.count,
        "recent": recent.count,
        "history": historyCount,
      ],
      // Ids only: no titles, no message text.
      "alerts": open.map { a -> [String: Any] in
        var d: [String: Any] = [
          "key": a.key, "kind": a.kind, "posted": iso.string(from: a.postedAt), "delivered": a.delivered,
          "snoozes": a.snoozeCount,
        ]
        if let t = a.tool { d["tool"] = t }
        if let s = a.snoozedUntil { d["snoozed_until"] = iso.string(from: s) }
        if dwellStart[a.key] != nil { d["in_view"] = true }
        return d
      },
      "recent_ended": recent.prefix(recentRows).map { ["key": $0.key, "reason": $0.endReason ?? ""] },
      "pending_permissions": pending.map { ["key": $0.key, "tool": $0.value.tool, "keys": $0.value.keys.count] },
      "paused_until": pauseUntil.map { iso.string(from: $0) } ?? "",
      "in_view_state": inViewState,
      "notification_center": deliveredKeys,
      "unknown_in_notification_center": deliveredKeys.filter { alerts[$0] == nil },
      "ui": [
        "hidden": NSApp.isHidden,
        "history_window_visible": historyWindow?.isVisible ?? false,
        "activation_policy": NSApp.activationPolicy() == .regular ? "regular" : "accessory",
        "menu_open": menuOpen,
        "icon": iconState,
        "count_title": statusItem.button?.title ?? "",
      ],
      "store_bytes": storeBytes,
      "store_note": store.note,
      "login_item": loginStatus(),
      "log_tail": Array(lines.suffix(200)),
      "errors_past_day": Array(errors.suffix(50)),
      "crash_reports": crashes,
    ]
    var opts: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
    if pretty {
      opts.insert(.prettyPrinted)
    }
    return (try? JSONSerialization.data(withJSONObject: obj, options: opts)) ?? Data("{}".utf8)
  }
}
