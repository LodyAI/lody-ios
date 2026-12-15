import Foundation
import LodyCore

extension RustRuntimeBackend {
  var callsReady: Bool { isStarted }

  func performRuntimeCall<C: RuntimeCall>(
    _ call: C.Type, _ params: C.Params, timeout: Double? = nil, e2ee: Bool = false
  ) async throws -> C.Result {
    // UniFFI owns its deadlines. Pairing may run before a workspace is attached.
    if !e2ee, let todayResult: C.Result = try await tryPerformTodayCall(call, params) {
      return todayResult
    }
    let result = try await performJsonBackedCall(call, params, allowWithoutActiveWorkspace: e2ee)
    #if DEBUG
    traceWriteResult(C.method, result)
    #endif
    return result
  }

  func performE2EECommand(
    _ action: RustE2eeCommand,
    workspaceId: String? = nil,
    payload: [String: any Sendable] = [:]
  ) async throws -> Data {
    guard let client = activeClient else {
      throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
    }
    let targetWorkspace = workspaceId ?? self.workspace ?? ""
    let command: [String: Any] = [
      "domain": "e2ee",
      "action": action.rawValue,
      "workspace_id": targetWorkspace,
      "payload": payload,
    ]
    let envelope: [String: Any] = [
      "schemaVersion": 1,
      "command": command,
    ]
    guard JSONSerialization.isValidJSONObject(envelope),
          let envelopeData = try? JSONSerialization.data(withJSONObject: envelope, options: []),
          let commandJson = String(data: envelopeData, encoding: .utf8) else {
      throw DataRuntime.failure("command_failed", "invalid_params: e2ee.\(action.rawValue)")
    }
    let replyJson: String
    do {
      replyJson = try await runClientBlocking {
        try client.executeJson(commandJson: commandJson)
      }
    } catch let error as MobileClientError {
      throw Self.mapClientError(error)
    } catch {
      throw DataRuntime.failure("command_failed", error.localizedDescription)
    }
    return Self.extractReplyData(replyJson)
  }

  // MARK: - Today Native UniFFI Dispatch

  private func tryPerformTodayCall<C: RuntimeCall>(_ call: C.Type, _ params: C.Params) async throws -> C.Result? {
    guard let client = activeClient else {
      if isTodayCall(call) {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      return nil
    }

    switch params {
    case let p as RuntimeContract.TodayListDatesParams:
      let res = try await runClientCall {
        try client.todayListDates(workspaceId: p.workspaceId, userId: p.userId).toContract()
      }
      return try castResult(res, as: C.self)

    case let p as RuntimeContract.TodayOpenPageParams:
      let res = try await runClientCall {
        try client.todayOpenPage(
          workspaceId: p.workspaceId,
          userId: p.userId,
          date: p.date,
          cachedSnapshotBase64: p.cachedSnapshotBase64
        ).toContract()
      }
      return try castResult(res, as: C.self)

    case let p as RuntimeContract.TodayClosePageParams:
      try await runClientCall {
        try client.todayClosePage(workspaceId: p.workspaceId, userId: p.userId, date: p.date)
      }
      return try castResult(RuntimeContract.Empty(), as: C.self)

    case _ as RuntimeContract.Empty where C.method == RuntimeContract.Calls.TodayCloseAll.method:
      try await runClientCall {
        try client.todayCloseAll()
      }
      return try castResult(RuntimeContract.Empty(), as: C.self)

    case let p as RuntimeContract.TodayGetSubtreeParams:
      let res = try await runClientCall {
        try client.todayGetSubtree(
          workspaceId: p.workspaceId,
          userId: p.userId,
          date: p.date,
          rootId: p.rootId
        ).toContract()
      }
      return try castResult(res, as: C.self)

    case let p as RuntimeContract.TodayCommandParams:
      let command = MobileTodayCommand.fromContract(p.command)
      let res = try await runClientCall {
        try client.todayCommand(
          workspaceId: p.workspaceId,
          userId: p.userId,
          date: p.date,
          command: command
        ).toContract()
      }
      return try castResult(res, as: C.self)

    case let p as RuntimeContract.TodayExtractParams:
      let includeAncestors = p.includeAncestors ?? false
      let res = try await runClientCall {
        try client.todayExtract(
          workspaceId: p.workspaceId,
          userId: p.userId,
          date: p.date,
          ids: p.ids,
          includeAncestors: includeAncestors
        ).toContract()
      }
      return try castResult(res, as: C.self)

    case let p as RuntimeContract.TodayAppendSessionParams:
      let res = try await runClientCall {
        try client.todayAppendSession(
          workspaceId: p.workspaceId,
          userId: p.userId,
          date: p.date,
          sessionId: p.sessionId,
          cachedSnapshotBase64: p.cachedSnapshotBase64
        ).toContract()
      }
      return try castResult(res, as: C.self)

    default:
      return nil
    }
  }

  private func isTodayCall<C: RuntimeCall>(_ call: C.Type) -> Bool {
    switch C.method {
    case RuntimeContract.Calls.TodayListDates.method,
         RuntimeContract.Calls.TodayOpenPage.method,
         RuntimeContract.Calls.TodayClosePage.method,
         RuntimeContract.Calls.TodayCloseAll.method,
         RuntimeContract.Calls.TodayGetSubtree.method,
         RuntimeContract.Calls.TodayCommand.method,
         RuntimeContract.Calls.TodayExtract.method,
         RuntimeContract.Calls.TodayAppendSession.method:
      return true
    default:
      return false
    }
  }

  private func runClientCall<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    do {
      return try await runClientBlocking(work)
    } catch let error as MobileClientError {
      throw Self.mapClientError(error)
    } catch {
      throw DataRuntime.failure("command_failed", error.localizedDescription)
    }
  }

  private func castResult<T, C: RuntimeCall>(_ value: T, as call: C.Type) throws -> C.Result {
    guard let result = value as? C.Result else {
      throw DataRuntime.failure("command_failed", "type_mismatch: \(C.method)")
    }
    return result
  }

  // MARK: - JSON-Backed E2EE & General Runtime Calls

  private func performJsonBackedCall<C: RuntimeCall>(
    _ call: C.Type,
    _ params: C.Params,
    allowWithoutActiveWorkspace: Bool
  ) async throws -> C.Result {
    guard let client = activeClient else {
      throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
    }
    if !allowWithoutActiveWorkspace {
      guard let workspace, modePins.allowsRuntime(workspace) else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
    }

    let replyData: Data
    if let action = resolveE2eeAction(method: C.method, params: params) {
      let payload = try RuntimeJSON.object(params)
      let commandJson = try buildE2eeCommandJson(action: action, method: C.method, payload: payload)
      let reply = try await runClientCall {
        try client.executeJson(commandJson: commandJson)
      }
      replyData = Self.extractReplyData(reply)
    } else {
      let method = C.method
      let paramsJson = String(decoding: try JSONEncoder().encode(params), as: UTF8.self)
      let reply = try await runClientCall {
        try client.runtimeCall(method: method, paramsJson: paramsJson)
      }
      replyData = Data(reply.utf8)
    }

    guard let decodableType = C.Result.self as? any Decodable.Type else {
      throw DataRuntime.failure("command_failed", "invalid_reply: \(C.method)")
    }
    do {
      let decoded = try Self.decodeReply(decodableType, from: replyData)
      return try castResult(decoded, as: C.self)
    } catch {
      throw DataRuntime.failure("command_failed", "invalid_reply: \(C.method)")
    }
  }

  private static func decodeReply<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    try JSONDecoder().decode(type, from: data)
  }

  private func buildE2eeCommandJson(
    action: RustE2eeCommand,
    method: String,
    payload: [String: Any]
  ) throws -> String {
    var normalizedPayload = payload
    normalizedPayload["method"] = method
    let command: [String: Any] = [
      "domain": "e2ee",
      "action": action.rawValue,
      "workspace_id": (payload["workspaceId"] as? String) ?? workspace ?? "",
      "payload": normalizedPayload,
    ]
    let envelope: [String: Any] = [
      "schemaVersion": 1,
      "command": command,
    ]
    guard JSONSerialization.isValidJSONObject(envelope),
          let data = try? JSONSerialization.data(withJSONObject: envelope, options: []),
          let json = String(data: data, encoding: .utf8) else {
      throw DataRuntime.failure("command_failed", "invalid_params: \(method)")
    }
    return json
  }

  func resolveE2eeAction<Params>(method: String, params: Params) -> RustE2eeCommand? {
    switch method {
    case RuntimeContract.Calls.E2eeStatus.method:
      return .getState
    case RuntimeContract.Calls.E2eeRefresh.method:
      return .syncEnvelopes
    case RuntimeContract.Calls.E2eeCreateWorkspace.method:
      return .createGroup
    case RuntimeContract.Calls.E2eePairStart.method:
      return .pairInitiate
    case RuntimeContract.Calls.E2eePairListPending.method:
      return .syncLedger
    case RuntimeContract.Calls.E2eePairApprove.method:
      if let p = params as? RuntimeContract.E2eePairApproveParams, !p.approve {
        return .revokeDevice
      }
      return .pairApprove
    case RuntimeContract.Calls.E2eePairPoll.method:
      return .pairComplete
    case RuntimeContract.Calls.E2eeAutoPair.method:
      if let p = params as? RuntimeContract.E2eeAutoPairParams {
        return mapAutoPairAction(p)
      }
      return .syncLedger
    case RuntimeContract.Calls.E2eeInviteCreate.method:
      return .inviteMember
    case RuntimeContract.Calls.E2eeInviteJoin.method:
      return .syncEnvelopes
    case RuntimeContract.Calls.E2eeInviteListPending.method:
      return .syncLedger
    case RuntimeContract.Calls.E2eeInviteDecide.method:
      if let p = params as? RuntimeContract.E2eeInviteDecideParams, !p.approve {
        return .revokeDevice
      }
      return .admitMember
    case RuntimeContract.Calls.E2eeInviteRevoke.method:
      return .revokeDevice
    case RuntimeContract.Calls.E2eeManageList.method:
      return .syncLedger
    case RuntimeContract.Calls.E2eeManageAction.method:
      if let p = params as? RuntimeContract.E2eeManageActionParams {
        return mapManageAction(p.action)
      }
      return .rotateEpoch
    case RuntimeContract.Calls.E2eeMemberRetire.method:
      return .removeMember
    case RuntimeContract.Calls.E2eeReplaceCheckpoint.method:
      return .rotateEpoch
    case RuntimeContract.Calls.E2eeMachineSharingList.method:
      return .syncLedger
    case RuntimeContract.Calls.E2eeMachineSharingUpdate.method:
      return .resumePendingRotations
    case RuntimeContract.Calls.E2eeMachineOffer.method:
      return .securityCode
    case RuntimeContract.Calls.E2eeRecovery.method:
      if let p = params as? RuntimeContract.E2eeRecoveryParams {
        return mapRecoveryAction(p.operation)
      }
      return .getState
    default:
      return nil
    }
  }

  private func mapAutoPairAction(_ params: RuntimeContract.E2eeAutoPairParams) -> RustE2eeCommand {
    switch params.operation {
    case .announce:
      return .pairInitiate
    case .pending:
      return .syncLedger
    case .poll:
      return .pairComplete
    case .respond:
      if params.terminal == .approved {
        return .pairApprove
      }
      return .revokeDevice
    }
  }

  private func mapManageAction(_ action: RuntimeContract.E2eeManageActionParamsAction) -> RustE2eeCommand {
    switch action {
    case .revokeDevice:
      return .revokeDevice
    case .revokeMember:
      return .removeMember
    case .rotateEpoch:
      return .rotateEpoch
    case .deleteWorkspace:
      return .completePendingWipe
    }
  }

  private func mapRecoveryAction(_ op: RuntimeContract.E2eeRecoveryParamsOperation) -> RustE2eeCommand {
    switch op {
    case .vaultSetup, .vaultSaveFile:
      return .vaultCreate
    case .vaultRestore, .verify, .restore:
      return .vaultUnlock
    case .vaultAddPasskey, .vaultSetPassword:
      return .vaultAddSlot
    case .vaultRemovePasskey, .vaultRemovePassword:
      return .vaultRemoveSlot
    case .vaultReplace, .vaultContinueReplacement:
      return .rewrapKek
    case .export, .vaultPlan, .vaultListPasskeys, .vaultAbandonReplacement, .vaultSecurityEvents:
      return .getState
    }
  }

  private static func extractReplyData(_ replyJson: String) -> Data {
    guard let raw = replyJson.data(using: .utf8),
          let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
      return Data("{}".utf8)
    }
    let payload: [String: Any]
    if let reply = root["reply"] as? [String: Any] {
      payload = (reply["data"] as? [String: Any]) ?? reply
    } else {
      payload = root
    }
    if JSONSerialization.isValidJSONObject(payload),
       let data = try? JSONSerialization.data(withJSONObject: payload, options: []) {
      return data
    }
    return Data("{}".utf8)
  }

  private static func mapClientError(_ error: MobileClientError) -> NSError {
    switch error {
    case .failed(let code, let message):
      return DataRuntime.failure(code, message)
    }
  }
}
