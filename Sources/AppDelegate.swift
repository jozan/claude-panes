// The menu bar app: state in memory, requests from the hooks, alerts, and the 1 s tick.

import AppKit
import ServiceManagement
import UserNotifications

/// A permission prompt waiting in a pane: the tool and the hashes of its input keys.
struct PendingPermission {
  let tool: String
  let keys: Set<String>
}

/// A number from the app's saved defaults only. `UserDefaults.standard` would also take one
/// from the launch arguments (`open --args -pauseUntil 1e300`; audit finding 4).
func savedDefault(_ key: String) -> Double? {
  let domain = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") ?? [:]
  return (domain[key] as? NSNumber)?.doubleValue
}

struct Check {
  let name: String
  let red: Bool
  let note: String
}

// Defaults (plan 1, locked).
let pauseMinutes = 45.0
let inViewSeconds = 10.0
let activeWindowSeconds = 30.0
let recentHours = 4.0
let recentRows = 10
let historyDays = 14.0

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate,
  UNUserNotificationCenterDelegate
{
  let startRequest: Request?
  let showHistoryAtStart: Bool
  let startedAt = Date()
  /// Test-only: minutes pass this many times faster (snooze, pause, ages). Default 1.
  let timeScale: Double = {
    let v = savedDefault("debugTimeScale") ?? 1
    return v.isFinite ? min(max(v, 1), 3600) : 1
  }()

  var store: Store!
  var server: SocketServer?
  var serverNote = "not started"

  // State, main thread only.
  var alerts: [String: AlertRecord] = [:]  // open alerts by key, one per pane
  var pending: [String: PendingPermission] = [:]  // by key
  var recent: [AlertRecord] = []  // ended, newest first
  var clearCount: [String: Int] = [:]  // by key: a slow notify must not bring back a cleared pane
  var lastClear: [String: String] = [:]  // by key: the reason of the last clear
  var historyCount = 0
  var loaded = false
  var storeLoaded = false  // the store's state has come (late or not)
  /// Responses to alerts the app did not know yet, because the store was slow: by key, the
  /// alert's id and the action. The late load applies them, or the alert comes back.
  var earlyResponses: [String: (id: String?, action: String)] = [:]
  var afterLoad: [() -> Void] = []

  // Menu and icon.
  let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  let menu = NSMenu()
  var menuOpen = false
  var icons: [String: NSImage] = [:]
  var timeItems: [(item: NSMenuItem, key: String)] = []
  var pauseItem: NSMenuItem?

  // History window.
  var historyWindow: NSWindow?
  let historyModel = HistoryModel()

  // In view.
  var dwellStart: [String: Date] = [:]
  var polling = false
  var inViewState = ""
  var tmuxRest = SocketRest(seconds: 60)  // in view leaves a hung tmux server alone this long
  var deliveredKeys: [String] = []  // in Notification Center, for the diagnostics
  var ghosttyAllowed = true
  lazy var focusScript: NSAppleScript? = {
    let s = NSAppleScript(
      source: """
        with timeout of 2 seconds
          tell application id "\(ghosttyId)" to get tty of focused terminal of selected tab of front window
        end timeout
        """)
    var error: NSDictionary?
    s?.compileAndReturnError(&error)
    return s
  }()

  // Checks.
  var checks: [Check] = []
  var tmuxVersion = "?"
  var lastChecks = Date()
  var lastPrune = Date()
  var sigterm: DispatchSourceSignal?

  init(startRequest: Request?, showHistory: Bool) {
    self.startRequest = startRequest
    self.showHistoryAtStart = showHistory
  }

  /// The pause end, kept in memory and saved. Read once at start, from the saved defaults only.
  lazy var pauseEnd: Date? = {
    guard let t = savedDefault("pauseUntil"), t.isFinite, t > 0 else {
      return nil
    }
    // Never longer than one pause from now (audit finding 4: a huge value crashed the menu).
    let latest = Date().addingTimeInterval(seconds(minutes: pauseMinutes))
    return min(Date(timeIntervalSince1970: t), latest)
  }()

  var pauseUntil: Date? {
    get { pauseEnd }
    set {
      pauseEnd = newValue
      UserDefaults.standard.set(newValue?.timeIntervalSince1970 ?? 0, forKey: "pauseUntil")
    }
  }

  var isPaused: Bool { (pauseUntil ?? .distantPast) > Date() }

  /// Real seconds for `minutes` of app time.
  func seconds(minutes: Double) -> Double { minutes * 60 / timeScale }

  // MARK: Start and stop

  func applicationWillFinishLaunching(_ n: Notification) {
    // Set before launch ends, so a click that started the app reaches us.
    UNUserNotificationCenter.current().delegate = self
  }

  func applicationDidFinishLaunching(_ n: Notification) {
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    log(
      "app.start",
      [
        "version": .s(version), "start_request": .s(startRequest?.op ?? ""),
        "show_history": .b(showHistoryAtStart), "time_scale": .d(timeScale),
      ])
    setUpIcons()
    setUpMenu()
    NSApp.mainMenu = makeMainMenu()
    let category = UNNotificationCategory(
      identifier: "alert",
      actions: [UNNotificationAction(identifier: "snooze15", title: "Snooze 15 min", options: [])],
      intentIdentifiers: [], options: [.customDismissAction])
    UNUserNotificationCenter.current().setNotificationCategories([category])
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { ok, _ in
      log("notify.allowed", ["ok": .b(ok)])
    }
    store = Store()
    loadState()
    startServer()
    let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    RunLoop.main.add(t, forMode: .common)
    // pkill and logout send SIGTERM: finish the store writes first.
    signal(SIGTERM, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    src.setEventHandler { NSApp.terminate(nil) }
    src.resume()
    sigterm = src
    registerLoginItemOnce()
    runChecks()
    pruneStore()
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    // Wait here, at most 1.5 s, for the store writes to finish. Not .terminateLater: a quit from
    // the SIGTERM handler runs inside a main-queue block, and the reply would wait for main-queue
    // blocks that can never run (the app hung on quit, found by r5-visible).
    let done = store.flushSync(timeout: 1.5)
    log("app.quit", ["store_flushed": .b(done)])
    return .terminateNow
  }

  private func startServer() {
    let req = ownDesignatedRequirement()
    if req == nil {
      log("socket.no-requirement", level: "error")
    }
    let s = SocketServer(
      path: socketPath, peerRequirement: req,
      onRequest: { [weak self] r, answer in self?.handle(r, answer: answer) },
      onResult: { r in
        log(
          "conn", ["op": .s(r.op), "outcome": .s(r.outcome), "peer_pid": .i(Int(r.peerPid)), "ms": .i(r.ms)],
          level: r.outcome == "ok" ? "info" : "warn")
      })
    do {
      try s.start()
      server = s
      serverNote = "listening"
      log("socket.listening")
    } catch {
      serverNote = "not listening (\(error))"
      log("socket.failed", ["error": .s("\(error)")], level: "error")
    }
  }

  /// First start only: start at login. If Johan turns it off later, it stays off.
  private func registerLoginItemOnce() {
    let key = "loginItemRegisteredOnce"
    guard !UserDefaults.standard.bool(forKey: key) else {
      return
    }
    do {
      try SMAppService.mainApp.register()
      UserDefaults.standard.set(true, forKey: key)
      log("login.registered")
    } catch {
      log("login.register-failed", ["error": .s("\(error)")], level: "error")
    }
  }

  // MARK: Loading the state from the store

  private func loadState() {
    let since = Date().addingTimeInterval(-recentHours * 3600 / timeScale)
    store.run { s in
      let open = await s.openRecords()
      let recent = await s.recent(since: since, limit: 50)
      let count = await s.count()
      DispatchQueue.main.async { self.didLoad(open: open, recent: recent, count: count) }
    }
    // A locked store must not hold up the hooks: go on without it after 2 s.
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
      if !self.loaded {
        log("store.load-slow", level: "warn")
        self.finishLoad()
      }
    }
  }

  private func didLoad(open: [AlertRecord], recent loadedRecent: [AlertRecord], count: Int) {
    historyCount = count
    let late = loaded
    storeLoaded = true
    var held: [String] = []
    // Two open alerts for one pane (after a crash): the newest one counts.
    let (newest, older) = newestPerKey(open, key: { $0.key }, date: { $0.postedAt })
    for r in older {
      var old = r
      old.delivered = false
      old.endedAt = Date()
      old.endReason = "replaced by a newer alert"
      remember(old)
    }
    for r in newest {
      if let newer = alerts[r.key] {
        // A newer alert for the pane came while the store was slow.
        var old = r
        old.delivered = false
        old.endedAt = Date()
        old.endReason = "replaced by a newer alert"
        remember(old)
        if !newer.delivered {
          // The newer one is not on screen (held in a pause), so nothing replaced the old one
          // there: take it off, as addAlert does.
          UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [r.key])
        }
        continue
      }
      if late, let e = earlyResponses[r.key], isSameAlert(open: r.id, sent: e.id) {
        // Johan clicked, closed or snoozed it while the store was slow (macOS took it off the
        // screen then). Apply that now, or it comes back as waiting.
        earlyResponses[r.key] = nil
        var old = r
        old.delivered = false
        if e.action == "snooze15" {
          old.snoozedUntil = Date().addingTimeInterval(seconds(minutes: 15))
          old.snoozeCount += 1
          alerts[r.key] = old
          store.save(old)
          log("alert.snooze", ["key": .s(r.key), "min": .d(15), "late": .b(true)])
          continue
        }
        old.endedAt = Date()
        old.endReason = e.action == UNNotificationDismissActionIdentifier ? "dismissed the alert" : "clicked the alert"
        remember(old)
        log("alert.end", ["key": .s(r.key), "reason": .s(old.endReason ?? ""), "late": .b(true)])
        continue
      }
      if late, clearCount[r.key, default: 0] > 0 {
        // The pane was cleared while the store was slow (a prompt or a tool done). The clear
        // found nothing then, so end the alert now, or it comes back as open.
        var old = r
        old.delivered = false
        old.endedAt = Date()
        old.endReason = lastClear[r.key] ?? "cleared"
        remember(old)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [r.key])
        log("alert.end", ["key": .s(r.key), "reason": .s(old.endReason ?? "")])
        continue
      }
      alerts[r.key] = r
      if r.snoozedUntil == nil && !r.delivered {
        held.append(r.key)
      }
    }
    let known = Set(recent.map(\.id))
    recent = (recent + loadedRecent.filter { !known.contains($0.id) }).sorted { $0.endedAt! > $1.endedAt! }
    log("store.loaded", ["open": .i(open.count), "recent": .i(loadedRecent.count), "late": .b(late)])
    if !late {
      finishLoad()
    } else {
      // finishLoad ran without these alerts. Held ones (a pause that ended while the app was
      // not running) come up now.
      if !isPaused {
        for key in held {
          post(key)
        }
      }
      refresh()
    }
  }

  private func finishLoad() {
    loaded = true
    // Held alerts (a pause that ended while the app was not running) come up now.
    if !isPaused {
      for (key, a) in alerts where a.snoozedUntil == nil && !a.delivered {
        post(key)
      }
    }
    refresh()
    // The v1 call that started this copy came first: run it before the requests that waited
    // for the load (a `--clear` from a second copy must not run before its `--notify`).
    if let r = startRequest {
      apply(r)
    }
    let waiting = afterLoad
    afterLoad = []
    waiting.forEach { $0() }
    if showHistoryAtStart {
      showHistory()
    }
  }

  /// Runs `f` now, or after the state has loaded.
  func whenLoaded(_ f: @escaping () -> Void) {
    if loaded {
      f()
    } else {
      afterLoad.append(f)
    }
  }

  // MARK: Requests

  func handle(_ r: Request, answer: @escaping (String?, Data?) -> Void) {
    switch r {
    case .ping:
      answer(nil, nil)
    case .diag:
      answer(nil, diagnosticsJSON(pretty: false))
    default:
      whenLoaded {
        self.apply(r)
        answer(nil, nil)
      }
    }
  }

  func apply(_ r: Request) {
    switch r {
    case .ping, .diag:
      break
    case .notify(let socket, let pane, let kind, let message):
      notify(socket: socket, pane: pane, kind: kind, message: message)
    case .prompt(let socket, let pane):
      // The pending permission goes only with a permission alert (in end). With another alert
      // or none, it stays: its permission alert may still come.
      let key = "\(socket)|\(pane)"
      clear(key, "cleared: you typed a prompt")
    case .permission(let socket, let pane, let tool, let keys):
      let key = "\(socket)|\(pane)"
      pending[key] = PendingPermission(tool: tool, keys: Set(keys))
      log("permission.pending", ["key": .s(key), "tool": .s(tool), "keys": .i(keys.count)])
      if var a = alerts[key], a.kind == "permission_prompt", a.tool == nil {
        a.tool = tool
        alerts[key] = a
        store.save(a)
        refresh()
      }
    case .toolDone(let socket, let pane, let tool, let keys):
      let key = "\(socket)|\(pane)"
      guard let p = pending[key], p.tool == tool, p.keys.isSubset(of: Set(keys)) else {
        return
      }
      pending[key] = nil
      log("permission.done", ["key": .s(key), "tool": .s(tool)])
      clear(key, "cleared: you answered (tool done)")
    }
  }

  // MARK: Alerts

  func notify(socket: String, pane: String, kind: String, message: String) {
    let key = socket.isEmpty ? noPaneKey : "\(socket)|\(pane)"
    let clears = clearCount[key, default: 0]
    let received = Date()
    tmuxQueue.async {
      let names = socket.isEmpty ? nil : lookUpPane(socket: socket, pane: pane)
      DispatchQueue.main.async {
        self.addAlert(
          key: key, socket: socket, pane: pane, kind: kind, message: message, names: names,
          clearedMeanwhile: self.clearCount[key, default: 0] != clears, received: received)
      }
    }
  }

  private func addAlert(
    key: String, socket: String, pane: String, kind: String, message: String, names: PaneNames?,
    clearedMeanwhile: Bool, received: Date
  ) {
    var a = AlertRecord(
      id: UUID(), key: key, socket: socket, pane: pane, sessionId: names?.sessionId ?? "",
      sessionName: names?.sessionName ?? "", place: names?.place ?? "", title: names?.title ?? "Claude",
      kind: kind, tool: nil, message: stripInvisible(message), postedAt: received, snoozedUntil: nil,
      snoozeCount: 0,
      delivered: false, endedAt: nil, endReason: nil)
    if clearedMeanwhile {
      // The pane was cleared after this alert came in but before tmux named it.
      a.endedAt = Date()
      a.endReason = lastClear[key] ?? "cleared"
      store.save(a)
      log("alert.cleared-before-shown", ["key": .s(key), "kind": .s(kind)])
      return
    }
    if var old = alerts[key] {
      old.delivered = false
      old.endedAt = Date()
      old.endReason = "replaced by a newer alert"
      remember(old)
      dwellStart[key] = nil
      if isPaused {
        // The new one is held, so nothing replaces the old one on screen: take it off
        // (found in B15: the old alert stayed up for the whole pause).
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [key])
      }
      log("alert.end", ["key": .s(key), "reason": .s("replaced")])
    }
    if kind == "permission_prompt", let p = pending[key] {
      a.tool = p.tool
    } else if kind != "permission_prompt" {
      pending[key] = nil
    }
    alerts[key] = a
    log("alert.new", ["key": .s(key), "kind": .s(kind), "named": .b(names != nil), "paused": .b(isPaused)])
    if isPaused {
      store.save(a)
    } else {
      post(key)  // saves
    }
    refresh()
  }

  /// Shows the alert. Same request id per pane, so a newer one replaces it on screen.
  func post(_ key: String) {
    guard var a = alerts[key] else {
      return
    }
    let c = UNMutableNotificationContent()
    c.title = a.title
    c.subtitle = a.sessionName.isEmpty ? "" : "\(a.sessionName):\(a.place)"
    c.body = a.message.isEmpty ? defaultMessage : a.message
    c.threadIdentifier = a.sessionName.isEmpty ? noPaneKey : "\(a.socket)|\(a.sessionName)"
    c.categoryIdentifier = "alert"
    c.userInfo = ["key": key, "socket": a.socket, "pane": a.pane, "session": a.sessionId, "id": a.id.uuidString]
    a.delivered = true
    alerts[key] = a
    store.save(a)
    let id = a.id
    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: key, content: c, trigger: nil)) {
      error in
      if let error {
        log("notify.post-failed", ["key": .s(key), "error": .s(error.localizedDescription)], level: "error")
        DispatchQueue.main.async {
          // Not shown after all: held again, so a resume or the next start posts it.
          if var b = self.alerts[key], b.id == id {
            b.delivered = false
            self.alerts[key] = b
            self.store.save(b)
          }
        }
      } else {
        log("notify.posted", ["key": .s(key)])
      }
      DispatchQueue.main.async { self.refreshDelivered() }
    }
  }

  /// Ends the pane's alert, if one is open (waiting, snoozed or held).
  func clear(_ key: String, _ reason: String) {
    clearCount[key, default: 0] += 1
    lastClear[key] = reason
    if alerts[key] == nil {
      // Not known (a store write lost in a quit): still take its alert off the screen.
      UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [key])
      refreshDelivered()
      return
    }
    end(key, reason)
  }

  /// Ends the alert: off the screen, into Recent and the history.
  func end(_ key: String, _ reason: String) {
    dwellStart[key] = nil
    guard var a = alerts[key] else {
      return
    }
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [key])
    alerts[key] = nil
    if a.kind == "permission_prompt" {
      // Only a permission alert takes the pending permission with it. Another alert may end
      // while a permission waits for its own alert (it comes about 6 s after the request).
      pending[key] = nil
    }
    a.delivered = false
    a.endedAt = Date()
    a.endReason = reason
    remember(a)
    log("alert.end", ["key": .s(key), "reason": .s(reason)])
    refresh()
  }

  /// Saves an ended alert and puts it first in Recent.
  private func remember(_ a: AlertRecord) {
    store.save(a)
    recent.insert(a, at: 0)
    if recent.count > 50 {
      recent.removeLast(recent.count - 50)
    }
  }

  func snooze(_ key: String, minutes: Double) {
    guard var a = alerts[key] else {
      return
    }
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [key])
    a.snoozedUntil = Date().addingTimeInterval(seconds(minutes: minutes))
    a.snoozeCount += 1
    a.delivered = false
    alerts[key] = a
    store.save(a)
    log("alert.snooze", ["key": .s(key), "min": .d(minutes)])
    refresh()
  }

  func pause() {
    pauseUntil = Date().addingTimeInterval(seconds(minutes: pauseMinutes))
    log("pause.start", ["min": .d(pauseMinutes)])
    refresh()
  }

  func resume(_ why: String) {
    pauseUntil = nil
    log("pause.end", ["why": .s(why)])
    for (key, a) in alerts where a.snoozedUntil == nil && !a.delivered {
      post(key)
    }
    refresh()
  }

  func jump(_ key: String, _ reason: String) {
    guard let a = alerts[key] else {
      return
    }
    end(key, reason)
    jumpTo(socket: a.socket, pane: a.pane, session: a.sessionId, why: reason)
  }

  // MARK: Tick, every second

  func tick() {
    let now = Date()
    if let p = pauseUntil, p <= now {
      resume("time")
    }
    for (key, var a) in alerts {
      guard let s = a.snoozedUntil, s <= now else {
        continue
      }
      a.snoozedUntil = nil
      alerts[key] = a
      log("snooze.end", ["key": .s(key), "paused": .b(isPaused)])
      if isPaused {
        store.save(a)
      } else {
        post(key)
      }
      refresh()
    }
    let cutoff = now.addingTimeInterval(-recentHours * 3600 / timeScale)
    if let last = recent.last, let t = last.endedAt, t < cutoff {
      recent.removeAll { ($0.endedAt ?? now) < cutoff }
      if menuOpen {
        rebuildMenu()
      }
    }
    pollInView()
    if menuOpen {
      updateMenuTimes()
    }
    if now.timeIntervalSince(lastChecks) >= 600 {
      runChecks()
    }
    if now.timeIntervalSince(lastPrune) >= 3600 {
      pruneStore()
    }
  }

  func pruneStore() {
    lastPrune = Date()
    let cutoff = Date().addingTimeInterval(-historyDays * 86400)
    store.run { s in
      let removed = await s.prune(before: cutoff)
      let count = await s.count()
      log("store.prune", ["removed": .i(removed), "count": .i(count)])
      DispatchQueue.main.async { self.historyCount = count }
    }
  }

  /// After a change: icon, count, the open menu, the open history window.
  func refresh() {
    updateStatusItem()
    if menuOpen {
      rebuildMenu()
    }
    if historyWindow?.isVisible == true {
      reloadHistory()
    }
    store?.run { s in
      let count = await s.count()
      DispatchQueue.main.async { self.historyCount = count }
    }
    refreshDelivered()
  }

  /// What Notification Center holds, for the diagnostics. Read now and again 0.5 s later:
  /// a post or a removal takes a moment to show.
  func refreshDelivered() {
    for delay in [0.0, 0.5] {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
        UNUserNotificationCenter.current().getDeliveredNotifications { ns in
          let keys = ns.map(\.request.identifier).sorted()
          DispatchQueue.main.async { self.deliveredKeys = keys }
        }
      }
    }
  }

  // MARK: Notification responses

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
    let key = response.notification.request.identifier
    let sentId = info["id"] as? String
    let action = response.actionIdentifier
    DispatchQueue.main.async {
      self.whenLoaded {
        // A newer alert for the pane may have come since this one was shown: a response to the
        // old one must not end or snooze the new one.
        let same = self.alerts[key].map { isSameAlert(open: $0.id, sent: sentId) } ?? false
        log("notify.response", ["key": .s(key), "action": .s(action), "same": .b(same)])
        if self.alerts[key] == nil && !self.storeLoaded {
          // The store is slow and this alert is not known yet: keep the response for the load.
          self.earlyResponses[key] = (sentId, action)
        }
        switch action {
        case UNNotificationDefaultActionIdentifier:
          if same {
            self.jump(key, "clicked the alert")
          } else {
            // Not in memory (a lost store), or an older alert of the pane: jump anyway, as v1 did.
            jumpTo(
              socket: info["socket"] as? String ?? "", pane: info["pane"] as? String ?? "",
              session: info["session"] as? String ?? "", why: "clicked the alert")
          }
        case "snooze15":
          if same {
            self.snooze(key, minutes: 15)
          }
        case UNNotificationDismissActionIdentifier:
          if same {
            self.end(key, "dismissed the alert")
          }
        default:
          break
        }
        done()
      }
    }
  }
}
