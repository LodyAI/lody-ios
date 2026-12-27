import UIKit

/// Dragging a conversation onto the page references it in the composer (web
/// `SessionMentionDropLayer` over the whole conversation column). Sources: Home's lists, the Tabs
/// panel and the related-conversations sheet; on iPhone a second finger opens the conversation
/// while the first one holds the drag.
extension SessionController {
  func installReferenceDrop() {
    guard referenceDrop == nil else { return }
    let target = SessionReferenceDropTarget(host: chat)
    target.verdict = { [weak self] drag in self?.referenceDropVerdict(drag) ?? .readOnly }
    target.insert = { [weak self] drags, point in
      guard let self else { return false }
      let composer = self.chat.composer
      let inInput = self.chat.convert(point, to: composer.input)
      return composer.insertDroppedReferences(drags.map(\.segment), at: inInput)
    }
    // Desktop's drop layer covers the conversation column, not its header: from below the page
    // header to the composer's bottom edge, inside the safe area.
    target.area = { [weak self] in
      guard let self else { return .zero }
      let chat = self.chat
      let safe = chat.safeAreaInsets
      var bottom = safe.bottom
      if !chat.composer.isHidden, chat.composer.window != nil {
        bottom = max(0, chat.bounds.maxY - chat.composer.convert(chat.composer.bounds, to: chat).maxY)
      }
      return UIEdgeInsets(top: safe.top + chat.pageHeaderHeight, left: safe.left, bottom: bottom, right: safe.right)
    }
    target.onEnd = { [weak self] in
      guard let self, let host = (self.parent ?? self).view,
            let overlay = ChatTabsOverlay.shown(in: host), !overlay.isUserInteractionEnabled else { return }
      overlay.close()
    }
    target.attach(to: chat.composer.input)
    referenceDrop = target
  }

  private func referenceDropVerdict(_ drag: SessionReferenceDrag) -> SessionReferenceDropVerdict {
    let state = source.state
    let composer = chat.composer
    let editable = composer.acceptsDroppedReferences && !composer.isHidden && !chat.composerRetired
      && viewIfLoaded?.window != nil
    return SessionReferenceDropVerdict.of(
      drag, scope: state.key, current: sessionId, editable: editable,
      referenced: composer.input.referenceWireTokens,
      target: state.catalog.session(drag.sessionId), pendingIds: state.pendingSessionIds
    )
  }
}
