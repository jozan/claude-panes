// The history window (plan 4.10): a floating window that AeroSpace manages as floating. The
// app has a Dock icon only while it is open: AeroSpace manages no window of an app without one.

import AppKit
import SwiftUI

final class HistoryModel: ObservableObject {
  @Published var rows: [AlertRecord] = []
  @Published var loaded = false
}

struct HistoryView: View {
  @ObservedObject var model: HistoryModel
  @State private var search = ""
  @State private var session = "All sessions"

  private var sessions: [String] {
    ["All sessions"] + Set(model.rows.map { $0.sessionName.isEmpty ? "no tmux" : $0.sessionName }).sorted()
  }

  private var shown: [AlertRecord] {
    model.rows.filter { r in
      let s = r.sessionName.isEmpty ? "no tmux" : r.sessionName
      return (session == "All sessions" || s == session)
        && (search.isEmpty || r.title.localizedCaseInsensitiveContains(search)
          || r.where_.localizedCaseInsensitiveContains(search)
          || r.message.localizedCaseInsensitiveContains(search))
    }
  }

  private func went(_ r: AlertRecord) -> String {
    if let t = r.endedAt {
      return "\(r.endReason ?? "ended") · \(t.formatted(date: .omitted, time: .shortened))"
    }
    if r.snoozedUntil != nil {
      return "snoozed"
    }
    return r.delivered ? "waiting" : "held"
  }

  var body: some View {
    VStack(spacing: 8) {
      HStack {
        TextField("Search Claude name, pane or message", text: $search)
          .textFieldStyle(.roundedBorder)
        Picker("", selection: $session) {
          ForEach(sessions, id: \.self) { Text($0) }
        }
        .frame(width: 200)
      }
      Table(shown) {
        TableColumn("Came") { r in Text(r.postedAt.formatted(.dateTime.day().month().hour().minute())) }
          .width(min: 90, ideal: 110)
        TableColumn("Claude") { r in Text(r.title) }.width(min: 80, ideal: 150)
        TableColumn("Pane") { r in Text(r.where_) }.width(min: 80, ideal: 140)
        TableColumn("Message") { r in Text(r.message.isEmpty ? defaultMessage : r.message).lineLimit(1) }
        TableColumn("Went") { r in Text(went(r)) }.width(min: 120, ideal: 220)
        TableColumn("Snoozes") { r in Text(r.snoozeCount > 0 ? "\(r.snoozeCount)" : "") }.width(60)
      }
      Text(
        model.loaded
          ? "\(shown.count) of \(model.rows.count) alerts, past 14 days" : "Loading…"
      )
      .font(.caption)
      .foregroundStyle(.secondary)
    }
    .padding(10)
    .frame(minWidth: 720, minHeight: 360)
  }
}

extension AppDelegate {
  func showHistory() {
    if historyWindow == nil {
      let w = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 960, height: 520),
        styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
      w.title = "\(appName) history"
      w.level = .floating
      w.isReleasedWhenClosed = false
      w.delegate = self
      w.contentView = NSHostingView(rootView: HistoryView(model: historyModel))
      w.center()
      historyWindow = w
    }
    // A Dock icon while open, so AeroSpace manages the window (as floating).
    NSApp.setActivationPolicy(.regular)
    // Never hidden: an app started hidden shows no window at all.
    NSApp.unhide(nil)
    NSApp.activate()
    historyWindow?.makeKeyAndOrderFront(nil)
    log("history.open")
    reloadHistory()
  }

  func reloadHistory() {
    let since = Date().addingTimeInterval(-historyDays * 86400)
    store.run { s in
      let rows = await s.history(since: since)
      DispatchQueue.main.async {
        self.historyModel.rows = rows
        self.historyModel.loaded = true
      }
    }
  }

  func windowWillClose(_ notification: Notification) {
    guard (notification.object as? NSWindow) === historyWindow else {
      return
    }
    NSApp.setActivationPolicy(.accessory)
    log("history.close")
  }
}
