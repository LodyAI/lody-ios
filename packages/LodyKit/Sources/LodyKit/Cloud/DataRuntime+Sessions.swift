import LodyCore
import Foundation
import UIKit

extension SessionAttachments {
  static func downloadForWorkspace(
    workspace: String,
    session: String,
    file: ChatMessageAttachment,
    directory: URL,
    pins: WorkspaceModePins = .shared
  ) async throws -> URL {
    let storageSession = file.storageSessionId ?? session
    let token: String?
    if pins.mode(workspace) == .e2ee {
      token = await E2EESessionStore.shared.resolveAttachmentToken(for: workspace)
    } else {
      token = nil
    }
    return try await downloadForWorkspace(
      workspace: workspace,
      session: storageSession,
      fileId: file.id,
      fileName: file.fileName,
      sizeBytes: file.sizeBytes,
      directory: directory,
      image: file.image != nil,
      encryption: file.encryption ?? file.image?.encryption,
      attachmentToken: token,
      pins: pins,
      refreshToken: {
        await E2EESessionStore.shared.resolveAttachmentToken(for: workspace, forceRefresh: true)
      }
    )
  }

  static func downloadEncryptedImage(
    workspace: String,
    session: String,
    image: ChatImage,
    pins: WorkspaceModePins = .shared
  ) async throws -> UIImage {
    let token = await E2EESessionStore.shared.resolveAttachmentToken(for: workspace)
    return try await downloadEncryptedImage(
      workspace: workspace,
      session: image.storageSessionId ?? session,
      manifest: image.encryption,
      attachmentToken: token,
      pins: pins,
      refreshToken: {
        await E2EESessionStore.shared.resolveAttachmentToken(for: workspace, forceRefresh: true)
      }
    )
  }
}

extension DataRuntime {
  /// The current workspace's plan for a typed call that the free-plan quota gates (a Tab);
  /// nil when unavailable, which fails open like the other writes.
  func billingEntitlement() async -> RuntimeContract.BillingEntitlement? {
    guard let workspace else { return nil }
    guard let value = await billing.entitlement(workspace: workspace, user: userId),
          let tier = (value["effectivePlanTier"] as? String).flatMap(RuntimeContract.BillingEntitlementEffectivePlanTier.init(rawValue:)),
          let pending = value["checkoutPending"] as? Bool else { return nil }
    return .init(effectivePlanTier: tier, checkoutPending: pending)
  }
  func releaseReserve(_ id: String) {
    let next = (externalReserveCounts[id] ?? 0) - 1
    if next > 0 {
      externalReserveCounts[id] = next
      return
    }
    externalReserveCounts.removeValue(forKey: id)
    guard !previewReserved.contains(id) else { return }
    reservedSessions.removeAll { $0 == id }
    dispatch(RuntimeContract.Calls.ReleaseReserve.self, .init(sessionId: id))
  }
  var sessionCallsReady: Bool {
    health.ready && contractReady && activeBackend.callsReady
  }
  func creationOptions(_ params: RuntimeContract.CreationOptionsParams) async throws -> RuntimeContract.Calls.CreationOptions.Result {
    guard workspace == params.workspaceId, activeBackend.callsReady else { throw Self.notReady }
    return try await perform(RuntimeContract.Calls.CreationOptions.self, params)
  }

  func createSession(_ payload: String) async throws -> RuntimeContract.CreateSessionResult {
    guard let workspace else { return .rejected(.init(reason: .metadataNotReady)) }
    let user = userId, scope = generation
    let entitlement = await billing.entitlement(workspace: workspace, user: user)
    var args = try request(payload)
    guard generation == scope, self.workspace == workspace, userId == user,
          args["workspaceId"] as? String == workspace else { return .rejected(.init(reason: .connectionSwitched)) }
    guard sessionCallsReady else { return .rejected(.init(reason: .metadataNotReady)) }
    args["billingEntitlement"] = entitlement ?? NSNull()
    chatMachines(in: workspace).wakeForSend(args["machineId"] as? String)
    args["preferRoost"] = LodyPreferences.roostHistoryEnabled
    typealias Call = RuntimeContract.Calls.CreateSession
    return try await perform(Call.self, decodeParams(Call.self, args))
  }

  func controlTurn(_ payload: String) async throws -> RuntimeContract.ControlTurnResult {
    guard activeBackend.callsReady else { throw Self.notReady }
    typealias Call = RuntimeContract.Calls.ControlTurn
    let params = try decodeParams(Call.self, request(payload, openSession: true))
    let confirm = params.action == .steer && params.interrupt != true ? rustQueueConfirmation(
      sessionId: params.sessionId, cid: params.queueSourceCid, revision: params.queueSourceRevision,
      sourceId: params.messageId, target: params.turnId
    ) : nil
    let result = try await perform(Call.self, params)
    if case .applied = result { confirm?() }
    return result
  }

  private static func wrapClearableFields(_ args: inout [String: Any]) {
    // Omission inherits the current value. Explicit null clears it.
    for key in ["modelId", "reasoningEffort", "agentRoleId"] {
      if let value = args[key] { args[key] = ["value": value] }
    }
  }

  func manageMessageQueue(_ payload: String, uploaded: OutboxUpload = { _ in }) async throws -> RuntimeContract.ManageMessageQueueResult {
    typealias Call = RuntimeContract.Calls.ManageMessageQueue
    var args = try request(payload, openSession: true)
    let action = args["action"] as? String
    if action == "save" || action == "send" { args["userId"] = userId }
    if action == "save" { Self.wrapClearableFields(&args) }
    var params = try decodeParams(Call.self, args)
    if case .save(var save) = params, Self.hasAttachments(args) {
      guard health.ready, let workspace, !save.sessionId.isEmpty else { throw Self.notReady }
      let scope = generation, user = userId
      do {
        save.attachmentBlocks = try await upload(payload, workspace: workspace, target: save.sessionId).value
      } catch {
        return .init(state: .rejected, reason: error.localizedDescription)
      }
      guard scope == generation, self.workspace == workspace, userId == user, sessionId == save.sessionId else {
        return .init(state: .rejected, reason: "connection_switched")
      }
      if let blocks = save.attachmentBlocks { try await uploaded(blocks) }
      guard scope == generation, self.workspace == workspace, userId == user, sessionId == save.sessionId else {
        return .init(state: .rejected, reason: "connection_switched")
      }
      params = .save(save)
    }
    guard activeBackend.callsReady else { throw Self.notReady }
    guard case .send(let send) = params, send.itemId == send.queueSourceCid else {
      return try await perform(Call.self, params)
    }
    let confirm = rustQueueConfirmation(
      sessionId: send.sessionId, cid: send.itemId, revision: send.queueSourceRevision
    )
    let result = try await perform(Call.self, params)
    if result.state == .ok { confirm?() }
    return result
  }

  func readEdit(_ payload: String) async throws -> RuntimeContract.EditSessionResult {
    guard sessionCallsReady else { throw Self.notReady }
    var args = try request(payload, openSession: true)
    args["userId"] = userId
    args["billingEntitlement"] = NSNull()
    typealias Call = RuntimeContract.Calls.EditSession
    let params = try decodeParams(Call.self, args)
    guard case .read = params else { throw RuntimeJSON.Invalid() }
    return try await perform(Call.self, params)
  }

  func prepareSessionEdit(_ payload: String) async throws -> EditMessageDraft {
    guard let workspace, let session = sessionId else { throw Self.notReady }
    let generation = self.generation
    do {
      guard case .ready(let draft) = try await readEdit(payload), self.generation == generation,
            self.sessionId == session else { throw CocoaError(.coderReadCorrupt) }
      var attachments: [EditMessageDraft.Attachment] = []
      guard draft.attachments.count <= 16 else { throw SessionAttachments.error(String(localized: "native.attachment.error.limit", bundle: .lody)) }
      let downloads = AttachmentDownloadBatch()
      // ponytail: download at most 16 originals for the shared local-file composer; use lazy remote previews if large attachments make editing slow.
      for original in draft.attachments {
        let block = try RuntimeJSON.object(original)
        let image = block["type"] as? String == "image"
        guard let id = block[image ? "imageId" : "fileId"] as? String,
              let editID = block["editId"] as? String else { throw SessionAttachments.error("Invalid attachment") }
        let name = block["fileName"] as? String ?? (image ? "image.jpg" : "file")
        let directory = downloads.makeDirectory()
        let storageSession = block["storageSessionId"] as? String ?? session
        let url: URL
        switch modePins.mode(workspace) {
        case .plaintext:
          url = try await SessionAttachments.download(
            workspace: workspace,
            session: storageSession,
            fileId: id,
            fileName: name,
            sizeBytes: block["sizeBytes"] as? Int,
            directory: directory,
            image: image
          )
        case .e2ee:
          let token = try await self.e2eeAttachmentToken(for: workspace)
          let manifest = try SessionAttachments.decodeEncryptedManifest(from: block)
          let downloaded = try await SessionAttachments.downloadEncrypted(
            workspaceId: workspace,
            sessionId: storageSession,
            manifest: manifest,
            attachmentToken: token,
            directory: directory,
            refreshToken: {
              await E2EESessionStore.shared.resolveAttachmentToken(for: workspace, forceRefresh: true)
            }
          )
          guard let localUri = downloaded.localUri, let fileURL = URL(string: localUri) else {
            throw SessionAttachments.E2EEAttachmentError("e2ee_attachment_download_failed")
          }
          url = fileURL
        case .unknown:
          throw WorkspaceContentError.blocked
        }
        guard self.generation == generation, self.sessionId == session else { throw CancellationError() }
        attachments.append(.init(id: editID, name: name, uri: url.absoluteString, kind: image ? "image" : "file"))
      }
      guard self.generation == generation, self.sessionId == session else { throw CancellationError() }
      downloads.handOff()
      return EditMessageDraft(state: "ready", text: draft.text,
        quotes: draft.quotes?.map { .init(id: $0.id, text: $0.text, comment: $0.comment ?? "") },
        attachments: attachments)
    } catch { throw Self.failure("edit_prepare_failed", error.localizedDescription) }
  }

  typealias AttachmentBlocks = [[String: RuntimeContract.JSONValue]]

  private static func hasAttachments(_ args: [String: Any]) -> Bool {
    (args["attachments"] as? [[String: Any]])?.isEmpty == false
  }

  private func e2eeAttachmentToken(for id: String) async throws -> String {
    guard id == workspace, let token = await E2EESessionStore.shared.resolveAttachmentToken(for: id) else {
      throw SessionAttachments.E2EEAttachmentError("e2ee_attachment_unavailable")
    }
    return token
  }

  /// A conflict draft stores durable remote references before newly picked
  /// files. Never reinterpret a missing reference as an empty local upload.
  nonisolated static func splitQueueAttachments(_ attachments: [[String: Any]], encrypted: Bool) throws
    -> (retained: [[String: Any]], local: [[String: Any]]) {
    var retained: [[String: Any]] = [], local: [[String: Any]] = []
    for item in attachments {
      guard let raw = item["queued"] else { local.append(item); continue }
      let value = try RuntimeJSON.decode(QueuedMessageAttachment.self, from: raw)
      guard local.isEmpty, value.type == "image" || value.type == "file",
            (value.type == "image" ? value.imageId : value.fileId)?.isEmpty == false,
            (value.encryption != nil) == encrypted, value.mimeType?.isEmpty == false,
            let size = value.sizeBytes, size >= 0,
            value.transport == "r2" || (value.type == "image" && value.transport == nil),
            value.type == "image" ? size > 0 : (value.fileName?.isEmpty == false &&
              value.sha256?.isEmpty == false && value.textPreview != nil && value.uploadedAt != nil),
            var block = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any] else {
        throw OutboxError.missingAttachment
      }
      block.removeValue(forKey: "editId")
      retained.append(block)
    }
    return (retained, local)
  }

  private func upload(_ payload: String, workspace: String, target: String,
                      progress: @escaping SessionAttachments.ProgressHandler = { _, _, _ in }) -> Task<AttachmentBlocks, Error> {
    let pins = modePins, scope = generation, user = userId
    return Task.detached { [weak self] in
      guard let items = Self.scope(payload)?["attachments"] as? [[String: Any]] else { throw RuntimeJSON.Invalid() }
      let mode = pins.mode(workspace)
      let (retained, attachments) = try Self.splitQueueAttachments(items, encrypted: mode == .e2ee)
      if !retained.isEmpty && attachments.isEmpty {
        guard mode != .unknown else { throw WorkspaceContentError.blocked }
        return try RuntimeJSON.decode(AttachmentBlocks.self, from: retained)
      }
      let blocks: [[String: Any]]
      switch mode {
      case .unknown: throw WorkspaceContentError.blocked
      case .plaintext:
        blocks = try await SessionAttachments.upload(attachments, workspace: workspace, session: target, pins: pins, onProgress: progress)
      case .e2ee:
        guard let self, let token = await self.uploadToken(workspace, scope, user) else {
          throw SessionAttachments.E2EEAttachmentError("e2ee_attachment_unavailable")
        }
        blocks = try await SessionAttachments.uploadEncryptedBatch(attachments, workspace: workspace, session: target,
          attachmentToken: token, pins: pins, refreshToken: {
            await self.uploadToken(workspace, scope, user, force: true)
          }, onProgress: progress)
      }
      try Task.checkCancellation()
      return try RuntimeJSON.decode(AttachmentBlocks.self, from: retained + blocks)
    }
  }

  private func uploadToken(_ id: String, _ scope: Int, _ user: String, force: Bool = false) async -> String? {
    guard generation == scope, userId == user, workspace == id else { return nil }
    let token = await E2EESessionStore.shared.resolveAttachmentToken(for: id, forceRefresh: force)
    guard generation == scope, userId == user, workspace == id, !Task.isCancelled else { return nil }
    return token
  }

  func sendTurn(_ payload: String, uploaded: OutboxUpload) async throws -> RuntimeContract.SendTurnResult {
    try await withTurn(payload, edit: false, uploaded: uploaded, refused: { .notSent(.init(reason: $0)) }) { args, blocks, finish in
      typealias Call = RuntimeContract.Calls.SendTurn
      guard var params = try? decodeParams(Call.self, args) else { return .notSent(.init(reason: "invalid_params")) }
      if let blocks { params.attachmentBlocks = blocks }
      let expands = ["$", "@session:", "@role:", "/shortcut:"].contains { params.text.contains($0) }
      let result = try await perform(Call.self, params, timeout: expands ? 120 : nil)
      switch result {
      case .prepared: finish = true
      case .accepted: finish = nil
      case .uploaded(let value) where value.awaitingGuide == true: finish = nil
      case .queued: finish = true
      default: break
      }
      return result
    }
  }

  func sendEdit(_ payload: String) async throws -> RuntimeContract.EditSessionResult {
    try await withTurn(payload, edit: true, refused: { .notSent(.init(reason: $0)) }) { args, blocks, finish in
      typealias Call = RuntimeContract.Calls.EditSession
      guard case .send(var send) = try decodeParams(Call.self, args) else { throw RuntimeJSON.Invalid() }
      if let blocks { send.attachmentBlocks = blocks }
      let result = try await perform(Call.self, .send(send))
      if case .accepted = result { finish = nil }
      return result
    }
  }

  /// Only failures before dispatch are definitely unwritten. Let transport
  /// errors escape so Outbox reconciles ambiguous writes without replaying.
  private func withTurn<Result>(
    _ payload: String, edit: Bool, uploaded: OutboxUpload = { _ in }, refused: (String) -> Result,
    dispatch: @MainActor ([String: Any], AttachmentBlocks?, inout Bool?) async throws -> Result
  ) async throws -> Result {
    guard let workspace, var args = try? request(payload),
          let target = args["sessionId"] as? String, !target.isEmpty else {
      if edit { throw Self.notReady }
      return refused("session_not_ready")
    }
    let user = userId, scope = generation
    let entitlement = await billingEntitlement()
    guard self.workspace == workspace, userId == user else {
      return refused(String(localized: "native.runtime.connectionSwitched", bundle: .lody))
    }
    func current() -> Bool {
      generation == scope && self.workspace == workspace && userId == user && sessionCallsReady
        && (!edit || target == sessionId)
        && E2EESessionStore.shared.allowsWorkspaceContent(workspace, mode: modePins.mode(workspace))
    }
    guard current() else {
      if edit && sessionId != target { throw Self.notReady }
      return refused("session_not_ready")
    }

    let uploading = Self.hasAttachments(args)
    if uploading {
      let params = RuntimeContract.CheckTurnQuotaParams(sessionId: target, billingEntitlement: entitlement)
      if case .notSent(let value)? = try? await perform(RuntimeContract.Calls.CheckTurnQuota.self, params) {
        return refused(value.reason.rawValue)
      }
      guard current(), attachmentTasks[target] == nil else { return refused("session_not_ready") }
    }

    let background = backgrounded ? nil : SessionBackgroundTasks.shared.begin(owner: owner)
    var finish: Bool? = false
    defer {
      // Accepted sends transfer ownership to the session progress listener.
      if let background, let finish { SessionBackgroundTasks.shared.finish(background, success: finish) }
    }
    var blocks: AttachmentBlocks?
    if uploading {
      let attempt = UUID()
      let sendID = args["id"] as? String ?? ""
      let task = upload(payload, workspace: workspace, target: target) { [weak self] id, phase, percent in
        DispatchQueue.main.async { [weak self] in
          guard let self, self.generation == scope, self.attachmentAttempts[target] == attempt else { return }
          var event: [String: Any] = ["sessionId": target, "sendId": sendID, "attachmentId": id, "phase": phase]
          event["percent"] = percent
          NotificationCenter.default.post(name: .lodyAttachmentUploadProgress, object: nil, userInfo: event)
        }
      }
      attachmentTasks[target] = task
      attachmentAttempts[target] = attempt
      defer {
        if attachmentAttempts[target] == attempt {
          attachmentTasks[target] = nil
          attachmentAttempts[target] = nil
          DispatchQueue.main.async { [weak self] in
            (self?.activeBackend as? RustRuntimeBackend)?.applyPendingRouteSwitchIfIdle()
          }
        }
      }
      do { blocks = try await task.value }
      catch { return refused(error.localizedDescription) }
      guard current(), attachmentAttempts[target] == attempt else { return refused("session_not_ready") }
      if let blocks { try await uploaded(blocks) }
      guard current(), attachmentAttempts[target] == attempt else { return refused("session_not_ready") }
    }
    args["backgroundTaskId"] = background
    args["billingEntitlement"] = try entitlement.map(RuntimeJSON.object) ?? NSNull()
    if edit { args["userId"] = user } else { Self.wrapClearableFields(&args) }
    chatMachines(in: workspace).wakeForSend(args["machineId"] as? String)
    return try await dispatch(args, blocks, &finish)
  }
}
