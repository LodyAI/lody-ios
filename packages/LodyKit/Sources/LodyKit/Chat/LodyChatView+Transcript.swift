import LodyCore
import UIKit

extension LodyChatView {
  func setPlanDecisionState(_ json: String) {
    let next = try? JSONDecoder().decode(ChatPlanDecisionState.self, from: Data(json.utf8))
    guard next != planDecisionState else { return }
    planDecisionState = next
    applyRows()
  }

  /// A proposal decision's progress or failure (`nil` clears it once the transcript carries the outcome).
  func setProposalState(entryId: String, itemId: String, _ state: ChatProposalState?) {
    let key = entryId + "/" + itemId
    guard proposalStates[key] != state else { return }
    proposalStates[key] = state
    applyRows()
  }

  /// An edit proposal's live schedule; `nil` forgets it so the next projection reads it again.
  func setProposalInspection(entryId: String, itemId: String, _ value: RuntimeContract.InspectProposalResult?) {
    let key = entryId + "/" + itemId
    if value == nil { proposalInspectRequested.remove(key) }
    guard proposalInspections[key] != value else { return }
    proposalInspections[key] = value
    applyRows()
  }

  /// Native has no schedule subscription: edit proposals read their schedule again whenever the
  /// conversation returns to the screen. The last answer stays shown until the new one lands.
  func rereadProposals() {
    guard !proposalInspectRequested.isEmpty else { return }
    proposalInspectRequested.removeAll()
    applyRows()
  }

  func setErrorRetryState(_ json: String) {
    let next = try? JSONDecoder().decode(ChatErrorRetryState.self, from: Data(json.utf8))
    guard next != errorRetryState else { return }
    errorRetryState = next
    applyRows()
  }

  func setProcessStartID(_ id: String) {
    guard processStartID != id else { return }
    processStartID = id
    deferredRows.removeAll()
    applyRows()
  }

  func setProcessEntryID(_ id: String) {
    guard processEntryID != id else { return }
    if !id.isEmpty, shareSelection != nil { endShareSelection() }
    processEntryID = id
    deferredRows.removeAll()
    backgroundColor = processBackground
    composer.isHidden = !id.isEmpty || composerRetired || shareSelection != nil
    edgeFade.isHidden = !id.isEmpty || shareSelection != nil
    setNeedsLayout()
    applyRows()
  }

  func setEntries(_ json: String, animate: Bool = true, synced: Bool = true) {
    if historyLoadStarted == 0 { historyLoadStarted = CACurrentMediaTime() }
    pendingEntries = (json, animate && (pendingEntries?.animate ?? true), synced)
  }

  func scheduleUpdate() {
    // All props have arrived. Cached first content is already decoded before push.
    guard !decoding, let input = pendingEntries else { return }
    let json = input.json
    pendingEntries = nil
    if let prepared = preparedEntries {
      preparedEntries = nil
      if prepared.json == json {
        receiveEntries(prepared.entries, animate: false, synced: input.synced)
        return
      }
      // Live props can overtake mounting. Keep the prepared first frame while
      // decoding that newer snapshot, just as an already-visible chat would.
      if !hasPositionedContent { receiveEntries(prepared.entries, animate: false, synced: false) }
    }
    decoding = true
    preparation.async { [weak self] in
      let decoded = Result { try PreparedChatEntries.decode(json) }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.decoding = false
        switch decoded {
        case .success(let entries): self.receiveEntries(entries, animate: input.animate, synced: input.synced)
        case .failure(let error):
          self.recordTranscriptDecodeError(error)
          self.displayError = String(localized: "native.chat.error.transcript", bundle: .lody)
        }
        self.scheduleUpdate()
      }
    }
  }

  private func receiveEntries(_ received: [ChatEntry], animate: Bool, synced: Bool) {
    entriesSynchronized = synced
    if !animate { pendingSnapshotEntries.formUnion(received.map(\.id)) }
    let entries = received
    if let page = messageDetailsPage { page.update(entries.first { $0.id == page.entryId }) }
    streamPerformanceProbe?.receive(entries)
    displayError = nil
    let user = entries.last { $0.role == "user" && !$0.isQueued }
    let userID = user?.id
    if processEntryID.isEmpty, userID != lastUserID, user?.delivery != nil {
      anchoredUserID = nil
      awaitingUserAnchor = false
    }
    if processEntryID.isEmpty, let userID, userID != lastUserID, awaitingUserAnchor {
      liveEntryID = nil
      anchoredUserID = userID + ":user"
      awaitingUserAnchor = false
      trackingPausedByGesture = false
      followsBottom = true
    }
    lastUserID = userID
    stream.receive(entries, animate: animate && window != nil && !UIAccessibility.isReduceMotionEnabled, deferredEntries: Set(deferredRows.keys), initialSnapshot: !hasPositionedContent)
    if hasPositionedContent { startFrameTimer() }
    else { renderFrame() }
  }

  func startFrameTimer() {
    guard frameTimer == nil else { return }
    guard !rendering else { framePending = true; return }
    guard window != nil else { stream.finish(); return }
    let interval = ChatStream.commitInterval(tailLength: renderTailLength)
    let delay = max(0.001, lastRenderTime + interval - CACurrentMediaTime())
    let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.frameTimer = nil
        if UIAccessibility.isReduceMotionEnabled { self.stream.finish() }
        self.renderFrame()
      }
    }
    frameTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  func renderFrame() {
    guard !rendering else { framePending = true; return }
    updateDeferredStreams()
    rendering = true
    lastRenderTime = CACurrentMediaTime()
    let animating = Set(rows.values.filter { store.isAnimating(id: $0.id) }.map(\.entryID))
    stream.advance(animatingEntries: animating)
    let entries = stream.presentation
    let snapshots = pendingSnapshotEntries
    pendingSnapshotEntries.removeAll()
    if !hasPositionedContent {
      // The first snapshot belongs to this layout transaction, not a later timer.
      transcript.entries = entries
      snapshotEntries.formUnion(snapshots)
      applyRows()
      rendering = false
      // The first layout may receive another snapshot while its diff is committing.
      // Do not strand pending reveals until the next network update.
      if framePending || stream.hasPending {
        framePending = false
        startFrameTimer()
      }
      return
    }
    let parser = store.parser
    let deferred = Set(deferredRows.keys)
    let prepareIDs = Set(entries.suffix(2).map(\.id)).union(catchingUpEntries)
    preparation.async { [weak self] in
      for entry in entries where prepareIDs.contains(entry.id) && !deferred.contains(entry.id) {
        for item in entry.items where item.type == "text" || item.type == "thought" {
          _ = parser.parse(item.text ?? "", streaming: entry.isRunning && item.itemId == entry.textTailID)
        }
      }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.transcript.entries = entries
        self.snapshotEntries.formUnion(snapshots)
        self.applyRows()
        self.rendering = false
        self.updateDeferredStreams()
        if self.framePending || self.stream.hasPending {
          self.framePending = false
          self.startFrameTimer()
        }
      }
    }
  }

  func text(for row: ChatRow) -> NSAttributedString {
    if let cached = attributedTextCache[row.id],
       cached.rowText == row.text,
       cached.kind == row.kind,
       cached.running == row.running,
       cached.references == row.references {
      return cached.attributed
    }
    let scale = UIFont.dynamicScale(compatibleWith: traitCollection)
    let paragraph = NSMutableParagraphStyle()
    if row.kind == "delivery" { paragraph.alignment = .right }
    let lineHeight = (row.kind == "user" ? 25 : 18) * scale
    paragraph.minimumLineHeight = lineHeight
    paragraph.maximumLineHeight = lineHeight
    let font = ChatCell.messageFont(for: row, compatibleWith: traitCollection)
    if row.kind == "tool_call" { paragraph.lineBreakMode = .byTruncatingTail }
    let displayText = row.kind == "tool_call"
      ? row.text.components(separatedBy: .newlines).joined(separator: " ") : row.text
    let base = NSAttributedString(string: displayText, attributes: [
      .font: font,
      .foregroundColor: textColor(for: row),
      .paragraphStyle: paragraph,
      .baselineOffset: (lineHeight - font.lineHeight) / 2,
    ])
    let result = row.kind == "user"
      ? ChatUserMentions.decorate(base, references: row.references, repository: mentionRepository, traits: traitCollection)
      : base
    attributedTextCache[row.id] = CachedAttributedText(
      rowText: row.text,
      kind: row.kind,
      references: row.references,
      running: row.running,
      attributed: result
    )
    return result
  }

  func applyOverlay() {
    if !processEntryID.isEmpty {
      overlay.slot = .idle
      return
    }
    overlay.slot = ChatOverlay.slot(connection: composer.connection, liveStatus: liveStatusLabel)
  }

  func updateComposerQueue(suppressedHandoffIDs: Set<String> = []) {
    let unconfirmedQueuedID: String?
    if let pendingSend,
       pendingSend.failed == true || (["unknown", "uploaded"].contains(pendingSend.phase ?? "") && pendingSend.guide != true) {
      unconfirmedQueuedID = pendingSend.id
    } else {
      unconfirmedQueuedID = nil
    }
    var queue: [ChatQueuedDraft]
    if hasAuthoritativeQueue || !queuedItems.isEmpty {
      queue = queuedItems.map { item in
        ChatQueuedDraft(
          cid: item.cid,
          id: item.id,
          text: item.task,
          displayText: item.displayText,
          editText: item.editText,
          quotes: item.quotes,
          keptAttachments: item.attachments,
          canSteer: item.canSteer,
          attachments: item.attachments.map(\.displayName),
          userId: item.userId,
          userName: item.userName,
          timestamp: item.timestamp,
          paused: item.paused,
          isEditing: item.isEditing,
          editingStartedAt: item.editingStartedAt,
          steering: item.steering,
          isPendingLocal: false,
          runConfig: item.runConfig
        )
      }
    } else {
      queue = transcript.entries.filter(\.isQueued).map { entry in
        ChatQueuedDraft(
          id: entry.id,
          text: entry.items.compactMap { $0.type == "text" ? $0.text : nil }.joined(separator: "\n"),
          canSteer: entry.canSteer != false,
          attachments: entry.items.compactMap { $0.image?.fileName ?? $0.file?.fileName }
        )
      }
    }
    if let unconfirmedQueuedID {
      queue.removeAll { $0.id == unconfirmedQueuedID }
    }
    if let pendingSend, pendingSend.queue == true, unconfirmedQueuedID == nil,
       !transcript.entries.contains(where: { $0.id == pendingSend.id }),
       !queue.contains(where: { $0.id == pendingSend.id }) {
      queue.append(ChatQueuedDraft(
        id: pendingSend.id,
        text: pendingSend.displayText ?? pendingSend.text,
        canSteer: false,
        attachments: pendingSend.attachments.map(\.name),
        isPendingLocal: true
      ))
    }
    if !suppressedQueueKeys.isEmpty {
      queue.removeAll { suppressedQueueKeys.contains($0.cid) || suppressedQueueKeys.contains($0.id) }
    }
    composer.setQueue(queue, suppressedHandoffIDs: suppressedHandoffIDs.union(suppressedQueueKeys))
  }

  func applyRows() {
    if let pendingSend, LodyComposerView.relays[pendingSend.id] != nil { return }
    applyOverlay()
    guard !applying else { needsApply = true; return }
    catchingUpEntries.formUnion(snapshotEntries)
    snapshotEntries.removeAll()
    applying = true
    let commitStart = CACurrentMediaTime()
    let previousOffset = collection.contentOffset.y
    let previousBottomOffset = bottomOffset
    let previousHistoryStart = historyStartID
    if composerHasAcknowledgedSend, let pendingSend,
       transcript.entries.contains(where: { $0.id == pendingSend.id && !$0.isQueued }),
       pendingSend.rows(entries: transcript.entries).isEmpty {
      self.pendingSend = nil
    }
    updateComposerQueue()
    let now = Date().timeIntervalSince1970 * 1000
    transcript.expandedWork = expandedWork
    transcript.expandedThoughts = expandedThoughts
    var projected = transcript.rows(
      processEntryID: processEntryID,
      processStartID: processStartID,
      now: now,
      turnStartedAt: turnStartedAt
    )
    deferredRows = deferredRows.filter { id, _ in transcript.entries.contains { $0.id == id } }
    if !deferredRows.isEmpty {
      let byEntry = Dictionary(grouping: projected, by: \.entryID)
      var deferredInserted = Set<String>()
      projected = projected.flatMap { row -> [ChatRow] in
        guard let frozen = deferredRows[row.entryID] else { return [row] }
        guard deferredInserted.insert(row.entryID).inserted else { return [] }
        return ChatStream.deferringMarkdown(byEntry[row.entryID] ?? [], previous: frozen)
      }
    }
    projected = ChatOperationPresentation.visible(projected, expanded: expandedOperations, titles: operationTitles)
    for index in projected.indices {
      guard let card = projected[index].operation else { continue }
      projected[index].operationCurrent = card.sessionId == operationCurrentID
      projected[index].operationAgentType = operationAgentTypes[card.sessionId]
      projected[index].operationCLIType = operationCLITypes[card.sessionId]

    }
    projected = ChatOperationGrouping.rows(projected, roots: operationRoots, opened: operationOpened)
    for index in projected.indices where projected[index].kind == "proposed_plan" {
      if let state = planDecisionState, state.entryId == projected[index].entryID, state.itemId == projected[index].itemID {
        projected[index].planDecision = state
      }
      // Web `PlanPanel`: a plan waiting on the reader's approval opens in full once; the reader
      // may still fold it, and it clamps again as history.
      if !projected[index].planPermissionItemID.isEmpty, awaitingPlansOpened.insert(projected[index].id).inserted {
        expandedPlans.insert(projected[index].id)
      }
    }
    for index in projected.indices where projected[index].kind == "proposal" {
      let row = projected[index]
      let key = row.entryID + "/" + row.itemID
      projected[index].proposalState = proposalStates[key]
      projected[index].proposalInspection = proposalInspections[key]
      if row.proposal?.isEdit == true, row.proposal?.decided == false, proposalInspectRequested.insert(key).inserted {
        onProposalInspect(row)
      }
      let requester = row.proposal?.requesterUserId
      projected[index].proposalDecidable = !proposalUserID.isEmpty
        && (row.proposal?.isRole != true || requester == proposalUserID)
    }
    for index in projected.indices where projected[index].kind == "chat_failed" {
      projected[index].errorSignIn = agentSignInAvailable && projected[index].errorMeta?.reason == "acp_auth_required"
      if let state = errorRetryState, state.entryId == projected[index].entryID, state.itemId == projected[index].itemID {
        projected[index].errorRetry = state
      }
    }
    if processEntryID.isEmpty, let pendingSend {
      for row in pendingSend.rows(entries: transcript.entries) {
        if row.kind == "delivery", let index = projected.lastIndex(where: { $0.entryID == row.entryID }) {
          projected.insert(row, at: index + 1)
        } else {
          projected.append(row)
        }
      }
    }
    if processEntryID.isEmpty, let liveStatusLabel, !liveStatusLabel.isEmpty {
      if let index = projected.lastIndex(where: { $0.kind == "duration" && $0.running }) {
        if projected[index].detail.isEmpty {
          projected[index].detail = liveStatusLabel
        }
      } else if let pendingSend,
                let index = projected.lastIndex(where: { $0.id == pendingSend.id + ":delivery" && $0.kind == "delivery" }),
                pendingSend.failed != true, pendingSend.phase != "unknown" {
        projected[index].text = liveStatusLabel
      } else if !projected.isEmpty {
        projected.append(ChatRow(
          id: "__live_status__:duration",
          entryID: "__live_status__",
          kind: "duration",
          text: liveStatusLabel,
          running: true
        ))
      }
    }
    for index in projected.indices where projected[index].kind == "attachments" {
      let entry = projected[index].entryID
      if projected[index].attachments.contains(where: { $0.localURI != nil }) {
        localAttachments[entry] = projected[index].attachments
      } else if let local = localAttachments[entry], local.count == projected[index].attachments.count {
        for item in projected[index].attachments.indices {
          let remote = projected[index].attachments[item]
          let convertedImage = local[item].image != nil && remote.image != nil
            && (local[item].fileName as NSString).deletingPathExtension == (remote.fileName as NSString).deletingPathExtension
          guard local[item].fileName == remote.fileName || convertedImage else { continue }
          projected[index].attachments[item].localURI = local[item].localURI
          projected[index].attachments[item].localID = local[item].id
        }
      }
    }
    if !localAttachments.isEmpty {
      let projectedEntryIDs = Set(projected.map(\.entryID))
      localAttachments = localAttachments.filter { projectedEntryIDs.contains($0.key) }
    }
    if ChatSendHandoff.hasAnyActive {
      projected = ChatPendingSend.hidingStatus(
        projected,
        inFlight: Set(projected.map(\.entryID).filter { ChatSendHandoff.isInFlight(id: $0) })
      )
    }
    // Keep a confirmed status in the layout while its height and opacity shrink.
    // Remove it only after the adjacent bubble has reached its final position.
    if !deliveryExits.isEmpty {
      let activeIDs = Set(projected.map(\.id))
      for id in deliveryExits.keys where activeIDs.contains(id) {
        deliveryExits[id] = nil
        rowHeights[id] = nil
      }
    }
    if hasPositionedContent && window != nil && !UIAccessibility.isReduceMotionEnabled {
      let hasOldDelivery = rows.values.contains { $0.kind == "delivery" }
      if hasOldDelivery {
        let activeIDs = Set(projected.map(\.id))
        for row in rows.values where row.kind == "delivery" && !activeIDs.contains(row.id) {
          guard let index = projected.lastIndex(where: { $0.entryID == row.entryID }) else { continue }
          if deliveryExits[row.id] == nil {
            let width = transcriptItemWidth
            let height = rowHeight(row, width: width)
            deliveryExits[row.id] = height
            rowHeights[row.id] = (height, 0, width)
          }
          if rowHeights[row.id] != nil { projected.insert(row, at: index + 1) }
        }
      }
    }
    if !deliveryExits.isEmpty {
      let projectedIDs = Set(projected.map(\.id))
      deliveryExits = deliveryExits.filter { projectedIDs.contains($0.key) }
    }
    let signedInUser = AuthSession.shared.snapshot.account?.user
    for index in projected.indices where !projected[index].author.isEmpty {
      if let agentAuthor = projected[index].agentAuthor {
        projected[index].authorName = agentAuthor.displayName
        projected[index].authorImage = ""
        if !agentAuthor.sessionId.isEmpty,
           agentAuthor.sessionId != operationCurrentID,
           let rawTitle = operationTitles[agentAuthor.sessionId]
        {
          projected[index].authorSourceNavigable = true
          projected[index].authorSourceTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
          projected[index].authorSourceNavigable = false
          projected[index].authorSourceTitle = ""
        }
        continue
      }
      let author = projected[index].author
      let memberID = author == ChatAuthors.unknownSender ? signedInUser?.id : author
      if let memberID, let member = members[memberID] {
        projected[index].authorName = member.name
        projected[index].authorImage = member.image ?? ""
      } else if let user = signedInUser, author == ChatAuthors.unknownSender || author == user.id {
        projected[index].authorName = user.name
        projected[index].authorImage = user.image ?? ""
      }
    }
    var nextBaselines: [String: (projectedAt: Double, durationMs: Int)] = [:]
    for row in projected where row.kind == "duration" && row.running {
      if let ms = row.workDurationMs {
        nextBaselines[row.id] = (projectedAt: now, durationMs: ms)
      }
    }
    workDurationBaselines = nextBaselines
    updateWorkDurationTimer(rows: projected)
    if tabClosed { projected = [] }
    let preHistoryCount = projected.count
    projected = prepareHistory(projected)
    if !tabClosed, processEntryID.isEmpty, !automationNotes.isEmpty {
      for note in automationNotes {
        projected.append(ChatRow(
          id: "__automation__:" + note.id,
          entryID: "__automation__",
          kind: "automation_note",
          text: note.title,
          detail: note.detail,
          automationNote: note
        ))
      }
    }
    let previous = rows
    let previousSectionIDs = committedSectionIDs
    let previousItemIDs = committedItemIDs
    let previousSectionByItemID = committedSectionByItemID
    let previousCachedHeights = cachedRowHeights
    let sameExactItemOrder = pendingSend == nil
      && !previousItemIDs.isEmpty
      && projected.count == previousItemIDs.count
      && zip(projected, previousItemIDs).allSatisfy { $0.id == $1 }
    let finalRetainedIDs: Set<String>? = sameExactItemOrder ? nil : Set(projected.map(\.id))
    if !sameExactItemOrder {
      if !expandedMessages.isEmpty || !expandedAttachments.isEmpty {
        let entryIDsToRetain = Set(projected.map(\.entryID))
        expandedMessages.formIntersection(entryIDsToRetain)
        expandedAttachments.formIntersection(entryIDsToRetain)
      }
      if let ids = finalRetainedIDs, preHistoryCount == projected.count {
        if !expandedPlans.isEmpty { expandedPlans.formIntersection(ids) }
        if !awaitingPlansOpened.isEmpty { awaitingPlansOpened.formIntersection(ids) }
      } else if !expandedPlans.isEmpty || !awaitingPlansOpened.isEmpty {
        let ids = finalRetainedIDs ?? Set(projected.map(\.id))
        expandedPlans.formIntersection(ids)
        awaitingPlansOpened.formIntersection(ids)
      }
    }
    let insertingHistory = previousHistoryStart != nil && previousHistoryStart != historyStartID
    // Starting/waiting for a page changes only the header, not the collection.
    if preparingHistory, projected.count == rows.count,
       projected.allSatisfy({ rows[$0.id] == $0 }) {
      applying = false
      updateHistoryHeader()
      return
    }
    let unreadAnchorTarget: (entryID: String, rowID: String)?
    if processEntryID.isEmpty, anchorUnreadLastUser, !projected.isEmpty,
       let lastUserEntryID = transcript.entries.last(where: { $0.role == "user" && !$0.isQueued })?.id,
       (!hasPositionedContent || (entriesSynchronized && lastUserEntryID != unreadAnchoredEntryID)),
       let targetRow = projected.first(where: { $0.entryID == lastUserEntryID }) {
      unreadAnchorTarget = (lastUserEntryID, targetRow.id)
      followsBottom = false
      trackingPausedByGesture = true
      anchoredUserID = nil
    } else {
      unreadAnchorTarget = nil
    }
    let liveEntryID = transcript.entries.last { $0.isRunning && (processEntryID.isEmpty || $0.id == processEntryID) }?.id
    let previousLive = self.liveEntryID
    let starting = previousLive == nil && liveEntryID != nil
    let nearTail = collection.contentSize.height - collection.bounds.height + collection.adjustedContentInset.bottom - previousOffset < CGFloat(ChatScroll.resumeDistance)
    let following = followsBottom || (starting && nearTail && !trackingPausedByGesture)
    followsBottom = following
    // Queue-promoted turns (native steer, interrupt-and-send, or FIFO drain)
    // land inline below the previous reply without jumping the viewport to a
    // blank reserved space.
    let delivered = ChatSendHandoff.hasAnyActive
      ? projected.last { $0.kind == "user" && $0.entryID != handoffID && ChatSendHandoff.isWaiting(id: $0.entryID) }
      : nil
    if delivered != nil {
      anchoredUserID = nil
    }
    let completing = previousLive != nil && liveEntryID == nil
    // A stale running reply can complete together with an entire newer history or
    // initial bulk sync. Only fold in place for a live completion at the tail.
    let folding = completing && hasPositionedContent && !insertingHistory && catchingUpEntries.isEmpty
      && deferredRows[previousLive ?? ""] == nil && processEntryID.isEmpty && window != nil
      && projected.last(where: { $0.entryID != "__automation__" })?.entryID == previousLive
    let containsRowID: (String) -> Bool = { id in
      if let finalRetainedIDs { return finalRetainedIDs.contains(id) }
      return previousSectionByItemID[id] != nil
    }
    let toggled = toggleAnchor.flatMap { id in containsRowID(id) ? id : nil }
    toggleAnchor = nil
    let anchorID = toggled ?? (folding && following
      ? projected.last(where: { $0.entryID == previousLive && $0.kind == "text" })?.id
      : collection.indexPathsForVisibleItems.sorted().compactMap { dataSource.itemIdentifier(for: $0) }.first(where: containsRowID))
    let anchor = anchorID.flatMap { id -> (String, CGFloat)? in
      guard let index = dataSource.indexPath(for: id), let frame = collection.layoutAttributesForItem(at: index)?.frame else { return nil }
      return (id, frame.minY - previousOffset)
    }
    if let finalRetainedIDs, finalRetainedIDs.count != projected.count {
      applying = false
      recordDuplicateRowError(in: projected)
      displayError = String(localized: "native.chat.error.transcript", bundle: .lody)
      return
    }
    if ChatHaptics.shouldNotifyTurnCompletion(
      previousLive: previousLive,
      nextLive: liveEntryID,
      processEntryID: processEntryID,
      inWindow: window != nil
    ) {
      turnFeedback.notificationOccurred(.success)
    }
    if liveEntryID != nil && processEntryID.isEmpty && window != nil && previousLive != liveEntryID {
      turnFeedback.prepare()
    }
    if replyHaptics.armed, let liveEntryID, processEntryID.isEmpty, window != nil, !catchingUpEntries.contains(liveEntryID) {
      let length = projected.reduce(0) { $1.entryID == liveEntryID && $1.kind == "text" ? $0 + $1.text.utf8.count : $0 }
      let before = replyText?.entryID == liveEntryID ? replyText?.length ?? 0 : 0
      if length > before { replyHaptics.textGrew() }
      replyText = (liveEntryID, length)
    } else {
      replyText = nil
    }
    self.liveEntryID = liveEntryID
    if !deferredRows.isEmpty, sameExactItemOrder,
       projected.allSatisfy({ previous[$0.id] == $0 }) {
      applying = false
      updateBottomButton()
      return
    }
    if catchingUpEntries.isEmpty {
      if !store.nonAnimatedRows.isEmpty { store.nonAnimatedRows.removeAll() }
    } else {
      store.nonAnimatedRows = Set(projected.filter { catchingUpEntries.contains($0.entryID) }.map(\.id))
    }
    var changedRows: [ChatRow] = []
    var changedRowIDs = Set<String>()
    var anyKindChanged = false
    if sameExactItemOrder {
      for row in projected {
        if let old = previous[row.id], old == row { continue }
        rowVersionCounter += 1
        rowVersions[row.id] = rowVersionCounter
        changedRows.append(row)
        changedRowIDs.insert(row.id)
        if previous[row.id]?.kind != row.kind { anyKindChanged = true }
      }
    } else {
      var nextRowVersions: [String: Int] = [:]
      nextRowVersions.reserveCapacity(projected.count)
      for row in projected {
        if let old = previous[row.id], old == row, let existingVersion = rowVersions[row.id] {
          nextRowVersions[row.id] = existingVersion
        } else {
          rowVersionCounter += 1
          nextRowVersions[row.id] = rowVersionCounter
          changedRows.append(row)
          if previous[row.id] != nil { changedRowIDs.insert(row.id) }
        }
      }
      rowVersions = nextRowVersions
      anyKindChanged = true
    }
    prepareRowHeights(changedRows, retainedIDs: finalRetainedIDs, previous: previous, animate: !folding && delivered == nil)
    for (id, height) in deliveryExits where rowHeights[id] == nil {
      rowHeights[id] = (height, 0, transcriptItemWidth)
    }
    if sameExactItemOrder {
      retiringRows = [:]
      for row in changedRows { rows[row.id] = row }
    } else {
      retiringRows = previous
      rows = Dictionary(projected.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    }
    hasStreamingRows = liveEntryID != nil || projected.contains(where: \.streaming)
    if !sameExactItemOrder || anyKindChanged {
      var nextPreviousKinds: [String: String] = [:]
      nextPreviousKinds.reserveCapacity(projected.count)
      var prevRowKind: String?
      for row in projected {
        if let prevRowKind { nextPreviousKinds[row.id] = prevRowKind }
        prevRowKind = row.kind
      }
      previousKindByRowID = nextPreviousKinds
    }
    if !sameExactItemOrder || liveEntryID != previousLive {
      var finishedAssistantIDs = Set<String>()
      for entry in transcript.entries where entry.role == "assistant" && entry.finished && entry.holdOpen != true {
        finishedAssistantIDs.insert(entry.id)
      }
      var nextCopyable = Set<String>()
      for row in projected where row.kind == "text" && !row.text.isEmpty && finishedAssistantIDs.contains(row.entryID) {
        nextCopyable.insert(row.entryID)
      }
      copyableEntryIDs = nextCopyable
    }
    let settlingDelivery: Bool
    if !sameExactItemOrder && hasPositionedContent && window != nil && !insertingHistory && catchingUpEntries.isEmpty {
      let entryIDsToRetain = Set(projected.map(\.entryID))
      settlingDelivery = previous.values.contains { row in row.kind == "delivery" && rows[row.id] == nil && entryIDsToRetain.contains(row.entryID) }
    } else {
      settlingDelivery = false
    }
    if let finalRetainedIDs {
      measurements = measurements.filter { finalRetainedIDs.contains($0.key) }
      attributedTextCache = attributedTextCache.filter { finalRetainedIDs.contains($0.key) }
      cachedRowHeights = cachedRowHeights.filter { finalRetainedIDs.contains($0.key) }
      store.retain(finalRetainedIDs)
    }
    let nextSectionIDs: [String]
    let nextSectionItems: [[String]]
    let nextItemIDs: [String]
    let nextSectionByItemID: [String: String]
    if sameExactItemOrder {
      nextSectionIDs = previousSectionIDs
      nextSectionItems = committedSectionItems
      nextItemIDs = previousItemIDs
      nextSectionByItemID = previousSectionByItemID
    } else {
      let grouped = Dictionary(grouping: projected, by: \.entryID)
      var seenEntryIDs = Set<String>()
      var entryIDs = projected.map(\.entryID).filter { seenEntryIDs.insert($0).inserted }
      if let pendingSend, !entryIDs.contains(pendingSend.id) { entryIDs.append(pendingSend.id) }
      var builtSectionIDs: [String] = []
      builtSectionIDs.reserveCapacity(entryIDs.count)
      var builtSectionItems: [[String]] = []
      builtSectionItems.reserveCapacity(entryIDs.count)
      var builtItemIDs: [String] = []
      builtItemIDs.reserveCapacity(projected.count)
      var builtSectionByItemID: [String: String] = [:]
      builtSectionByItemID.reserveCapacity(projected.count)
      for id in entryIDs {
        guard let entryRows = grouped[id], !entryRows.isEmpty else { continue }
        if let duration = entryRows.firstIndex(where: { $0.kind == "duration" }) {
          // The local timer already occupies the reply section. Server takeover
          // replaces its contents without moving the timer across section insets.
          if duration > 0 {
            let beforeIDs = entryRows[..<duration].map(\.id)
            builtSectionIDs.append(id)
            builtSectionItems.append(beforeIDs)
            builtItemIDs.append(contentsOf: beforeIDs)
            for itemID in beforeIDs { builtSectionByItemID[itemID] = id }
          }
          let replySection = entryRows[duration].id
          let afterIDs = entryRows[duration...].map(\.id)
          builtSectionIDs.append(replySection)
          builtSectionItems.append(afterIDs)
          builtItemIDs.append(contentsOf: afterIDs)
          for itemID in afterIDs { builtSectionByItemID[itemID] = replySection }
        } else {
          let allIDs = entryRows.map(\.id)
          builtSectionIDs.append(id)
          builtSectionItems.append(allIDs)
          builtItemIDs.append(contentsOf: allIDs)
          for itemID in allIDs { builtSectionByItemID[itemID] = id }
        }
      }
      nextSectionIDs = builtSectionIDs
      nextSectionItems = builtSectionItems
      nextItemIDs = builtItemIDs
      nextSectionByItemID = builtSectionByItemID
    }
    committedSectionIDs = nextSectionIDs
    committedSectionItems = nextSectionItems
    committedItemIDs = nextItemIDs
    committedSectionByItemID = nextSectionByItemID
    var toReload: [String] = []
    var toReconfigure: [String] = []
    for row in projected where changedRowIDs.contains(row.id) {
      guard let previousSection = previousSectionByItemID[row.id], let old = previous[row.id] else { continue }
      let changedCellKind = Self.cellKind(for: old) != Self.cellKind(for: row)
      let changedSection = previousSection != nextSectionByItemID[row.id]
      if changedCellKind || changedSection {
        toReload.append(row.id)
      } else {
        toReconfigure.append(row.id)
      }
    }
    empty.isHidden = displayError != nil || (!tabClosed && !projected.isEmpty)
    let hasTrailingCardBelowStreaming = Self.hasTrailingCardAfterStreamingRow(projected)
    let wasAtBottom = !hasPositionedContent || previousBottomOffset - previousOffset <= 2
    let updateLayout = { [self] in
      // Queue/attachment removal changes the composer's intrinsic height and
      // therefore the scroll inset used to calculate the flight destination.
      self.layoutIfNeeded()
      self.collection.collectionViewLayout.invalidateLayout()
      self.collection.layoutIfNeeded()
      self.updateBottomInset()
      if let target = unreadAnchorTarget {
        self.pinTrailingCardToBottom = false
        self.positionUnreadAnchor(entryID: target.entryID, rowID: target.rowID)
      } else {
        if self.anchorUnreadLastUser, self.entriesSynchronized, !projected.isEmpty {
          self.anchorUnreadLastUser = false
          self.unreadAnchoredEntryID = nil
        }
        let pinTrailingCard = self.followsBottom
          && !folding
          && self.sendScroll == nil
          && !self.collection.isDragging
          && !self.collection.isDecelerating
          && hasTrailingCardBelowStreaming
          && wasAtBottom
        self.pinTrailingCardToBottom = pinTrailingCard
        if pinTrailingCard {
          self.collection.setContentOffset(CGPoint(x: 0, y: self.bottomOffset), animated: false)
        } else {
          if !folding || !self.followsBottom { self.restoreAnchor(anchor) }
          if !self.followsBottom, let (id, offset) = anchor, let index = self.dataSource.indexPath(for: id), let frame = self.collection.layoutAttributesForItem(at: index)?.frame {
            self.historyAnchorError = max(self.historyAnchorError, abs(frame.minY - self.collection.contentOffset.y - offset))
          }
          if self.followsBottom { self.scrollToBottom() }
        }
      }
      if !projected.isEmpty { self.hasPositionedContent = true }
      if !self.rowHeights.isEmpty { self.startMotion() }
      self.updateBottomButton()
      self.deliverPendingContent()
    }
    let finish = { [weak self] in
      // UIKit may invoke snapshot completion before its apply call returns.
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        if folding { ChatContextViewProbe.checkHitTesting() }
        self.recordHistoryCommit()
        self.streamPerformanceProbe?.commit(milliseconds: (CACurrentMediaTime() - commitStart) * 1000)
        self.applying = false
        self.retiringRows.removeAll()
        self.markdownSelectionsDirty = true
        self.refreshMarkdownSelections()
        self.scrollToEditedMessage()
        self.catchingUpEntries.removeAll()
        self.store.nonAnimatedRows.removeAll()
        self.updateDeferredStreams()
        self.refreshFind()
        self.updateHistoryHeader()
        self.syncShareSelectionToolbar()
        self.refreshVisibleShareSelections()
        self.prefetchHistoryIfNeeded()
        self.deliverPendingContent()
        if let tail = projected.last(where: { $0.streaming }) {
          self.renderTailLength = self.store.tailLength(id: tail.id)
        }
        if self.needsApply || self.needsTextRefresh {
          self.drainChatUpdates()
        } else {
          self.imagePreview?.updateItems(ChatImageGallery.items(from: projected))
        }
      }
    }
    // Fast incremental path for live streaming commits where snapshot structure is unchanged and
    // only text/thought/duration rows updated: update visible cells directly without building or
    // diffing an NSDiffableDataSourceSnapshot, and skip invalidateLayout when height is unchanged.
    let canFastUpdateMarkdown = hasPositionedContent
      && !folding && !insertingHistory && catchingUpEntries.isEmpty
      && previousSectionIDs == nextSectionIDs
      && previousItemIDs == nextItemIDs
      && toReload.isEmpty
      && !toReconfigure.isEmpty
      && toReconfigure.allSatisfy { id in
        guard let kind = rows[id]?.kind else { return false }
        return kind == "text" || kind == "thought" || kind == "duration"
      }
    if canFastUpdateMarkdown {
      let itemWidth = transcriptItemWidth
      var anyHeightChanged = !rowHeights.isEmpty
      for id in toReconfigure {
        guard let row = rows[id] else { continue }
        if row.kind == "duration" {
          let oldHeight = previousCachedHeights[id]?.height
          let nextHeight = rowHeight(row, width: itemWidth)
          if oldHeight == nil || abs(nextHeight - oldHeight!) > 0.5 {
            anyHeightChanged = true
          }
          if let index = dataSource.indexPath(for: id),
             let cell = collection.cellForItem(at: index) as? ChatCell {
            cell.updateDuration(row)
          }
          continue
        }
        let secondary = row.kind == "thought"
        let textWidth = ChatCell.textWidth(row, width: itemWidth)
        let markdown = store.view(id: id, text: row.text, secondary: secondary, streaming: row.streaming, width: textWidth)
        let nextHeight = rowHeight(row, width: itemWidth)
        let oldHeight = previousCachedHeights[id]?.height
        if oldHeight == nil || abs(nextHeight - oldHeight!) > 0.5 {
          anyHeightChanged = true
        }
        if let index = dataSource.indexPath(for: id),
           let cell = collection.cellForItem(at: index) as? ChatMarkdownCell {
          cell.onLink = { [weak self] in self?.openMessageLink($0) }
          cell.configure(row, markdown: markdown, previousKind: previousKindByRowID[id])
          if shareSelection != nil || hasUsedShareSelection {
            applyShareSelection(to: cell, row: row)
          }
          if !anyHeightChanged {
            cell.setNeedsLayout()
            cell.layoutIfNeeded()
          }
        }
      }
      let pinTrailingCard = self.followsBottom
        && !folding
        && self.sendScroll == nil
        && !self.collection.isDragging
        && !self.collection.isDecelerating
        && hasTrailingCardBelowStreaming
        && wasAtBottom
      self.pinTrailingCardToBottom = pinTrailingCard
      if anyHeightChanged {
        self.collection.collectionViewLayout.invalidateLayout()
        self.collection.layoutIfNeeded()
        self.updateBottomInset()
        if pinTrailingCard {
          self.collection.setContentOffset(CGPoint(x: 0, y: self.bottomOffset), animated: false)
        } else {
          if !self.followsBottom { self.restoreAnchor(anchor) }
          if self.followsBottom { self.scrollToBottom() }
        }
        if !self.rowHeights.isEmpty { self.startMotion() }
        self.updateBottomButton()
        self.deliverPendingContent()
      } else {
        if pinTrailingCard {
          self.collection.setContentOffset(CGPoint(x: 0, y: self.bottomOffset), animated: false)
        }
        updateBottomButton()
        deliverPendingContent()
      }
      finish()
      return
    }
    var snapshot = NSDiffableDataSourceSnapshot<String, String>()
    snapshot.appendSections(nextSectionIDs)
    for (sectionIndex, sectionID) in nextSectionIDs.enumerated() {
      let items = nextSectionItems[sectionIndex]
      if !items.isEmpty { snapshot.appendItems(items, toSection: sectionID) }
    }
    if !toReload.isEmpty { snapshot.reloadItems(toReload) }
    if !toReconfigure.isEmpty { snapshot.reconfigureItems(toReconfigure) }
    if folding && !UIAccessibility.isReduceMotionEnabled {
      UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseInOut]) {
        self.dataSource.apply(snapshot, animatingDifferences: true, completion: finish)
        updateLayout()
      }
    } else if folding || (settlingDelivery && UIAccessibility.isReduceMotionEnabled) {
      UIView.transition(with: collection, duration: 0.12, options: [.transitionCrossDissolve]) {
        self.dataSource.apply(snapshot, animatingDifferences: false)
        updateLayout()
      } completion: { _ in finish() }
    } else if insertingHistory || !catchingUpEntries.isEmpty {
      // Resolve the viewport inside UIKit's update, before the first new frame.
      historyLayoutAnchor = anchor
      UIView.performWithoutAnimation {
        dataSource.apply(snapshot, animatingDifferences: true) {
          updateLayout()
          self.historyLayoutAnchor = nil
          finish()
        }
      }
    } else {
      dataSource.apply(snapshot, animatingDifferences: false) {
        updateLayout()
        finish()
      }
    }
  }

  private func recordTranscriptDecodeError(_ error: Error) {
    let code: String
    if let decoding = error as? DecodingError {
      switch decoding {
      case .typeMismatch: code = "decode_type_mismatch"
      case .keyNotFound: code = "decode_key_not_found"
      case .valueNotFound: code = "decode_value_not_found"
      case .dataCorrupted: code = "decode_data_corrupted"
      @unknown default: code = "decode_unknown"
      }
    } else if (error as NSError).domain == "LodyChat" {
      code = (error as NSError).code == 2 ? "duplicate_item_id" : "duplicate_entry_id"
    } else {
      code = "decode_unknown"
    }
    var fields = ["syncCode": code]
    if !imageSession.isEmpty { fields["session"] = DiagnosticsStore.correlation(imageSession) }
    DiagnosticsStore.shared.record("session-sync", "transcript_decode_failed", fields: fields)
  }

  private func recordDuplicateRowError(in projected: [ChatRow]) {
    var seen: Set<String> = []
    let duplicateKind = projected.first { !seen.insert($0.id).inserted }?.kind ?? "other"
    let normalizedKind = duplicateKind
      .lowercased()
      .map { ($0.isASCII && ($0.isLetter || $0.isNumber)) ? String($0) : "_" }
      .joined()
    let syncCode = DiagnosticsStore.syncCode("duplicate_row_" + normalizedKind) ?? "duplicate_row_other"
    var fields = ["syncCode": syncCode, "count": String(projected.count)]
    if !imageSession.isEmpty { fields["session"] = DiagnosticsStore.correlation(imageSession) }
    DiagnosticsStore.shared.record("session-sync", "transcript_duplicate_row", fields: fields)
  }

  func updateWorkDurationTimer(rows: [ChatRow]) {
    let needsTimer = window != nil
      && UIApplication.shared.applicationState == .active
      && ChatWorkDuration.needsTimer(rows)
    guard needsTimer else {
      workDurationTimer?.invalidate()
      workDurationTimer = nil
      return
    }
    guard workDurationTimer == nil else { return }
    let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tickWorkDuration() }
    }
    timer.tolerance = 0.1
    workDurationTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  @discardableResult
  func tickWorkDuration(now: Double = Date().timeIntervalSince1970 * 1000) -> Bool {
    guard window != nil, !applying else { return false }
    let runningIDs = rows.values
      .filter { $0.kind == "duration" && $0.running && $0.workDurationMs != nil }
      .map(\.id)
    guard !runningIDs.isEmpty else {
      workDurationTimer?.invalidate()
      workDurationTimer = nil
      return false
    }
    var updatedAny = false
    for id in runningIDs {
      guard var row = rows[id] else { continue }
      let baseline: (projectedAt: Double, durationMs: Int)
      if let existing = workDurationBaselines[id] {
        baseline = existing
      } else {
        let fallback = (projectedAt: now, durationMs: row.workDurationMs ?? 0)
        workDurationBaselines[id] = fallback
        baseline = fallback
      }
      let nextMs = max(0, baseline.durationMs + Int(max(0, now - baseline.projectedAt)))
      let nextText = ChatWorkDuration.title(nextMs, running: true)
      let textChanged = row.text != nextText
      row.workDurationMs = nextMs
      row.text = nextText
      rows[id] = row
      if textChanged {
        updatedAny = true
        rowVersionCounter += 1
        rowVersions[id] = rowVersionCounter
        if let indexPath = dataSource?.indexPath(for: id),
           let cell = collection.cellForItem(at: indexPath) as? ChatCell {
          cell.updateDuration(row)
        }
      }
    }
    return updatedAny
  }
}

private func textColor(for row: ChatRow) -> UIColor {
  if row.kind == "chat_failed" { return .systemRed }
  // No warning orange in a conversation (failed steps look like any other).
  if row.kind == "changes" || row.kind == "file" || (row.kind == "summary" && row.running) { return .lodyAccent }
  if row.kind == "user" { return .label }
  return .secondaryLabel
}

extension LodyChatView {
  /// Keep the displayed boundary by entry ID so live appends do not evict history.
  /// Only the next page is measured; UIKit text measurement stays on main.
  func prepareHistory(_ projected: [ChatRow]) -> [ChatRow] {
    historyPreparation?.cancel()
    historyPreparation = nil
    let entryIDs = projected.reduce(into: [String]()) { ids, row in
      if ids.last != row.entryID { ids.append(row.entryID) }
    }
    historyFirstID = entryIDs.first
    guard !entryIDs.isEmpty else {
      historyStartID = nil
      historyTargetID = nil
      preparingHistory = false
      hasEarlierHistory = remoteHasEarlierHistory
      hasPagedHistory = remoteHasEarlierHistory
      return projected
    }
    let retainedStart = historyStartID.flatMap { entryIDs.firstIndex(of: $0) }
    let start = retainedStart ?? max(0, entryIDs.count - 50)
    historyStartID = entryIDs[start]
    hasEarlierHistory = start > 0 || remoteHasEarlierHistory
    hasPagedHistory = hasEarlierHistory || (retainedStart != nil && hasPagedHistory)
    let width = transcriptItemWidth
    if width != historyWidth {
      preparedHistory.removeAll()
      historyWidth = width
    }
    if preparingHistory {
      let target = min(start, historyTargetID.flatMap { entryIDs.firstIndex(of: $0) } ?? max(0, start - 50))
      historyTargetID = entryIDs[target]
      let page = Set(entryIDs[target..<start])
      let remaining = projected.filter { page.contains($0.entryID) && preparedHistory[$0.id] != $0 }
      if remaining.isEmpty && !historyScrollIsMoving {
        historyStartID = historyTargetID
        historyTargetID = nil
        preparingHistory = false
        preparedHistory.removeAll()
        hasEarlierHistory = target > 0 || remoteHasEarlierHistory
      } else if !remaining.isEmpty, window != nil {
        prepareHistorySlice(remaining, index: 0, width: width)
      }
    }
    let boundary = projected.firstIndex { $0.entryID == historyStartID } ?? 0
    return Array(projected[boundary...])
  }

  var historyScrollIsMoving: Bool {
    collection.isTracking || collection.isDecelerating || scrollingToTop
  }

  func commitPreparedHistory() {
    if preparingHistory { applyRows() }
  }

  func loadEarlierHistory() {
    guard hasEarlierHistory, !preparingHistory, !applying, window != nil else { return }
    if historyStartID == historyFirstID, remoteHasEarlierHistory {
      guard !remoteHistoryLoading else { return }
      onLoadEarlierHistory()
      return
    }
    pauseTracking()
    preparingHistory = true
    applyRows()
  }

  func prefetchHistoryIfNeeded() {
    guard !findPresented, !followsBottom, hasPositionedContent,
          collection.contentOffset.y + collection.adjustedContentInset.top < collection.bounds.height else { return }
    loadEarlierHistory()
  }

  func updateHistoryHeader() {
    for case let header as ChatHistoryHeader in collection.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionHeader) {
      header.configure(loading: preparingHistory || remoteHistoryLoading, hasEarlier: hasEarlierHistory)
    }
  }

  private func prepareHistorySlice(_ rows: [ChatRow], index: Int, width: CGFloat) {
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.window != nil else { return }
      self.historyPreparation = nil
      guard self.transcriptItemWidth == width else {
        self.applyRows()
        return
      }
      let started = CACurrentMediaTime()
      let deadline = started + 0.004
      var next = index
      // ponytail: one row can exceed the budget; block-level measurement is the
      // next step if individual huge messages dominate, rather than history size.
      repeat {
        let row = rows[next]
        let previousKind = next > 0 ? rows[next - 1].kind : nil
        _ = self.rowHeight(row, width: width, previousKind: previousKind)
        self.preparedHistory[row.id] = row
        next += 1
      } while next < rows.count && CACurrentMediaTime() < deadline
      self.historySliceTimes.append((CACurrentMediaTime() - started) * 1000)
      if next == rows.count {
        if !self.historyScrollIsMoving { self.applyRows() }
      } else {
        self.prepareHistorySlice(rows, index: next, width: width)
      }
    }
    historyPreparation = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.008, execute: work)
  }

  func recordHistoryCommit() {
    guard transcript.entries.first?.id == "perf-0", historyLoadStarted > 0 else { return }
    let elapsed = (CACurrentMediaTime() - historyLoadStarted) * 1000
    if historyFirstContent == 0, !rows.isEmpty {
      historyFirstContent = elapsed
      historyFirstRows = rows.count
    }
    if !preparingHistory, historyPages.last?["rows"] as? Int != rows.count {
      historyPages.append(["rows": rows.count, "firstEntry": historyStartID ?? "", "elapsedMs": elapsed])
    }
    guard !preparingHistory, !hasEarlierHistory, rows.count == 15_000 else { return }
    let report: [String: Any] = [
      "firstContentMs": historyFirstContent, "firstRows": historyFirstRows,
      "completeMs": elapsed, "rows": rows.count,
      "sliceMs": historySliceTimes, "pages": historyPages, "anchorError": historyAnchorError,
      "metric": "Native entries prop to layout completion; excludes JS fixture creation",
    ]
    if let data = try? JSONSerialization.data(withJSONObject: report, options: .sortedKeys) {
      try? data.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("lody-chat-loading.json"), options: .atomic)
    }
    historyLoadStarted = 0
  }
}
