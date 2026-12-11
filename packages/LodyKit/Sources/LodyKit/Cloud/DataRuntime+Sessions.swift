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
      token = await MainActor.run {
        Task { @MainActor in
          await E2EESessionStore.shared.resolveAttachmentToken(for: workspace)
        }
      }.value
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
        await MainActor.run {
          Task { @MainActor in
            await E2EESessionStore.shared.resolveAttachmentToken(for: workspace, forceRefresh: true)
          }
        }.value
      }
    )
  }

  static func downloadEncryptedImage(
    workspace: String,
    session: String,
    image: ChatImage,
    pins: WorkspaceModePins = .shared
  ) async throws -> UIImage {
    let token = await MainActor.run {
      Task { @MainActor in
        await E2EESessionStore.shared.resolveAttachmentToken(for: workspace)
      }
    }.value
    return try await downloadEncryptedImage(
      workspace: workspace,
      session: image.storageSessionId ?? session,
      manifest: image.encryption,
      attachmentToken: token,
      pins: pins,
      refreshToken: {
        await MainActor.run {
          Task { @MainActor in
            await E2EESessionStore.shared.resolveAttachmentToken(for: workspace, forceRefresh: true)
          }
        }.value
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
  func createSession(_ payload: String, sink: ReplySink) {
    guard let workspace else {
      sink.resolve(#"{"state":"rejected","reason":"metadata_not_ready"}"#); return
    }
    let user = userId, generation = self.generation
    Task { @MainActor in
      let entitlement = await billing.entitlement(workspace: workspace, user: user)
      guard self.generation == generation, self.workspace == workspace, self.userId == user else {
        sink.resolve(#"{"state":"rejected","reason":"connection_switched"}"#); return
      }
      guard Self.scope(payload)?["workspaceId"] as? String == workspace else {
        sink.resolve(#"{"state":"rejected","reason":"connection_switched"}"#); return
      }
      guard self.health.ready, self.contractReady, self.channel != nil else {
        sink.resolve(#"{"state":"rejected","reason":"metadata_not_ready"}"#); return
      }
      self.callJSON(RuntimeContract.Calls.CreateSession.self, payload: payload,
        inject: ["billingEntitlement": entitlement ?? NSNull(), "preferRoost": LodyPreferences.roostHistoryEnabled], sink: sink)
    }
  }
  func controlTurn(_ payload: String, sink: ReplySink) {
    guard inOpenSession(payload, sink: sink) else { return }
    callJSON(RuntimeContract.Calls.ControlTurn.self, payload: payload, sink: sink)
  }
  private func e2eeAttachmentToken(for workspaceId: String, forceRefresh: Bool = false) async throws -> String {
    guard E2EESessionStore.shared.isUnlocked(workspaceId) else {
      throw SessionAttachments.E2EEAttachmentError("e2ee_attachment_unavailable")
    }
    if !forceRefresh,
       let cached = cachedE2EEAttachmentToken,
       cached.workspaceId == workspaceId,
       !cached.token.isEmpty,
       cached.expiresAt > Date() {
      return cached.token
    }
    if let resolved = await E2EESessionStore.shared.resolveAttachmentToken(for: workspaceId, forceRefresh: forceRefresh),
       !resolved.isEmpty {
      return resolved
    }
    throw SessionAttachments.E2EEAttachmentError("e2ee_attachment_unavailable")
  }

  func manageMessageQueue(_ payload: String, sink: ReplySink) {
    guard inOpenSession(payload, sink: sink) else { return }
    guard let data = payload.data(using: .utf8), data.count <= 128 * 1024,
          var args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      fail(sink, "invalid_params", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      return
    }
    let action = args["action"] as? String ?? ""
    if action == "save",
       let attachments = args.removeValue(forKey: "attachments") as? [[String: Any]],
       !attachments.isEmpty {
      guard health.ready, let workspace, let target = args["sessionId"] as? String, !target.isEmpty else {
        fail(sink, "not_ready", String(localized: "native.runtime.sessionNotReady", bundle: .lody))
        return
      }
      let mode = WorkspaceModePins.shared.mode(workspace)
      if mode == .unknown {
        let result = (try? JSONSerialization.data(withJSONObject: ["state": "rejected", "reason": WorkspaceContentError.blocked.localizedDescription])) ?? Data()
        sink.resolve(String(decoding: result, as: UTF8.self))
        return
      }
      let generation = self.generation
      Task.detached { [weak self] in
        do {
          let blocks: [[String: Any]]
          if mode == .e2ee {
            guard let e2eeToken = try await self?.e2eeAttachmentToken(for: workspace) else {
              throw SessionAttachments.E2EEAttachmentError("e2ee_attachment_unavailable")
            }
            blocks = try await SessionAttachments.uploadEncryptedBatch(
              attachments,
              workspace: workspace,
              session: target,
              attachmentToken: e2eeToken,
              refreshToken: {
                await MainActor.run {
                  Task { @MainActor in
                    await E2EESessionStore.shared.resolveAttachmentToken(for: workspace, forceRefresh: true)
                  }
                }.value
              }
            ) { _, _, _ in }
          } else {
            blocks = try await SessionAttachments.upload(attachments, workspace: workspace, session: target) { _, _, _ in }
          }
          try Task.checkCancellation()
          args["attachmentBlocks"] = blocks
          let prepared = String(data: try JSONSerialization.data(withJSONObject: args), encoding: .utf8)!
          await MainActor.run { [weak self] in
            guard let self, self.generation == generation, !Task.isCancelled else {
              sink.resolve(#"{"state":"rejected","reason":"connection_switched"}"#)
              return
            }
            self.dispatchManageMessageQueue(prepared, sink: sink)
          }
        } catch {
          let result = (try? JSONSerialization.data(withJSONObject: ["state": "rejected", "reason": error.localizedDescription])) ?? Data()
          await MainActor.run {
            sink.resolve(String(decoding: result, as: UTF8.self))
          }
        }
      }
      return
    }
    dispatchManageMessageQueue(payload, sink: sink)
  }
  private func dispatchManageMessageQueue(_ payload: String, sink: ReplySink) {
    let args = payload.data(using: .utf8).flatMap { data in
      data.count <= 128 * 1024 ? (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] : nil
    }
    guard let args else {
      fail(sink, "invalid_params", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      return
    }
    var inject: [String: Any] = [:]
    let action = args["action"] as? String ?? ""
    if action == "save" || action == "send" {
      inject["userId"] = userId
    }
    if action == "save" {
      for key in ["modelId", "reasoningEffort", "agentRoleId"] {
        if let value = args[key] { inject[key] = ["value": value] }
      }
    }
    callJSON(RuntimeContract.Calls.ManageMessageQueue.self, payload: payload, inject: inject, sink: sink)
  }
  func prepareSessionEdit(_ payload: String, sink: ReplySink) {
    let generation = self.generation
    guard let workspace, let session = sessionId else { fail(sink, "not_ready", "Session unavailable"); return }
    Task { @MainActor in
      do {
        let result: String = try await withCheckedThrowingContinuation {
          self.dispatchTurn(payload, sink: .continuation($0), billing: nil, edit: true)
        }
        guard var draft = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any],
              draft["state"] as? String == "ready" else { sink.resolve(result); return }
        var attachments: [[String: Any]] = []
        let originals = draft["attachments"] as? [[String: Any]] ?? []
        guard originals.count <= 16 else { throw SessionAttachments.error(String(localized: "native.attachment.error.limit", bundle: .lody)) }
        let downloads = AttachmentDownloadBatch()
        // ponytail: download at most 16 originals for the shared local-file composer; use lazy remote previews if large attachments make editing slow.
        for block in originals {
          let image = block["type"] as? String == "image"
          guard let id = block[image ? "imageId" : "fileId"] as? String,
                let editID = block["editId"] as? String else { throw SessionAttachments.error("Invalid attachment") }
          let name = block["fileName"] as? String ?? (image ? "image.jpg" : "file")
          let directory = downloads.makeDirectory()
          let storageSession = block["storageSessionId"] as? String ?? session
          let url: URL
          switch WorkspaceModePins.shared.mode(workspace) {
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
                await MainActor.run {
                  Task { @MainActor in
                    await E2EESessionStore.shared.resolveAttachmentToken(for: workspace, forceRefresh: true)
                  }
                }.value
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
          attachments.append(["id": editID, "name": name, "uri": url.absoluteString, "kind": image ? "image" : "file"])
        }
        guard self.generation == generation, self.sessionId == session else { throw CancellationError() }
        draft["attachments"] = attachments
        let encoded = String(data: try JSONSerialization.data(withJSONObject: draft), encoding: .utf8)!
        downloads.handOff()
        sink.resolve(encoded)
      } catch { fail(sink, "edit_prepare_failed", error.localizedDescription) }
    }
  }
  func sendTurn(_ payload: String, sink: ReplySink, edit: Bool = false) {
    guard let workspace else { dispatchTurn(payload, sink: sink, billing: nil, edit: edit); return }
    let user = userId, generation = self.generation
    Task { @MainActor in
      let entitlement = await billing.entitlement(workspace: workspace, user: user)
      guard self.workspace == workspace, self.userId == user else {
        sink.resolve(notSentJSON("native.runtime.connectionSwitched")); return
      }
      guard self.generation == generation else {
        sink.resolve(notSentReasonJSON("session_not_ready")); return
      }
      let hasAttachments = payload.data(using: .utf8)
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        .flatMap { $0["attachments"] as? [[String: Any]] }
        .map { !$0.isEmpty } ?? false
      if hasAttachments, let quota = await turnQuota(payload, billing: entitlement) {
        sink.resolve(quota); return
      }
      sendTurnWithBilling(payload, sink: sink, billing: entitlement, edit: edit)
    }
  }
  private func turnQuota(_ payload: String, billing: [String: Any]?) async -> String? {
    guard health.ready, contractReady, let channel, workspace != nil, payload.utf8.count <= 128 * 1024,
          let target = Self.scope(payload)?["sessionId"] as? String, !target.isEmpty else {
      return notSentReasonJSON("session_not_ready")
    }
    let entitlement = billing.flatMap { try? RuntimeJSON.decode(RuntimeContract.BillingEntitlement.self, from: $0) }
    let params = RuntimeContract.CheckTurnQuotaParams(sessionId: target, billingEntitlement: entitlement)
    guard case .notSent(let value)? = try? await channel.call(RuntimeContract.Calls.CheckTurnQuota.self, params),
          let data = try? JSONEncoder().encode(RuntimeContract.CheckTurnQuotaResult.notSent(value)) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }
  private func sendTurnWithBilling(_ payload: String, sink: ReplySink, billing: [String: Any]?, edit: Bool) {
    guard let data = payload.data(using: .utf8), data.count <= 128 * 1024,
          var args = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let attachments = args.removeValue(forKey: "attachments") as? [[String: Any]], !attachments.isEmpty else {
      dispatchTurn(payload, sink: sink, billing: billing, edit: edit); return
    }
    guard health.ready, let workspace,
          let target = args["sessionId"] as? String, !target.isEmpty,
          attachmentTasks[target] == nil else {
      sink.resolve(notSentReasonJSON("session_not_ready")); return
    }
    let mode = WorkspaceModePins.shared.mode(workspace)
    if mode == .unknown {
      let result = (try? JSONSerialization.data(withJSONObject: ["state": "not_sent", "reason": WorkspaceContentError.blocked.localizedDescription])) ?? Data()
      sink.resolve(String(decoding: result, as: UTF8.self))
      return
    }
    if !backgrounded {
      args["backgroundTaskId"] = SessionBackgroundTasks.shared.begin(owner: owner)
    }
    let backgroundTaskId = args["backgroundTaskId"] as? String
    let user = self.userId
    let generation = self.generation
    let sendID = args["id"] as? String ?? ""
    let attempt = UUID()
    let billingTier = billing?["effectivePlanTier"] as? String
    let checkoutPending = billing?["checkoutPending"] as? Bool
    attachmentAttempts[target] = attempt
    attachmentTasks[target] = Task.detached { [weak self] in
      do {
        let onProgress: SessionAttachments.ProgressHandler = { [weak self] attachmentID, phase, percent in
          DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == generation, self.workspace == workspace,
              self.attachmentAttempts[target] == attempt, self.attachmentTasks[target] != nil else { return }
            var event: [String: Any] = ["sessionId": target, "sendId": sendID,
              "attachmentId": attachmentID, "phase": phase]
            if let percent { event["percent"] = percent }
            NotificationCenter.default.post(name: .lodyAttachmentUploadProgress, object: nil, userInfo: event)
          }
        }
        if mode == .e2ee {
          guard let e2eeToken = try await self?.e2eeAttachmentToken(for: workspace) else {
            throw SessionAttachments.E2EEAttachmentError("e2ee_attachment_unavailable")
          }
          args["attachmentBlocks"] = try await SessionAttachments.uploadEncryptedBatch(
            attachments,
            workspace: workspace,
            session: target,
            attachmentToken: e2eeToken,
            refreshToken: {
              await MainActor.run {
                Task { @MainActor in
                  await E2EESessionStore.shared.resolveAttachmentToken(for: workspace, forceRefresh: true)
                }
              }.value
            },
            onProgress: onProgress
          )
        } else {
          args["attachmentBlocks"] = try await SessionAttachments.upload(
            attachments,
            workspace: workspace,
            session: target,
            onProgress: onProgress
          )
        }
        try Task.checkCancellation()
        let prepared = String(data: try JSONSerialization.data(withJSONObject: args), encoding: .utf8)!
        await MainActor.run { [weak self] in
          guard let self, !Task.isCancelled, self.workspace == workspace, self.userId == user else {
            if let backgroundTaskId { SessionBackgroundTasks.shared.finish(backgroundTaskId, success: false) }
            sink.resolve(notSentJSON("native.runtime.connectionSwitched")); return
          }
          guard self.generation == generation else {
            if let backgroundTaskId { SessionBackgroundTasks.shared.finish(backgroundTaskId, success: false) }
            sink.resolve(notSentReasonJSON("session_not_ready")); return
          }
          self.attachmentTasks[target] = nil
          self.attachmentAttempts[target] = nil
          var projection: [String: Any]?
          if let billingTier, let checkoutPending {
            projection = ["effectivePlanTier": billingTier, "checkoutPending": checkoutPending]
          }
          self.dispatchTurn(prepared, sink: sink, billing: projection, edit: edit)
        }
      } catch {
        let result = (try? JSONSerialization.data(withJSONObject: ["state": "not_sent", "reason": error.localizedDescription])) ?? Data()
        await MainActor.run { [weak self] in
          if let self, self.generation == generation, !Task.isCancelled {
            self.attachmentTasks[target] = nil
            self.attachmentAttempts[target] = nil
          }
          if let backgroundTaskId { SessionBackgroundTasks.shared.finish(backgroundTaskId, success: false) }
          sink.resolve(String(data: result, encoding: .utf8)!)
        }
      }
    }
  }
  func dispatchTurn(_ payload: String, sink: ReplySink, billing: [String: Any]?, edit: Bool) {
    let args = payload.data(using: .utf8).flatMap { data in
      data.count <= 128 * 1024 ? (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] : nil
    }
    let target = args?["sessionId"] as? String
    var task = args?["backgroundTaskId"] as? String
    let allowed = edit ? target == sessionId : workspace != nil && target?.isEmpty == false
    guard health.ready, contractReady, channel != nil, let args, allowed else {
      if let task { SessionBackgroundTasks.shared.finish(task, success: false) }
      if edit { fail(sink, "not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody)) }
      else { sink.resolve(notSentReasonJSON("session_not_ready")) }
      return
    }
    var inject: [String: Any] = ["billingEntitlement": billing ?? NSNull()]
    if edit { inject["userId"] = userId }
    if task == nil, !edit || args["action"] as? String == "send", !backgrounded {
      task = SessionBackgroundTasks.shared.begin(owner: owner)
      if let task { inject["backgroundTaskId"] = task }
    }
    if edit {
      turnCall(RuntimeContract.Calls.EditSession.self, payload, inject: inject, sink: sink, task: task)
      return
    }
    // Clearable on the wire: null clears (an explicit None Role, the agent's default model).
    for key in ["modelId", "reasoningEffort", "agentRoleId"] {
      if let value = args[key] { inject[key] = ["value": value] }
    }
    let text = args["text"] as? String ?? ""
    // Catalog/shortcut expansion precedes the durable send and has its own bounded read.
    let expands = text.contains("$") || text.contains("@session:") || text.contains("@role:") || text.contains("/shortcut:")
    sendTurnCall(payload, inject: inject, sink: sink, task: task, timeout: expands ? 120 : nil)
  }
  private func allowsTurnSend(workspace: String) -> Bool {
    switch WorkspaceModePins.shared.mode(workspace) {
    case .plaintext:
      return true
    case .e2ee:
      return E2EESessionStore.shared.isUnlocked(workspace)
    case .unknown:
      return false
    }
  }
  private func sendTurnCall(_ payload: String, inject: [String: Any], sink: ReplySink, task: String?, timeout: Double?) {
    let release: @MainActor (Bool) -> Void = { success in
      if let task { SessionBackgroundTasks.shared.finish(task, success: success) }
    }
    guard let workspace, allowsTurnSend(workspace: workspace),
          health.ready, contractReady, channel != nil,
          let data = payload.data(using: .utf8), data.count <= 128 * 1024,
          var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      release(false)
      sink.resolve(notSentReasonJSON("session_not_ready"))
      return
    }
    object.merge(inject) { _, injected in injected }
    let params: RuntimeContract.Calls.SendTurn.Params
    do {
      params = try RuntimeJSON.decode(RuntimeContract.Calls.SendTurn.Params.self, from: object)
    } catch {
      release(false)
      sink.resolve(notSentReasonJSON("invalid_params"))
      return
    }
    Task { @MainActor in
      guard let workspace = self.workspace, self.allowsTurnSend(workspace: workspace),
            self.health.ready, self.contractReady, let channel = self.channel else {
        release(false)
        sink.resolve(notSentReasonJSON("session_not_ready"))
        return
      }
      do {
        let result = try await channel.call(RuntimeContract.Calls.SendTurn.self, params, timeout: timeout)
        let encoded = try? JSONEncoder().encode(result)
        let reply = encoded.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        if reply?["state"] as? String != "accepted" && reply?["awaitingGuide"] as? Bool != true {
          release(reply?["state"] as? String == "queued")
        }
        sink.resolve(encoded.map { String(decoding: $0, as: UTF8.self) })
      } catch let failure as RuntimeFailure {
        release(false)
        switch failure.code {
        case "timeout": sink.reject(Self.failure("send_timeout", String(localized: "native.runtime.sendTimeout", bundle: .lody)))
        case "runtime_replaced": sink.reject(Self.failure("runtime_replaced", String(localized: "native.runtime.replaced", bundle: .lody)))
        default: sink.reject(Self.failure("command_failed", failure.detail ?? failure.code))
        }
      } catch {
        release(false)
        sink.reject(Self.failure("command_failed", error.localizedDescription))
      }
    }
  }
  private func turnCall<C: RuntimeCall>(_ call: C.Type, _ payload: String, inject: [String: Any], sink: ReplySink,
    task: String?, timeout: Double? = nil) where C.Params: Decodable, C.Result: Encodable {
    let release: @MainActor (Bool) -> Void = { success in
      if let task { SessionBackgroundTasks.shared.finish(task, success: success) }
    }
    guard let params = decodeParams(C.self, payload: payload, inject: inject, sink: sink) else { release(false); return }
    self.call(C.self, params, sink: sink, timeout: timeout, failed: { release(false) }) { result in
      let data = try? JSONEncoder().encode(result)
      let reply = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
      if reply?["state"] as? String != "accepted" && reply?["awaitingGuide"] as? Bool != true {
        release(reply?["state"] as? String == "queued")
      }
      return data.map { String(decoding: $0, as: UTF8.self) }
    }
  }
}

private func notSentJSON(_ key: String) -> String {
  notSentReasonJSON(String(localized: String.LocalizationValue(key), bundle: .lody))
}

private func notSentReasonJSON(_ reason: String) -> String {
  let payload: [String: Any] = ["state": "not_sent", "reason": reason]
  guard let data = try? JSONSerialization.data(withJSONObject: payload),
        let json = String(data: data, encoding: .utf8) else { return #"{"state":"not_sent"}"# }
  return json
}
