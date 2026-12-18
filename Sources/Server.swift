// Unix socket server (POSIX + Dispatch) and client, for the wire protocol in Protocol.swift.

import Foundation
import Security

let maxConnections = 16
let requestDeadline = 1.0  // seconds from accept to a full frame
let replyDeadline = 1.0  // seconds to write one answer line
let mainDeadline = 5.0  // seconds the main thread has to answer a ping or diag
let clientWait = 10.0  // seconds a client waits for the answer (all hooks are async)

/// One result per connection, for the log.
struct ConnResult {
  let op: String  // the op, or "" if the frame did not parse
  let outcome: String  // "ok" or an error code
  let peerPid: pid_t
  let ms: Int
}

final class SocketServer {
  let path: String
  let queue = DispatchQueue(label: "claude-panes.socket")
  private var listenFD: Int32 = -1
  private var acceptSource: DispatchSourceRead?
  private var acceptPaused = false
  private var openCount = 0
  /// The peer must meet this code requirement. Nil: every peer is refused.
  let peerRequirement: SecRequirement?
  /// Called on the main queue with a parsed request. Call `answer` once, on any queue, with an
  /// error code (nil is ok) and, for diag only, a JSON value.
  let onRequest: (Request, @escaping (_ error: String?, _ data: Data?) -> Void) -> Void
  let onResult: (ConnResult) -> Void
  private(set) var isListening = false

  init(
    path: String, peerRequirement: SecRequirement?,
    onRequest: @escaping (Request, @escaping (String?, Data?) -> Void) -> Void,
    onResult: @escaping (ConnResult) -> Void
  ) {
    self.path = path
    self.peerRequirement = peerRequirement
    self.onRequest = onRequest
    self.onResult = onResult
  }

  enum StartError: Error { case pathTooLong, socket(Int32), bind(Int32), listen(Int32) }

  /// Call only while holding the single-copy lock: it removes a socket file left behind.
  func start() throws {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
      throw StartError.pathTooLong
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
      for (i, b) in bytes.enumerated() {
        buf[i] = b
      }
      buf[bytes.count] = 0
    }
    unlink(path)  // a file left by a dead copy
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw StartError.socket(errno)
    }
    let old = umask(0o177)
    let r = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    umask(old)
    guard r == 0 else {
      let e = errno
      close(fd)
      throw StartError.bind(e)
    }
    chmod(path, 0o600)
    // SOMAXCONN, not a small number: a burst of hooks must wait in the queue, not be refused.
    guard listen(fd, SOMAXCONN) == 0 else {
      let e = errno
      close(fd)
      throw StartError.listen(e)
    }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    listenFD = fd
    let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    src.setEventHandler { [weak self] in self?.acceptAll() }
    src.resume()
    acceptSource = src
    isListening = true
  }

  /// Accepts until the cap. At the cap it stops accepting; the kernel queue holds the rest, and
  /// `slotFreed` starts accepting again. Never answers "busy".
  private func acceptAll() {
    while true {
      if openCount >= maxConnections {
        if !acceptPaused {
          acceptPaused = true
          acceptSource?.suspend()
        }
        return
      }
      let c = accept(listenFD, nil, nil)
      if c < 0 {
        return  // EAGAIN: none left
      }
      _ = fcntl(c, F_SETFD, FD_CLOEXEC)
      var one: Int32 = 1
      setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
      handle(c)
    }
  }

  private func slotFreed() {
    openCount -= 1
    if acceptPaused {
      acceptPaused = false
      acceptSource?.resume()
    }
  }

  /// Writes the answer line, non-blocking, with one time limit for the whole line (1 s), so a
  /// slow reader can't hold the socket queue (audit finding 3).
  private func reply(_ fd: Int32, _ error: String?, _ data: Data? = nil) {
    var line = Data(error == nil ? "{\"ok\":true".utf8 : "{\"ok\":false,\"error\":\"\(error!)\"".utf8)
    if let data {
      line += Data(",\"data\":".utf8) + data
    }
    line += Data("}\n".utf8)
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    let end = Date().addingTimeInterval(replyDeadline)
    line.withUnsafeBytes { buf in
      var off = 0
      while off < buf.count {
        let n = send(fd, buf.baseAddress! + off, buf.count - off, 0)
        if n > 0 {
          off += n
          continue
        }
        let left = end.timeIntervalSinceNow
        guard n < 0, errno == EAGAIN, left > 0 else {
          return
        }
        var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        _ = poll(&p, 1, Int32(left * 1000) + 1)
      }
    }
  }

  private func handle(_ fd: Int32) {
    let start = Date()
    var uid: uid_t = 0
    var gid: gid_t = 0
    var pid: pid_t = 0
    var len = socklen_t(MemoryLayout<pid_t>.size)
    getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len)
    func done(_ op: String, _ outcome: String) {
      onResult(ConnResult(op: op, outcome: outcome, peerPid: pid, ms: Int(Date().timeIntervalSince(start) * 1000)))
    }
    guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
      close(fd)
      done("", "peer-uid")
      return
    }
    guard let req = peerRequirement, let token = peerToken(fd), peerMatches(token, req) else {
      reply(fd, ProtocolError.peerSigner.rawValue)
      close(fd)
      done("", ProtocolError.peerSigner.rawValue)
      return
    }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    openCount += 1
    var buf = Data()
    var finished = false  // the frame is in, or the connection failed
    var suspended = false
    var answered = false
    let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    /// Closes the connection. Once only; on the socket queue.
    func finish() {
      if suspended {
        suspended = false
        src.resume()
      }
      src.cancel()
    }
    let deadline = DispatchWorkItem { [weak self] in
      guard let self, !finished else {
        return
      }
      finished = true
      self.reply(fd, ProtocolError.timeout.rawValue)
      finish()
      done("", ProtocolError.timeout.rawValue)
    }
    src.setCancelHandler { [weak self] in
      close(fd)
      self?.slotFreed()
    }
    src.setEventHandler { [weak self] in
      guard let self, !finished else {
        return
      }
      var chunk = [UInt8](repeating: 0, count: 4096)
      func fail(_ e: ProtocolError?) {
        finished = true
        deadline.cancel()
        if let e {
          self.reply(fd, e.rawValue)
        }
        finish()
        done("", e?.rawValue ?? "read-error")
      }
      while true {
        let n = read(fd, &chunk, chunk.count)
        if n > 0 {
          buf.append(chunk, count: n)
          if buf.count > maxFrame {
            fail(.tooBig)  // stop reading
            return
          }
          if buf.contains(0x0A) {
            break
          }
          continue
        }
        if n == 0 {
          fail(.truncated)  // EOF before a newline
          return
        }
        if errno == EAGAIN {
          return
        }
        fail(nil)
        return
      }
      finished = true
      deadline.cancel()
      // Stop reading: an armed source on a socket nobody reads fires without end (audit
      // finding 2: 100% CPU while a ping or diag waited for the main thread).
      src.suspend()
      suspended = true
      // The peer again, now that the frame is in: the same process as at accept, still signed
      // like us. At accept the socket may have been in another process's hands (audit finding 1).
      guard let now = self.peerToken(fd), sameProcess(now, token), self.peerMatches(now, req) else {
        self.reply(fd, ProtocolError.peerSigner.rawValue)
        finish()
        done("", ProtocolError.peerSigner.rawValue)
        return
      }
      switch parseFrame(buf) {
      case .failure(let e):
        self.reply(fd, e.rawValue)
        finish()
        done("", e.rawValue)
      case .success(let req) where req.answeredOnReceipt:
        // Answer now; the work runs on the main queue after, in arrival order. A hook must never
        // wait on the main thread (found in B15: a first Apple Event blocked it for 4.8 s,
        // longer than the client waits).
        self.reply(fd, nil)
        finish()
        done(req.op, "ok")
        DispatchQueue.main.async {
          self.onRequest(req) { _, _ in }
        }
      case .success(let req):
        // ping and diag: act on the main queue, then answer, so they show whether it is free.
        // If the main thread does not answer in time, answer "timeout" (audit finding 2).
        let late = DispatchWorkItem {
          guard !answered else {
            return
          }
          answered = true
          self.reply(fd, ProtocolError.timeout.rawValue)
          finish()
          done(req.op, ProtocolError.timeout.rawValue)
        }
        self.queue.asyncAfter(deadline: .now() + mainDeadline, execute: late)
        DispatchQueue.main.async {
          self.onRequest(req) { err, data in
            self.queue.async {
              guard !answered else {
                return
              }
              answered = true
              late.cancel()
              self.reply(fd, err, data)
              finish()
              done(req.op, err ?? "ok")
            }
          }
        }
      }
    }
    queue.asyncAfter(deadline: .now() + requestDeadline, execute: deadline)
    src.resume()
  }

  /// The audit token of the process that used the peer's socket last. Nil if the peer is gone.
  private func peerToken(_ fd: Int32) -> audit_token_t? {
    var token = audit_token_t()
    var len = socklen_t(MemoryLayout<audit_token_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &len) == 0 else {
      return nil
    }
    return token
  }

  /// True if the process with this audit token is signed and meets `req`.
  private func peerMatches(_ token: audit_token_t, _ req: SecRequirement) -> Bool {
    var t = token
    let data = withUnsafeBytes(of: &t) { Data($0) }
    var code: SecCode?
    guard
      SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: data] as CFDictionary, [], &code)
        == errSecSuccess,
      let code
    else {
      return false
    }
    return SecCodeCheckValidity(code, [], req) == errSecSuccess
  }
}

/// True if both audit tokens name the same process (pid and pid version included).
func sameProcess(_ a: audit_token_t, _ b: audit_token_t) -> Bool {
  var x = a
  var y = b
  return withUnsafeBytes(of: &x) { xa in withUnsafeBytes(of: &y) { ya in xa.elementsEqual(ya) } }
}

/// This app's own designated requirement, read at run time: same identifier and certificate.
/// A renewed certificate needs no code change.
func ownDesignatedRequirement() -> SecRequirement? {
  var me: SecCode?
  guard SecCodeCopySelf([], &me) == errSecSuccess, let me else {
    return nil
  }
  var st: SecStaticCode?
  guard SecCodeCopyStaticCode(me, [], &st) == errSecSuccess, let st else {
    return nil
  }
  var req: SecRequirement?
  guard SecCodeCopyDesignatedRequirement(st, [], &req) == errSecSuccess else {
    return nil
  }
  return req
}

// MARK: - Client

struct SendResult {
  let reply: String  // the server's line, or "error: ..."
  let launched: Bool
  let ms: Int

  var ok: Bool { reply.hasPrefix("{\"ok\":true") }
}

/// Connects to the socket. Returns the fd, or -errno.
func connectSocket(_ path: String) -> Int32 {
  var addr = sockaddr_un()
  addr.sun_family = sa_family_t(AF_UNIX)
  let bytes = Array(path.utf8)
  guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
    return -ENAMETOOLONG
  }
  withUnsafeMutableBytes(of: &addr.sun_path) { buf in
    for (i, b) in bytes.enumerated() {
      buf[i] = b
    }
    buf[bytes.count] = 0
  }
  let fd = socket(AF_UNIX, SOCK_STREAM, 0)
  if fd < 0 {
    return -errno
  }
  var one: Int32 = 1
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
  let r = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
  }
  if r != 0 {
    let e = errno
    close(fd)
    return -e
  }
  return fd
}

/// Sends one frame and reads the answer. If no app listens (no socket, or a stale one), starts
/// `appPath` once with `open -g` (never `-j`: a hidden app shows no window) and tries again
/// every 50 ms for up to `launchWait` seconds.
func sendFrame(_ frame: Data, socketPath: String, appPath: String?, launchWait: Double = 5) -> SendResult {
  let start = Date()
  var launched = false
  var fd = connectSocket(socketPath)
  if fd < 0, let appPath, fd == -ENOENT || fd == -ECONNREFUSED {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-g", appPath]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
    launched = true
    while fd < 0 && Date().timeIntervalSince(start) < launchWait {
      usleep(50_000)
      fd = connectSocket(socketPath)
    }
  }
  func ms() -> Int { Int(Date().timeIntervalSince(start) * 1000) }
  guard fd >= 0 else {
    return SendResult(reply: "error: connect errno \(-fd)", launched: launched, ms: ms())
  }
  defer { close(fd) }
  var tv = timeval(tv_sec: Int(clientWait), tv_usec: 0)
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
  let sent = frame.withUnsafeBytes { send(fd, $0.baseAddress, frame.count, 0) }
  guard sent == frame.count else {
    return SendResult(reply: "error: send", launched: launched, ms: ms())
  }
  var got = Data()
  var buf = [UInt8](repeating: 0, count: 65536)
  while got.count < 4_000_000 {
    let n = recv(fd, &buf, buf.count, 0)
    if n <= 0 {
      break
    }
    got.append(buf, count: n)
    if got.last == 0x0A {
      break
    }
  }
  guard !got.isEmpty else {
    return SendResult(reply: "error: no answer", launched: launched, ms: ms())
  }
  var s = String(decoding: got, as: UTF8.self)
  if s.hasSuffix("\n") {
    s.removeLast()
  }
  return SendResult(reply: s, launched: launched, ms: ms())
}
