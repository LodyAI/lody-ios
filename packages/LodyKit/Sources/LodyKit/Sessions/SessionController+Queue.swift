import Foundation
import LodyDesignSystem
import UIKit

@MainActor
final class SessionQueueEditState {
  struct OptimisticRemoval {
    let cid: String
    let id: String
    var confirmed: Bool
  }

  var editingItem: ChatQueuedDraft?
  var editSourceLost = false
  var leaseTask: Task<Void, Never>?
  var busy = false
  var lastLockedAt: Date = .distantPast
  var optimisticRemovals: [String: OptimisticRemoval] = [:]
  var pendingRemovalQueue: [(draft: ChatQueuedDraft, deletingEdit: Bool)] = []
  var removalWorker: Task<Void, Never>?

  func beginEditDeletion(_ draft: ChatQueuedDraft) -> Bool {
    guard !busy, editingItem?.cid == draft.cid, editingItem?.id == draft.id,
          !isRemoved(cid: draft.cid, id: draft.id) else { return false }
    busy = true
    // Serialize behind list removals, but keep the editing row visible until acknowledged.
    pendingRemovalQueue.append((draft, true))
    return true
  }

  var suppressedKeys: Set<String> {
    var keys = Set<String>()
    for entry in optimisticRemovals.values {
      keys.insert(entry.cid)
      if !entry.cid.hasPrefix("qr1:") { keys.insert(entry.id) }
    }
    return keys
  }

  func isRemoved(cid: String, id: String) -> Bool {
    optimisticRemovals[cid] != nil || (!cid.hasPrefix("qr1:") && optimisticRemovals.values.contains {
      !$0.cid.hasPrefix("qr1:") && $0.id == id
    })
  }
}

extension SessionController {
  private static let queueEditLeaseInterval: Duration = .seconds(60)

  func handleQueueAction(_ action: ChatQueueAction) {
    switch action {
    case .interrupt(let draft, let turnID):
      Task { @MainActor [weak self] in
        guard let self else { return }
        await self.waitForPendingQueueRemovals()
        self.controlTurn("steer", messageId: draft.id, interruptTurnID: turnID, queueCid: draft.cid)
      }
    case .steer(let draft):
      let selectedTurn = feed?.state.transcript.unfinishedTurnId
      if queueEditState.removalWorker != nil {
        Task { @MainActor [weak self] in
          guard let self else { return }
          await self.waitForPendingQueueRemovals()
          guard let selectedTurn, self.feed?.state.transcript.unfinishedTurnId == selectedTurn else { return }
          self.controlTurn("steer", messageId: draft.id, queueCid: draft.cid)
        }
      } else {
        controlTurn("steer", messageId: draft.id, queueCid: draft.cid)
      }
    case .send(let draft):
      sendQueuedItemNow(draft)
    case .edit(let draft):
      startQueueEdit(draft)
    case .details(let draft):
      presentQueueDetails(draft)
    case .moveToTop(let draft):
      reorderQueuedItem(draft, to: .top)
    case .moveUp(let draft):
      reorderQueuedItem(draft, to: .up)
    case .moveDown(let draft):
      reorderQueuedItem(draft, to: .down)
    case .remove(let draft):
      removeQueuedItem(draft)
    case .deleteEdit(let draft):
      confirmQueueEditDeletion(draft)
    case .focusEdit:
      chat.composer.focusComposer()
    }
  }

  private enum QueueMoveDirection { case top, up, down }

  private func authoritativeQueuedItems() -> [QueuedMessageItem] {
    feed?.state.queuedMessages ?? []
  }

  private func currentQueuedItems() -> [QueuedMessageItem] {
    authoritativeQueuedItems().filter { !queueEditState.isRemoved(cid: $0.cid, id: $0.id) }
  }

  private func waitForPendingQueueRemovals() async {
    while let worker = queueEditState.removalWorker {
      await worker.value
    }
  }

  func reconcileOptimisticQueueRemovals(with items: [QueuedMessageItem]) {
    guard !queueEditState.optimisticRemovals.isEmpty else { return }
    let presentCIDs = Set(items.map(\.cid))
    let presentIDs = Set(items.map(\.id))
    let before = queueEditState.optimisticRemovals.count
    queueEditState.optimisticRemovals = queueEditState.optimisticRemovals.filter { _, entry in
      !entry.confirmed || presentCIDs.contains(entry.cid) || (!entry.cid.hasPrefix("qr1:") && presentIDs.contains(entry.id))
    }
    if queueEditState.optimisticRemovals.count != before {
      chat.setSuppressedQueueKeys(queueEditState.suppressedKeys)
    }
  }

  private func presentQueueDetails(_ draft: ChatQueuedDraft) {
    guard presentedViewController == nil else { return }
    let senderName: String?
    if let uid = draft.userId, let member = chat.members[uid], !member.name.isEmpty {
      senderName = member.name
    } else if let name = draft.userName, !name.isEmpty {
      senderName = name
    } else if draft.userId == source.state.userId {
      senderName = chat.members[source.state.userId]?.name
    } else {
      senderName = nil
    }
    let described = composerModel.describeQueuedRunConfig(draft.runConfig)
    let editDisabled = queueEditState.editingItem != nil || queueEditState.busy || draft.isEditing || draft.steering
      || activeSession?.archived == true || feed?.state.controlReady != true
    let controller = ChatQueueDetailsController(
      draft: draft,
      senderName: senderName,
      runConfig: described,
      editDisabled: editDisabled
    ) { [weak self] in
      self?.startQueueEdit(draft)
    }
    present(controller, animated: UIView.areAnimationsEnabled)
  }

  private func reorderQueuedItem(_ draft: ChatQueuedDraft, to direction: QueueMoveDirection) {
    guard !queueEditState.busy, queueEditState.editingItem == nil else { return }
    let items = currentQueuedItems()
    guard let fromIndex = items.firstIndex(where: { $0.cid == draft.cid && $0.id == draft.id }) else { return }
    let toIndex: Int
    switch direction {
    case .top: toIndex = 0
    case .up: toIndex = max(0, fromIndex - 1)
    case .down: toIndex = min(items.count - 1, fromIndex + 1)
    }
    guard toIndex != fromIndex else { return }
    var reordered = items
    let moved = reordered.remove(at: fromIndex)
    reordered.insert(moved, at: toIndex)
    let orderedIds = reordered.map(\.cid)
    queueEditState.busy = true
    renderComposer()
    var body: [String: Any] = [
      "action": "reorder",
      "sessionId": sessionId,
      "orderedIds": orderedIds,
    ]
    if orderedIds.contains(where: { $0.hasPrefix("qr1:") }) {
      body["expectedIds"] = items.map(\.cid)
    }
    let payload = Self.json(body)
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.queueEditState.busy = false
        self.renderComposer()
      }
      await self.waitForPendingQueueRemovals()
      do {
        let raw = try await self.environment.manageQueue(payload)
        let state = Self.queueResultState(raw)
        if state != "ok" {
          LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.reorderFailed", bundle: .lody), kind: .error)
        }
      } catch {
        LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.reorderFailed", bundle: .lody), kind: .error)
      }
    }
  }

  private func confirmQueueEditDeletion(_ draft: ChatQueuedDraft) {
    guard presentedViewController == nil, chat.composer.canDeleteQueueEdit else { return }
    let alert = UIAlertController(
      title: String(localized: "native.chat.queue.deleteConfirm", bundle: .lody),
      message: nil, preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    alert.addAction(UIAlertAction(title: String(localized: "common.delete", bundle: .lody), style: .destructive) { [weak self] _ in
      guard let self, self.chat.composer.canDeleteQueueEdit,
            self.queueEditState.beginEditDeletion(draft) else { return }
      self.chat.composer.setQueueEditSaving(true)
      self.renderComposer()
      self.startQueueRemovalWorkerIfNeeded()
    })
    present(alert, animated: UIView.areAnimationsEnabled)
  }

  private func removeQueuedItem(_ draft: ChatQueuedDraft) {
    guard !queueEditState.busy else { return }
    if let editing = queueEditState.editingItem, editing.cid == draft.cid || editing.id == draft.id {
      return
    }
    guard !queueEditState.isRemoved(cid: draft.cid, id: draft.id) else { return }
    ChatSendHandoff.cancel(id: draft.id)
    queueEditState.optimisticRemovals[draft.cid] = .init(cid: draft.cid, id: draft.id, confirmed: false)
    queueEditState.pendingRemovalQueue.append((draft, false))
    chat.setSuppressedQueueKeys(queueEditState.suppressedKeys)
    startQueueRemovalWorkerIfNeeded()
  }

  private func startQueueRemovalWorkerIfNeeded() {
    guard queueEditState.removalWorker == nil else { return }
    queueEditState.removalWorker = Task { @MainActor [weak self] in
      defer { self?.queueEditState.removalWorker = nil }
      while let self, !self.queueEditState.pendingRemovalQueue.isEmpty {
        let (draft, deletingEdit) = self.queueEditState.pendingRemovalQueue.removeFirst()
        defer {
          if deletingEdit {
            self.queueEditState.busy = false
            self.chat.composer.setQueueEditSaving(false)
            self.renderComposer()
          }
        }
        let payload = Self.json([
          "action": "remove",
          "sessionId": self.sessionId,
          "itemId": draft.cid,
        ])
        do {
          let raw = try await self.environment.manageQueue(payload)
          let state = Self.queueResultState(raw)
          if state == "ok" || state == "gone" {
            if deletingEdit {
              self.stopQueueEditLeaseRenewal()
              self.queueEditState.editingItem = nil
              self.composerModel.endQueueEdit()
              self.chat.composer.finishQueueEdit(restore: true)
              ChatSendHandoff.cancel(id: draft.id)
            }
            self.sender?.discardQueued(draft.id, cid: draft.cid)
            let stillInFeed = self.authoritativeQueuedItems().contains { $0.cid == draft.cid || $0.id == draft.id }
            if stillInFeed {
              self.queueEditState.optimisticRemovals[draft.cid] = .init(cid: draft.cid, id: draft.id, confirmed: true)
              self.chat.setSuppressedQueueKeys(self.queueEditState.suppressedKeys)
            } else {
              self.queueEditState.optimisticRemovals.removeValue(forKey: draft.cid)
              self.chat.setSuppressedQueueKeys(self.queueEditState.suppressedKeys)
            }
          } else {
            self.rollbackOptimisticQueueRemoval(draft)
          }
        } catch {
          self.rollbackOptimisticQueueRemoval(draft)
        }
      }
    }
  }

  private func rollbackOptimisticQueueRemoval(_ draft: ChatQueuedDraft) {
    queueEditState.optimisticRemovals.removeValue(forKey: draft.cid)
    chat.setSuppressedQueueKeys(queueEditState.suppressedKeys)
    LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.removeFailed", bundle: .lody), kind: .error)
  }

  private func sendQueuedItemNow(_ draft: ChatQueuedDraft) {
    guard !queueEditState.busy, let session = activeSession, let sender else { return }
    let scopeKey = source.state.key
    queueEditState.busy = true
    renderComposer()
    var body: [String: Any] = [
      "action": "send",
      "sessionId": sessionId,
      "machineId": session.machineId,
      "itemId": draft.cid,
      "userId": source.state.userId,
    ]
    let name = chat.members[source.state.userId]?.name ?? ""
    if !name.isEmpty { body["userName"] = name }
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.queueEditState.busy = false
        self.renderComposer()
      }
      await self.waitForPendingQueueRemovals()
      do {
        guard self.sender === sender, self.source.state.key == scopeKey,
              let item = self.currentQueuedItems().first(where: { $0.cid == draft.cid && $0.id == draft.id }) else {
          throw OutboxError.scopeExpired
        }
        let move = try await sender.stageQueueHandoff(item, steerTarget: nil)
        defer { move.finish() }
        move.bind(&body)
        guard self.sender === sender, self.source.state.key == scopeKey else { return }
        let raw = try await self.environment.manageQueue(Self.json(body))
        guard self.sender === sender, self.source.state.key == scopeKey else { return }
        let state = Self.queueResultState(raw)
        if state == "gone" {
          // Another device may already have moved it. Keep our snapshot
          // until the exact input is accounted for or removed locally.
          LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.editTargetGone", bundle: .lody), kind: .neutral)
        } else if state != "ok" {
          LodyToastOverlay.shared.show(message: String(localized: "native.chat.composer.controlError", bundle: .lody), kind: .error)
        }
      } catch {
        guard self.sender === sender, self.source.state.key == scopeKey else { return }
        LodyToastOverlay.shared.show(message: String(localized: "native.chat.composer.controlError", bundle: .lody), kind: .error)
      }
    }
  }

  private func startQueueEdit(_ draft: ChatQueuedDraft) {
    guard queueEditState.editingItem == nil, !queueEditState.busy else { return }
    let items = currentQueuedItems()
    let position = (items.firstIndex(where: { $0.cid == draft.cid || $0.id == draft.id }) ?? 0) + 1
    queueEditState.busy = true
    renderComposer()
    let payload = Self.json([
      "action": "lock",
      "sessionId": sessionId,
      "itemId": draft.cid,
    ])
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.queueEditState.busy = false
        self.renderComposer()
      }
      await self.waitForPendingQueueRemovals()
      do {
        let raw = try await self.environment.manageQueue(payload)
        let state = Self.queueResultState(raw)
        if state == "gone" {
          LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.editTargetGone", bundle: .lody), kind: .neutral)
          return
        }
        guard state == "ok" else {
          LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.editFailed", bundle: .lody), kind: .error)
          return
        }
        self.queueEditState.editSourceLost = false
        self.queueEditState.editingItem = draft
        self.queueEditState.lastLockedAt = Date()
        self.composerModel.beginQueueEdit(runConfig: draft.runConfig)
        self.chat.composer.beginQueueEdit(draft, position: position)
        self.updateQueueEditLeaseRenewal()
      } catch {
        LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.editFailed", bundle: .lody), kind: .error)
      }
    }
  }

  func cancelQueueEdit(cid: String) {
    guard queueEditState.editingItem != nil else { return }
    stopQueueEditLeaseRenewal()
    queueEditState.editingItem = nil
    composerModel.endQueueEdit()
    let payload = Self.json([
      "action": "unlock",
      "sessionId": sessionId,
      "itemId": cid,
    ])
    Task { @MainActor [weak self] in
      guard let self else { return }
      await self.waitForPendingQueueRemovals()
      _ = try? await self.environment.manageQueue(payload)
    }
  }

  func saveQueueEdit(_ rawPayload: [String: Any]) {
    guard let editing = queueEditState.editingItem, !queueEditState.busy else { return }
    let text = rawPayload["text"] as? String ?? ""
    let retainedIds = rawPayload["retainedIds"] as? [String] ?? []
    let addedAttachments = rawPayload["attachments"] as? [[String: Any]] ?? []
    let rawQuotes = rawPayload["quotes"] as? [[String: Any]] ?? []

    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty && retainedIds.isEmpty && addedAttachments.isEmpty && rawQuotes.isEmpty {
      LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.editEmpty", bundle: .lody), kind: .error)
      return
    }

    let originalText = editing.editText.trimmingCharacters(in: .whitespacesAndNewlines)
    let originalRetainedIds = editing.keptAttachments.map(\.editId)
    let originalQuotes = editing.quotes.map { ["id": $0.id, "text": $0.text, "comment": $0.comment ?? ""] }
    let currentQuotes = rawQuotes.map { [
      "id": $0["id"] as? String ?? "",
      "text": $0["text"] as? String ?? "",
      "comment": $0["comment"] as? String ?? "",
    ] }
    let configChanged = composerModel.queueEditConfigChanged
    let contentUnchanged =
      trimmed == originalText &&
      retainedIds == originalRetainedIds &&
      addedAttachments.isEmpty &&
      currentQuotes == originalQuotes

    if !configChanged && contentUnchanged {
      chat.composer.finishQueueEdit(restore: true)
      if queueEditState.editSourceLost {
        queueEditState.editingItem = nil
        composerModel.endQueueEdit()
      } else {
        cancelQueueEdit(cid: editing.cid)
      }
      return
    }

    queueEditState.busy = true
    chat.composer.setQueueEditSaving(true)

    var body: [String: Any] = [
      "action": "save",
      "sessionId": sessionId,
      "itemId": editing.cid,
      "userId": source.state.userId,
      "text": text,
      "retainedIds": retainedIds,
      "configChanged": configChanged,
    ]
    let userName = chat.members[source.state.userId]?.name ?? ""
    if !userName.isEmpty { body["userName"] = userName }
    if !addedAttachments.isEmpty { body["attachments"] = addedAttachments }
    if !rawQuotes.isEmpty { body["quotes"] = rawQuotes }
    if configChanged {
      for (key, value) in composerModel.queueEditRunConfigPayload() {
        body[key] = value
      }
    }
    let scope = source.state.key
    let choice = composerModel.explicitSendChoice
    let role = composerModel.sendRole
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.queueEditState.busy = false
        self.chat.composer.setQueueEditSaving(false)
        self.renderComposer()
      }
      do {
        guard let sender = self.sender, self.source.state.key == scope else { return }
        var localPayload = body
        for key in ["displayText", "copyText", "references"] { localPayload[key] = rawPayload[key] }
        let (draft, finish) = try await sender.stageQueueEdit(editing, payload: localPayload, choice: choice, role: role)
        var local = draft
        defer { finish() }
        guard self.sender === sender, self.source.state.key == scope,
              self.queueEditState.editingItem?.cid == editing.cid else { return }
        let lost = self.queueEditState.editSourceLost
        self.stopQueueEditLeaseRenewal()
        self.queueEditState.editingItem = nil
        self.composerModel.endQueueEdit()
        self.chat.composer.finishQueueEdit(restore: true)
        let state: String?
        var revision: String?
        if lost {
          state = "gone"
        } else {
          // Only remote mutations wait for earlier removals. The local edit is already durable.
          await self.waitForPendingQueueRemovals()
          guard self.sender === sender, self.source.state.key == scope else { return }
          if editing.cid.hasPrefix("qr1:") { body["queueOperationId"] = local.sendId }
          let raw = try? await self.environment.manageQueue(Self.json(body)) { blocks in
            local = try await sender.recordEditUploads(blocks, for: local)
            guard self.sender === sender, self.source.state.key == scope else { throw OutboxError.scopeExpired }
          }
          let result = raw.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
          state = result?["state"] as? String
          revision = result?["revisionId"] as? String
        }
        guard self.sender === sender, self.source.state.key == scope else { return }
        sender.resolveQueueEdit(local, state: state, revision: revision)
        if state == "ok" {
          // A no-op save may return the original revision. Keep the
          // just-saved operation until storage has taken over its body.
          sender.discardQueued(editing.id, cid: editing.cid, preserving: local.key)
        } else if state == "gone" || state == "rejected" {
          LodyToastOverlay.shared.show(
            message: state == "gone" ? String(localized: "native.chat.queue.editTargetGoneDraft", bundle: .lody)
              : String(localized: "native.chat.queue.editFailed", bundle: .lody),
            kind: state == "gone" ? .neutral : .error
          )
        }
      } catch {
        LodyToastOverlay.shared.show(
          message: String(localized: "native.chat.queue.editFailed", bundle: .lody),
          kind: .error
        )
      }
    }
  }

  func reconcileQueueEdit(ready: Bool, items: [QueuedMessageItem]) {
    guard ready, let editing = queueEditState.editingItem, !queueEditState.busy else { return }
    let stillPresent = items.contains { $0.cid == editing.cid && $0.id == editing.id }
    if !stillPresent, !queueEditState.editSourceLost, let payload = chat.composer.currentQueueEditPayload {
      stopQueueEditLeaseRenewal()
      queueEditState.editSourceLost = true
      saveQueueEdit(payload)
    }
  }

  func updateQueueEditLeaseRenewal() {
    guard let editing = queueEditState.editingItem, !queueEditState.editSourceLost,
          isQueueEditVisible,
          UIApplication.shared.applicationState != .background else {
      stopQueueEditLeaseRenewal()
      return
    }
    guard queueEditState.leaseTask == nil else { return }
    let cid = editing.cid
    queueEditState.leaseTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        let elapsed = Date().timeIntervalSince(self.queueEditState.lastLockedAt)
        if elapsed < 59 {
          let remaining = max(1, Int(ceil(60 - elapsed)))
          do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
        }
        guard !Task.isCancelled,
              self.queueEditState.editingItem?.cid == cid,
              self.isQueueEditVisible,
              UIApplication.shared.applicationState != .background else { return }
        if !self.queueEditState.busy && self.queueEditState.removalWorker == nil {
          let payload = Self.json([
            "action": "lock",
            "sessionId": self.sessionId,
            "itemId": cid,
          ])
          self.queueEditState.lastLockedAt = Date()
          _ = try? await self.environment.manageQueue(payload)
        }
        do { try await Task.sleep(for: Self.queueEditLeaseInterval) } catch { return }
      }
    }
  }

  func stopQueueEditLeaseRenewal() {
    queueEditState.leaseTask?.cancel()
    queueEditState.leaseTask = nil
  }

  private static func queueResultState(_ raw: String) -> String {
    (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])?["state"] as? String ?? "unknown"
  }
}
