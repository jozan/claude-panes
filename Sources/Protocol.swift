// Claude Panes wire protocol, version 1. Shared by the app (server), the hook client and the
// test harness.
//
// Transport: a Unix stream socket, mode 0600, in a folder with mode 0700.
// Framing: one request per connection. The client writes one JSON object in UTF-8 and ends it
// with "\n". The whole frame is at most `maxFrame` bytes, newline included. The server answers
// one line and closes: {"ok":true}, {"ok":true,"data":<json>} (only `diag`), or
// {"ok":false,"error":"<code>"}.
//
// Requests. Every listed key is required, no other key is allowed, and each value must have
// exactly this JSON type:
//   {"v":1,"op":"ping"}
//   {"v":1,"op":"notify","socket":S,"pane":P,"kind":K,"message":M}
//   {"v":1,"op":"prompt","socket":S,"pane":P}
//   {"v":1,"op":"permission","socket":S,"pane":P,"tool":T,"keys":[H,...]}
//   {"v":1,"op":"tool-done","socket":S,"pane":P,"tool":T,"keys":[H,...]}
//   {"v":1,"op":"diag"}
// v: the integer 1.
// S: absolute path, 2 to 104 bytes, no control characters. P: "%" and 1 to 10 ASCII digits.
//    On notify only, S and P may both be "" (the hook ran outside tmux).
// K: 1 to 40 of [a-z_]. M: at most 4000 UTF-8 bytes, no control characters but \n and \t.
// T: 1 to 128 of [A-Za-z0-9_.:-]. keys: 1 to 64 strings, each 64 lowercase hex characters.

import CryptoKit
import Foundation

let protocolVersion = 1
let maxFrame = 16 * 1024
let maxMessage = 4000
let maxKeys = 64

enum Request: Equatable {
  case ping
  case notify(socket: String, pane: String, kind: String, message: String)
  case prompt(socket: String, pane: String)
  case permission(socket: String, pane: String, tool: String, keys: [String])
  case toolDone(socket: String, pane: String, tool: String, keys: [String])
  case diag

  /// Answered as soon as the frame parses, before the work (all but ping and diag).
  var answeredOnReceipt: Bool {
    switch self {
    case .ping, .diag: return false
    default: return true
    }
  }

  /// The op name, for the log.
  var op: String {
    switch self {
    case .ping: return "ping"
    case .notify: return "notify"
    case .prompt: return "prompt"
    case .permission: return "permission"
    case .toolDone: return "tool-done"
    case .diag: return "diag"
    }
  }
}

/// Why a frame was refused. The raw value is sent back to the client. It never holds input.
enum ProtocolError: String, Error {
  case tooBig = "too-big"
  case truncated = "truncated"
  case trailingData = "trailing-data"
  case timeout = "timeout"
  case badJSON = "bad-json"
  case notObject = "not-object"
  case unknownKey = "unknown-key"
  case missingField = "missing-field"
  case badType = "bad-type"
  case badValue = "bad-value"
  case badVersion = "bad-version"
  case badOp = "bad-op"
  case peerSigner = "peer-signer"
}

private struct AnyKey: CodingKey {
  var stringValue: String
  var intValue: Int? { nil }
  init(stringValue: String) { self.stringValue = stringValue }
  init?(intValue: Int) { return nil }
}

/// Decodes the object with every key it holds, so unknown keys can be refused.
private struct RawObject: Decodable {
  let container: KeyedDecodingContainer<AnyKey>
  init(from decoder: Decoder) throws {
    container = try decoder.container(keyedBy: AnyKey.self)
  }
}

private let allowedKeys: [String: Set<String>] = [
  "ping": ["v", "op"],
  "notify": ["v", "op", "socket", "pane", "kind", "message"],
  "prompt": ["v", "op", "socket", "pane"],
  "permission": ["v", "op", "socket", "pane", "tool", "keys"],
  "tool-done": ["v", "op", "socket", "pane", "tool", "keys"],
  "diag": ["v", "op"],
]

// MARK: - Value checks

/// True if `s` is `prefix` followed by 1 to 10 ASCII digits.
func isPrefixAndDigits(_ s: String, _ prefix: String) -> Bool {
  guard s.hasPrefix(prefix) else {
    return false
  }
  let digits = s.utf8.dropFirst(prefix.utf8.count)
  return !digits.isEmpty && digits.count <= 10 && digits.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
}

func isPaneId(_ s: String) -> Bool { isPrefixAndDigits(s, "%") }
func isSessionId(_ s: String) -> Bool { isPrefixAndDigits(s, "$") }
func isTty(_ s: String) -> Bool { isPrefixAndDigits(s, "/dev/ttys") }

/// True for C0, DEL, C1 and the line and paragraph separators.
func isControl(_ u: Unicode.Scalar) -> Bool {
  u.value < 0x20 || (u.value >= 0x7F && u.value <= 0x9F) || u.value == 0x2028 || u.value == 0x2029
}

private func hasControl(_ s: String, allowNewlineTab: Bool) -> Bool {
  s.unicodeScalars.contains { u in
    !(allowNewlineTab && (u == "\n" || u == "\t")) && isControl(u)
  }
}

private func onlyBytes(_ s: String, max: Int, _ ok: (UInt8) -> Bool) -> Bool {
  !s.isEmpty && s.utf8.count <= max && s.utf8.allSatisfy(ok)
}

func isKind(_ s: String) -> Bool {
  onlyBytes(s, max: 40) { ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x5F }
}

func isToolName(_ s: String) -> Bool {
  onlyBytes(s, max: 128) { b in
    (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
      || b == 0x5F || b == 0x2E || b == 0x3A || b == 0x2D
  }
}

func isKeyHash(_ s: String) -> Bool {
  s.utf8.count == 64 && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
}

/// Checks a tmux socket path's shape only. The app checks the owner and folder before use.
func isSocketPathShape(_ s: String) -> Bool {
  s.hasPrefix("/") && s.utf8.count >= 2 && s.utf8.count <= 104 && !hasControl(s, allowNewlineTab: false)
}

func isMessage(_ s: String) -> Bool {
  s.utf8.count <= maxMessage && !hasControl(s, allowNewlineTab: true)
}

// MARK: - Parser

/// Parses one frame: the bytes up to and including the first "\n".
func parseFrame(_ frame: Data) -> Result<Request, ProtocolError> {
  if frame.count > maxFrame {
    return .failure(.tooBig)
  }
  guard let nl = frame.firstIndex(of: 0x0A) else {
    return .failure(.truncated)
  }
  if nl != frame.index(before: frame.endIndex) {
    return .failure(.trailingData)
  }
  let raw: RawObject
  do {
    raw = try JSONDecoder().decode(RawObject.self, from: Data(frame[frame.startIndex..<nl]))
  } catch DecodingError.typeMismatch, DecodingError.valueNotFound {
    return .failure(.notObject)
  } catch {
    return .failure(.badJSON)
  }
  let c = raw.container
  func has(_ k: String) -> Bool { c.contains(AnyKey(stringValue: k)) }
  func string(_ k: String) throws -> String {
    guard has(k) else {
      throw ProtocolError.missingField
    }
    // The parser checks string contents only here: bad UTF-8 or a raw control byte is bad JSON.
    do {
      return try c.decode(String.self, forKey: AnyKey(stringValue: k))
    } catch DecodingError.typeMismatch, DecodingError.valueNotFound {
      throw ProtocolError.badType
    } catch {
      throw ProtocolError.badJSON
    }
  }
  func strings(_ k: String) throws -> [String] {
    guard has(k) else {
      throw ProtocolError.missingField
    }
    do {
      return try c.decode([String].self, forKey: AnyKey(stringValue: k))
    } catch DecodingError.typeMismatch, DecodingError.valueNotFound {
      throw ProtocolError.badType
    } catch {
      throw ProtocolError.badJSON
    }
  }
  /// The tmux socket and pane, both required in a valid shape.
  func target() throws -> (String, String) {
    let socket = try string("socket")
    let pane = try string("pane")
    guard isSocketPathShape(socket), isPaneId(pane) else {
      throw ProtocolError.badValue
    }
    return (socket, pane)
  }
  func tool() throws -> (String, [String]) {
    let t = try string("tool")
    let keys = try strings("keys")
    guard isToolName(t), !keys.isEmpty, keys.count <= maxKeys, keys.allSatisfy(isKeyHash) else {
      throw ProtocolError.badValue
    }
    return (t, keys)
  }
  do {
    guard has("v") else {
      throw ProtocolError.missingField
    }
    // An integer, and not a JSON true or false.
    guard let v = try? c.decode(Int.self, forKey: AnyKey(stringValue: "v")),
      (try? c.decode(Bool.self, forKey: AnyKey(stringValue: "v"))) == nil
    else {
      throw ProtocolError.badType
    }
    guard v == protocolVersion else {
      throw ProtocolError.badVersion
    }
    let op = try string("op")
    guard let allowed = allowedKeys[op] else {
      throw ProtocolError.badOp
    }
    for k in c.allKeys where !allowed.contains(k.stringValue) {
      throw ProtocolError.unknownKey
    }
    switch op {
    case "ping":
      return .success(.ping)
    case "diag":
      return .success(.diag)
    case "notify":
      let socket = try string("socket")
      let pane = try string("pane")
      let kind = try string("kind")
      let message = try string("message")
      // Both empty: the hook ran outside tmux. The alert then has no click target.
      let noPane = socket.isEmpty && pane.isEmpty
      guard noPane || (isSocketPathShape(socket) && isPaneId(pane)), isKind(kind), isMessage(message)
      else {
        throw ProtocolError.badValue
      }
      return .success(.notify(socket: socket, pane: pane, kind: kind, message: message))
    case "prompt":
      let (socket, pane) = try target()
      return .success(.prompt(socket: socket, pane: pane))
    case "permission":
      let (socket, pane) = try target()
      let (t, keys) = try tool()
      return .success(.permission(socket: socket, pane: pane, tool: t, keys: keys))
    default:  // tool-done
      let (socket, pane) = try target()
      let (t, keys) = try tool()
      return .success(.toolDone(socket: socket, pane: pane, tool: t, keys: keys))
    }
  } catch let e as ProtocolError {
    return .failure(e)
  } catch {
    return .failure(.badJSON)
  }
}

// MARK: - Building frames (client side)

/// One request as the client sends it. Nil fields are left out.
struct Frame: Encodable {
  var v = protocolVersion
  let op: String
  var socket: String?
  var pane: String?
  var kind: String?
  var message: String?
  var tool: String?
  var keys: [String]?

  init(_ r: Request) {
    op = r.op
    switch r {
    case .ping, .diag:
      break
    case .notify(let s, let p, let k, let m):
      (socket, pane, kind, message) = (s, p, k, m)
    case .prompt(let s, let p):
      (socket, pane) = (s, p)
    case .permission(let s, let p, let t, let k), .toolDone(let s, let p, let t, let k):
      (socket, pane, tool, keys) = (s, p, t, k)
    }
  }
}

/// Builds the frame with a JSON encoder, so quoting is always right. Nil if it is too big.
func makeFrame(_ r: Request) -> Data? {
  let enc = JSONEncoder()
  enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
  guard var d = try? enc.encode(Frame(r)) else {
    return nil
  }
  d.append(0x0A)
  return d.count <= maxFrame ? d : nil
}

// MARK: - Cleaning hook input (client side), so the strict server accepts it

/// Control characters (but \n and \t) become a space; then cut to `maxMessage` bytes on a
/// character boundary.
func cleanMessage(_ s: String) -> String {
  var out = String.UnicodeScalarView()
  for u in s.unicodeScalars where !isInvisible(u) {
    out.append(u != "\n" && u != "\t" && isControl(u) ? " " : u)
  }
  var text = String(out)
  while text.utf8.count > maxMessage {
    text.removeLast()
  }
  return text
}

/// Bidi controls and zero-width characters: they can make shown text read differently from
/// what it is (audit finding 5).
func isInvisible(_ u: Unicode.Scalar) -> Bool {
  switch u.value {
  case 0x061C, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069, 0xFEFF: return true
  default: return false
  }
}

/// `s` without bidi controls and zero-width characters.
func stripInvisible(_ s: String) -> String {
  var out = String.UnicodeScalarView()
  out.append(contentsOf: s.unicodeScalars.filter { !isInvisible($0) })
  return String(out)
}

/// The notification type if it has the allowed shape, else "other".
func cleanKind(_ s: String?) -> String {
  guard let s, isKind(s) else {
    return "other"
  }
  return s
}

/// A tool name the server accepts: other characters become "_", cut to 128. Nil if empty.
func cleanToolName(_ s: String?) -> String? {
  guard let s, !s.isEmpty else {
    return nil
  }
  var out = ""
  for b in s.utf8.prefix(128) {
    let ok = (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
      || b == 0x5F || b == 0x2E || b == 0x3A || b == 0x2D
    out.append(ok ? Character(Unicode.Scalar(b)) : "_")
  }
  return out
}

private func sha256Hex(_ data: Data) -> String {
  SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// The value as JSON with sorted keys. `.fragmentsAllowed`: a bare string or number must not
/// raise an exception.
private func sortedJSON(_ value: Any) -> Data {
  // JSONSerialization raises an exception (it does not throw) for inf or nan, and the parser
  // reads -1e400 as -inf (audit finding 4). Check first.
  guard JSONSerialization.isValidJSONObject([value]) else {
    return Data("invalid".utf8)
  }
  return (try? JSONSerialization.data(
    withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]))
    ?? Data("null".utf8)
}

/// One hash per top-level key of the tool input: sha256 of key + NUL + the value as sorted-key
/// JSON. Never the input itself. `PostToolUse` for `AskUserQuestion` adds keys, so the app
/// matches when every hash from the permission request is in the finished call.
/// No object or no keys: one hash of the whole input. Over 64: the 64 smallest hashes.
func toolKeyHashes(_ input: Any?) -> [String] {
  guard let obj = input as? [String: Any], !obj.isEmpty else {
    var d = Data([0])
    d.append(sortedJSON(input ?? NSNull()))
    return [sha256Hex(d)]
  }
  var hashes: [String] = []
  for (k, v) in obj {
    var d = Data(k.utf8)
    d.append(0)
    d.append(sortedJSON(v))
    hashes.append(sha256Hex(d))
  }
  return Array(hashes.sorted().prefix(maxKeys))
}
