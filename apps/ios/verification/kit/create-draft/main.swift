import Foundation

let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
  .appendingPathComponent("../../../tests/fixtures").standardized
let catalogURL = fixtures.appendingPathComponent("../../../../packages/LodyKit/Sources/LodyKit/Resources/Localizable.xcstrings").standardized
let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as! [String: Any]
let english = (catalog["strings"] as! [String: [String: Any]]).compactMapValues { entry -> String? in
  let localizations = entry["localizations"] as? [String: [String: Any]]
  let unit = localizations?["en"]?["stringUnit"] as? [String: String]
  return unit?["value"]
}
let cases = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtures.appendingPathComponent("create-draft.json"))) as! [[String: Any]]
let golden = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtures.appendingPathComponent("create-draft.golden.json"))) as! [String: [String: String]]

for item in cases {
  let name = item["name"] as! String
  let draftData = try JSONSerialization.data(withJSONObject: item["draft"]!)
  let draft = try JSONDecoder().decode(CreateSessionDraft.self, from: draftData)
  let built = CreateDraftRecord(
    draft: draft, payload: item["payload"] as! [String: Any], createdAt: item["createdAt"] as! String,
    text: { english[$0] ?? $0 }
  )
  precondition(built.recordJSON == golden[name]!["record"], "\(name) record differs from JS:\n\(built.recordJSON)")
  precondition(built.createdJSON == golden[name]!["created"], "\(name) created differs from JS:\n\(built.createdJSON)")
  precondition(built.record?.sessionId == draft.sessionId, "\(name) record does not decode for the outbox")
  let recovered = built.record.flatMap(CreateDraftRecord.selectionSnapshot(from:))
  precondition(recovered == ShareSelectionSnapshot(draft: draft), "\(name) selectionSnapshot does not round-trip draft")
}

// Verify copyText persists in CreateDraftRecord when present in composer payload.
if let first = cases.first {
  let draftData = try JSONSerialization.data(withJSONObject: first["draft"]!)
  let draft = try JSONDecoder().decode(CreateSessionDraft.self, from: draftData)
  var payload = first["payload"] as! [String: Any]
  let expandedCopy = "use /auth [Skill Path](/skills/auth/SKILL.md) [@Other](lody://session/s1) [Agent Role: Reviewer (agentRoleId: r1, agentRoleMachineId: m2)]"
  payload["displayText"] = "$auth @Other 🧪 Reviewer"
  payload["copyText"] = expandedCopy
  let built = CreateDraftRecord(draft: draft, payload: payload, createdAt: first["createdAt"] as! String, text: { english[$0] ?? $0 })
  precondition(built.record?.send["copyText"]?.string == expandedCopy, "CreateDraftRecord must persist copyText for pending bubble copy")
}
print("PASS: CreateDraftRecord matches createDraft.ts byte for byte, persists copyText, and round-trips ShareSelectionSnapshot")
