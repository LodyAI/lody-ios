import UIKit

struct ChatFindMatch: Equatable {
  let rowID: String
  let ordinal: Int
}

extension LodyChatView {
  func setFindRequest(_ json: String) {
    guard json != lastFindRequest else { return }
    lastFindRequest = json
    guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return }
    guard object["open"] as? Bool == true else { closeFind(); return }
    openFind(query: object["query"] as? String ?? "", keyboard: object["keyboard"] as? Bool == true)
  }

  func openFind(query: String, keyboard: Bool) {
    layoutIfNeeded()
    if findBar.isHidden { findBar.alpha = 0 }
    findBar.isHidden = false
    findPresented = true
    if hasPositionedContent { pauseTracking() }
    findBar.field.text = query
    findFocusRequest = keyboard
    findNeedsInitialPosition = true
    findSelection = nil
    findBar.changed = { [weak self] in
      self?.findNeedsInitialPosition = true
      self?.findSelection = nil
      self?.refreshFind()
    }
    findBar.move = { [weak self] in self?.moveFind($0) }
    findBar.dismiss = { [weak self] in self?.closeFind() }
    setNeedsLayout()
    animateFind()
    if !updateDeferredStreams() { refreshFind() }
  }

  func closeFind() {
    guard findPresented else { return }
    layoutIfNeeded()
    findPresented = false
    findBar.field.resignFirstResponder()
    findMatches = []
    findSelection = nil
    findNeedsInitialPosition = false
    findFocusRequest = nil
    for view in findHighlightedViews.allObjects { ChatFindHighlight.apply(to: view, query: "", active: nil) }
    findHighlightedViews.removeAllObjects()
    setNeedsLayout()
    animateFind()
  }

  private func animateFind() {
    UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.25,
      delay: 0, options: [.beginFromCurrentState, .curveEaseInOut, .allowUserInteraction]) {
      self.findBar.alpha = self.findPresented ? 1 : 0
      self.layoutIfNeeded()
    } completion: { finished in
      if finished, !self.findPresented { self.findBar.isHidden = true }
    }
  }

  func layoutFind() {
    let height: CGFloat = findPresented ? findBar.preferredHeight : 0
    findBar.frame = CGRect(x: safeAreaInsets.left, y: safeAreaInsets.top + pageHeaderHeight,
      width: bounds.width - safeAreaInsets.left - safeAreaInsets.right, height: height)
    let topInset = pageHeaderHeight + height
    if collection.contentInset.top != topInset {
      let offset = collection.contentOffset
      collection.contentInset.top = topInset
      collection.contentOffset = offset
    }
    collection.verticalScrollIndicatorInsets.top = topInset
    if let keyboard = findFocusRequest, let window {
      findFocusRequest = nil
      if keyboard { findBar.field.becomeFirstResponder() }
      else { window.endEditing(true) }
    }
    refreshFindHighlights()
  }

  func refreshFind() {
    guard findPresented, !applying else { return }
    let query = (findBar.field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let ids = dataSource.snapshot().itemIdentifiers
    let oldSelection = findSelection
    findMatches = ids.flatMap { id -> [ChatFindMatch] in
      guard let row = rows[id], ["user", "text", "thought", "proposed_plan"].contains(row.kind) else { return [] }
      let text = SessionProse.text(row.text, role: row.kind == "user" ? "user" : "assistant")
      return TextSearch.ranges(in: text, query: query).indices.map { ChatFindMatch(rowID: id, ordinal: $0) }
    }
    if let oldSelection, findMatches.contains(oldSelection) { findSelection = oldSelection }
    else { findSelection = findMatches.last }
    findBar.update(current: findSelection.flatMap { findMatches.firstIndex(of: $0) }.map { $0 + 1 } ?? 0,
      total: findMatches.count, partial: hasEarlierHistory)
    refreshFindHighlights()
    if findNeedsInitialPosition, !ids.isEmpty {
      findNeedsInitialPosition = false
      // TODO: Extend the history window when supporting older search targets.
      // ponytail: navigate expanded rows in this window only; otherwise keep the latest result.
      if findSelection != nil { scrollToFind() }
    }
  }

  func moveFind(_ direction: Int) {
    guard !findMatches.isEmpty else { return }
    let current = findSelection.flatMap { findMatches.firstIndex(of: $0) } ?? 0
    findSelection = findMatches[(current + direction + findMatches.count) % findMatches.count]
    findBar.update(current: (findMatches.firstIndex(of: findSelection!) ?? 0) + 1,
      total: findMatches.count, partial: hasEarlierHistory)
    scrollToFind()
  }

  private func scrollToFind() {
    guard let match = findSelection, let index = dataSource.indexPath(for: match.rowID) else { return }
    pauseTracking()
    if rows[match.rowID]?.kind == "proposed_plan", expandedPlans.insert(match.rowID).inserted {
      rowHeights[match.rowID] = nil
      (collection.cellForItem(at: index) as? ChatPlanCell)?.expanded = true
      collection.collectionViewLayout.invalidateLayout()
    }
    layoutIfNeeded()
    collection.scrollToItem(at: index, at: .centeredVertically, animated: false)
    collection.layoutIfNeeded()
    refreshFindHighlights()
    if let cell = collection.cellForItem(at: index),
       let rect = ChatFindHighlight.apply(to: cell.contentView,
         query: (findBar.field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines), active: match.ordinal, reveal: true) {
      collection.scrollRectToVisible(cell.contentView.convert(rect, to: collection).insetBy(dx: 0, dy: -12), animated: false)
    }
  }

  func refreshFindHighlights() {
    guard findPresented else {
      if collection.layer.mask != nil {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        collection.layer.mask = nil
        CATransaction.commit()
      }
      return
    }
    // Clip behind search without changing scroll geometry during keyboard dismissal.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    findClip.backgroundColor = UIColor.black.cgColor
    findClip.frame = collection.bounds.inset(by: UIEdgeInsets(
      top: findBar.frame.maxY, left: 0, bottom: 0, right: 0))
    collection.layer.mask = findClip
    CATransaction.commit()
    let query = (findBar.field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    for cell in collection.visibleCells {
      guard let index = collection.indexPath(for: cell), let id = dataSource.itemIdentifier(for: index) else { continue }
      let searchable = rows[id].map { ["user", "text", "thought", "proposed_plan"].contains($0.kind) } == true
      findHighlightedViews.add(cell.contentView)
      ChatFindHighlight.apply(to: cell.contentView, query: searchable ? query : "",
        active: findSelection?.rowID == id ? findSelection?.ordinal : nil)
    }
  }

  func clearQuoteHighlights() {
    quoteJumpToken &+= 1
    quoteHighlightFadeTimer?.invalidate()
    quoteHighlightFadeTimer = nil
    quoteHighlightClearTimer?.invalidate()
    quoteHighlightClearTimer = nil
    for view in quoteHighlightedViews.allObjects {
      ChatQuoteHighlight.clear(from: view)
    }
    quoteHighlightedViews.removeAllObjects()
  }

  private func userRowSearchableText(_ row: ChatRow) -> String {
    let quoteRanges = row.references
      .filter { $0.kind == "message_quote" }
      .sorted { $0.start < $1.start }
    if quoteRanges.isEmpty { return row.text }
    let ns = row.text as NSString
    var result = ""
    var cursor = 0
    for ref in quoteRanges {
      let start = max(cursor, min(ref.start, ns.length))
      let end = max(start, min(ref.end, ns.length))
      if start > cursor {
        result += ns.substring(with: NSRange(location: cursor, length: start - cursor))
      }
      result += " "
      cursor = end
    }
    if cursor < ns.length {
      result += ns.substring(with: NSRange(location: cursor, length: ns.length - cursor))
    }
    return result
  }

  private func textContainsQuote(_ haystack: String, role: String, snapshot: String) -> Bool {
    let needleRaw = ChatQuoteHighlight.normalized(snapshot)
    let needlePlain = ChatQuoteHighlight.normalized(SessionProse.text(snapshot, role: "assistant"))
    guard !needleRaw.isEmpty || !needlePlain.isEmpty else { return false }
    let hayRaw = ChatQuoteHighlight.normalized(haystack)
    if !needleRaw.isEmpty, hayRaw.range(of: needleRaw, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
      return true
    }
    if !needlePlain.isEmpty, hayRaw.range(of: needlePlain, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
      return true
    }
    if role == "assistant", !needlePlain.isEmpty {
      let hayPlain = ChatQuoteHighlight.normalized(SessionProse.text(haystack, role: "assistant"))
      if hayPlain.range(of: needlePlain, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
        return true
      }
    }
    return false
  }

  private func findQuoteSourceRowID(_ snapshot: String, beforeRowID: String) -> String? {
    let ids = dataSource.snapshot().itemIdentifiers
    let endIndex = ids.firstIndex(of: beforeRowID) ?? ids.count
    guard endIndex > 0 else { return nil }
    for index in stride(from: endIndex - 1, through: 0, by: -1) {
      let id = ids[index]
      guard let row = rows[id] else { continue }
      if row.kind == "text" || row.kind == "proposed_plan" {
        if textContainsQuote(row.text, role: "assistant", snapshot: snapshot) {
          return id
        }
      } else if row.kind == "user" {
        let stripped = userRowSearchableText(row)
        if textContainsQuote(stripped, role: "user", snapshot: snapshot) {
          return id
        }
      }
    }
    var seenEntries = Set<String>()
    for index in stride(from: endIndex - 1, through: 0, by: -1) {
      let id = ids[index]
      guard let row = rows[id], row.kind == "text", seenEntries.insert(row.entryID).inserted else { continue }
      let entryRows = ids[0..<endIndex].compactMap { rowID -> (String, String)? in
        guard let candidate = rows[rowID], candidate.entryID == row.entryID, candidate.kind == "text" else { return nil }
        return (rowID, candidate.text)
      }
      if entryRows.count > 1,
         textContainsQuote(entryRows.map(\.1).joined(separator: "\n\n"), role: "assistant", snapshot: snapshot) {
        return entryRows.first?.0
      }
    }
    return nil
  }

  func scrollToQuoteSource(_ snapshot: String, fromRowID: String, fromEntryID: String) -> Bool {
    var targetRowID = findQuoteSourceRowID(snapshot, beforeRowID: fromRowID)

    // If the quoted passage lives inside a folded assistant turn, expand that turn first.
    if targetRowID == nil {
      let entries = transcript.entries
      let endIndex = entries.firstIndex(where: { $0.id == fromEntryID }) ?? entries.count
      if endIndex > 0 {
        for index in stride(from: endIndex - 1, through: 0, by: -1) {
          let entry = entries[index]
          guard entry.role == "assistant", !expandedWork.contains(entry.id) else { continue }
          let textItems = entry.items.compactMap { item -> String? in
            guard item.type == "text", let text = item.text, !text.isEmpty else { return nil }
            return text
          }
          let matched = textItems.contains { textContainsQuote($0, role: "assistant", snapshot: snapshot) }
            || (textItems.count > 1 && textContainsQuote(textItems.joined(separator: "\n\n"), role: "assistant", snapshot: snapshot))
          if matched {
            expandedWork.insert(entry.id)
            deferredRows.removeValue(forKey: entry.id)
            followsBottom = false
            applyRows()
            targetRowID = findQuoteSourceRowID(snapshot, beforeRowID: fromRowID)
            break
          }
        }
      }
    }

    guard let rowID = targetRowID, let index = dataSource.indexPath(for: rowID) else {
      return false
    }

    clearQuoteHighlights()
    let token = quoteJumpToken
    pauseTracking()
    // Expand a collapsed user bubble or proposed plan before scrolling & highlighting;
    // `applyRows()` would skip reconfiguring an unchanged `ChatRow`, so invalidate layout directly.
    if let targetRow = rows[rowID] {
      if targetRow.kind == "user", expandedMessages.insert(targetRow.entryID).inserted {
        rowHeights[rowID] = nil
        if let cell = collection.cellForItem(at: index) as? ChatCell {
          cell.expanded = true
          cell.setNeedsLayout()
        }
        collection.collectionViewLayout.invalidateLayout()
      } else if targetRow.kind == "proposed_plan", expandedPlans.insert(rowID).inserted {
        rowHeights[rowID] = nil
        if let cell = collection.cellForItem(at: index) as? ChatPlanCell {
          cell.expanded = true
          cell.setNeedsLayout()
        }
        collection.collectionViewLayout.invalidateLayout()
      }
    }
    revealAndHighlightQuote(rowID: rowID, snapshot: snapshot, token: token, remainingAttempts: 3)
    return true
  }

  private func revealAndHighlightQuote(rowID: String, snapshot: String, token: Int, remainingAttempts: Int) {
    guard quoteJumpToken == token, let index = dataSource.indexPath(for: rowID) else { return }
    layoutIfNeeded()
    collection.scrollToItem(at: index, at: .centeredVertically, animated: false)
    collection.layoutIfNeeded()

    guard let cell = collection.cellForItem(at: index) else {
      if remainingAttempts > 0 {
        DispatchQueue.main.async { [weak self] in
          self?.revealAndHighlightQuote(
            rowID: rowID,
            snapshot: snapshot,
            token: token,
            remainingAttempts: remainingAttempts - 1
          )
        }
      }
      return
    }

    if let targetRow = rows[rowID] {
      if let chatCell = cell as? ChatCell, targetRow.kind == "user" {
        chatCell.expanded = expandedMessages.contains(targetRow.entryID)
      } else if let planCell = cell as? ChatPlanCell, targetRow.kind == "proposed_plan" {
        planCell.expanded = expandedPlans.contains(rowID)
      }
    }
    cell.setNeedsLayout()
    cell.layoutIfNeeded()
    cell.contentView.layoutIfNeeded()
    quoteHighlightedViews.add(cell.contentView)
    if let rect = ChatQuoteHighlight.apply(to: cell.contentView, snapshot: snapshot, reveal: true) {
      _ = updateBottomInset()
      let targetRect = cell.contentView.convert(rect, to: collection)
      let topInset = collection.adjustedContentInset.top
      let bottomInset = collection.safeAreaInsets.bottom + composerInset
      let visibleHeight = max(1, collection.bounds.height - topInset - bottomInset)
      let padding = min(24, visibleHeight / 4)
      let visibleTop = collection.contentOffset.y + topInset + padding
      let visibleBottom = collection.contentOffset.y + topInset + visibleHeight - padding
      if targetRect.minY < visibleTop || targetRect.maxY > visibleBottom {
        let desiredY: CGFloat
        if targetRect.height + padding * 2 > visibleHeight {
          desiredY = targetRect.minY - topInset - padding
        } else {
          desiredY = targetRect.midY - topInset - visibleHeight / 2
        }
        let minOffset = -topInset
        let maxOffset = max(minOffset, bottomOffset)
        collection.setContentOffset(CGPoint(x: 0, y: min(maxOffset, max(minOffset, desiredY))), animated: false)
        updateBottomButton()
      }
    }
    quoteHighlightFadeTimer = Timer.scheduledTimer(withTimeInterval: 1.8, repeats: false) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, self.quoteJumpToken == token else { return }
        for view in self.quoteHighlightedViews.allObjects {
          ChatQuoteHighlight.fadeOut(in: view, duration: 0.5)
        }
        self.quoteHighlightClearTimer = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: false) { [weak self] _ in
          Task { @MainActor [weak self] in
            guard let self, self.quoteJumpToken == token else { return }
            self.clearQuoteHighlights()
          }
        }
      }
    }
  }
}
