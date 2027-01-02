import LodyCore
import UIKit

extension DataRuntime {
  func handle(_ id: String, _ request: RuntimeContract.HostRequest) {
    if workspace == nil {
      // A link is not a workspace grant. Only join custody, claim and key delivery are needed.
      guard invitationIsCurrent?() == true else {
        channel?.fail(id: id, method: request.method, code: "account_changed")
        return
      }
      switch request {
      case .e2eeCustody(.getOrCreateKek), .e2eeCustody(.readSlot), .e2eeCustody(.writeSlot), .e2eeCustody(.deleteSlot):
        break
      case .e2eeCloud(.convex(let call)) where [
        "e2eeMembers:preview", "e2eeMembers:submit", "e2eeMembers:claim", "e2eeWorkspaces:history",
        "e2eeEpochStaging:readGroup", "e2eeMailbox:fetch", "e2eeMailbox:report", "e2eeMailbox:repair",
      ].contains(call.path):
        break
      default:
        channel?.fail(id: id, method: request.method, code: "workspace_required")
        return
      }
    }
    switch request {
    case .grant:
      grantWaiters.append(id)
      if let prefetchedGrant {
        self.prefetchedGrant = nil
        var grant = prefetchedGrant.value
        let elapsed = prefetchedGrant.requestedAt.duration(to: .now).components
        grant.expiresIn -= Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        if grant.expiresIn > 30, let workspace, self.modePins.allowsPlaintextOnlyFeature(workspace) {
          deliverGrant(grant)
          return
        }
      }
      StreamsGrantKeychain.clear()
      fetchGrant(allowCached: false)
    case .githubMentions(let params): githubMentions(id, params)
    case .shareRequest(let params): shareRequest(id, params)
    case .repoStorage(let params): repoStorage(id, params)
    case .e2eeCustody(let params): e2eeCustody(id, params)
    case .e2eeCloud(let params): e2eeCloud(id, params)
    case .e2eePasskey(let params): e2eePasskey(id, params)
    case .e2eeSaveFile(let params): e2eeSaveFile(id, params)
    case .e2eeAttachmentBlob(let params): e2eeAttachmentBlob(id, params)
    }
  }
  private func e2eeCustody(_ id: String, _ params: RuntimeContract.E2eeCustodyParams) {
    typealias Call = RuntimeContract.HostCalls.E2eeCustody
    guard let channel else { return }
    let accountId: String
    switch params {
    case .getOrCreateKek(let p): accountId = p.accountId
    case .readSlot(let p): accountId = p.accountId
    case .writeSlot(let p): accountId = p.accountId
    case .deleteSlot(let p): accountId = p.accountId
    case .clearScope(let p): accountId = p.accountId
    case .syncNotificationKeys(let p): accountId = p.accountId
    }
    guard !userId.isEmpty, accountId == userId else {
      channel.fail(id: id, method: Call.method, code: "account_changed")
      return
    }
    do {
      switch params {
      case .getOrCreateKek(let p):
        let keyBase64 = try E2EEKeychain.shared.getOrCreateKek(accountId: p.accountId)
        channel.reply(Call.self, id: id, .init(ok: true, keyBase64: keyBase64))
      case .readSlot(let p):
        let dataBase64 = try E2EEKeychain.shared.readSlot(accountId: p.accountId, workspaceId: p.workspaceId, slot: p.slot)
        channel.reply(Call.self, id: id, .init(ok: true, dataBase64: dataBase64))
      case .writeSlot(let p):
        try E2EEKeychain.shared.writeSlot(accountId: p.accountId, workspaceId: p.workspaceId, slot: p.slot, dataBase64: p.dataBase64)
        channel.reply(Call.self, id: id, .init(ok: true))
      case .deleteSlot(let p):
        try E2EEKeychain.shared.deleteSlot(accountId: p.accountId, workspaceId: p.workspaceId, slot: p.slot)
        channel.reply(Call.self, id: id, .init(ok: true))
      case .clearScope(let p):
        try E2EEKeychain.shared.clearScope(accountId: p.accountId, workspaceId: p.workspaceId)
        if let workspaceId = p.workspaceId { SealedNotificationKeys.remove(workspaceId: workspaceId) }
        channel.reply(Call.self, id: id, .init(ok: true))
      case .syncNotificationKeys(let p):
        if !p.keys.isEmpty {
          guard workspace == p.workspaceId,
                modePins.mode(p.workspaceId) == .e2ee,
                E2EESessionStore.shared.isUnlocked(p.workspaceId) else {
            channel.fail(id: id, method: Call.method, code: "e2ee_workspace_locked")
            return
          }
        }
        // Subkeys of the newest epochs, derived by the runtime; the extension never sees an epoch key.
        let keys = p.keys.compactMap { item -> (epoch: UInt32, key: Data)? in
          guard let epoch = UInt32(exactly: item.epoch), let key = Data(base64Encoded: item.keyBase64), key.count == 32
          else { return nil }
          return (epoch, key)
        }
        try SealedNotificationKeys.replace(workspaceId: p.workspaceId, genesisHex: p.genesisHash, keys: keys)
        channel.reply(Call.self, id: id, .init(ok: true))
      }
    } catch let error as E2EEKeychain.CustodyError {
      channel.fail(id: id, method: Call.method, code: error.code)
    } catch {
      channel.fail(id: id, method: Call.method, code: "e2ee_custody_error")
    }
  }
  private func e2eeCloud(_ id: String, _ params: RuntimeContract.E2eeCloudParams) {
    typealias Call = RuntimeContract.HostCalls.E2eeCloud
    guard let channel, e2eeCloudTasks[id] == nil else { return }
    guard !userId.isEmpty, e2eeCloudTasks.count < 16 else {
      channel.fail(id: id, method: Call.method, code: "e2ee_cloud_busy", retryable: true)
      return
    }
    let user = userId, scope = generation, activeWorkspace = workspace
    e2eeCloudTasks[id] = Task { [weak self] in
      guard !Task.isCancelled, let self, self.channel === channel, self.generation == scope, self.userId == user else { return }
      guard activeWorkspace != nil || self.invitationIsCurrent?() == true else {
        self.e2eeCloudTasks.removeValue(forKey: id)
        channel.fail(id: id, method: Call.method, code: "account_changed")
        return
      }
      let result = await E2EECloud.execute(params)
      guard !Task.isCancelled, self.channel === channel else { return }
      self.e2eeCloudTasks.removeValue(forKey: id)
      if !result.ok, case .convex(let convex) = params {
        DiagnosticsStore.shared.record("e2ee", "cloud_failed", fields: [
          "e2eePath": convex.path, "e2eeCode": result.errorCode ?? "",
        ])
      }
      guard self.userId == user, activeWorkspace != nil || self.invitationIsCurrent?() == true else {
        channel.fail(id: id, method: Call.method, code: "account_changed")
        return
      }
      if case .convex(let convex) = params, convex.path == "e2eeContent:contentStreamsToken",
         let wsId = activeWorkspace, self.generation == scope, self.workspace == wsId,
         convex.workspaceId == nil || convex.workspaceId == wsId,
         E2EESessionStore.shared.cacheAttachmentGrant(result, for: wsId) != nil,
         case .string(let credential)? = convex.args["credential"], !credential.isEmpty {
        self.cachedE2EEContentTokenCredential = (wsId, user, credential)
      }
      channel.reply(Call.self, id: id, result)
    }
  }
  private func e2eePasskey(_ id: String, _ params: RuntimeContract.E2eePasskeyParams) {
    typealias Call = RuntimeContract.HostCalls.E2eePasskey
    guard let channel else { return }
    let user = userId
    guard !user.isEmpty else {
      channel.fail(id: id, method: Call.method, code: "account_changed")
      return
    }
    Task { @MainActor [weak self] in
      let result = await E2EEPasskey.shared.execute(params)
      guard let self, self.channel === channel else { return }
      guard self.userId == user else {
        channel.fail(id: id, method: Call.method, code: "account_changed")
        return
      }
      channel.reply(Call.self, id: id, result)
    }
  }
  private func e2eeSaveFile(_ id: String, _ params: RuntimeContract.E2eeSaveFileParams) {
    typealias Call = RuntimeContract.HostCalls.E2eeSaveFile
    guard let channel else { return }
    let user = userId
    guard !user.isEmpty else {
      channel.fail(id: id, method: Call.method, code: "account_changed")
      return
    }
    Task { @MainActor [weak self] in
      let result = await E2EERecoveryFileSaver.shared.execute(params)
      guard let self, self.channel === channel else { return }
      guard self.userId == user else {
        channel.fail(id: id, method: Call.method, code: "account_changed")
        return
      }
      channel.reply(Call.self, id: id, result)
    }
  }
  private func e2eeAttachmentBlob(_ id: String, _ params: RuntimeContract.E2eeAttachmentBlobParams) {
    typealias Call = RuntimeContract.HostCalls.E2eeAttachmentBlob
    guard let channel, e2eeAttachmentTasks[id] == nil else { return }
    let targetWorkspace: String
    switch params {
    case .upload(let p): targetWorkspace = p.workspaceId
    case .download(let p): targetWorkspace = p.workspaceId
    }
    guard let workspace, targetWorkspace == workspace, !userId.isEmpty else {
      channel.fail(id: id, method: Call.method, code: "workspace_changed")
      return
    }
    guard self.modePins.allowsRuntime(workspace) else {
      channel.fail(id: id, method: Call.method, code: "workspace_blocked")
      return
    }
    guard e2eeAttachmentTasks.count < 4 else {
      channel.fail(id: id, method: Call.method, code: "e2ee_attachment_busy", retryable: true)
      return
    }
    let user = userId
    e2eeAttachmentTasks[id] = Task { [weak self] in
      let outcome: Result<RuntimeContract.E2eeAttachmentBlobResult, SessionAttachments.E2EEAttachmentError>
      do {
        let result: RuntimeContract.E2eeAttachmentBlobResult
        switch params {
        case .upload(let p):
          result = try await SessionAttachments.uploadEncrypted(
            workspaceId: p.workspaceId,
            sessionId: p.sessionId,
            localUri: p.localUri,
            kind: p.kind,
            fileName: p.fileName,
            mimeType: p.mimeType,
            attachmentToken: p.attachmentToken,
            refreshToken: {
              await E2EESessionStore.shared.resolveAttachmentToken(for: p.workspaceId, forceRefresh: true)
            }
          )
        case .download(let p):
          result = try await SessionAttachments.downloadEncrypted(
            workspaceId: p.workspaceId,
            sessionId: p.sessionId,
            manifest: p.manifest,
            attachmentToken: p.attachmentToken,
            refreshToken: {
              await E2EESessionStore.shared.resolveAttachmentToken(for: p.workspaceId, forceRefresh: true)
            }
          )
        }
        outcome = .success(result)
      } catch let error as SessionAttachments.E2EEAttachmentError {
        outcome = .failure(error)
      } catch is WorkspaceContentError {
        outcome = .failure(.init("workspace_blocked"))
      } catch is CancellationError {
        outcome = .failure(.init("cancelled"))
      } catch {
        outcome = .failure(.init("e2ee_attachment_failed", retryable: true))
      }
      guard !Task.isCancelled, let self, self.channel === channel else { return }
      self.e2eeAttachmentTasks.removeValue(forKey: id)
      guard self.workspace == workspace, self.userId == user else {
        channel.fail(id: id, method: Call.method, code: "workspace_changed")
        return
      }
      switch outcome {
      case .success(let result):
        channel.reply(Call.self, id: id, result)
      case .failure(let error):
        channel.fail(id: id, method: Call.method, code: error.code, retryable: error.retryable)
      }
    }
  }
  private func repoStorage(_ id: String, _ params: RuntimeContract.RepoStorageParams) {
    typealias Call = RuntimeContract.HostCalls.RepoStorage
    guard let channel else { return }
    let scope = Self.repoStorageScope(params)
    guard let workspace, scope.workspaceId == workspace, scope.accountId == userId else {
      channel.fail(id: id, method: Call.method, code: "workspace_changed")
      return
    }
    let qos: DispatchQoS = Self.isReadOnlyRepoStorage(params) ? .default : .utility
    RepoSqliteStore.queue.async(qos: qos) { [weak self] in
      let outcome: Result<RuntimeContract.RepoStorageResult, RepoSqliteError>
      do {
        outcome = .success(try RepoSqliteStore.shared.execute(params))
      } catch let error as RepoSqliteError {
        var fields: [String: String] = [
          "syncCode": error.code, "code": String(error.sqliteCode), "errorName": "RepoSqliteError",
        ]
        if let detail = error.detail { fields["errorDetail"] = detail }
        DiagnosticsStore.shared.record("runtime", "repo_storage_error", fields: fields)
        outcome = .failure(error)
      } catch {
        DiagnosticsStore.shared.record("runtime", "repo_storage_error", fields: [
          "syncCode": "sqlite_error", "errorName": String(describing: type(of: error)),
        ])
        outcome = .failure(RepoSqliteError(code: "sqlite_error", sqliteCode: 1, retryable: false))
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.channel === channel else { return }
        switch outcome {
        case .success(let result):
          channel.reply(Call.self, id: id, result)
        case .failure(let error):
          channel.fail(id: id, method: Call.method, code: error.code, retryable: error.retryable, detail: error.detail)
        }
      }
    }
  }
  private static func repoStorageScope(_ params: RuntimeContract.RepoStorageParams) -> (accountId: String, workspaceId: String) {
    switch params {
    case .loadDoc(let p): return (p.accountId, p.workspaceId)
    case .stageDocChunk(let p): return (p.accountId, p.workspaceId)
    case .saveDocSnapshot(let p): return (p.accountId, p.workspaceId)
    case .deleteDoc(let p): return (p.accountId, p.workspaceId)
    case .captureReplica(let p): return (p.accountId, p.workspaceId)
    case .compactFlock(let p): return (p.accountId, p.workspaceId)
    case .deleteFlockDoc(let p): return (p.accountId, p.workspaceId)
    case .writeCheckpoint(let p): return (p.accountId, p.workspaceId)
    case .saveMany(let p): return (p.accountId, p.workspaceId)
    case .docCursorIndexLoad(let p): return (p.accountId, p.workspaceId)
    case .docCursorIndexAdd(let p): return (p.accountId, p.workspaceId)
    case .docCursorIndexDelete(let p): return (p.accountId, p.workspaceId)
    case .loadCursor(let p): return (p.accountId, p.workspaceId)
    case .saveCursor(let p): return (p.accountId, p.workspaceId)
    case .deleteCursor(let p): return (p.accountId, p.workspaceId)
    case .loadRecovery(let p): return (p.accountId, p.workspaceId)
    case .saveRecovery(let p): return (p.accountId, p.workspaceId)
    case .deleteRecovery(let p): return (p.accountId, p.workspaceId)
    }
  }
  private static func isReadOnlyRepoStorage(_ params: RuntimeContract.RepoStorageParams) -> Bool {
    switch params {
    case .loadDoc, .captureReplica, .docCursorIndexLoad, .loadCursor, .loadRecovery:
      return true
    case .stageDocChunk, .saveDocSnapshot, .deleteDoc, .compactFlock, .deleteFlockDoc, .writeCheckpoint, .saveMany,
         .docCursorIndexAdd, .docCursorIndexDelete, .saveCursor, .deleteCursor, .saveRecovery, .deleteRecovery:
      return false
    }
  }
  private func githubMentions(_ id: String, _ params: RuntimeContract.GitHubMentionsParams) {
    typealias Call = RuntimeContract.HostCalls.GithubMentions
    guard let channel, githubTasks[id] == nil else { return }
    guard let workspace, params.workspaceId == workspace, githubTasks.count < 4 else {
      channel.fail(id: id, method: Call.method, code: "github_mentions_unavailable"); return
    }
    githubTasks[id] = Task { [weak self] in
      var catalog: RuntimeContract.GitHubMentionsResult?
      if let result = try? await GitHubMentions.load(workspace: workspace, repo: params.repoFullName) {
        catalog = try? RuntimeJSON.decode(RuntimeContract.GitHubMentionsResult.self, from: result)
      }
      guard !Task.isCancelled, let self, self.channel === channel else { return }
      self.githubTasks.removeValue(forKey: id)
      if let catalog, self.workspace == workspace { channel.reply(Call.self, id: id, catalog) }
      else { channel.fail(id: id, method: Call.method, code: "github_mentions_unavailable") }
    }
  }
  private func shareRequest(_ id: String, _ params: RuntimeContract.ShareRequestParams) {
    typealias Call = RuntimeContract.HostCalls.ShareRequest
    guard let channel, shareTasks[id] == nil else { return }
    guard let workspace, let body = try? RuntimeJSON.object(params), body["workspaceId"] as? String == workspace,
          let operation = body["operation"] as? String, let args = body["args"] as? [String: Any],
          self.modePins.allowsPlaintextOnlyFeature(workspace),
          shareTasks.count < 4 else {
      channel.fail(id: id, method: Call.method, code: "share_request_failed"); return
    }
    let user = userId
    shareTasks[id] = Task { [weak self] in
      var value: RuntimeContract.JSONValue?
      if let result = try? await SessionSharing.run(operation, args: args, workspace: workspace, userId: user) {
        value = try? RuntimeJSON.decode(RuntimeContract.JSONValue.self, from: result)
      }
      guard !Task.isCancelled, let self, self.channel === channel else { return }
      self.shareTasks.removeValue(forKey: id)
      if let value, self.workspace == workspace, self.userId == user { channel.reply(Call.self, id: id, .init(value: value)) }
      else { channel.fail(id: id, method: Call.method, code: "share_request_failed") }
    }
  }
  func fetchGrant(allowCached: Bool = false) {
    guard grantTask == nil else { return }
    guard let workspace, self.modePins.allowsPlaintextOnlyFeature(workspace), let view = webView else { deliverGrant(nil); return }
    let user = userId
    do {
      guard let authToken = try AuthKeychain.read() else { throw NSError(domain: "MissingAuth", code: 1) }
      if allowCached,
         let cached = StreamsGrantKeychain.read(workspaceId: workspace, userId: user, authToken: authToken)
      {
        let grant = RuntimeContract.Grant(
          token: cached.token,
          gatewayBaseUrl: cached.gatewayBaseUrl,
          expiresIn: cached.expiresIn,
          shardHostSuffix: cached.shardHostSuffix,
          routeCandidates: cached.routeCandidates
        )
        if self.grantWaiters.isEmpty {
          self.prefetchedGrant = (grant, .now)
        } else {
          self.deliverGrant(grant)
        }
        return
      }
      var request = URLRequest(url: URL(string: "\(BackendEnvironment.site)/api/loro-streams/token")!, timeoutInterval: 15)
      request.httpMethod = "POST"
      request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONSerialization.data(withJSONObject: ["workspaceId": workspace])
      let requestedAt = ContinuousClock.now
      grantTask = URLSession.shared.dataTask(with: request) { [weak self, weak view] data, response, error in
        DispatchQueue.main.async {
          guard let self, let view, self.webView === view else { return }
          self.grantTask = nil
          var grant: RuntimeContract.Grant?
          if self.modePins.allowsPlaintextOnlyFeature(workspace), error == nil, (response as? HTTPURLResponse)?.statusCode == 200, let data,
             let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
             let token = value["token"] as? String, !token.isEmpty,
             let address = value["gatewayBaseUrl"] as? String,
             let url = URL(string: address), url.scheme == "https", url.user == nil, url.password == nil,
             let expiry = value["expiresIn"] as? Double, expiry > 0 {
            let nextGrant = RuntimeContract.Grant(
              token: token,
              gatewayBaseUrl: address,
              expiresIn: expiry,
              shardHostSuffix: value["shardHostSuffix"] as? String,
              routeCandidates: value["routeCandidates"] as? [String]
            )
            if (try? AuthKeychain.read()) == authToken, self.userId == user, self.workspace == workspace {
              grant = nextGrant
              StreamsGrantKeychain.save(
                .init(token: token, gatewayBaseUrl: address, expiresIn: expiry, shardHostSuffix: nextGrant.shardHostSuffix,
                      routeCandidates: nextGrant.routeCandidates),
                workspaceId: workspace, userId: user, authToken: authToken
              )
            }
          }
          if self.grantWaiters.isEmpty, let grant {
            self.prefetchedGrant = (grant, requestedAt)
          } else { self.deliverGrant(grant) }
        }
      }
      grantTask?.resume()
    } catch { deliverGrant(nil) }
  }
  private func deliverGrant(_ grant: RuntimeContract.Grant?) {
    guard let channel else { return }
    let waiters = grantWaiters
    grantWaiters.removeAll()
    for id in waiters {
      if let grant { channel.reply(RuntimeContract.HostCalls.Grant.self, id: id, grant) }
      else { channel.fail(id: id, method: RuntimeContract.HostCalls.Grant.method, code: "grant_failed", retryable: true) }
    }
  }
}
