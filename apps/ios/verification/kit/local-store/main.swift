import Foundation
import SQLite3
import MarkdownParser

let markdown = "# **Hello** *world*\n\n[visible](https://hidden.invalid/token) ![alt](https://image.invalid)\n\n`**literal**`\n\n| Left | Right |\n| --- | --- |\n| body | value |\n\n```swift\nlet x = \"**kept**\"\n```"
let plain = MarkdownPlainText.string(markdown)
assert(plain.contains("Hello world"))
assert(plain.contains("visible"))
assert(!plain.contains("hidden.invalid") && !plain.contains("image.invalid") && !plain.contains("alt"))
assert(plain.contains("**literal**") && plain.contains("**kept**"))
assert(plain.contains("Left\tRight") && plain.contains("body\tvalue"))
assert(MarkdownPlainText.string("跨**格式**正文") == "跨格式正文")
assert(MarkdownPlainText.string(#"\*字面星号\*"#) == "*字面星号*")
assert(TextSearch.ranges(in: "👨‍👩‍👧 café CAFE 中文中文", query: "cafe").count == 2)
assert(TextSearch.ranges(in: "中文中文", query: "中文") == [NSRange(location: 0, length: 2), NSRange(location: 2, length: 2)])
assert(TextSearch.ranges(in: "anything", query: " ").isEmpty)
let longLead = String(repeating: "context ", count: 12) + "needle and the rest of the message continues for a while longer"
let leadSnippet = TextSearch.snippet(longLead, query: "needle")!
assert(leadSnippet.hasPrefix("…") && (leadSnippet as NSString).range(of: "needle").location <= 24,
       "The match stays near the start of a snippet so one line shows it: \(leadSnippet)")
assert(leadSnippet.dropFirst().hasPrefix("context ") || leadSnippet.dropFirst().hasPrefix("needle"), "Snippets start on a whole word: \(leadSnippet)")
assert(TextSearch.snippet(String(repeating: "中文", count: 30) + "needle", query: "needle")!.hasSuffix("needle"), "Unspaced scripts keep the plain cut")
for (text, query) in [("ＣＡＦＥ café", "cafe"), ("İstanbul istanbul", "istanbul"), ("中文你好", "你好"), ("e\u{301}", "é")] {
  assert(TextSearch.ranges(in: text, query: query).first == text.localizedStandardRange(of: query).map { NSRange($0, in: text) })
}
assert(MarkdownPlainText.string("Before $x+y$ after") == "Before x+y after")
print("PASS: readable Markdown tokens, literal code, Unicode matching and no hidden metadata")

let ruby = "<ruby>日本語<rp>(</rp><rt>にほんご</rt><rp>)</rp></ruby>"
assert(MarkdownPlainText.string(ruby) == "日本語")
assert(MarkdownPlainText.string("**" + ruby + "**") == "日本語")
assert(MarkdownPlainText.string("`" + ruby + "`") == ruby)
assert(MarkdownPlainText.string("```html\n" + ruby + "\n```").trimmingCharacters(in: .newlines) == ruby)
assert(MarkdownPlainText.string(#"\<ruby>literal\</ruby>"#) == "<ruby>literal</ruby>")
let rubyFixtures = [
  ruby,
  "- " + ruby,
  "## " + ruby,
  "| Word |\n| --- |\n| " + ruby + " |",
  "[" + ruby + "](https://example.com)",
  "**" + ruby + "**",
]
for source in rubyFixtures {
  var found: [MarkdownRuby.Annotation] = []
  _ = MarkdownRuby.blocks(MarkdownParser().parse(source).document).rewrite { (node: MarkdownInlineNode) -> [MarkdownInlineNode] in
    if case .text(let text) = node, let annotation = MarkdownRuby.decode(text) { found.append(annotation) }
    return [node]
  }
  assert(found.count == 1 && found[0].base == "日本語" && found[0].reading == "にほんご", source)
}
assert(MarkdownPlainText.string("<ruby>日<rt>に</rt>本<rt>ほん</rt></ruby>") == "日本")
for source in ["<ruby>日本語<rt>にほん", "`" + ruby + "`", #"\<ruby>日本語<rt>にほんご</rt></ruby>"#,
               "<ruby>日本語<script>alert(1)</script><rt>にほんご</rt></ruby>"] {
  let blocks = MarkdownParser().parse(source).document
  assert(MarkdownRuby.blocks(blocks) == blocks, source)
}
print("PASS: Ruby base/reading parsing, lists/headings/tables/links, fallback parentheses, literal code and incomplete input")

let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("catalog.sqlite")
defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
try WorkspaceModePins.shared.observe("first", mode: .plaintext, genesis: nil)
try WorkspaceModePins.shared.observe("second", mode: .plaintext, genesis: nil)
try WorkspaceModePins.shared.observe("w", mode: .plaintext, genesis: nil)
let account = #"{"user":{"id":"a"},"workspaces":[{"id":"first"},{"id":"second"}]}"#
do {
  let store = LocalStore(url: url)
  try store.write("account", account)
  try store.write("workspace:a", #""second""#)
  try store.write("catalog:a:second", #"{"catalog":{"sessions":[{"id":"cached"}]}}"#)
  try store.write("catalog:b:second", "other-user")
  try store.writeSession("before", userId: "a", workspace: "second", id: "会话/1")
  try store.writeSession("synced offscreen", userId: "a", workspace: "second", id: "会话/1")
  try store.writeSession("another account", userId: "b", workspace: "second", id: "会话/1")
}
let reopened = LocalStore(url: url)
let restoredSession = try reopened.read(#"session:["a","second","会话/1"]"#)
assert(restoredSession == "synced offscreen")
let otherSession = try reopened.read(#"session:["b","second","会话/1"]"#)
assert(otherSession == "another account")
let boot = try reopened.startup()
assert(boot["workspace"] == "second")
assert(boot["catalog"]?.contains("cached") == true)
try reopened.write("workspace:a", #""removed""#)
let fallback = try reopened.startup()
assert(fallback["workspace"] == "first")
try reopened.clear()
let cleared = try reopened.startup()
assert(cleared.isEmpty)
let clearedSession = try reopened.read(#"session:["a","second","会话/1"]"#)
assert(clearedSession == nil)
let issued = reopened.generation
try reopened.write("fenced", "current", generation: issued)
try reopened.clear()
try reopened.write("fenced", "old account", generation: issued)
try reopened.write("unfenced", "next account", generation: nil)
let droppedWrite = try reopened.read("fenced")
let unfencedWrite = try reopened.read("unfenced")
assert(droppedWrite == nil && unfencedWrite == "next account")
try reopened.write("fenced", "next account", generation: reopened.generation)
let currentWrite = try reopened.read("fenced")
assert(currentWrite == "next account")
try reopened.clear()
print("PASS: durable reopen, selected workspace, account isolation, removed selection, logout and generation fence")

func envelope(_ text: String) -> String {
  let object: [String: Any] = ["v": 1, "entries": [["id": "entry", "role": "assistant", "items": [
    ["itemId": "body", "type": "text", "text": text],
    ["itemId": "thought", "type": "thought", "text": "折叠思路"],
    ["itemId": "tool", "type": "tool_call", "title": "读取工具", "text": "不该命中"],
  ]]]]
  return String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
}
func sessions(_ store: LocalStore, _ query: String, user: String = "a", workspace: String = "w") throws -> [[String: Any]] {
  try store.searchInbox(userID: user, workspaceID: workspace, query: query)["sessions"] as! [[String: Any]]
}
func check(_ condition: @autoclosure () throws -> Bool) rethrows {
  let result = try condition()
  assert(result)
}
var database: OpaquePointer?
assert(sqlite3_open(url.path, &database) == SQLITE_OK)
defer { sqlite3_close(database) }
do {
  var stmt: OpaquePointer?
  assert(sqlite3_prepare_v2(database, "PRAGMA journal_mode", -1, &stmt, nil) == SQLITE_OK)
  defer { sqlite3_finalize(stmt) }
  assert(sqlite3_step(stmt) == SQLITE_ROW)
  assert(String(cString: sqlite3_column_text(stmt, 0)).lowercased() == "wal")
}
@MainActor func sql(_ statement: String, _ values: [String] = []) {
  var prepared: OpaquePointer?
  assert(sqlite3_prepare_v2(database, statement, -1, &prepared, nil) == SQLITE_OK)
  defer { sqlite3_finalize(prepared) }
  for (index, value) in values.enumerated() {
    sqlite3_bind_text(prepared, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
  }
  assert(sqlite3_step(prepared) == SQLITE_DONE)
}
do {
  let key = "catalog:a:first"
  let generation = reopened.generation
  let payload = String(repeating: "x", count: 2048)
  let sessions = (0..<6500).map { CatalogRow(json: #"{"id":"\#($0)","title":"\#(payload)"}"#) }
  let full = CatalogRows(metadata: [CatalogRow(json: #"{"machineIds":[]}"#)], projects: [],
                         sessions: sessions, syncedAt: 1, nowMs: nil)
  try reopened.writeCatalog(key, full, generation: generation)
  let cold = LocalStore(url: url)
  let saved = try cold.read(key)
  assert((saved?.utf8.count ?? 0) > 12 * 1024 * 1024 && saved == full.saved(json: \.json))

  // Reject any attempt to rewrite a copied row, even when its position changes.
  sql("CREATE TRIGGER preserve_copy BEFORE INSERT ON cache WHEN NEW.key = 'catalog-row:a:first:\(sessions[1].id)' BEGIN SELECT RAISE(ABORT, 'copy rewritten'); END")
  let delta = CatalogRows(metadata: full.metadata, projects: [],
                          sessions: [sessions[1], CatalogRow(json: #"{"id":"changed"}"#)], syncedAt: 3, nowMs: 42)
  sql("CREATE TRIGGER reject_index BEFORE UPDATE ON cache WHEN OLD.key = 'catalog:a:first' BEGIN SELECT RAISE(ABORT, 'disk full'); END")
  do { try reopened.writeCatalog(key, delta, generation: generation); assertionFailure("expected rollback") } catch {}
  try check(try cold.read(key) == saved)
  sql("DROP TRIGGER reject_index")
  try reopened.writeCatalog(key, delta, generation: generation)
  try check(try cold.read(key) == delta.saved(json: \.json))
  try check(try cold.keys(withPrefix: "catalog-row:a:first:").count == 3)
  sql("DROP TRIGGER preserve_copy")
  try reopened.write("account", account)
  sql("DELETE FROM cache WHERE key = ?", ["catalog-row:a:first:\(sessions[1].id)"])
  let offline = try cold.startup()
  assert(offline["account"] == account && offline["workspace"] == "first" && offline["catalog"] == "null")
  try reopened.remove(key)
  try check(try cold.keys(withPrefix: "catalog-row:a:first:").isEmpty)
  print("PASS: large catalog cold restore, copied rows, transaction rollback and pruning")
}
do {
  struct FixtureKeychain: E2EEKeychain.Backend {
    func read(service: String, account: String) throws -> Data? { Data(repeating: 7, count: 32) }
    func write(service: String, account: String, data: Data) throws { fatalError() }
    func delete(service: String, account: String) throws { fatalError() }
    func deleteMatching(service: String, accountPrefix: String?) throws { fatalError() }
  }
  try WorkspaceModePins.shared.observe("private-catalog", mode: .e2ee)
  let vault = WorkspaceCacheVault(keychain: E2EEKeychain(backend: FixtureKeychain()))
  let store = LocalStore(url: url, vault: vault)
  let key = "catalog:a:private-catalog"
  let item = CatalogRow(json: #"{"id":"private-title"}"#)
  let rows = CatalogRows(metadata: [CatalogRow(json: #"{"machineIds":[]}"#)], projects: [], sessions: [item], syncedAt: 4, nowMs: nil)
  vault.setUnlocked(["private-catalog"])
  try store.writeCatalog(key, rows, generation: store.generation)
  vault.setUnlocked([])
  try check(try store.read(key) == nil)
  try check(try store.read("catalog-row:a:private-catalog:\(item.id)") == nil)
  vault.setUnlocked(["private-catalog"])
  try check(try store.read(key) == rows.saved(json: \.json))
  try store.removeWorkspace(userId: "a", workspaceId: "private-catalog")
  try check(try store.keys(withPrefix: "catalog-row:a:private-catalog:").isEmpty)
  print("PASS: encrypted catalog index and records respect lock and workspace removal")
}
// Old installs have KV envelopes but no prose rows or completed migration.
sql("INSERT INTO cache VALUES (?, ?)", [#"session:["a","w","old"]"#, envelope("用**项目**分组。")])
sql("INSERT INTO cache VALUES (?, ?)", [#"session:["b","w","other"]"#, envelope("别人的秘密")])
sql("INSERT INTO cache VALUES (?, ?)", [#"session:["a","other-workspace","elsewhere"]"#, envelope("另一个工作区")])
sql("INSERT INTO cache VALUES (?, ?)", [#"session:["a","w","broken"]"#, "not an envelope"])
sql("INSERT INTO cache VALUES (?, ?)", ["session:invalid", envelope("invalid key")])
sql("CREATE TRIGGER fail_prose BEFORE INSERT ON session_prose BEGIN SELECT RAISE(ABORT, 'injected write failure'); END")
do { _ = try sessions(reopened, "项目"); assertionFailure("Migration should fail") } catch {}
try check(try reopened.read("session-prose-version") == nil)
sql("DROP TRIGGER fail_prose")
let backfilled = try sessions(reopened, "项目分组")
assert(backfilled.count == 1 && backfilled[0]["id"] as? String == "old")
assert(backfilled[0]["snippet"] as? String == "用项目分组。")
try check(try sessions(reopened, "折叠思路").count == 1)
try check(try sessions(reopened, "读取工具").isEmpty)
try check(try sessions(reopened, "不该命中").isEmpty)
try check(try sessions(reopened, "别人的秘密").isEmpty)
try check(try sessions(reopened, "另一个工作区").isEmpty)
try reopened.write("catalog:a:w", #"{"catalog":{"projects":[{"id":"p","name":"Project","rootPath":"/local/repo"}],"sessions":[{"id":"old","projectId":"p","title":"项目分组","branchName":"feature/search","archived":true}]}}"#)
try check(try sessions(reopened, "项目分组")[0]["snippet"] is NSNull)
try check(try sessions(reopened, "feature/search").count == 1)
try check(try reopened.searchInbox(userID: "a", workspaceID: "w", query: "/local")["projectIds"] as? [String] == ["p"])
let previous = try reopened.read(#"session:["a","w","old"]"#)
sql("CREATE TRIGGER fail_prose BEFORE INSERT ON session_prose BEGIN SELECT RAISE(ABORT, 'injected write failure'); END")
do { try reopened.writeSession(envelope("new value"), userId: "a", workspace: "w", id: "old"); assertionFailure("Write should fail") } catch {}
try check(try reopened.read(#"session:["a","w","old"]"#) == previous)
// Already migrated: searching must not insert anything even after reopening.
try check(try sessions(LocalStore(url: url), "项目").count == 1)
sql("DROP TRIGGER fail_prose")
try reopened.writeSession(envelope("replacement"), userId: "a", workspace: "w", id: "old")
try check(try sessions(reopened, "replacement").count == 1)
try check(try sessions(reopened, "用项目").isEmpty)
try reopened.clear()
try check(try sessions(reopened, "replacement").isEmpty)
try check(try sessions(reopened, "别人的秘密", user: "b").isEmpty)
print("PASS: legacy backfill, retry, atomic writes, native field matching, scope isolation, replacement and logout")

let planProse = SessionProse.extract(##"{"v":1,"entries":[{"id":"plan","role":"assistant","items":[{"itemId":"doc","type":"proposed_plan","markdown":"# Read [lighthouse](https://hidden.example)","status":"completed"},{"itemId":"removed","type":"proposed_plan","markdown":"Gone","status":"cleared"},{"itemId":"tasks","type":"plan","entries":[]}]}]}"##)
assert(planProse.count == 1 && planProse[0].itemID == "doc")
assert(planProse[0].text.contains("lighthouse") && !planProse[0].text.contains("hidden.example"))

let searchablePlan = #"{"v":1,"entries":[{"id":"plan","role":"assistant","items":[{"itemId":"doc","type":"proposed_plan","markdown":"Hidden lighthouse paragraph","status":"completed"}]}]}"#
try reopened.writeSession(searchablePlan, userId: "a", workspace: "w", id: "plan-session")
try check(try sessions(reopened, "lighthouse").count == 1)
try reopened.writeSession(searchablePlan.replacingOccurrences(of: "completed", with: "cleared"), userId: "a", workspace: "w", id: "plan-session")
try check(try sessions(reopened, "lighthouse").isEmpty)
print("PASS: proposed document prose is searchable and clearing removes persisted matches")

// Unknown workspace mode must fail closed for plaintext cache, session_prose, and startup catalog restore.
try reopened.clear()
assert(WorkspaceModePins.shared.mode("unknown-ws") == .unknown)
try reopened.write("catalog:a:unknown-ws", #"{"catalog":{"sessions":[{"id":"leaked"}]}}"#)
try reopened.write("creation-options:v1:[\"a\",\"unknown-ws\"]", #"{"agents":[]}"#)
try reopened.writeSession(envelope("secret unknown workspace prose"), userId: "a", workspace: "unknown-ws", id: "s-unknown")
try check(try reopened.read("catalog:a:unknown-ws") == nil)
try check(try reopened.read(#"creation-options:v1:["a","unknown-ws"]"#) == nil)
try check(try reopened.read(#"session:["a","unknown-ws","s-unknown"]"#) == nil)
try check(try sessions(reopened, "secret unknown", user: "a", workspace: "unknown-ws").isEmpty)
try reopened.write("account", #"{"user":{"id":"a"},"workspaces":[{"id":"unknown-ws"}]}"#)
try reopened.write("workspace:a", #""unknown-ws""#)
sql("INSERT INTO cache VALUES (?, ?)", ["catalog:a:unknown-ws", #"{"catalog":{"sessions":[{"id":"preexisting"}]}}"#])
try check(try reopened.read("catalog:a:unknown-ws") == nil)
try check((try reopened.searchInbox(userID: "a", workspaceID: "unknown-ws", query: "preexisting")["sessions"] as? [[String: Any]])?.isEmpty == true)
let unknownBoot = try reopened.startup()
assert(unknownBoot["workspace"] == "unknown-ws")
assert(unknownBoot["catalog"] == "null", "startup() must fail closed for .unknown workspace mode")
print("PASS: .unknown workspace mode fails closed on cache reads/writes, session_prose indexing, searchInbox, and startup catalog restore")

// Transparent LZFSE BLOB compression for >=4 KiB cache entries, SHA256 write dedup, and backfillProse decompression.
try reopened.clear()
let largeBody = String(repeating: "Lody streaming output with repeated structured context and searchable beacon. ", count: 320)
let largeSession = envelope(largeBody)
assert(largeSession.utf8.count > 20_000)
let largeKey = #"session:["a","w","compressed"]"#
let writesBefore = reopened.cacheWriteCount
let proseBefore = reopened.proseIndexMutationCount
try reopened.writeSession(largeSession, userId: "a", workspace: "w", id: "compressed")
assert(reopened.cacheWriteCount == writesBefore + 1)
assert(reopened.proseIndexMutationCount == proseBefore + 1)
let roundTrippedLarge = try reopened.read(largeKey)
assert(roundTrippedLarge == largeSession, "Compressed cache row must round-trip losslessly")
// Identical rewrite must skip both SQLite cache write and prose index mutation.
try reopened.writeSession(largeSession, userId: "a", workspace: "w", id: "compressed")
assert(reopened.cacheWriteCount == writesBefore + 1, "Duplicate write must be skipped by SHA256 digest dedup")
assert(reopened.proseIndexMutationCount == proseBefore + 1)
// Inspect raw SQLite storage type and compressed size.
do {
  var stmt: OpaquePointer?
  assert(sqlite3_prepare_v2(database, "SELECT value FROM cache WHERE key = ?", -1, &stmt, nil) == SQLITE_OK)
  defer { sqlite3_finalize(stmt) }
  sqlite3_bind_text(stmt, 1, largeKey, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
  assert(sqlite3_step(stmt) == SQLITE_ROW)
  assert(sqlite3_column_type(stmt, 0) == SQLITE_BLOB, "Large compressible value must be stored as LZFSE SQLITE_BLOB")
  let storedBytes = Int(sqlite3_column_bytes(stmt, 0))
  assert(storedBytes < largeSession.utf8.count / 4, "LZFSE BLOB should shrink repetitive JSON dramatically: \(storedBytes) vs \(largeSession.utf8.count)")
}
// Small values stay SQLITE_TEXT.
try reopened.write("small-key", "hello")
do {
  var stmt: OpaquePointer?
  assert(sqlite3_prepare_v2(database, "SELECT value FROM cache WHERE key = ?", -1, &stmt, nil) == SQLITE_OK)
  defer { sqlite3_finalize(stmt) }
  sqlite3_bind_text(stmt, 1, "small-key", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
  assert(sqlite3_step(stmt) == SQLITE_ROW)
  assert(sqlite3_column_type(stmt, 0) == SQLITE_TEXT, "Small value must remain SQLITE_TEXT")
}
// Reopen and verify backfillProse reads compressed BLOB rows transparently.
sql("DELETE FROM session_prose")
sql("DELETE FROM cache WHERE key = 'session-prose-version'")
let freshAfterCompress = LocalStore(url: url)
let freshReadLarge = try freshAfterCompress.read(largeKey)
assert(freshReadLarge == largeSession)
try check(try sessions(freshAfterCompress, "searchable beacon").count == 1)
print("PASS: LZFSE BLOB compression, SHA256 write dedup, small TEXT preservation, and compressed prose backfill")
