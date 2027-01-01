import LodyCore
import LodyDesignSystem
import SwiftUI
import UIKit

@MainActor
struct SessionSendEnvironment {
  var store: @MainActor (_ userId: String, _ workspaceId: String) -> OutboxStore?
  var services: @MainActor () -> OutboxServices
  var inflight: OutboxInflight
  var serverCreated: @MainActor (_ sessionId: String) -> Bool
  var foreground: @MainActor (_ sessionId: String, _ active: Bool) -> Void
  var control: SessionControl.Request
  var queueRequest: @MainActor (String, OutboxUpload) async throws -> String = { payload, uploaded in
    guard let runtime = DataRuntime.current else { throw OutboxError.scopeExpired }
    return try await RuntimeJSON.string(runtime.manageMessageQueue(payload, uploaded: uploaded))
  }
  func manageQueue(_ payload: String, uploaded: OutboxUpload = { _ in }) async throws -> String {
    try await queueRequest(payload, uploaded)
  }
  var composer: SessionComposerService
  var retryInput: @MainActor (String, String, OutboxRecord) async throws -> RuntimeContract.RetryPendingInputResult = { workspace, user, record in
    let sessionId = record.sessionId
    guard let runtime = DataRuntime.current, runtime.workspace == workspace, runtime.userId == user else { throw OutboxError.scopeExpired }
    try await runtime.ensureSession(sessionId)
    defer {
      if runtime.workspace == workspace, runtime.userId == user { runtime.releaseReserve(sessionId) }
    }
    guard runtime.workspace == workspace, runtime.userId == user else { throw OutboxError.scopeExpired }
    return try await runtime.workspaceCall(RuntimeContract.Calls.RetryPendingInput.self) { _, _ in
      record.recoveryRequest(readOnly: record.tracksSteer && !record.needsHandoffRecovery)
    }
  }
  var forgetInput: @MainActor (String, String, String, String) async throws -> Void = { workspace, user, sessionId, inputId in
    guard let runtime = DataRuntime.current, runtime.workspace == workspace, runtime.userId == user else { throw OutboxError.scopeExpired }
    _ = try await runtime.workspaceCall(RuntimeContract.Calls.ForgetPendingInput.self) { _, _ in
      RuntimeContract.ForgetPendingInputParams(sessionId: sessionId, inputId: inputId)
    }
  }
  var previewDecision: (@MainActor (String) async throws -> String)?
  var readEdit: @MainActor (_ payload: String) async throws -> String = { payload in
    guard let runtime = DataRuntime.current else { throw OutboxError.scopeExpired }
    return try await RuntimeJSON.string(runtime.readEdit(payload))
  }

  static let live = SessionSendEnvironment(
    store: { OutboxSession.shared.outboxStore(user: $0, workspace: $1) },
    services: { OutboxSession.shared.services },
    inflight: OutboxSession.inflight,
    serverCreated: { OutboxSession.shared.serverCreated($0) },
    foreground: { id, active in
      if active { OutboxSession.shared.setForeground(id) } else { OutboxSession.shared.leaveForeground(id) }
    },
    control: SessionControl.live,
    composer: .live
  )
}

extension SessionController {
  func startSender(_ state: SessionListState) {
    let store = environment.store(state.userId, state.workspaceId)
    // The catalog can arrive before the workspace mode is known. Rebind
    // when it becomes readable or its previous store has been invalidated.
    guard sender == nil || sender?.store !== store else { return }
    let sender = SessionSender(
      sessionId: sessionId, store: store,
      services: environment.services(), inflight: environment.inflight
    )
    sender.changed = { [weak self] in self?.renderComposer() }
    sender.clearDraft = { [weak self] in self?.chat.clearDraft(token: $0, id: $1) }
    sender.cacheHandoff = { [weak self] in self?.chat.retainUntilRendered($0, queued: $1, revision: $2) }
    sender.restoreDraft = { [weak self] in self?.chat.restoreDraft(token: $0) }
    composerModel.changed = { [weak self] in self?.renderComposer() }
    composerModel.draftAgentChanged = { [weak self] agent in self?.updateDraftTabAgent(agent) }
    control.changed = { [weak self] in self?.renderComposer() }
    let scopeKey = state.key
    control.prepareSteer = { [weak self, weak sender] id, target, cid in
      guard let self, let sender, self.sender === sender,
            let item = self.feed?.state.queuedMessages.first(where: { $0.id == id && (cid == nil || $0.cid == cid) }) else { throw OutboxError.scopeExpired }
      let move = try await sender.stageQueueHandoff(item, steerTarget: target)
      guard self.sender === sender, self.feed?.state.transcript.unfinishedTurnId == target,
            self.source.state.key == scopeKey else {
        move.finish()
        throw OutboxError.scopeExpired
      }
      return move
    }
    self.sender = sender
    environment.foreground(sessionId, true)
    if persistsDraft { chat.setDraftKey("draft:\(state.userId):\(state.workspaceId):\(sessionId)") }
  }

  func wireSendEvents() {
    composerModel.changed = { [weak self] in self?.renderComposer() }
    composerModel.draftAgentChanged = { [weak self] agent in self?.updateDraftTabAgent(agent) }
    chat.onSend = { [weak self] body in
      guard let self, !SessionActions.isDeleting(self.source.state.workspaceId, self.sessionId), !self.planDecision.pending
      else { return }
      if self.isDraftTab {
        self.submitDraftTab(body)
        return
      }
      guard !self.composerModel.awaitingAgent else { return }
      if let session = self.activeSession,
         let shown = self.promptSuggestionText(for: session) {
        PromptSuggestionsStore.shared.markAnswered(
          workspaceId: self.source.state.workspaceId,
          machineId: session.machineId,
          sessionId: self.sessionId,
          text: shown
        )
      }
      self.sender?.submit(
        body,
        choice: self.composerModel.sendChoice,
        switchAgent: self.composerModel.turnAgent,
        role: self.composerModel.sendRole,
        mcpServerIds: self.composerModel.sendMcpServerIds,
        submitted: self.chat.takeSubmittedDraft(body["id"] as? String)
      )
    }
    chat.onRetrySend = { [weak self] body in
      if body["pendingActions"] as? Bool == true { self?.presentPendingActions(body["id"] as? String) }
      else if body["forget"] as? Bool == true { self?.confirmForgetPendingInput(body["id"] as? String) }
      else if let id = body["id"] as? String {
        guard let self else { return }
        guard let record = self.sender?.record(for: id), record.typedPhase == .failed else { return }
        if record.isQueueEdit { self.presentQueueEditActions(record) }
        else if record.creation != nil { self.presentFailedCreationActions(record) }
        else if record.localSaveFailed { self.presentLocalSaveActions(record) }
        else { self.sender?.retry(id) }
      }
    }
    chat.onComposerOptionChange = { [weak self] body in self?.composerModel.change(body) }
    // The conversation composer is the new-chat composer (web's mobile session page): a card
    // with +, the run-config chip and Send, no @ button; the chip opens the run-config sheet.
    chat.composer.cardStyle = true
    // At rest one line (+, prompt, agent mark ⌄, Send); the card opens while editing.
    chat.composer.restsCollapsed = true
    chat.composer.onSwitchWarning = { [weak self] in
      guard let self, let agent = self.composerModel.stagedAgent else { return }
      let title = String.localizedStringWithFormat(String(localized: "session.switch.title", bundle: .lody), agent.name)
      let alert = UIAlertController(title: title, message: String(localized: "session.switch.message", bundle: .lody), preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: String(localized: "session.switch.revert", bundle: .lody), style: .default) { [weak self] _ in
        MainActor.assumeIsolated { self?.composerModel.revertSwitch() }
      })
      alert.addAction(UIAlertAction(title: String(localized: "common.ok", bundle: .lody), style: .cancel))
      self.present(alert, animated: true)
    }
    chat.composer.onRunConfig = { [weak self] in self?.presentRunConfig() }
    chat.composer.onMcpSelectionChange = { [weak self] ids in self?.composerModel.setSelectedMcpIds(ids) }
    // Quotes need the conversation's computer to advertise `messageQuotes` (web gate).
    chat.composer.quotesSupported = { [weak self] in self?.supportsMessageQuotes == true }
    chat.onStop = { [weak self] _ in self?.controlTurn("stop") }
    chat.onSteer = { [weak self] body in self?.controlTurn("steer", messageId: body["id"] as? String) }
    chat.onQueueAction = { [weak self] action in self?.handleQueueAction(action) }
    chat.onQueueEditSave = { [weak self] payload in self?.saveQueueEdit(payload) }
    chat.onQueueEditCancel = { [weak self] cid in self?.cancelQueueEdit(cid: cid) }
  }

  /// A computer that catches up, comes online or a runtime that becomes ready changes the
  /// creation options; the composer reads them again while its last read was incomplete.
  func observeAgentRoles() -> NSObjectProtocol {
    NotificationCenter.default.addObserver(forName: .lodyRolesChanged, object: nil, queue: .main) { [weak self] note in
      let eventScope = note.userInfo?["scopeKey"] as? String
      MainActor.assumeIsolated {
        guard let self, eventScope == self.source.state.key else { return }
        self.composerModel.rolesChanged()
      }
    }
  }

  func observeMcpCatalog() -> NSObjectProtocol {
    NotificationCenter.default.addObserver(forName: .lodyMcpCatalogChanged, object: nil, queue: .main) { [weak self] note in
      let eventScope = note.userInfo?["scopeKey"] as? String
      MainActor.assumeIsolated {
        guard let self, eventScope == self.source.state.key else { return }
        self.composerModel.mcpCatalogChanged()
      }
    }
  }

  func observePromptSuggestions() -> NSObjectProtocol {
    NotificationCenter.default.addObserver(forName: .lodyPromptSuggestionsChanged, object: nil, queue: .main) { [weak self] note in
      let eventWorkspace = note.userInfo?["workspaceId"] as? String
      MainActor.assumeIsolated {
        guard let self else { return }
        if let eventWorkspace, eventWorkspace != self.source.state.workspaceId { return }
        self.renderComposer()
      }
    }
  }

  func promptSuggestionText(for session: SessionItem) -> PromptSuggestionText? {
    guard !isDraftTab, !session.archived else { return nil }
    return PromptSuggestionsStore.shared.suggestion(
      workspaceId: source.state.workspaceId,
      machineId: session.machineId,
      sessionId: sessionId
    )
  }

  func observeCreationOptions() -> NSObjectProtocol {
    lastCreationRuntimeLive = false
    return NotificationCenter.default.addObserver(forName: .lodyDataRuntimeEvent, object: nil, queue: .main) { [weak self] note in
      let info = note.userInfo
      guard info?["session"] == nil && info?["sessionId"] == nil else { return }
      let optionsChanged = info?["creationOptionsChanged"] as? Bool == true
      let live = info?["state"] as? String == "live"
      MainActor.assumeIsolated {
        guard let self else { return }
        let becameLive = live && !self.lastCreationRuntimeLive
        self.lastCreationRuntimeLive = live
        guard optionsChanged || becameLive else { return }
        guard DataRuntime.current?.workspace == self.source.state.workspaceId else { return }
        self.pendingRoleRefresh = self.pendingRoleRefresh || optionsChanged
        self.optionsRefresh?.cancel()
        self.optionsRefresh = Task { [weak self] in
          do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
          guard let self else { return }
          let refreshRoles = self.pendingRoleRefresh
          self.pendingRoleRefresh = false
          self.composerModel.optionsChanged(refreshRoles: refreshRoles)
        }
      }
    }
  }

  var supportsMessageQuotes: Bool {
    let catalog = source.state.catalog
    guard let session = catalog.session(sessionId) else { return false }
    return (catalog.machineCapabilities[session.machineId]?[ChatMessageQuote.capability] ?? 0) >= 1
  }

  private func retryPendingInput(_ id: String) {
    guard let sender, let original = sender.record(for: id) else { return }
    let workspace = source.state.workspaceId, user = source.state.userId
    Task { @MainActor [weak self] in
      guard let self, self.source.state.workspaceId == workspace, self.source.state.userId == user,
            self.sender === sender, sender.record(for: id) == original else { return }
      do {
        let result = try await self.environment.retryInput(workspace, user, original)
        guard self.source.state.workspaceId == workspace, self.source.state.userId == user,
              self.sender === sender, sender.record(for: id) == original else { return }
        try await sender.applyReconcileResult(result, for: id)
        guard self.sender === sender, self.source.state.workspaceId == workspace,
              self.source.state.userId == user, let current = sender.record(for: id) else { return }
        if current.handoffBlocked {
          LodyToastOverlay.shared.show(message: String(localized: "send.recover.failed", bundle: .lody), kind: .error)
        } else if original.tracksSteer, current.needsSteerInspection {
          let status = OutboxForeground.statusKey(current.send, live: sender.inputs.context.live)
          LodyToastOverlay.shared.show(message: String(localized: String.LocalizationValue(status), bundle: .lody), kind: .neutral)
        }
      } catch {
        guard self.source.state.workspaceId == workspace, self.source.state.userId == user else { return }
        LodyToastOverlay.shared.show(message: String(localized: "send.recover.failed", bundle: .lody), kind: .error)
      }
    }
  }

  private func presentQueueEditActions(_ record: OutboxRecord) {
    let title = record.queueEditUnconfirmed ? String(localized: "send.recover.title", bundle: .lody)
      : String(localized: "native.chat.queue.editFailed", bundle: .lody)
    let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
    if sender?.canSend == true {
      alert.addAction(UIAlertAction(title: String(localized: "send.steer.resend", bundle: .lody), style: .default) { [weak self] _ in
        self?.sender?.sendEditAsNew(record)
      })
    }
    if let text = record.send["text"]?.string, !text.isEmpty {
      alert.addAction(UIAlertAction(title: String(localized: "common.copy", bundle: .lody), style: .default) { [weak self] _ in
        guard self?.sender?.record(for: record.sendId) == record else { return }
        UIPasteboard.general.setMessageMarkdown(text)
      })
    }
    alert.addAction(UIAlertAction(title: String(localized: "share.discard", bundle: .lody), style: .destructive) { [weak self] _ in
      self?.sender?.store?.remove(record)
    })
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    present(alert, animated: true)
  }

  private func presentLocalSaveActions(_ record: OutboxRecord) {
    let saved = sender?.store?.hasSavedInput(record.key) == true
    let title = saved ? String(localized: "send.error.notSent", bundle: .lody) : String(localized: "send.error.draftSaveShort", bundle: .lody)
    let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
    let id = record.sendId
    if sender?.canSend == true {
      alert.addAction(UIAlertAction(title: String(localized: "common.retry", bundle: .lody), style: .default) { [weak self] _ in
        guard self?.sender?.record(for: id) == record else { return }
        self?.sender?.retry(id)
      })
      if !isQueueEditVisible {
        alert.addAction(UIAlertAction(title: String(localized: "common.edit", bundle: .lody), style: .default) { [weak self] _ in
          guard let self, self.sender?.record(for: id) == record,
                let input = self.chat.pendingSends.first(where: { $0.id == id }) else { return }
          self.chat.composer.editFailedInput(input)
        })
      }
    }
    if let text = record.send["copyText"]?.string ?? record.send["text"]?.string, !text.isEmpty {
      alert.addAction(UIAlertAction(title: String(localized: "common.copy", bundle: .lody), style: .default) { [weak self] _ in
        guard self?.sender?.record(for: id) == record else { return }
        UIPasteboard.general.setMessageMarkdown(text)
      })
    }
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    present(alert, animated: true)
  }

  private func presentFailedCreationActions(_ record: OutboxRecord) {
    let sendId = record.sendId
    let reason = record.send["reason"]?.string
    let alert = UIAlertController(
      title: String(localized: "send.alert.title", bundle: .lody),
      message: reason,
      preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: String(localized: "send.creation.editAction", bundle: .lody), style: .default) { [weak self] _ in
      MainActor.assumeIsolated { self?.recoverFailedCreation(record) }
    })
    if !record.isPermanentCreationFailure {
      alert.addAction(UIAlertAction(title: String(localized: "common.retry", bundle: .lody), style: .default) { [weak self] _ in
        MainActor.assumeIsolated { self?.sender?.retry(sendId) }
      })
    }
    alert.addAction(UIAlertAction(title: String(localized: "send.creation.discardAction", bundle: .lody), style: .destructive) { [weak self] _ in
      MainActor.assumeIsolated { self?.sender?.discardFailedCreation(sendId) }
    })
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    present(alert, animated: true)
  }

  private func recoverFailedCreation(_ record: OutboxRecord) {
    guard let selection = CreateDraftRecord.selectionSnapshot(from: record) else { return }
    let attachmentsJSON: String
    if let value = record.send["attachments"],
       let data = try? JSONEncoder().encode(value) {
      attachmentsJSON = String(decoding: data, as: UTF8.self)
    } else {
      attachmentsJSON = "[]"
    }
    let sendId = record.sendId
    let request = CreateNavigationRequest(
      workspaceId: source.state.workspaceId,
      projectId: selection.projectId,
      context: selection.context ?? (selection.projectId == nil ? "chat" : "project"),
      initialText: record.send["text"]?.string ?? "",
      initialAttachmentsJSON: attachmentsJSON,
      initialSelection: selection,
      sheet: true,
      onSubmitted: { [weak sender] in
        guard sender?.record(for: sendId) == record else { return }
        sender?.discardFailedCreation(sendId)
      }
    )
    do {
      _ = try SessionNavigation.openCreate(request)
    } catch {
      LodyToastOverlay.shared.show(message: String(localized: "session.toast.openFailed", bundle: .lody), kind: .error)
    }
  }

  private func presentPendingActions(_ selectedId: String?) {
    guard let selectedId, let record = sender?.record(for: selectedId), record.canResolve else { return }
    if record.creation != nil {
      confirmForgetPendingInput(selectedId)
      return
    }
    let workspace = source.state.workspaceId, user = source.state.userId, inputId = record.sendId
    let canCopy = record.canCopySteer && sender?.canSend == true
    let action: String
    let message: String?
    if record.needsHandoffRecovery {
      action = String(localized: "send.recover.action", bundle: .lody)
      message = nil
    } else if record.tracksSteer || record.deliveryUnknown {
      guard record.needsSteerInspection || record.deliveryUnknown else { return }
      action = String(localized: "send.steer.check", bundle: .lody)
      message = canCopy ? String(localized: "send.steer.warning", bundle: .lody) : nil
    } else {
      action = String(localized: "send.recover.action", bundle: .lody)
      message = String(localized: "send.recover.message", bundle: .lody)
    }
    let title = record.steerDelivery == .rejected ? String(localized: "native.chat.message.guide.rejected", bundle: .lody)
      : String(localized: "send.recover.title", bundle: .lody)
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: action, style: .default) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.source.state.workspaceId == workspace, self.source.state.userId == user,
              self.sender?.record(for: inputId) == record else { return }
        self.retryPendingInput(inputId)
      }
    })
    if canCopy {
      alert.addAction(UIAlertAction(title: String(localized: "send.steer.resend", bundle: .lody), style: .destructive) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, self.source.state.workspaceId == workspace, self.source.state.userId == user,
                !SessionActions.isDeleting(workspace, self.sessionId), !self.planDecision.pending, !self.errorRetry.pending else { return }
          self.sender?.resendAsNew(record)
        }
      })
    }
    alert.addAction(UIAlertAction(title: String(localized: "send.forget.action", bundle: .lody), style: .destructive) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.source.state.workspaceId == workspace, self.source.state.userId == user,
              self.sender?.record(for: inputId) == record else { return }
        self.forgetPendingInput(inputId, workspace: workspace, user: user)
      }
    })
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    present(alert, animated: true)
  }

  private func confirmForgetPendingInput(_ selectedId: String?) {
    guard let inputId = selectedId ?? sender?.record?.sendId, !inputId.isEmpty else { return }
    let workspace = source.state.workspaceId, user = source.state.userId
    SettingsPage.confirm(from: self, title: String(localized: "send.forget.title", bundle: .lody),
      message: String(localized: "send.forget.message", bundle: .lody), action: String(localized: "send.forget.action", bundle: .lody), destructive: true) { [weak self] in
      self?.forgetPendingInput(inputId, workspace: workspace, user: user)
    }
  }

  private func forgetPendingInput(_ inputId: String, workspace: String, user: String) {
    Task { @MainActor [weak self] in
      await self?.performForgetPendingInput(inputId, workspace: workspace, user: user)
    }
  }

  func performForgetPendingInput(_ inputId: String, workspace: String, user: String) async {
    guard source.state.workspaceId == workspace, source.state.userId == user else { return }
    let isUncreated = sender?.record(for: inputId)?.creation != nil
    do {
      if !isUncreated {
        try await environment.forgetInput(workspace, user, sessionId, inputId)
        guard source.state.workspaceId == workspace, source.state.userId == user else { return }
      }
      try await sender?.discardPending(inputId)
      if isUncreated {
        render()
      }
    } catch {
      guard source.state.workspaceId == workspace, source.state.userId == user else { return }
      LodyToastOverlay.shared.show(message: String(localized: "send.forget.failed", bundle: .lody), kind: .error)
    }
  }

  func controlTurn(_ action: String, messageId: String? = nil, interruptTurnID: String? = nil, queueCid: String? = nil) {
    guard let session = source.state.catalog.session(sessionId), let state = feed?.state else { return }
    guard action != "steer" || interruptTurnID != nil || (state.liveStatus != nil && composerModel.steerable) else { return }
    let selected = state.queuedMessages.first { $0.id == messageId }
    if let queueCid, selected?.cid != queueCid { return }
    control.act(
      action, messageId: messageId, session: session, transcript: state.transcript, live: state.controlReady,
      overflow: state.overflow, interruptTurnID: interruptTurnID, source: selected
    )
  }

  func updateDraftTabAgent(_ agent: CreationAgent) {
    guard isDraftTab, var draft = draftTab, draft.machineId == agent.machineId else { return }
    draft.selectAgent(agent)
    draftTab = draft
    renderMentions(source.state, draft)
  }

  func renderComposer() {
    guard isViewLoaded, let session = activeSession else { return }
    if !isDraftTab, sender?.record?.creation == nil, !session.pending || sender?.record != nil {
      if let feed, !feed.watching { feed.start() }
      if mentions == nil { renderMentions(source.state, session) }
    }
    renderComposer(session, feed?.state ?? SessionFeedState())
  }

  /// Creates the shared-directory Tab and sends its first turn through the shared Outbox pipeline
  /// (same createSession + sendTurn flow as CreateSessionHostController).
  func submitDraftTab(_ body: [String: Any]) {
    let state = source.state
    guard let draft = draftTab,
          E2EESessionStore.shared.allowsWorkspaceContent(
            state.workspaceId,
            mode: state.workspace?.resolvedMode ?? .unknown
          ),
          !state.userId.isEmpty, !state.workspaceId.isEmpty,
          let agentConfigId = draft.agentConfigId ?? composerModel.matchedAgentConfigId,
          let store = environment.store(state.userId, state.workspaceId),
          let parentSessionId = draft.parentSessionId, !parentSessionId.isEmpty,
          var send = SessionSender.object(body) else {
      draftRestoreToken += 1
      chat.restoreDraft(token: draftRestoreToken)
      LodyToastOverlay.shared.show(message: String(localized: "session.tabs.failed", bundle: .lody), kind: .error)
      return
    }
    let message = body["text"] as? String ?? ""
    let shown = (body["displayText"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let title = CreateDraftRecord.title(shown ?? message, fallback: String(localized: "session.tabs.defaultTitle", bundle: .lody))
    let createdAt = CreateDraftRecord.now()
    var sessionValue: [String: OutboxValue] = [
      "id": .string(sessionId),
      "projectId": .string(draft.projectId),
      "machineId": .string(draft.machineId),
      "cliType": .string(draft.cliType),
      "agentType": .string(draft.agentType),
      "agentConfigId": .string(agentConfigId),
      "parentSessionId": .string(parentSessionId),
      "title": .string(title),
      "status": .string("idle"),
      "archived": .bool(false),
      "pinned": .bool(false),
      "createdAt": .string(createdAt),
    ]
    if let branch = draft.branchName, !branch.isEmpty { sessionValue["branchName"] = .string(branch) }
    var creationFields: [String: Any] = [
      "workspaceId": state.workspaceId,
      "sessionId": sessionId,
      "parentSessionId": parentSessionId,
      "machineId": draft.machineId,
      "agentConfigId": agentConfigId,
      "userId": state.userId,
      "title": title,
    ]
    if let role = composerModel.activeRole?.role {
      creationFields["agentRoleId"] = role.id
      creationFields["agentRoleRevision"] = role.revision
    }
    send["choice"] = .object(composerModel.explicitSendChoice)
    send["agentRoleId"] = composerModel.sendRole
    if let mcpServerIds = composerModel.sendMcpServerIds {
      send["mcpServerIds"] = .array(mcpServerIds.map(OutboxValue.string))
    }
    send["creation"] = .string(Self.json(creationFields))
    send["phase"] = .string("waiting")
    let record = OutboxRecord(session: sessionValue, send: send)
    let put = store.put(record, submitted: chat.takeSubmittedDraft(record.sendId))
    guard store.snapshot.record(record.key) != nil else {
      draftRestoreToken += 1
      chat.restoreDraft(token: draftRestoreToken)
      return
    }
    draftTabSubmitted = true
    render()
    Task { @MainActor in
      if case .success = await put.result { NotificationOfferController.offerAfterSend() }
    }
  }

  func renderComposer(_ session: SessionItem, _ feed: SessionFeedState) {
    syncOperationRoleBadges()
    let state = source.state, live = feed.status == "live"
    let presence = state.presence.status(of: session.machineId)
    chat.setNavigationMachineState(composerModel.navigationStatus(machine: session.machineId, presence: presence))
    let projection = feed.composerJSON.flatMap { CreateJSON.decode(ComposerProjection.self, $0) }
    composerModel.configureSwitch(session: session, pendingId: projection?.pendingAgentConfigId, supported: !isDraftTab && !session.archived
      && !StatusViewActions.readOnly(state) && feed.transcript.conversational
      && (state.catalog.machineCapabilities[session.machineId]?["sessionAgentSwitch"] ?? 0) >= 1)
    composerModel.hydrate(
      pending: sender?.composerRecord, ready: sender?.ready == true,
      snapshot: projection?.choice, role: projection?.role ?? nil, mcpServerIds: projection?.mcpServerIds,
      turnKey: feed.composerTurnKey,
      resolved: feed.composerLoaded
    )
    let project = state.catalog.projects.first { $0.id == session.projectId }
    // Draft Tabs and multi-repository projects read workspace-wide options, as a plain chat.
    let workspaceWideOptions = isDraftTab || project?.id.hasPrefix(CreateSessionSelection.groupPrefix) == true
    let optionsProject = workspaceWideOptions ? nil : project?.id
    composerModel.load(workspaceId: state.workspaceId, projectId: optionsProject, session: session, isDraftTab: isDraftTab)
    let switching = composerModel.stagedAgent != nil && !composerModel.isQueueEditing
    chat.composer.showSwitchWarning(switching)
    let steerable = composerModel.steerable
    let behavior = queuedMessageBehavior
    let context = OutboxForeground(
      live: feed.sendReady, overflow: feed.overflow, serverCreated: environment.serverCreated(sessionId), steerable: steerable,
      promptBusy: feed.liveStatus != nil, queuedMessageBehavior: behavior,
      watermarks: session.outboxWatermarks, transcript: feed.transcript
    )
    let inputs = SessionSender.Inputs(
      userId: state.userId, connected: state.connected && !state.loading,
      machineOnline: presence == "online", session: session, context: context
    )
    if let sender, sender.inputs != inputs { sender.update(inputs) }
    let control = self.control.state(
      session: session, transcript: feed.transcript, promptBusy: context.promptBusy,
      live: feed.controlReady, overflow: feed.overflow, steerable: steerable
    )
    let deleting = SessionActions.isDeleting(state.workspaceId, sessionId)
    let draft = isDraftTab
    let draftReady = draft
      && E2EESessionStore.shared.allowsWorkspaceContent(
        state.workspaceId,
        mode: state.workspace?.resolvedMode ?? .unknown
      )
      && !state.userId.isEmpty && !state.workspaceId.isEmpty
      && (session.agentConfigId ?? composerModel.matchedAgentConfigId) != nil
    let editable = !session.archived && !deleting
    var composer: [String: Any] = [
      "editable": editable,
      "canSend": (draft ? draftReady : sender?.canSend == true && !composerModel.awaitingAgent) && !deleting && !planDecision.pending && !errorRetry.pending,
      "canMutateQueue": editable && (feed.sendReady || feed.controlReady) && !queueEditState.busy,
      "sending": sender?.sending == true,
      "running": control.running || sender?.awaitingReply == true,
      "canSteer": control.canSteer,
      "canStop": control.canStop, "stopping": control.stopping, "controlling": control.controlling,
      "steerID": control.steerID,
      "queuedMessageBehavior": behavior,
      "notice": feed.overflow ? String(localized: "chat.notice.syncStopped", bundle: .lody) : "",
      "connection": draft ? "" : connection(feed),
      "placeholder": placeholder(session),
    ]
    if editable, control.canStop, !queueEditState.busy {
      composer["interruptTurnID"] = feed.transcript.unfinishedTurnId
    }
    if editable, let suggestion = promptSuggestionText(for: session) {
      composer["promptSuggestion"] = suggestion.rawValue
    }
    let busy = control.running || sender?.awaitingReply == true || sender?.sending == true
    composer["actionBar"] = draft ? [:] : actionBarState(session, busy: busy)
    composer["usage"] = sessionUsage(session, feed: feed)
    adjustComposer(&composer)
    apply("composer", Self.json(composer), chat.setComposerState)
    chat.setLiveStatusLabel(draft ? nil : SessionLiveStatusLabel.text(for: feed.liveStatus), hasLivePrompt: !draft && context.promptBusy)
    apply("options", composerModel.optionsJSON, chat.setComposerOptions)
    chat.composer.mcpState = composerModel.mcpState(disabled: session.archived || deleting || sender?.sending == true)
    if let sheet = runConfigSheet {
      let rows = composerModel.runConfig
      if rows.isEmpty || session.archived || deleting {
        runConfigSheet = nil
        sheet.dismissCleanly()
      } else if !sheet.isDismissPending {
        if sheet.state.runConfig != rows { sheet.state.runConfig = rows }
        if let open = sheet.state.openInSheet,
           !rows.contains(where: { $0.id == open && !$0.options.isEmpty }) {
          sheet.state.openInSheet = nil
        }
      }
    }
    apply("pending", sender?.pendingSendJSON ?? "", chat.setPendingSendJSON)
    renderDecisions(feed)
    renderEditable(feed, enabled: live && state.connected && !state.loading && !session.archived && sender?.sending != true
      && !control.controlling && !feed.overflow && !deleting)
  }

  private func sessionUsage(_ session: SessionItem, feed: SessionFeedState) -> [String: Any]? {
    var usage = feed.usageJSON.flatMap { CreateJSON.decode(ChatSessionUsage.self, $0) } ?? ChatSessionUsage()
    let model = composerModel.active.modelId
    let catalog = RemoteSettingsContext.current().agentUsage[session.machineId]
    if catalog != nil || (model != nil && model != usage.modelId) { usage.quota = nil }
    if let quota = SessionUsageSelection.quota(catalog, configId: session.agentConfigId, provider: session.agentType, model: model) {
      usage.quota = .init(name: quota.name, windows: quota.windows.map {
        .init(label: $0.label, usedPercent: $0.usedPercent, duration: $0.duration, resetsAt: $0.resetsAt)
      })
    }
    let previousLabel = model == usage.modelId ? usage.modelLabel : nil
    usage.modelLabel = composerModel.capability?.models.first { $0.id == model }?.name ?? previousLabel ?? model
    usage.quotaEligible = usage.quota != nil
    guard usage.visible, let data = try? JSONEncoder().encode(usage) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  func apply(_ key: String, _ value: String, _ set: (String) -> Void) {
    guard rendered[key] != value else { return }
    rendered[key] = value
    set(value)
  }

  func scheduleDisplayErrorResync() {
    guard isQueueEditVisible, chat.displayError != nil, !isDraftTab else { return }
    displayErrorScheduler.schedule { [weak self] in
      guard let self, self.isQueueEditVisible, self.chat.displayError != nil else { return }
      self.renderedEntries = nil
      self.feed?.reconnect()
      self.renderComposer()
    }
  }

  func rearmDisplayErrorIfNeeded() {
    guard isQueueEditVisible, !isDraftTab, chat.displayError != nil else { return }
    displayErrorScheduler.rearm { [weak self] in
      guard let self, self.isQueueEditVisible else { return }
      self.renderedEntries = nil
      self.feed?.reconnect()
      self.renderComposer()
    }
  }

  private func connection(_ feed: SessionFeedState) -> String {
    if feed.overflow || feed.status == "live" {
      connectingTask?.cancel()
      connectingTask = nil
      connectingShown = false
      return ""
    }
    if ["offline", "failed", "stopped"].contains(feed.status) {
      connectingTask?.cancel()
      connectingTask = nil
      connectingShown = true
      return "connecting"
    }
    if connectingShown { return "connecting" }
    if connectingTask == nil {
      connectingTask = Task { @MainActor [weak self] in
        do { try await Task.sleep(for: .milliseconds(4000)) } catch { return }
        guard let self else { return }
        self.connectingTask = nil
        self.connectingShown = true
        self.renderComposer()
      }
    }
    return ""
  }

  private func placeholder(_ session: SessionItem) -> String {
    if session.archived { return String(localized: "chat.composer.archived", bundle: .lody) }
    // Web: "Work with <assistant>" — the Agent Role when one is, else the conversation's agent.
    guard let name = composerModel.activeRole?.role.name ?? composerModel.agentName, !name.isEmpty else {
      return String(localized: "chat.composer.placeholder", bundle: .lody)
    }
    return String.localizedStringWithFormat(String(localized: "create.composer.placeholderAgent", bundle: .lody), name)
  }

  private struct ComposerProjection: Decodable {
    let choice: ModelChoice?
    let role: String??
    let mcpServerIds: [String]?
    let pendingAgentConfigId: String?

    enum Keys: CodingKey { case agentRoleId, mcpServerIds, pendingAgentConfigId }

    init(from decoder: Decoder) throws {
      choice = try? ModelChoice(from: decoder)
      let fields = try decoder.container(keyedBy: Keys.self)
      // Omitted Role is unknown, explicit null means None.
      if let id = try? fields.decode(String.self, forKey: .agentRoleId), !id.isEmpty {
        role = .some(id)
      } else {
        role = (try? fields.decodeNil(forKey: .agentRoleId)) == true ? .some(nil) : nil
      }
      mcpServerIds = try? fields.decode([String].self, forKey: .mcpServerIds)
      pendingAgentConfigId = try? fields.decode(String.self, forKey: .pendingAgentConfigId)
    }
  }

  /// Web's mobile run-config sheet from the composer chip, the same sheet as a new chat.
  func presentRunConfig() {
    guard presentedViewController == nil, runConfigSheet?.isActive != true else { return }
    let rows = composerModel.runConfig
    guard !rows.isEmpty else { return }
    chat.endEditing(true)
    let state = CreatePanelState()
    state.runConfig = rows
    state.onPick = { [weak self, weak state] row, option in
      guard let self else { return }
      self.composerModel.pick(row, option)
      state?.runConfig = self.composerModel.runConfig
    }
    let sheet = CreateRunConfigSheetController(state: state)
    sheet.view.accessibilityIdentifier = "session-run-config"
    runConfigSheet = sheet
    present(sheet, animated: UIView.areAnimationsEnabled)
  }
}
