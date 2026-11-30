import Foundation

// Exercise the decoded history -> visible user-header projection, including
// execution outcomes that prove receipt even when execution did not succeed.
for status in ["seen", "processing", "handled", "failed", "canceled", "completed", "done", "pending", "pending_apply", "not_sent", "unknown"] {
  let json = """
  [{"id":"user","role":"user","finished":true,"status":"\(status)","items":[{"itemId":"text","type":"text","text":"Hi"}]}]
  """
  let transcript = ChatTranscript(entries: try JSONDecoder().decode([ChatEntry].self, from: Data(json.utf8)))
  let row = transcript.rows().first { $0.kind == "user" }
  let delivered = ["seen", "processing", "handled", "failed", "canceled", "completed", "done"].contains(status)
  assert(row?.readState == (delivered ? "seen" : "sent"), "Incorrect user read state for \(status): \(row?.readState ?? "missing")")
}
assert(ChatAuthors.readState("queued") == "queued")
let pendingJSON = #"[{"id":"local","role":"user","finished":true,"status":"pending","inputState":"unknown","items":[{"itemId":"text","type":"text","text":"Hi"}]}]"#
let pending = ChatTranscript(entries: try JSONDecoder().decode([ChatEntry].self, from: Data(pendingJSON.utf8))).rows()
assert(pending.first(where: { $0.kind == "user" })?.readState == "sending")
assert(pending.contains { $0.kind == "delivery" && $0.actionable && $0.attention })
assert(pending.first?.kind == "user" && pending.last?.kind == "delivery",
  "An unconfirmed persisted send keeps its delivery action below the user bubble")
let durableAccepted = ChatPendingSend(id: "durable-1", text: "Hi", attachments: [], status: "Waiting", phase: "accepted", rpcAccepted: false)
let durableRows = durableAccepted.rows(entries: [])
assert(!durableRows.contains { $0.kind == "duration" },
  "Durable handoff without RPC ACK must not infer an active running duration timer")
assert(durableRows.contains { $0.kind == "delivery" && !$0.actionable && !$0.attention },
  "Durable handoff without RPC ACK shows passive waiting status")
let queuedUnknown = ChatPendingSend(id: "queued-1", text: "Hi", attachments: [], status: "Confirming", queue: true, phase: "unknown")
let queuedRows = queuedUnknown.rows(entries: [])
assert(queuedRows.contains { $0.kind == "delivery" && $0.actionable && $0.attention },
  "Queued unknown send remains recoverable")
let queuedLandedEntries = try JSONDecoder().decode([ChatEntry].self, from: Data(
  #"[{"id":"queued-1","role":"user","finished":true,"status":"queued","items":[{"itemId":"text","type":"text","text":"Hi"}]}]"#.utf8
))
let queuedLandedRows = queuedUnknown.rows(entries: queuedLandedEntries)
assert(queuedLandedRows.contains { $0.kind == "user" } && queuedLandedRows.contains { $0.kind == "delivery" && $0.actionable },
  "Queued unknown send keeps its bubble and recovery row even when mq already projected a queued entry")
var reconcilingSend = queuedUnknown
reconcilingSend.reconciling = true
let reconcilingDelivery = reconcilingSend.rows(entries: []).first { $0.kind == "delivery" }
let restingDelivery = queuedUnknown.rows(entries: []).first { $0.kind == "delivery" }
assert(reconcilingDelivery?.text == "Confirming",
  "Active reconciliation shows the confirming status")
assert(restingDelivery?.text != "Confirming" && (restingDelivery?.text.contains("·") == true),
  "Resting unconfirmed send shows an explicit check-and-continue action label instead of looking like an active spinner")
let roostUnknownEntries = try JSONDecoder().decode([ChatEntry].self, from: Data(
  #"[{"id":"roost-1","role":"user","finished":true,"status":"pending","inputState":"unknown","items":[{"itemId":"text","type":"text","text":"Hi"}]}]"#.utf8
))
let roostTranscriptRows = ChatTranscript(entries: roostUnknownEntries).rows()
let roostPendingRows = ChatPendingSend(id: "roost-1", text: "Hi", attachments: [], status: "Waiting", phase: "uploaded").rows(entries: roostUnknownEntries)
let combinedIDs = (roostTranscriptRows + roostPendingRows).map(\.id)
assert(Set(combinedIDs).count == combinedIDs.count,
  "Pending Roost unknown entry and uploaded Outbox record must not emit duplicate :delivery row IDs")
print("User message delivery projection passed")
