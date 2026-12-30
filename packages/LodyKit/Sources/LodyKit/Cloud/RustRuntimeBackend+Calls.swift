import Foundation
import LodyCore

extension RustRuntimeBackend {
  private static let readOnlyCallMethods: Set<String> = [
    "agentProviderDetail",
    "agentProviderProbe",
    "agentProviders",
    "agentRoles",
    "checkTurnQuota",
    "conversationMarkdown",
    "conversationShareMessages",
    "creationOptions",
    "e2eeInviteListPending",
    "e2eeLedgerHistory",
    "e2eeMachineSharingList",
    "e2eeManageList",
    "e2eePairListPending",
    "e2eePairPoll",
    "e2eeStatus",
    "fileDiff",
    "gitHosts",
    "hello",
    "inspectProposal",
    "itemDetail",
    "listDir",
    "loadOlderSession",
    "localProjects",
    "machineSettings",
    "mcpCatalog",
    "mentionCatalog",
    "openSession",
    "parentConversationCandidates",
    "ping",
    "probeSchema",
    "projectGroups",
    "projectSettings",
    "promptShortcuts",
    "readFile",
    "readFileChunk",
    "remoteSettings",
    "requestCatalog",
    "scheduleDetail",
    "schedules",
    "sessionLiveStatus",
    "sessionPreview",
    "sessionWorkspacePath",
    "snoozePresets",
    "todayExtract",
    "todayGetSubtree",
    "todayListDates",
    "todayOpenPage",
    "todayResolveImage",
    "turnDiff",
    "workspaceChanges",
  ]

  private static func isMutatingCall<C: RuntimeCall>(_ call: C.Type, params: C.Params) -> Bool {
    if readOnlyCallMethods.contains(C.method) { return false }
    if let offer = params as? RuntimeContract.Calls.E2eeMachineOffer.Params, offer.operation == .poll {
      return false
    }
    return true
  }

  var callsReady: Bool { isStarted && state.ledger != nil }

  // The SDK is independently pinned. Older libraries accept these methods but
  // ignore the prepared request, comparison revision, target or read-only flag.
  private struct InputCapabilities: Decodable {
    let sessionInputProtocol: Int?
  }

  private static func needsInputProtocol(_ params: Any) -> Bool {
    func versioned(_ cid: String?) -> Bool { cid?.hasPrefix("qr1:") == true }
    switch params {
    case let p as RuntimeContract.SendTurnParams:
      return p.ownedRequest != nil || p.ownedRevision != nil || p.steerTarget != nil
    case let p as RuntimeContract.RetryPendingInputParams:
      return p.ownedRequest != nil || p.ownedRevision != nil || p.readOnly == true || p.steerTarget != nil || p.repairDispatch == true ||
        p.queueSourceId != nil || p.queueSourceCid != nil || p.queueSourceRevision != nil || p.queueOperationId != nil
    case let p as RuntimeContract.ControlTurnParams:
      return versioned(p.queueSourceCid) || p.queueSourceRevision != nil || p.queueOperationId != nil
    case let p as RuntimeContract.ManageMessageQueueParams:
      switch p {
      case .lock(let value): return versioned(value.itemId)
      case .unlock(let value): return versioned(value.itemId)
      case .remove(let value): return versioned(value.itemId)
      case .reorder(let value): return value.expectedIds != nil || value.orderedIds.contains { versioned($0) }
      case .save(let value): return versioned(value.itemId) || value.queueOperationId != nil
      case .send(let value):
        return versioned(value.itemId) || versioned(value.queueSourceCid) ||
          value.queueSourceRevision != nil || value.queueOperationId != nil
      }
    default: return false
    }
  }

  func performRuntimeCall<C: RuntimeCall>(
    _ call: C.Type, _ params: C.Params, timeout: Double? = nil, e2ee: Bool = false
  ) async throws -> C.Result {
    // UniFFI owns its deadlines. Pairing and recovery may run before a workspace is attached.
    if activeClient == nil, isStartingRoute {
      let expectedUser = userId
      let expectedWorkspace = workspace
      let expectedGeneration = generation
      await awaitRouteStartupIfNeeded()
      guard !Task.isCancelled,
            userId == expectedUser,
            workspace == expectedWorkspace,
            generation == expectedGeneration else {
        throw DataRuntime.notReady
      }
    }
    if e2ee { prepareLockedClientIfNeeded() }
    guard let client = activeClient else { throw DataRuntime.notReady }
    if !e2ee {
      guard callsReady, let workspace, modePins.allowsRuntime(workspace) else { throw DataRuntime.notReady }
    }
    let scope = generation
    if Self.needsInputProtocol(params) {
      let raw = try await runClientCall { try client.runtimeCall(method: "capabilities", paramsJson: "{}") }
      try Task.checkCancellation()
      guard scope == generation, activeClient === client, callsReady,
            let workspace, modePins.allowsRuntime(workspace) else { throw DataRuntime.notReady }
      let capabilities = try? JSONDecoder().decode(InputCapabilities.self, from: Data(raw.utf8))
      if capabilities?.sessionInputProtocol != 1 {
        if params is RuntimeContract.RetryPendingInputParams {
          return try castResult(RuntimeContract.RetryPendingInputResult(state: .pending), as: call)
        }
        throw DataRuntime.failure("input_owner_unavailable", C.method)
      }
    }
    let tracksWrite = Self.isMutatingCall(call, params: params)
    if tracksWrite { beginInFlightWriteCall(generation: scope) }
    defer {
      if tracksWrite { endInFlightWriteCall(generation: scope) }
    }
    if !e2ee, let todayResult: C.Result = try await tryPerformTodayCall(call, params, client: client) {
      return todayResult
    }
    let finishPull = C.method == RuntimeContract.Calls.RequestCatalog.method ? beginCatalogPull?() : nil
    var pulled = false
    defer { finishPull?(pulled && scope == generation && activeClient === client && !Task.isCancelled) }
    let result = try await performJsonBackedCall(call, params, client: client)
    pulled = true
    // An ambiguous write must go through Outbox reconciliation. A receipt for
    // another session, turn or client generation cannot acknowledge this input.
    if params is RuntimeContract.ControlTurnParams || params is RuntimeContract.ManageMessageQueueParams ||
        params is RuntimeContract.RetryPendingInputParams {
      guard scope == generation, activeClient === client else { throw DataRuntime.failure("invalid_reply", C.method) }
    }
    if let receipt = result as? RuntimeContract.CreateSessionResult {
      let requested = (params as? RuntimeContract.CreateSessionParams)?.sessionId
        ?? (params as? RuntimeContract.CreateTabParams)?.sessionId
      let id: String?
      switch receipt {
      case .created(let value): id = value.session.id
      case .unknown(let value): id = value.session?.id
      case .rejected: id = nil
      }
      guard scope == generation, activeClient === client,
            id == nil || id == requested else { throw DataRuntime.failure("invalid_reply", C.method) }
    }
    if let turn = params as? RuntimeContract.SendTurnParams,
       let receipt = result as? RuntimeContract.SendTurnResult {
      let id: String?
      switch receipt {
      case .prepared(let value): id = value.id
      case .notSent(let value): id = value.id
      case .unknown(let value): id = value.id
      case .accepted(let value): id = value.id
      case .uploaded(let value): id = value.id
      case .queued(let value): id = value.id
      }
      guard scope == generation, activeClient === client,
            turn.id == nil || id == nil || id == turn.id else { throw DataRuntime.failure("invalid_reply", C.method) }
    }
    #if DEBUG
    traceWriteResult(C.method, result)
    #endif
    return result
  }

  // MARK: - Today Native UniFFI Dispatch

  private func tryPerformTodayCall<C: RuntimeCall>(
    _ call: C.Type, _ params: C.Params, client: any MobileLodyClientProtocol
  ) async throws -> C.Result? {
    switch params {
    case let p as RuntimeContract.TodayListDatesParams:
      let result = try await runClientCall { try client.todayListDates(p) }
      return try castResult(result, as: C.self)
    case let p as RuntimeContract.TodayOpenPageParams:
      let result = try await runClientCall { try client.todayOpenPage(p) }
      return try castResult(result, as: C.self)
    case let p as RuntimeContract.TodayClosePageParams:
      try await runClientCall { try client.todayClosePage(p) }
      return try castResult(RuntimeContract.Empty(), as: C.self)
    case _ as RuntimeContract.Empty where C.method == RuntimeContract.Calls.TodayCloseAll.method:
      try await runClientCall { try client.todayCloseAll() }
      return try castResult(RuntimeContract.Empty(), as: C.self)
    case let p as RuntimeContract.TodayGetSubtreeParams:
      let result = try await runClientCall { try client.todayGetSubtree(p) }
      return try castResult(result, as: C.self)
    case let p as RuntimeContract.TodayCommandParams:
      let result = try await runClientCall { try client.todayCommand(p) }
      return try castResult(result, as: C.self)
    case let p as RuntimeContract.TodayExtractParams:
      let result = try await runClientCall { try client.todayExtract(p) }
      return try castResult(result, as: C.self)
    case let p as RuntimeContract.TodayAppendSessionParams:
      let result = try await runClientCall { try client.todayAppendSession(p) }
      return try castResult(result, as: C.self)
    case let p as RuntimeContract.TodayResolveImageParams:
      let result = try await runClientCall { try client.todayResolveImage(p) }
      return try castResult(result, as: C.self)
    default:
      return nil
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
    client: any MobileLodyClientProtocol
  ) async throws -> C.Result {
    // A typed method is the RPC identity. In particular decline, revoke and join
    // must never be inferred from a lower-level ledger command.
    let method = C.method
    let paramsJson = String(decoding: try JSONEncoder().encode(params), as: UTF8.self)
    let reply = try await runClientCall {
      try client.runtimeCall(method: method, paramsJson: paramsJson)
    }
    let replyData = Data(reply.utf8)

    guard let decodableType = C.Result.self as? any Decodable.Type else {
      throw DataRuntime.failure("command_failed", "invalid_reply: \(C.method)")
    }
    do {
      let decoded = try Self.decodeReply(decodableType, from: replyData)
      #if DEBUG
      if let request = params as? RuntimeContract.Calls.E2eeMachineOffer.Params, let offer = decoded as? RuntimeContract.Calls.E2eeMachineOffer.Result {
        traceMachineOffer(request, offer)
      }
      #endif
      return try castResult(decoded, as: C.self)
    } catch {
      throw DataRuntime.failure("command_failed", "invalid_reply: \(C.method)")
    }
  }

  private static func decodeReply<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    try JSONDecoder().decode(type, from: data)
  }

  private static func mapClientError(_ error: MobileClientError) -> NSError {
    switch error {
    case .failed(let code, let message):
      return DataRuntime.failure(code, message)
    }
  }
}
