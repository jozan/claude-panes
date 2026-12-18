// The history store: SwiftData, written off the main thread by a @ModelActor.
// SwiftData waits forever on a locked store, with no error, so the main thread never touches
// it. The menu works from memory.

import Foundation
import SwiftData

@Model final class AlertEntry {
  @Attribute(.unique) var id: UUID
  var key: String  // socket|pane, or no-pane
  var socket: String
  var pane: String
  var sessionId: String
  var sessionName: String
  var place: String  // window.pane, as in 1.4
  var title: String
  var kind: String
  var tool: String?
  var message: String
  var postedAt: Date
  var snoozedUntil: Date?
  var snoozeCount: Int
  var delivered: Bool
  var endedAt: Date?
  var endReason: String?

  init(_ r: AlertRecord) {
    id = r.id
    key = r.key
    socket = r.socket
    pane = r.pane
    sessionId = r.sessionId
    sessionName = r.sessionName
    place = r.place
    title = r.title
    kind = r.kind
    tool = r.tool
    message = r.message
    postedAt = r.postedAt
    snoozedUntil = r.snoozedUntil
    snoozeCount = r.snoozeCount
    delivered = r.delivered
    endedAt = r.endedAt
    endReason = r.endReason
  }

  func update(_ r: AlertRecord) {
    sessionId = r.sessionId
    sessionName = r.sessionName
    place = r.place
    title = r.title
    tool = r.tool
    snoozedUntil = r.snoozedUntil
    snoozeCount = r.snoozeCount
    delivered = r.delivered
    endedAt = r.endedAt
    endReason = r.endReason
  }

  var record: AlertRecord {
    AlertRecord(
      id: id, key: key, socket: socket, pane: pane, sessionId: sessionId, sessionName: sessionName,
      place: place, title: title, kind: kind, tool: tool, message: message, postedAt: postedAt,
      snoozedUntil: snoozedUntil, snoozeCount: snoozeCount, delivered: delivered, endedAt: endedAt,
      endReason: endReason)
  }
}

/// An error as its domain and code only. Core Data errors can hold a record's values (message
/// and title), and the log must never hold those.
func errorCode(_ error: Error) -> String {
  let e = error as NSError
  return "\(e.domain) \(e.code)"
}

/// One alert as plain data: the app's state in memory, and what the store returns.
struct AlertRecord: Identifiable, Sendable {
  let id: UUID
  let key: String
  let socket: String
  let pane: String
  var sessionId: String
  var sessionName: String
  var place: String
  var title: String
  let kind: String
  var tool: String?
  let message: String
  let postedAt: Date
  var snoozedUntil: Date?
  var snoozeCount: Int
  var delivered: Bool  // shown by macOS right now
  var endedAt: Date?
  var endReason: String?

  /// `session:w.p`, or "no tmux".
  var where_: String { sessionName.isEmpty ? "no tmux" : "\(sessionName):\(place)" }
}

@ModelActor actor HistoryStore {
  private var checkedThread = false

  private func noteThread() {
    if !checkedThread {
      checkedThread = true
      log("store.thread", ["main": .b(Thread.isMainThread)], level: Thread.isMainThread ? "error" : "info")
    }
  }

  func upsert(_ r: AlertRecord) {
    noteThread()
    let id = r.id
    do {
      var fd = FetchDescriptor<AlertEntry>(predicate: #Predicate { $0.id == id })
      fd.fetchLimit = 1
      if let e = try modelContext.fetch(fd).first {
        e.update(r)
      } else {
        modelContext.insert(AlertEntry(r))
      }
      try modelContext.save()
    } catch {
      log("store.save-failed", ["error": .s(errorCode(error))], level: "error")
    }
  }

  func openRecords() -> [AlertRecord] {
    noteThread()
    let fd = FetchDescriptor<AlertEntry>(
      predicate: #Predicate { $0.endedAt == nil }, sortBy: [SortDescriptor(\.postedAt)])
    return ((try? modelContext.fetch(fd)) ?? []).map(\.record)
  }

  func recent(since: Date, limit: Int) -> [AlertRecord] {
    var fd = FetchDescriptor<AlertEntry>(
      predicate: #Predicate { $0.endedAt != nil && $0.endedAt! > since },
      sortBy: [SortDescriptor(\.endedAt, order: .reverse)])
    fd.fetchLimit = limit
    return ((try? modelContext.fetch(fd)) ?? []).map(\.record)
  }

  func history(since: Date) -> [AlertRecord] {
    let fd = FetchDescriptor<AlertEntry>(
      predicate: #Predicate { $0.postedAt > since }, sortBy: [SortDescriptor(\.postedAt, order: .reverse)])
    return ((try? modelContext.fetch(fd)) ?? []).map(\.record)
  }

  func count() -> Int {
    (try? modelContext.fetchCount(FetchDescriptor<AlertEntry>())) ?? 0
  }

  /// Removes ended entries posted before `cutoff`. Returns how many went.
  func prune(before cutoff: Date) -> Int {
    let before = count()
    do {
      try modelContext.delete(model: AlertEntry.self, where: #Predicate { $0.endedAt != nil && $0.postedAt < cutoff })
      try modelContext.save()
    } catch {
      log("store.prune-failed", ["error": .s(errorCode(error))], level: "error")
    }
    return before - count()
  }
}

/// Opens the store, or moves a broken one aside and opens a fresh one, or falls back to memory.
/// Returns the container and a note for the self-check ("ok" when all is well).
private func openContainer() -> (ModelContainer, String) {
  let url = URL(fileURLWithPath: storePath)
  let fm = FileManager.default
  func open() throws -> ModelContainer {
    let c = try ModelContainer(for: AlertEntry.self, configurations: ModelConfiguration(url: url))
    _ = try ModelContext(c).fetchCount(FetchDescriptor<AlertEntry>())
    return c
  }
  do {
    return (try open(), "ok")
  } catch {
    log("store.open-failed", ["error": .s(errorCode(error))], level: "error")
  }
  let stamp = Int(Date().timeIntervalSince1970)
  let broken = supportDir + "/history-broken-\(stamp).store"
  for suffix in ["", "-wal", "-shm"] where fm.fileExists(atPath: storePath + suffix) {
    try? fm.moveItem(atPath: storePath + suffix, toPath: broken + suffix)
  }
  do {
    let c = try open()
    log("store.moved-aside", ["to": .s((broken as NSString).lastPathComponent)], level: "error")
    return (c, "moved a broken store aside (\((broken as NSString).lastPathComponent))")
  } catch {
    log("store.memory-only", ["error": .s(errorCode(error))], level: "error")
    let c = try! ModelContainer(
      for: AlertEntry.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    return (c, "store unusable; history kept in memory only")
  }
}

/// Runs store work in order, off the main thread. `run` never waits.
final class Store {
  typealias Op = @Sendable (HistoryStore) async -> Void
  private let continuation: AsyncStream<Op>.Continuation
  /// "ok", or what went wrong when it opened. Set on the main thread.
  private(set) var note = "opening"

  init() {
    let (stream, continuation) = AsyncStream.makeStream(of: Op.self)
    self.continuation = continuation
    // Detached: the container, its context and the actor must not belong to the main thread.
    Task.detached(priority: .utility) { [weak self] in
      let (container, note) = openContainer()
      DispatchQueue.main.async { self?.note = note }
      let store = HistoryStore(modelContainer: container)
      for await op in stream {
        await op(store)
      }
    }
  }

  func run(_ op: @escaping Op) {
    continuation.yield(op)
  }

  func save(_ r: AlertRecord) {
    run { await $0.upsert(r) }
  }

  /// Waits until all earlier work is done, or `timeout` seconds. True if it finished.
  /// Blocks the caller: only for quitting.
  func flushSync(timeout: Double) -> Bool {
    let sem = DispatchSemaphore(value: 0)
    run { _ in sem.signal() }
    return sem.wait(timeout: .now() + timeout) == .success
  }
}
