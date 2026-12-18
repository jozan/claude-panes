// The menu bar icon and its menu (plan 4.9).

import AppKit

extension AppDelegate {
  func setUpIcons() {
    for name in ["idle", "waiting", "paused", "problem"] {
      if let url = Bundle.main.url(forResource: "menubar-\(name)", withExtension: "svg"),
        let img = NSImage(contentsOf: url)
      {
        img.isTemplate = true
        img.size = NSSize(width: 18, height: 18)
        icons[name] = img
      } else {
        log("icon.missing", ["name": .s(name)], level: "error")
      }
    }
  }

  func setUpMenu() {
    statusItem.button?.imagePosition = .imageLeading
    menu.delegate = self
    menu.autoenablesItems = false
    statusItem.menu = menu
    updateStatusItem()
  }

  /// Waiting alerts, not snoozed (held ones count too).
  var waitingCount: Int { alerts.values.filter { $0.snoozedUntil == nil }.count }

  var hasProblem: Bool { checks.contains { $0.red } }

  var iconState: String {
    hasProblem ? "problem" : isPaused ? "paused" : waitingCount > 0 ? "waiting" : "idle"
  }

  func updateStatusItem() {
    let n = waitingCount
    statusItem.button?.image = icons[iconState]
    statusItem.button?.title = n > 0 ? " \(n)" : ""
    statusItem.button?.toolTip = appName
  }

  // MARK: Open and close

  func menuWillOpen(_ m: NSMenu) {
    guard m === menu else {
      return
    }
    menuOpen = true
    rebuildMenu()
  }

  func menuDidClose(_ m: NSMenu) {
    guard m === menu else {
      return
    }
    menuOpen = false
  }

  // MARK: Text

  func age(_ d: Date) -> String {
    let s = Int(Date().timeIntervalSince(d) * timeScale)
    if s < 60 {
      return "just now"
    }
    if s < 3600 {
      return "\(s / 60) min"
    }
    return "\(s / 3600) h"
  }

  func backIn(_ d: Date) -> String {
    let m = Int((d.timeIntervalSinceNow * timeScale / 60).rounded(.up))
    return "back in \(max(m, 1)) min"
  }

  func clock(_ d: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    return f.string(from: d)
  }

  func kindText(_ a: AlertRecord) -> String {
    switch a.kind {
    case "permission_prompt" where a.tool == "AskUserQuestion":
      return "asks a question"
    case "permission_prompt" where a.tool != nil:
      return "needs permission: \(a.tool!)"
    case "idle_prompt":
      return "waiting for your input"
    default:
      return a.kind.replacingOccurrences(of: "_", with: " ")
    }
  }

  /// A row with tab stops: left at 0, 170, 225; the time right-aligned at 480.
  func rowTitle(_ cols: [String], right: String) -> NSAttributedString {
    let p = NSMutableParagraphStyle()
    p.tabStops = [
      NSTextTab(textAlignment: .left, location: 170), NSTextTab(textAlignment: .left, location: 225),
      NSTextTab(textAlignment: .right, location: 480),
    ]
    let font = NSFont.menuFont(ofSize: 0)
    let s = NSMutableAttributedString(
      string: cols.joined(separator: "\t") + "\t", attributes: [.paragraphStyle: p, .font: font])
    s.append(
      NSAttributedString(
        string: right,
        attributes: [
          .paragraphStyle: p, .foregroundColor: NSColor.secondaryLabelColor,
          .font: NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .regular),
        ]))
    return s
  }

  func alertRowTitle(_ a: AlertRecord) -> NSAttributedString {
    if let until = a.snoozedUntil {
      return rowTitle([String(a.title.prefix(24)), a.place, ""], right: backIn(until))
    }
    return rowTitle([String(a.title.prefix(24)), a.place, kindText(a)], right: age(a.postedAt))
  }

  var pauseRowTitle: String {
    if let p = pauseUntil, p > Date() {
      let m = Int((p.timeIntervalSinceNow * timeScale / 60).rounded(.up))
      return "Paused · \(max(m, 1)) min left · Resume now"
    }
    return "Pause alerts for 45 min"
  }

  // MARK: Building

  func item(_ title: String, _ action: Selector?, _ key: String? = nil) -> NSMenuItem {
    let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
    i.target = self
    i.representedObject = key
    return i
  }

  func rebuildMenu() {
    menu.removeAllItems()
    timeItems = []
    let pauseRow = item(pauseRowTitle, #selector(pauseRowClicked))
    pauseItem = pauseRow
    menu.addItem(pauseRow)

    let waiting = alerts.values.filter { $0.snoozedUntil == nil }
    let bySession = Dictionary(grouping: waiting) { $0.sessionName.isEmpty ? "No tmux" : $0.sessionName }
    for session in bySession.keys.sorted() {
      menu.addItem(.separator())
      menu.addItem(.sectionHeader(title: session))
      for a in bySession[session]!.sorted(by: { $0.postedAt > $1.postedAt }) {
        let row = item("", #selector(rowClicked(_:)), a.key)
        row.attributedTitle = alertRowTitle(a)
        let sub = NSMenu()
        sub.autoenablesItems = false
        sub.addItem(item("Snooze 15 min", #selector(snooze15(_:)), a.key))
        sub.addItem(item("Snooze 1 h", #selector(snooze60(_:)), a.key))
        sub.addItem(item("Dismiss", #selector(dismissRow(_:)), a.key))
        row.submenu = sub
        menu.addItem(row)
        timeItems.append((row, a.key))
      }
    }

    let snoozed = alerts.values.filter { $0.snoozedUntil != nil }.sorted { $0.snoozedUntil! < $1.snoozedUntil! }
    if !snoozed.isEmpty {
      menu.addItem(.separator())
      menu.addItem(.sectionHeader(title: "Snoozed"))
      for a in snoozed {
        let row = item("", #selector(rowClicked(_:)), a.key)
        row.attributedTitle = alertRowTitle(a)
        menu.addItem(row)
        timeItems.append((row, a.key))
      }
    }

    menu.addItem(.separator())
    menu.addItem(.sectionHeader(title: "Recent (4 h)"))
    for a in recent.prefix(recentRows) {
      let row = item("", nil)
      row.attributedTitle = rowTitle([a.where_, "", a.endReason ?? ""], right: clock(a.endedAt ?? Date()))
      row.isEnabled = false
      menu.addItem(row)
    }
    menu.addItem(item("Show full history…", #selector(showHistoryClicked)))

    menu.addItem(.separator())
    let trouble = item("Troubleshoot", nil)
    let sub = NSMenu()
    sub.autoenablesItems = false
    for c in checks {
      let line = NSMenuItem(title: "\(c.red ? "🔴" : "🟢") \(c.name): \(c.note)", action: nil, keyEquivalent: "")
      line.isEnabled = false
      sub.addItem(line)
    }
    sub.addItem(.separator())
    sub.addItem(item("Run checks again", #selector(runChecksClicked)))
    sub.addItem(item("Copy diagnostics", #selector(copyDiagnostics)))
    trouble.submenu = sub
    menu.addItem(trouble)
    menu.addItem(.separator())
    menu.addItem(item("Quit \(appName)", #selector(quitClicked)))
  }

  /// While the menu is open: the times and the pause row, in place.
  func updateMenuTimes() {
    for (row, key) in timeItems {
      if let a = alerts[key] {
        row.attributedTitle = alertRowTitle(a)
      }
    }
    pauseItem?.title = pauseRowTitle
  }

  // MARK: Actions

  @objc func pauseRowClicked() {
    if isPaused {
      resume("menu")
    } else {
      pause()
    }
  }

  @objc func rowClicked(_ sender: NSMenuItem) {
    guard let key = sender.representedObject as? String else {
      return
    }
    jump(key, "clicked in the menu")
  }

  @objc func snooze15(_ sender: NSMenuItem) {
    if let key = sender.representedObject as? String {
      snooze(key, minutes: 15)
    }
  }

  @objc func snooze60(_ sender: NSMenuItem) {
    if let key = sender.representedObject as? String {
      snooze(key, minutes: 60)
    }
  }

  @objc func dismissRow(_ sender: NSMenuItem) {
    if let key = sender.representedObject as? String {
      end(key, "dismissed in the menu")
    }
  }

  @objc func showHistoryClicked() { showHistory() }
  @objc func runChecksClicked() { runChecks() }
  @objc func quitClicked() { NSApp.terminate(nil) }

  @objc func copyDiagnostics() {
    let d = String(decoding: diagnosticsJSON(pretty: true), as: UTF8.self)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(d, forType: .string)
    log("diag.copied", ["bytes": .i(d.utf8.count)])
  }

  /// The app menu bar while the history window is open: Close, Quit, and Edit for the search field.
  func makeMainMenu() -> NSMenu {
    let main = NSMenu()
    let appItem = NSMenuItem()
    let appMenu = NSMenu()
    appMenu.addItem(NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
    appMenu.addItem(.separator())
    appMenu.addItem(NSMenuItem(title: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    appItem.submenu = appMenu
    main.addItem(appItem)
    let editItem = NSMenuItem()
    let edit = NSMenu(title: "Edit")
    edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
    edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
    edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
    edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
    editItem.submenu = edit
    main.addItem(editItem)
    return main
  }
}
