// Fuzz harness for protocol v1. Plain swiftc, no Xcode. Built and signed by tests/build-harness.sh.
//   harness parser                cases against parseFrame() only
//   harness client                the hook client's cleaning and hashing
//   harness live <socket>         the parser cases plus socket abuse, against the running app
//   harness pingloop <socket> <s> pings for <s> seconds; prints the slowest
//   harness send <socket> <json>  sends one request; prints the answer
//   harness server                a server in the harness with a blocked main thread (R13, R15)
//   harness hold <socket> <n> <s>  holds n silent connections for s seconds (R14)
// Every case has its expected result. Prints one line per case and a total. Exit 1 on a fail.

import Foundation

struct Case {
  let name: String
  let bytes: Data
  let expect: String  // "ok" or an error code; "a|b" means either
}

func c(_ name: String, _ s: String, _ expect: String) -> Case {
  var d = Data(s.utf8)
  d.append(0x0A)
  return Case(name: name, bytes: d, expect: expect)
}
func raw(_ name: String, _ d: Data, _ expect: String) -> Case { Case(name: name, bytes: d, expect: expect) }

let sock = "/private/tmp/tmux-502/default"
let n4000 = String(repeating: "a", count: 4000)
let deep = String(repeating: "[", count: 5000) + String(repeating: "]", count: 5000)
let h = String(repeating: "a", count: 64)  // a key hash
let h2 = String(repeating: "b", count: 64)
func keys(_ n: Int) -> String { "[" + (0..<n).map { _ in "\"\(h)\"" }.joined(separator: ",") + "]" }

var cases: [Case] = [
  // From the planning harness (61), adapted to the v2 messages: "clear" is now "prompt".
  c("ping", #"{"v":1,"op":"ping"}"#, "ok"),
  c("notify", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%12","kind":"permission_prompt","message":"Claude needs your permission"}"#, "ok"),
  c("prompt", #"{"v":1,"op":"prompt","socket":"\#(sock)","pane":"%12"}"#, "ok"),
  c("notify without tmux", #"{"v":1,"op":"notify","socket":"","pane":"","kind":"idle_prompt","message":"x"}"#, "ok"),
  c("notify socket empty, pane set", #"{"v":1,"op":"notify","socket":"","pane":"%1","kind":"x","message":"x"}"#, "bad-value"),
  c("spaces around object", #"   {"v":1,"op":"ping"}   "#, "ok"),
  raw("no newline (EOF)", Data(#"{"v":1,"op":"ping"}"#.utf8), "truncated"),
  c("two frames in one", #"{"v":1,"op":"ping"}"# + "\n" + #"{"v":1,"op":"ping"}"#, "trailing-data"),
  c("empty line", "", "bad-json"),
  c("not JSON", "hello", "bad-json"),
  c("cut JSON", #"{"v":1,"op":"pi"#, "bad-json"),
  c("array", "[1,2]", "not-object"),
  c("string", #""ping""#, "not-object"),
  c("number", "1", "not-object"),
  c("null", "null", "not-object"),
  c("v missing", #"{"op":"ping"}"#, "missing-field"),
  c("v as string", #"{"v":"1","op":"ping"}"#, "bad-type"),
  c("v 1.5", #"{"v":1.5,"op":"ping"}"#, "bad-type"),
  c("v true", #"{"v":true,"op":"ping"}"#, "bad-type"),
  c("v 2", #"{"v":2,"op":"ping"}"#, "bad-version"),
  c("v 1e400", #"{"v":1e400,"op":"ping"}"#, "bad-type|bad-json"),
  c("v null", #"{"v":null,"op":"ping"}"#, "bad-type"),
  c("op missing", #"{"v":1}"#, "missing-field"),
  c("op number", #"{"v":1,"op":5}"#, "bad-type"),
  c("op unknown", #"{"v":1,"op":"rm"}"#, "bad-op"),
  c("op clear (v1 test op)", #"{"v":1,"op":"clear","socket":"\#(sock)","pane":"%1","why":"prompt"}"#, "bad-op"),
  c("op test (test app op)", #"{"v":1,"op":"test","cmd":"crash","arg":""}"#, "bad-op"),
  c("extra key", #"{"v":1,"op":"ping","x":1}"#, "unknown-key"),
  c("key of another op", #"{"v":1,"op":"prompt","socket":"\#(sock)","pane":"%1","message":"m"}"#, "unknown-key"),
  c("message missing", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"x"}"#, "missing-field"),
  c("message number", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"x","message":5}"#, "bad-type"),
  c("message null", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"x","message":null}"#, "bad-type"),
  c("message object", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"x","message":{"a":1}}"#, "bad-type"),
  c("pane only %", #"{"v":1,"op":"prompt","socket":"\#(sock)","pane":"%"}"#, "bad-value"),
  c("pane 11 digits", #"{"v":1,"op":"prompt","socket":"\#(sock)","pane":"%12345678901"}"#, "bad-value"),
  c("pane with shell", #"{"v":1,"op":"prompt","socket":"\#(sock)","pane":"%1; rm -rf x"}"#, "bad-value"),
  c("pane fullwidth digit", #"{"v":1,"op":"prompt","socket":"\#(sock)","pane":"%１"}"#, "bad-value"),
  c("pane tmux target", #"{"v":1,"op":"prompt","socket":"\#(sock)","pane":"main:1.1"}"#, "bad-value"),
  c("socket relative", #"{"v":1,"op":"prompt","socket":"tmp/x","pane":"%1"}"#, "bad-value"),
  c("socket 105 bytes", #"{"v":1,"op":"prompt","socket":"/\#(String(repeating: "s", count: 104))","pane":"%1"}"#, "bad-value"),
  c("socket with newline", #"{"v":1,"op":"prompt","socket":"/tmp/a\nb","pane":"%1"}"#, "bad-value"),
  c("message NUL", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"x","message":"a\u0000b"}"#, "bad-value"),
  c("message ESC", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"x","message":"\u001b[31mred"}"#, "bad-value"),
  c("message U+2028", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"x","message":"a\u2028b"}"#, "bad-value"),
  c("message C1 U+0085", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"x","message":"a\u0085b"}"#, "bad-value"),
  c("message newline and tab", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"x","message":"a\nb\tc"}"#, "ok"),
  c("message 4000 bytes", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"x","message":"\#(n4000)"}"#, "ok"),
  c("message 4001 bytes", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"x","message":"\#(n4000)b"}"#, "bad-value"),
  c("message 1000 emoji (4000 bytes)", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"x","message":"\#(String(repeating: "🙂", count: 1000))"}"#, "ok"),
  // R3: a lone surrogate, bad UTF-8 or a raw NUL in a string is bad JSON.
  c("R3 message lone surrogate", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"x","message":"\ud800"}"#, "bad-json"),
  c("R3 message lone low surrogate", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"x","message":"\udc00x"}"#, "bad-json"),
  c("kind upper case", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"Permission","message":"m"}"#, "bad-value"),
  c("kind empty", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"","message":"m"}"#, "bad-value"),
  c("kind 41 chars", #"{"v":1,"op":"notify","socket":"\#(sock)","pane":"%1","kind":"\#(String(repeating: "k", count: 41))","message":"m"}"#, "bad-value"),
  c("duplicate key op", #"{"v":1,"op":"ping","op":"rm"}"#, "bad-op|bad-json|ok"),
  c("duplicate key v", #"{"v":2,"v":1,"op":"ping"}"#, "ok|bad-version|bad-json"),
  c("deep nesting 5000", #"{"v":1,"op":"ping","x":\#(deep)}"#, "bad-json|unknown-key"),
  c("UTF-8 BOM first", "\u{FEFF}" + #"{"v":1,"op":"ping"}"#, "ok|bad-json"),
  c("unicode key escape", #"{"\u0076":1,"op":"ping"}"#, "ok"),
  raw("R3 invalid UTF-8 in string", Data(#"{"v":1,"op":"notify","socket":"/tmp","pane":"%1","kind":"x","message":""#.utf8) + Data([0xFF, 0xFE]) + Data("\"}\n".utf8), "bad-json"),
  raw("R3 raw NUL inside JSON", Data(#"{"v":1,"op":"pi"#.utf8) + Data([0]) + Data("ng\"}\n".utf8), "bad-json"),
  raw("R3 raw NUL inside a message", Data(#"{"v":1,"op":"notify","socket":"/tmp","pane":"%1","kind":"x","message":"a"#.utf8) + Data([0]) + Data("b\"}\n".utf8), "bad-json"),
  raw("16384 bytes exactly", { var d = Data(#"{"v":1,"op":"ping","x":""#.utf8); d += Data(repeating: 0x61, count: 16384 - d.count - 3); d += Data("\"}\n".utf8); return d }(), "unknown-key"),
  raw("16385 bytes", { var d = Data(#"{"v":1,"op":"ping","x":""#.utf8); d += Data(repeating: 0x61, count: 16385 - d.count - 3); d += Data("\"}\n".utf8); return d }(), "too-big"),

  // New in v2: prompt, permission, tool-done, diag.
  c("prompt socket empty", #"{"v":1,"op":"prompt","socket":"","pane":""}"#, "bad-value"),
  c("prompt pane missing", #"{"v":1,"op":"prompt","socket":"\#(sock)"}"#, "missing-field"),
  c("prompt pane number", #"{"v":1,"op":"prompt","socket":"\#(sock)","pane":12}"#, "bad-type"),
  c("permission", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"Bash","keys":["\#(h)","\#(h2)"]}"#, "ok"),
  c("tool-done", #"{"v":1,"op":"tool-done","socket":"\#(sock)","pane":"%3","tool":"Bash","keys":["\#(h)"]}"#, "ok"),
  c("permission MCP tool name", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"mcp__claude-artifacts__publish_version","keys":["\#(h)"]}"#, "ok"),
  c("permission tool 128 chars", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"\#(String(repeating: "T", count: 128))","keys":["\#(h)"]}"#, "ok"),
  c("permission tool 129 chars", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"\#(String(repeating: "T", count: 129))","keys":["\#(h)"]}"#, "bad-value"),
  c("permission tool empty", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"","keys":["\#(h)"]}"#, "bad-value"),
  c("permission tool with space", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"Bash x","keys":["\#(h)"]}"#, "bad-value"),
  c("permission tool with slash", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"a/b","keys":["\#(h)"]}"#, "bad-value"),
  c("permission tool with quote", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"a\"b","keys":["\#(h)"]}"#, "bad-value"),
  c("permission tool number", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":7,"keys":["\#(h)"]}"#, "bad-type"),
  c("permission keys empty", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"Bash","keys":[]}"#, "bad-value"),
  c("permission 64 keys", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"Bash","keys":\#(keys(64))}"#, "ok"),
  c("permission 65 keys", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"Bash","keys":\#(keys(65))}"#, "bad-value"),
  c("permission key not hex", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"Bash","keys":["\#(String(repeating: "g", count: 64))"]}"#, "bad-value"),
  c("permission key upper hex", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"Bash","keys":["\#(String(repeating: "A", count: 64))"]}"#, "bad-value"),
  c("permission key 63 chars", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"Bash","keys":["\#(String(repeating: "a", count: 63))"]}"#, "bad-value"),
  c("permission key 65 chars", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"Bash","keys":["\#(String(repeating: "a", count: 65))"]}"#, "bad-value"),
  c("permission keys a string", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"Bash","keys":"\#(h)"}"#, "bad-type"),
  c("permission keys hold a number", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"Bash","keys":[1]}"#, "bad-type"),
  c("permission keys null", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"Bash","keys":null}"#, "bad-type"),
  c("permission keys missing", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"Bash"}"#, "missing-field"),
  c("permission with a message", #"{"v":1,"op":"permission","socket":"\#(sock)","pane":"%3","tool":"Bash","keys":["\#(h)"],"message":"m"}"#, "unknown-key"),
  c("permission socket empty", #"{"v":1,"op":"permission","socket":"","pane":"","tool":"Bash","keys":["\#(h)"]}"#, "bad-value"),
  c("tool-done bad pane", #"{"v":1,"op":"tool-done","socket":"\#(sock)","pane":"3","tool":"Bash","keys":["\#(h)"]}"#, "bad-value"),
  c("tool-done 65 keys", #"{"v":1,"op":"tool-done","socket":"\#(sock)","pane":"%3","tool":"Bash","keys":\#(keys(65))}"#, "bad-value"),
  c("tool-done keys empty", #"{"v":1,"op":"tool-done","socket":"\#(sock)","pane":"%3","tool":"Bash","keys":[]}"#, "bad-value"),
  c("diag", #"{"v":1,"op":"diag"}"#, "ok"),
  c("diag with an extra key", #"{"v":1,"op":"diag","x":""}"#, "unknown-key"),
  c("ping with socket", #"{"v":1,"op":"ping","socket":"\#(sock)"}"#, "unknown-key"),
]

func matches(_ actual: String, _ expect: String) -> Bool { expect.split(separator: "|").contains { $0 == actual } }

var fails = 0
func report(_ name: String, _ expect: String, _ actual: String, _ extra: String = "") {
  let ok = matches(actual, expect)
  if !ok {
    fails += 1
  }
  let n = name.padding(toLength: 36, withPad: " ", startingAt: 0)
  let e = expect.padding(toLength: 24, withPad: " ", startingAt: 0)
  print("\(ok ? "PASS" : "FAIL")  \(n) expect \(e) got \(actual) \(extra)")
}

func parserRun() {
  print("== parser: \(cases.count) cases")
  for k in cases {
    let got: String
    switch parseFrame(k.bytes) {
    case .success: got = "ok"
    case .failure(let e): got = e.rawValue
    }
    report(k.name, k.expect, got)
  }
}

// MARK: - Client helpers

func jsonObject(_ s: String) -> Any { try! JSONSerialization.jsonObject(with: Data(s.utf8)) }

func clientRun() {
  print("== client")
  report("cleanMessage keeps newline and tab", "ok", cleanMessage("a\nb\tc") == "a\nb\tc" ? "ok" : "changed")
  report("cleanMessage ESC to space", "ok", cleanMessage("\u{1b}[31mred") == " [31mred" ? "ok" : "wrong")
  report("cleanMessage C1, U+2028 to space", "ok", cleanMessage("a\u{85}b\u{2028}c") == "a b c" ? "ok" : "wrong")
  let long = cleanMessage(String(repeating: "🙂", count: 1001))
  report("cleanMessage cut on a character", "ok", long.utf8.count == 4000 && long.unicodeScalars.allSatisfy { $0 == "🙂" } ? "ok" : "\(long.utf8.count)")
  let mixed = cleanMessage("a" + String(repeating: "🙂", count: 1000))
  report("cleanMessage cut never splits", "ok", mixed.utf8.count <= 4000 && mixed.utf8.count == 3997 ? "ok" : "\(mixed.utf8.count)")
  report("cleanMessage result is accepted", "ok", isMessage(cleanMessage("x\u{0}y\u{7f}z" + String(repeating: "é", count: 3000))) ? "ok" : "refused")
  report("cleanKind unknown type", "other", cleanKind("Weird-Type"))
  report("cleanKind nil", "other", cleanKind(nil))
  report("cleanKind idle_prompt", "idle_prompt", cleanKind("idle_prompt"))
  report("cleanToolName MCP", "mcp__a-b__c", cleanToolName("mcp__a-b__c") ?? "nil")
  report("cleanToolName odd chars", "a_b_c", cleanToolName("a b/c") ?? "nil")
  report("cleanToolName empty", "nil", cleanToolName("") ?? "nil")
  report("cleanToolName 300 chars cut", "ok", cleanToolName(String(repeating: "x", count: 300)).map { isToolName($0) && $0.count == 128 } == true ? "ok" : "bad")

  // R9: the key hashes of PermissionRequest and PostToolUse.
  let bashReq = jsonObject(#"{"command":"touch approve.txt","description":"Create empty file approve.txt"}"#)
  let bashDone = jsonObject(#"{"description":"Create empty file approve.txt","command":"touch approve.txt"}"#)
  let bashOther = jsonObject(#"{"command":"touch other.txt","description":"Create empty file approve.txt"}"#)
  let askReq = jsonObject(#"{"questions":[{"question":"Red or blue?","header":"Color","options":[{"label":"Red","description":"Choose red"},{"label":"Blue","description":"Choose blue"}],"multiSelect":false}]}"#)
  let askDone = jsonObject(#"{"questions":[{"question":"Red or blue?","header":"Color","options":[{"label":"Red","description":"Choose red"},{"label":"Blue","description":"Choose blue"}],"multiSelect":false}],"answers":{"Red or blue?":"Blue"},"annotations":{}}"#)
  let sub = { (a: Any, b: Any) -> String in Set(toolKeyHashes(a)).isSubset(of: Set(toolKeyHashes(b))) ? "match" : "no match" }
  report("R9 hashes: equal Bash input", "match", sub(bashReq, bashDone))
  report("R9 hashes: AskUserQuestion + answers", "match", sub(askReq, askDone))
  report("R9 hashes: other Bash command", "no match", sub(bashReq, bashOther))
  report("hashes: all valid", "ok", (toolKeyHashes(bashReq) + toolKeyHashes(askDone)).allSatisfy(isKeyHash) ? "ok" : "bad")
  report("hashes: one per key", "2", "\(toolKeyHashes(bashReq).count)")
  report("hashes: empty input", "1", "\(toolKeyHashes(jsonObject("{}")).count)")
  report("hashes: no input", "1", "\(toolKeyHashes(nil).count)")
  report("hashes: string input (no crash)", "1", "\(toolKeyHashes("just a string").count)")
  let many = Dictionary(uniqueKeysWithValues: (0..<100).map { ("k\($0)", $0) })
  report("hashes: 100 keys cut to 64", "64", "\(toolKeyHashes(many).count)")
  report("hashes: number 1 vs string \"1\"", "no match", sub(jsonObject(#"{"a":1}"#), jsonObject(#"{"a":"1"}"#)))

  // R18 (audit finding 5): bidi and zero-width characters go; a huge name fits fast.
  report("R18 cleanMessage drops bidi and zero-width", "ab cd", cleanMessage("a\u{202E}b \u{200B}c\u{2066}d"))
  report("R18 stripInvisible keeps other text", "Ärger 🙂", stripInvisible("\u{FEFF}Ärger 🙂\u{200F}"))
  let huge = String(repeating: "x", count: 60_000)
  let t0 = Date()
  let fitted = menuColumns(first: huge, second: "1.0", third: huge, right: "1 min")
  let fitMs = Date().timeIntervalSince(t0) * 1000
  report("R18 a 60 KB name fits in under 50 ms", "ok", fitMs < 50 && fitted[0].0.count < 100 ? "ok" : String(format: "%.0f ms", fitMs))

  // Two open alerts for one pane in the store: the newest one counts (closing item 6).
  let t0d = Date(timeIntervalSince1970: 1000)
  let recs: [(String, Date, String)] = [("p1", t0d, "old"), ("p2", t0d, "only"), ("p1", t0d.addingTimeInterval(5), "new")]
  let (keep, drop) = newestPerKey(recs, key: { $0.0 }, date: { $0.1 })
  report("newest open alert per pane is kept", "only,new", keep.map(\.2).joined(separator: ","))
  report("the older one is ended", "old", drop.map(\.2).joined(separator: ","))
  // A hung tmux server rests for a minute (closing item 4).
  var rest = SocketRest(seconds: 60)
  rest.failed("/s", at: t0d)
  report("a socket rests after a timeout", "true,true,false",
    "\(rest.isResting("/s", at: t0d)),\(rest.isResting("/s", at: t0d.addingTimeInterval(59))),\(rest.isResting("/s", at: t0d.addingTimeInterval(61)))")
  report("other sockets don't rest", "false", "\(rest.isResting("/other", at: t0d))")

  // R17 (audit finding 4): no crash on numbers JSON can't hold.
  report("R17 hashes of -1e400 (read as -inf)", "1", "\(toolKeyHashes(jsonObject(#"{"a":-1e400}"#)).count)")
  report("R17 log value inf is text", "inf", (LogValue.d(.infinity).json as? String) ?? "number")
  report("R17 log value nan is text", "nan", (LogValue.d(.nan).json as? String) ?? "number")
  log("harness.r17", ["v": .d(-.infinity)])
  report("R17 logging -inf does not crash", "ok", "ok")
  // `--diagnostics` with an answer JSON can't write back: no report, no crash (review finding 9).
  report("diag report of -1e400 (read as -inf)", "nil", diagReport(#"{"ok":true,"data":{"a":-1e400}}"#) == nil ? "nil" : "data")
  report("diag report of a bare string", "nil", diagReport(#"{"ok":true,"data":"x"}"#) == nil ? "nil" : "data")
  report("diag report of an object", "data", diagReport(#"{"ok":true,"data":{"a":1}}"#) == nil ? "nil" : "data")

  // A response to an older alert of the pane must not act on the newer one (review finding 5).
  let alertId = UUID()
  report("alert response, same id", "same", isSameAlert(open: alertId, sent: alertId.uuidString) ? "same" : "other")
  report("alert response, older id", "other", isSameAlert(open: alertId, sent: UUID().uuidString) ? "same" : "other")
  report("alert response, no id (older build)", "same", isSameAlert(open: alertId, sent: nil) ? "same" : "other")

  // Frames from the client always parse.
  let reqs: [Request] = [
    .ping, .diag,
    .notify(socket: sock, pane: "%1", kind: "idle_prompt", message: cleanMessage("quote \" back\\slash / slash \u{1}")),
    .notify(socket: "", pane: "", kind: "other", message: ""),
    .prompt(socket: sock, pane: "%2"),
    .permission(socket: sock, pane: "%3", tool: "Bash", keys: toolKeyHashes(bashReq)),
    .toolDone(socket: sock, pane: "%3", tool: "AskUserQuestion", keys: toolKeyHashes(askDone)),
  ]
  for r in reqs {
    let f = makeFrame(r)!
    var back = "?"
    if case .success(let p) = parseFrame(f) {
      back = p == r ? "same" : "different"
    } else if case .failure(let e) = parseFrame(f) {
      back = e.rawValue
    }
    report("frame round trip: \(r.op)", "same", back)
  }

  // v1 calls.
  func v1(_ a: [String]) -> String {
    switch parseV1Call(a) {
    case .none: return "not v1"
    case .some(.none): return "bad"
    case .some(.some(let r)): return r.op
    }
  }
  report("v1 --notify", "notify", v1(["--notify", "--socket", sock, "--pane", "%1", "--message", "hi"]))
  report("v1 --clear", "prompt", v1(["--clear", "--socket", sock, "--pane", "%1"]))
  report("v1 --clear outside tmux", "bad", v1(["--clear", "--socket", "", "--pane", ""]))
  report("v1 --notify no message", "bad", v1(["--notify", "--socket", sock, "--pane", "%1"]))
  report("v1 repeated key", "bad", v1(["--notify", "--socket", sock, "--socket", sock, "--message", "m"]))
  report("v1 bad pane", "notify", v1(["--notify", "--socket", sock, "--pane", "%2; rm -rf x", "--message", "m"]))
  if case .some(.some(.notify(let s, let p, _, _))) = parseV1Call(["--notify", "--socket", sock, "--pane", "%2; x", "--message", "m"]) {
    report("v1 bad pane becomes no tmux", "ok", s.isEmpty && p.isEmpty ? "ok" : "kept")
  }
  report("no arguments", "not v1", v1([]))
  report("--show-history", "not v1", v1(["--show-history"]))

  // R11 (found in B10): a long name or reason never pushes a menu column out of line.
  let longs: [(String, String?, String, String)] = [
    ("task-orch-improvements:2.1", nil, "cleared: you typed a prompt", "18:35"),
    ("a-very-long-claude-name-xx", "12.10", "needs permission: mcp__claude-artifacts__publish_version", "59 min"),
    ("WWWWWWWWWWWWWWWWWWWWWWWW", "99.99", "waiting for your input", "just now"),
    ("cp-alpha-claude", "1.0", "waiting for your input", "3 min"),
  ]
  for (a, b, c3, r) in longs {
    let cols = menuColumns(first: a, second: b, third: c3, right: r)
    let fits = cols.allSatisfy { textWidth($0.0, menuFont()) <= $0.1 }
    report("R11 menu row fits: \(a.prefix(20))", "ok", fits ? "ok" : "overflow")
    let tabs = menuRow(first: a, second: b, third: c3, right: r).string.filter { $0 == "\t" }.count
    report("R11 menu row tabs: \(a.prefix(20))", b == nil ? "2" : "3", "\(tabs)")
  }
  report("R11 short text is kept", "cp-alpha-claude", menuColumns(first: "cp-alpha-claude", second: "1.0", third: "x", right: "1 min")[0].0)

  // Transcript path and prompt id checks.
  let home = NSHomeDirectory()
  report("transcript path ok", "ok", isTranscriptPath(home + "/.claude/projects/x/y.jsonl") ? "ok" : "refused")
  report("transcript path outside", "refused", isTranscriptPath("/etc/passwd.jsonl") ? "ok" : "refused")
  report("transcript path with /../", "refused", isTranscriptPath(home + "/.claude/projects/../../x.jsonl") ? "ok" : "refused")
  report("transcript path not .jsonl", "refused", isTranscriptPath(home + "/.claude/projects/x/y.json") ? "ok" : "refused")
  report("transcript path with NUL", "refused", isTranscriptPath(home + "/.claude/projects/x\u{0}.jsonl") ? "ok" : "refused")
  report("prompt id uuid", "ok", isPromptId("7f557200-2b27-4e49-9744-8464dc850c5d") ? "ok" : "refused")
  report("prompt id with quote", "refused", isPromptId("7f55\"x") ? "ok" : "refused")
  report("prompt id 65 chars", "refused", isPromptId(String(repeating: "a", count: 65)) ? "ok" : "refused")
}

// MARK: - Live

/// Sends bytes in one write, reads the answer line (3 s limit).
func exchange(_ path: String, _ bytes: Data, closeWrite: Bool = false, timeout: Int = 3) -> String {
  let fd = connectSocket(path)
  if fd < 0 {
    return "connect-errno-\(-fd)"
  }
  defer { close(fd) }
  var tv = timeval(tv_sec: timeout, tv_usec: 0)
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
  var off = 0
  while off < bytes.count {
    let n = bytes.withUnsafeBytes { send(fd, $0.baseAddress! + off, bytes.count - off, 0) }
    if n <= 0 {
      break  // the server may close a too-big frame early
    }
    off += n
  }
  if closeWrite {
    shutdown(fd, SHUT_WR)
  }
  var got = Data()
  var buf = [UInt8](repeating: 0, count: 65536)
  while true {
    let n = recv(fd, &buf, buf.count, 0)
    if n <= 0 {
      if got.isEmpty {
        return n == 0 ? "closed-no-answer" : "recv-errno-\(errno)"
      }
      break
    }
    got.append(buf, count: n)
    if got.last == 0x0A {
      break
    }
  }
  return String(decoding: got, as: UTF8.self).trimmingCharacters(in: .newlines)
}

let pingFrame = Data("{\"v\":1,\"op\":\"ping\"}\n".utf8)
func alive(_ path: String) -> Bool { answerCode(exchange(path, pingFrame)) == "ok" }

/// The live cases must not leave alerts behind: notify goes to a socket that does not exist,
/// and the run ends with a prompt for each pane it used. The no-tmux notify would leave an
/// alert that only a click or a dismiss clears, so it runs in the parser cases only.
let fakeSocket = "/private/tmp/claude-panes-no-such-dir/sock"

func liveRun(_ path: String) {
  print("== live: \(path)")
  var panes = Set<String>()
  for k in cases where k.name != "notify without tmux" {
    var bytes = k.bytes
    if let s = String(data: bytes, encoding: .utf8) {
      bytes = Data(s.replacingOccurrences(of: sock, with: fakeSocket).utf8)
      for p in ["%1", "%3", "%12"] where s.contains("\"pane\":\"\(p)\"") {
        panes.insert(p)
      }
    }
    let answer = exchange(path, bytes, closeWrite: k.name == "no newline (EOF)")
    report(k.name, k.expect, answerCode(answer), alive(path) ? "" : "APP DEAD")
    if k.name == "diag" {
      // R4: diag answers with data, and the data is JSON (no crash on a fragment).
      let ok = answer.hasPrefix("{\"ok\":true,\"data\":{")
        && (try? JSONSerialization.jsonObject(with: Data(answer.utf8))) != nil
      report("R4 diag answers with JSON data", "ok", ok ? "ok" : "bad", "(\(answer.utf8.count) bytes)")
    }
  }
  // A peer that is not this app's signed binary is refused.
  let nc = Process()
  nc.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
  nc.arguments = ["-U", path]
  let inPipe = Pipe()
  let outPipe = Pipe()
  nc.standardInput = inPipe
  nc.standardOutput = outPipe
  nc.standardError = FileHandle.nullDevice
  try? nc.run()
  inPipe.fileHandleForWriting.write(pingFrame)
  try? inPipe.fileHandleForWriting.close()
  nc.waitUntilExit()
  let ncOut = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
  report("other peer (nc -U) refused", "peer-signer", answerCode(ncOut.trimmingCharacters(in: .newlines)))

  // R1: 1 MB in one go; the server stops reading and the app survives.
  var big = Data(#"{"v":1,"op":"ping","x":""#.utf8)
  big += Data(repeating: 0x61, count: 1_000_000)
  big += Data("\"}\n".utf8)
  var t0 = Date()
  report(
    "R1 1 MB frame", "too-big|closed-no-answer|recv-errno-54", answerCode(exchange(path, big)),
    String(format: "%.0f ms%@", Date().timeIntervalSince(t0) * 1000, alive(path) ? "" : " APP DEAD"))
  // Connects and never sends.
  t0 = Date()
  let silent = answerCode(exchange(path, Data()))
  report("silent client", "timeout", silent, String(format: "after %.2f s", Date().timeIntervalSince(t0)))
  // Slow client: one byte every 0.3 s.
  t0 = Date()
  let fd = connectSocket(path)
  var slowGot = "?"
  if fd >= 0 {
    var tv = timeval(tv_sec: 0, tv_usec: 1000)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    let frame = Array(pingFrame)
    var buf = [UInt8](repeating: 0, count: 512)
    for b in frame {
      var x = b
      if send(fd, &x, 1, 0) <= 0 {
        var tv2 = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv2, socklen_t(MemoryLayout<timeval>.size))
        let n = recv(fd, &buf, buf.count, 0)
        if n > 0 {
          slowGot = answerCode(String(decoding: buf[0..<n], as: UTF8.self).trimmingCharacters(in: .newlines))
        }
        break
      }
      let n = recv(fd, &buf, buf.count, 0)
      if n > 0 {
        slowGot = answerCode(String(decoding: buf[0..<n], as: UTF8.self).trimmingCharacters(in: .newlines))
        break
      }
      usleep(300_000)
    }
    close(fd)
  }
  report("slow client (1 byte / 0.3 s)", "timeout", slowGot, String(format: "after %.2f s", Date().timeIntervalSince(t0)))
  // R1: connect and close at once, 100 times (SIGPIPE on the answer must not kill the app).
  for _ in 0..<100 {
    let f = connectSocket(path)
    if f >= 0 {
      close(f)
    }
  }
  usleep(300_000)
  report("R1 100 connect-and-close", "ok", alive(path) ? "ok" : "dead")
  // R1: send a ping and leave before the answer, 100 times.
  for _ in 0..<100 {
    let f = connectSocket(path)
    if f >= 0 {
      _ = pingFrame.withUnsafeBytes { send(f, $0.baseAddress, pingFrame.count, 0) }
      close(f)
    }
  }
  usleep(300_000)
  report("R1 100 pings left before the answer", "ok", alive(path) ? "ok" : "dead")
  // R2: 200 idle connections held open at once. None is told "busy". The kernel queue holds
  // 128 (kern.ipc.somaxconn); a connect past that is refused by the kernel, and the hook client
  // then retries (next case).
  var fds: [Int32] = []
  for _ in 0..<200 {
    fds.append(connectSocket(path))
  }
  let refused = fds.filter { $0 < 0 }.count
  var busy = 0
  for f in fds where f >= 0 {
    var tv = timeval(tv_sec: 0, tv_usec: 1000)
    setsockopt(f, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var buf = [UInt8](repeating: 0, count: 256)
    let n = recv(f, &buf, buf.count, 0)
    if n > 0, String(decoding: buf[0..<n], as: UTF8.self).contains("busy") {
      busy += 1
    }
  }
  fds.filter { $0 >= 0 }.forEach { close($0) }
  usleep(1_200_000)
  report("R2 200 idle connections", "0 busy, alive", "\(busy) busy, \(alive(path) ? "alive" : "dead")", "(kernel refused \(refused))")
  // R2: 200 clients at once, each retrying a refused connect every 50 ms for up to 5 s, as the
  // hook client does: all get through.
  let burst = DispatchGroup()
  let burstLock = NSLock()
  var burstOk = 0
  t0 = Date()
  for _ in 0..<200 {
    burst.enter()
    Thread.detachNewThread {
      defer { burst.leave() }
      let start = Date()
      var r = exchange(path, pingFrame)
      while r.hasPrefix("connect-errno") && Date().timeIntervalSince(start) < 5 {
        usleep(50_000)
        r = exchange(path, pingFrame)
      }
      burstLock.lock()
      if answerCode(r) == "ok" {
        burstOk += 1
      }
      burstLock.unlock()
    }
  }
  burst.wait()
  report("R2 200 clients at once, with retry", "200", "\(burstOk)", String(format: "%.0f ms total", Date().timeIntervalSince(t0) * 1000))
  // R2: 50 pings in parallel, then 300 in a row.
  let group = DispatchGroup()
  let lock = NSLock()
  var okCount = 0
  t0 = Date()
  for _ in 0..<50 {
    DispatchQueue.global().async(group: group) {
      let r = answerCode(exchange(path, pingFrame))
      lock.lock()
      if r == "ok" {
        okCount += 1
      }
      lock.unlock()
    }
  }
  group.wait()
  report("R2 50 parallel pings", "50", "\(okCount)", String(format: "%.0f ms total", Date().timeIntervalSince(t0) * 1000))
  t0 = Date()
  var seq = 0
  for _ in 0..<300 where answerCode(exchange(path, pingFrame)) == "ok" {
    seq += 1
  }
  report("300 pings in a row", "300", "\(seq)", String(format: "%.2f ms each", Date().timeIntervalSince(t0) * 1000 / 300))
  // R16 (audit finding 3): a client that reads a diag answer very slowly can't hold the
  // socket queue: other clients are answered within about 1 s.
  let slow = connectSocket(path)
  var small: Int32 = 1024
  setsockopt(slow, SOL_SOCKET, SO_RCVBUF, &small, socklen_t(MemoryLayout<Int32>.size))
  let diagFrame = Data("{\"v\":1,\"op\":\"diag\"}\n".utf8)
  _ = diagFrame.withUnsafeBytes { send(slow, $0.baseAddress, diagFrame.count, 0) }
  var slowRead = 0
  let slowDone = DispatchSemaphore(value: 0)
  Thread.detachNewThread {
    var b = [UInt8](repeating: 0, count: 100)
    let end = Date().addingTimeInterval(4)
    while Date() < end {
      let n = recv(slow, &b, b.count, 0)
      if n <= 0 { break }
      slowRead += n
      usleep(100_000)
    }
    close(slow)
    slowDone.signal()
  }
  usleep(300_000)
  var worstPing = 0.0
  for _ in 0..<10 {
    let t = Date()
    _ = exchange(path, pingFrame)
    worstPing = max(worstPing, Date().timeIntervalSince(t) * 1000)
    usleep(200_000)
  }
  slowDone.wait()
  report("R16 slow diag reader: pings still fast", "ok", worstPing < 1500 ? "ok" : String(format: "%.0f ms", worstPing),
    String(format: "(slowest %.0f ms, slow reader got %d bytes)", worstPing, slowRead))
  // Clean up: the notify cases left alerts for the fake socket's panes.
  for p in panes.sorted() {
    let frame = makeFrame(.prompt(socket: fakeSocket, pane: p))!
    report("clean up alert \(p)", "ok", answerCode(exchange(path, frame)))
  }
  report("app alive at the end", "ok", alive(path) ? "ok" : "dead")
}

/// A server in this process whose handler blocks the main thread for 6 s on the first notify.
/// R13 (found in B15): hook messages are answered while the main thread is blocked.
/// R15 (audit finding 2): a ping waiting on the main thread does not spin the CPU after its
/// client left, and is answered "timeout" after 5 s.
func blockedMainRun() {
  print("== server with a blocked main thread")
  let path = NSTemporaryDirectory() + "cp-r13-\(getpid()).sock"
  var blocked = false
  let server = SocketServer(
    path: path, peerRequirement: ownDesignatedRequirement(),
    onRequest: { r, answer in
      if case .notify = r, !blocked {
        blocked = true
        Thread.sleep(forTimeInterval: 6)
      }
      answer(nil, nil)
    }, onResult: { _ in })
  do {
    try server.start()
  } catch {
    report("R13 server starts", "ok", "\(error)")
    return
  }
  let notify = makeFrame(.notify(socket: sock, pane: "%1", kind: "idle_prompt", message: "m"))!
  let prompt = makeFrame(.prompt(socket: sock, pane: "%1"))!
  func cpu() -> Double {
    var ru = rusage()
    getrusage(RUSAGE_SELF, &ru)
    return Double(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) + Double(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1e6
  }
  Thread.detachNewThread {
    var t = Date()
    let a = answerCode(exchange(path, notify))
    let ms1 = Int(Date().timeIntervalSince(t) * 1000)
    usleep(200_000)  // the main thread is blocked now
    t = Date()
    let b = answerCode(exchange(path, prompt))
    let ms2 = Int(Date().timeIntervalSince(t) * 1000)
    // A ping whose client leaves after 0.2 s, while the main thread is blocked.
    let f = connectSocket(path)
    _ = pingFrame.withUnsafeBytes { send(f, $0.baseAddress, pingFrame.count, 0) }
    usleep(200_000)
    close(f)
    let cpu0 = cpu()
    t = Date()
    let c = answerCode(exchange(path, pingFrame, timeout: 10))
    let ms3 = Int(Date().timeIntervalSince(t) * 1000)
    let spent = cpu() - cpu0
    DispatchQueue.main.async {
      report("R13 notify answered at once", "ok", a == "ok" && ms1 < 500 ? "ok" : "\(a) \(ms1) ms")
      report("R13 prompt answered while main is blocked", "ok", b == "ok" && ms2 < 500 ? "ok" : "\(b) \(ms2) ms")
      report("R15 ping waits, then gets timeout at 5 s", "timeout", c == "timeout" && ms3 > 4500 && ms3 < 6000 ? "timeout" : "\(c) \(ms3) ms")
      report("R15 no CPU spin while it waits", "ok", spent < 0.5 ? "ok" : String(format: "%.2f s CPU", spent))
      unlink(path)
      print("== \(fails == 0 ? "all passed" : "\(fails) failed")")
      exit(fails == 0 ? 0 : 1)
    }
  }
  RunLoop.main.run()
}

/// Opens `n` connections and sends nothing for `seconds`: they hold the app's 16 slots. R14.
func hold(_ path: String, _ n: Int, _ seconds: Double) {
  let fds = (0..<n).map { _ in connectSocket(path) }
  usleep(useconds_t(seconds * 1_000_000))
  fds.filter { $0 >= 0 }.forEach { close($0) }
}

/// Pings for `seconds`; prints the count, the slowest and the failures. Used by R6.
func pingLoop(_ path: String, _ seconds: Double) {
  var worst = 0.0
  var n = 0
  var failed = 0
  let start = Date()
  while Date().timeIntervalSince(start) < seconds {
    let t = Date()
    if answerCode(exchange(path, pingFrame)) != "ok" {
      failed += 1
    }
    worst = max(worst, Date().timeIntervalSince(t) * 1000)
    n += 1
    usleep(100_000)
  }
  print(String(format: "pings %d failed %d worst_ms %.1f", n, failed, worst))
}

let a = CommandLine.arguments
if a.count >= 2 && a[1] == "parser" {
  parserRun()
} else if a.count >= 2 && a[1] == "client" {
  clientRun()
} else if a.count >= 5 && a[1] == "hold" {
  hold(a[2], Int(a[3]) ?? 16, Double(a[4]) ?? 2)
  exit(0)
} else if a.count >= 2 && a[1] == "server" {
  blockedMainRun()
} else if a.count >= 3 && a[1] == "live" {
  liveRun(a[2])
} else if a.count >= 4 && a[1] == "send" {
  // One raw request; prints the answer line. For test set-up and clean-up.
  var f = Data(a[3].utf8)
  f.append(0x0A)
  print(exchange(a[2], f))
  exit(0)
} else if a.count >= 4 && a[1] == "pingloop" {
  pingLoop(a[2], Double(a[3]) ?? 5)
  exit(0)
} else {
  print("usage: harness parser | client | live <socket> | pingloop <socket> <seconds> | send <socket> <json>")
  exit(2)
}
print("== \(fails == 0 ? "all passed" : "\(fails) failed")")
exit(fails == 0 ? 0 : 1)
