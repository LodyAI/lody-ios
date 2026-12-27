import LodyDesignSystem
import UIKit
import UniformTypeIdentifiers

/// A conversation dragged onto a conversation page to be referenced in its composer (web
/// `session-mention-drag.ts`). The drag stays inside the app: items carry the payload as their
/// `localObject` and register only an own-process data representation, never text or a URL, so
/// other apps cannot take it and the composer's own text drop never pastes it as text or as an
/// attachment.
struct SessionReferenceDrag: Codable, Equatable, Sendable {
  /// `SessionListState.key`: the account and workspace the conversation belongs to.
  let scope: String
  let sessionId: String
  let title: String
  /// The drag card's second line: the project, or Chat for a project-less conversation.
  var detail = ""

  static let typeIdentifier = ChatComposerInput.droppedReferenceType

  /// The wire token its chip sends, as the @ panel's `@session:<id>`.
  var token: String { "@session:" + sessionId }

  init(scope: String, sessionId: String, title: String, detail: String = "") {
    self.scope = scope
    self.sessionId = sessionId
    self.title = title
    self.detail = detail
  }

  /// A listed conversation that can be referenced: known to the catalog, not archived and not an
  /// Outbox creation the computer has not made yet (draft Tabs are not in the catalog either).
  init?(_ session: SessionItem?, state: SessionListState) {
    guard let session, !state.key.isEmpty, !session.id.isEmpty, !session.archived,
          !state.pendingSessionIds.contains(session.id) else { return nil }
    let detail = SessionRows.isChat(session.projectId)
      ? String(localized: "inbox.section.chat", bundle: .lody)
      : state.catalog.projects.first { $0.id == session.projectId }?.name ?? ""
    self.init(scope: state.key, sessionId: session.id, title: session.title, detail: detail)
  }

  /// The title the chip and the drag card show.
  var displayTitle: String {
    let title = self.title.trimmingCharacters(in: .whitespacesAndNewlines)
    return title.isEmpty ? String(localized: "session.operation.untitled", bundle: .lody) : title
  }

  /// The chip's label and portable copy text, exactly as choosing the conversation from the @ panel.
  var segment: ChatComposerSegment {
    let resolved = ChatMentionItem(path: sessionId, name: displayTitle, kind: "session", subtitle: "", insertText: token).resolvedReference
    return .reference(display: resolved.label ?? resolved.token, wire: resolved.token, copy: resolved.copyText)
  }

  func itemProvider() -> NSItemProvider {
    let provider = NSItemProvider()
    let data = try? JSONEncoder().encode(self)
    provider.registerDataRepresentation(forTypeIdentifier: Self.typeIdentifier, visibility: .ownProcess) { done in
      done(data, nil)
      return nil
    }
    provider.suggestedName = title
    return provider
  }

  /// The item for a UIKit source. Once lifted it flies as the drag card (desktop's row ghost),
  /// whatever the lifted row looked like.
  @MainActor func dragItem() -> UIDragItem {
    let item = UIDragItem(itemProvider: itemProvider())
    item.localObject = self
    item.previewProvider = { [self] in MainActor.assumeIsolated { self.dragPreview() } }
    return item
  }

  @MainActor func dragPreview() -> UIDragPreview {
    let card = SessionReferenceDragCard(self)
    let parameters = UIDragPreviewParameters()
    parameters.visiblePath = UIBezierPath(roundedRect: card.bounds, cornerRadius: SessionReferenceDragCard.radius)
    parameters.backgroundColor = .clear
    return UIDragPreview(view: card, parameters: parameters)
  }

  /// The conversations a drop session carries; empty for any other drag.
  @MainActor static func payloads(in session: UIDropSession) -> [SessionReferenceDrag] {
    guard session.localDragSession != nil else { return [] }
    return session.items.compactMap { $0.localObject as? SessionReferenceDrag }
  }
}

/// Whether a conversation page takes a dropped reference (web `SessionMentionDropLayer`).
enum SessionReferenceDropVerdict: Equatable, Sendable {
  case accept
  /// The composer cannot be edited (read-only member, archived or retired conversation).
  case readOnly
  /// Dragged from another account or workspace (another window).
  case otherWorkspace
  /// The conversation the composer sends to.
  case current
  /// Its chip is already in the prompt.
  case duplicate
  /// Archived, deleted or not created yet.
  case unavailable

  var accepts: Bool { self == .accept }

  /// What the drop overlay says over the page.
  var message: String {
    switch self {
    case .accept: return String(localized: "session.referenceDrop.accept", bundle: .lody)
    case .readOnly: return String(localized: "session.referenceDrop.readOnly", bundle: .lody)
    case .otherWorkspace: return String(localized: "session.referenceDrop.otherWorkspace", bundle: .lody)
    case .current: return String(localized: "session.referenceDrop.current", bundle: .lody)
    case .duplicate: return String(localized: "session.referenceDrop.duplicate", bundle: .lody)
    case .unavailable: return String(localized: "session.referenceDrop.unavailable", bundle: .lody)
    }
  }

  /// The verdict for one dragged conversation, ordered so the most specific refusal reads first.
  static func of(
    _ drag: SessionReferenceDrag, scope: String, current: String, editable: Bool,
    referenced: Set<String>, target: SessionItem?, pendingIds: [String]
  ) -> SessionReferenceDropVerdict {
    guard editable else { return .readOnly }
    guard !scope.isEmpty, drag.scope == scope else { return .otherWorkspace }
    guard drag.sessionId != current else { return .current }
    guard let target, !target.archived, !pendingIds.contains(drag.sessionId) else { return .unavailable }
    guard !referenced.contains(drag.token) else { return .duplicate }
    return .accept
  }

  /// Several dragged conversations: the accepted ones (each once), or the first refusal.
  static func resolve(
    _ drags: [SessionReferenceDrag], verdict: (SessionReferenceDrag) -> SessionReferenceDropVerdict
  ) -> (accepted: [SessionReferenceDrag], verdict: SessionReferenceDropVerdict) {
    var seen: Set<String> = []
    var accepted: [SessionReferenceDrag] = []
    var refusal: SessionReferenceDropVerdict?
    for drag in drags where seen.insert(drag.sessionId).inserted {
      let verdict = verdict(drag)
      if verdict.accepts { accepted.append(drag) } else if refusal == nil { refusal = verdict }
    }
    return (accepted, accepted.isEmpty ? (refusal ?? .unavailable) : .accept)
  }
}

/// The conversation page below its header as a drop target for dragged conversations: the area
/// shows the drop overlay while a drag is over it and inserts the accepted conversations as chips.
@MainActor
final class SessionReferenceDropTarget: NSObject, UIDropInteractionDelegate {
  private weak var host: UIView?
  private let overlay = SessionReferenceDropOverlay()
  private lazy var interaction = UIDropInteraction(delegate: self)
  private let feedback = UIImpactFeedbackGenerator(style: .light)
  /// The verdict for one dragged conversation against the page's composer right now.
  var verdict: (SessionReferenceDrag) -> SessionReferenceDropVerdict = { _ in .readOnly }
  /// Inserts the accepted conversations; `point` is the drop location in the host's coordinates.
  var insert: (_ drags: [SessionReferenceDrag], _ point: CGPoint) -> Bool = { _, _ in false }
  /// What of the host takes drops: everything but these insets (the page header above, the space
  /// below the composer). Drops elsewhere on the host are cancelled.
  var area: () -> UIEdgeInsets = { .zero }
  /// Called when a drag session ends (for example, to dismiss a panel that stepped aside).
  var onEnd: (() -> Void)?
  /// The verdict while a drag hovers the area, resolved when it enters: updates arrive every frame.
  private var hovering: SessionReferenceDropVerdict?
  private enum Surface { case host, input }
  private var hoveringSurfaces: Set<Surface> = []
  private var lastEndedSessionId: ObjectIdentifier?

  init(host: UIView) {
    self.host = host
    super.init()
    host.addInteraction(interaction)
  }

  /// Shares the same drop handling with a `UITextView` so its built-in text drop interaction does
  /// not swallow conversation references dragged directly onto the composer input.
  func attach(to textView: UITextView) {
    textView.textDropDelegate = self
  }

  private func resolve(_ session: UIDropSession) -> (accepted: [SessionReferenceDrag], verdict: SessionReferenceDropVerdict) {
    SessionReferenceDropVerdict.resolve(SessionReferenceDrag.payloads(in: session), verdict: verdict)
  }

  private func sessionIdentity(_ session: UIDropSession) -> ObjectIdentifier {
    session.localDragSession.map(ObjectIdentifier.init) ?? ObjectIdentifier(session)
  }

  /// Follows a hovering drag: the verdict inside the area (showing the overlay), nil outside it.
  private func track(_ session: UIDropSession, surface: Surface) -> SessionReferenceDropVerdict? {
    guard let host else { return nil }
    let id = sessionIdentity(session)
    if lastEndedSessionId == id { lastEndedSessionId = nil }
    let frame = host.bounds.inset(by: area())
    guard frame.width > 0, frame.height > 0, frame.contains(session.location(in: host)) else {
      leave(surface)
      return nil
    }
    hoveringSurfaces.insert(surface)
    if hovering == nil { feedback.prepare() }
    let verdict = hovering ?? resolve(session).verdict
    hovering = verdict
    overlay.render(verdict)
    overlay.show(in: host, frame: frame)
    return verdict
  }

  private func leave(_ surface: Surface) {
    hoveringSurfaces.remove(surface)
    guard hoveringSurfaces.isEmpty else { return }
    hovering = nil
    overlay.hide()
  }

  private func leaveAll() {
    hoveringSurfaces.removeAll()
    hovering = nil
    overlay.hide()
  }

  private func end(_ session: UIDropSession, surface: Surface) {
    leave(surface)
    let id = sessionIdentity(session)
    guard lastEndedSessionId != id else { return }
    lastEndedSessionId = id
    leaveAll()
    onEnd?()
  }

  private func perform(_ session: UIDropSession) {
    leaveAll()
    guard let host else { return }
    let resolved = resolve(session)
    guard !resolved.accepted.isEmpty, insert(resolved.accepted, session.location(in: host)) else { return }
    feedback.impactOccurred()
  }

  func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
    !SessionReferenceDrag.payloads(in: session).isEmpty
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter session: UIDropSession) {
    _ = track(session, surface: .host)
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
    guard let verdict = track(session, surface: .host) else { return UIDropProposal(operation: .cancel) }
    return UIDropProposal(operation: verdict.accepts ? .copy : .forbidden)
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) {
    leave(.host)
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) {
    end(session, surface: .host)
  }

  func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
    perform(session)
  }
}

extension SessionReferenceDropTarget: UITextDropDelegate {
  func textDroppableView(_ textDroppableView: UIView & UITextDroppable, proposalForDrop drop: UITextDropRequest) -> UITextDropProposal {
    guard !SessionReferenceDrag.payloads(in: drop.dropSession).isEmpty else {
      if drop.isSameView { return UITextDropProposal(operation: .move) }
      let providers = drop.dropSession.items.map(\.itemProvider)
      guard !providers.contains(where: ChatComposerInput.isDroppedReference) else {
        return UITextDropProposal(operation: .cancel)
      }
      let accepts = ChatAttachment.canPaste(providers)
        || drop.dropSession.canLoadObjects(ofClass: NSString.self)
        || drop.dropSession.hasItemsConforming(toTypeIdentifiers: [UTType.text.identifier, UTType.url.identifier])
      return UITextDropProposal(operation: accepts ? .copy : .cancel)
    }
    guard let verdict = track(drop.dropSession, surface: .input) else { return UITextDropProposal(operation: .cancel) }
    guard verdict.accepts else { return UITextDropProposal(operation: .forbidden) }
    let proposal = UITextDropProposal(operation: .copy)
    proposal.dropPerformer = .delegate
    proposal.dropProgressMode = .custom
    return proposal
  }

  func textDroppableView(_ textDroppableView: UIView & UITextDroppable, willPerformDrop drop: UITextDropRequest) {
    guard !SessionReferenceDrag.payloads(in: drop.dropSession).isEmpty else { return }
    perform(drop.dropSession)
  }

  func textDroppableView(_ textDroppableView: UIView & UITextDroppable, dropSessionDidEnter session: UIDropSession) {
    guard !SessionReferenceDrag.payloads(in: session).isEmpty else { return }
    _ = track(session, surface: .input)
  }

  func textDroppableView(_ textDroppableView: UIView & UITextDroppable, dropSessionDidExit session: UIDropSession) {
    guard !SessionReferenceDrag.payloads(in: session).isEmpty else { return }
    leave(.input)
  }

  func textDroppableView(_ textDroppableView: UIView & UITextDroppable, dropSessionDidEnd session: UIDropSession) {
    guard !SessionReferenceDrag.payloads(in: session).isEmpty else { return }
    end(session, surface: .input)
  }
}

/// The dragged conversation in flight, as desktop's row ghost: its title and project on an
/// elevated card, whatever its source looked like.
final class SessionReferenceDragCard: UIView {
  static let radius = LodyRadius.md
  static let maxWidth: CGFloat = 300
  private let title = UILabel()
  private let detail = UILabel()

  init(_ reference: SessionReferenceDrag) {
    super.init(frame: .zero)
    // The card flies outside the window's hierarchy: take the app's light or dark look explicitly.
    let traits = UIApplication.shared.connectedScenes.lazy.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.traitCollection
      ?? UITraitCollection.current
    overrideUserInterfaceStyle = traits.userInterfaceStyle
    backgroundColor = LodyUIColor.bgRaised
    layer.cornerRadius = Self.radius
    layer.cornerCurve = .continuous
    layer.borderWidth = 0.5
    layer.borderColor = UIColor.separator.resolvedColor(with: traits).cgColor
    title.font = LodyTextStyle.body.uiFont
    title.textColor = LodyUIColor.textPrimary
    title.text = reference.displayTitle
    detail.font = LodyTextStyle.footnote.uiFont
    detail.textColor = LodyUIColor.textSecondary
    detail.text = reference.detail
    detail.isHidden = reference.detail.isEmpty
    for label in [title, detail] {
      label.lineBreakMode = .byTruncatingTail
      addSubview(label)
    }
    let inner = Self.maxWidth - 2 * LodySpacing.md
    let titleSize = title.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude))
    let detailSize = detail.isHidden ? .zero : detail.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude))
    let width = min(Self.maxWidth, max(200, max(titleSize.width, detailSize.width) + 2 * LodySpacing.md))
    var y = LodySpacing.sm + 2
    title.frame = CGRect(x: LodySpacing.md, y: y, width: width - 2 * LodySpacing.md, height: titleSize.height)
    y = title.frame.maxY
    if !detail.isHidden {
      y += LodySpacing.xxs
      detail.frame = CGRect(x: LodySpacing.md, y: y, width: width - 2 * LodySpacing.md, height: detailSize.height)
      y = detail.frame.maxY
    }
    frame = CGRect(x: 0, y: 0, width: width, height: max(LodySize.listRow, y + LodySpacing.sm + 2))
  }
  required init?(coder: NSCoder) { fatalError() }
}

/// Web `ConversationDropOverlay`: a dashed accent outline over a light accent wash, inset from the
/// drop area, with a pill naming what the drop does (or why it is refused). It never takes touches.
final class SessionReferenceDropOverlay: UIView {
  let outline = CAShapeLayer()
  let pill = UIView()
  private let glyph = UIImageView(image: UIImage(systemName: "at"))
  private let label = UILabel()
  private var verdict: SessionReferenceDropVerdict = .accept
  private(set) var showing = false

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    accessibilityIdentifier = "session-reference-drop"
    outline.lineWidth = 2
    outline.lineDashPattern = [6, 6]
    layer.addSublayer(outline)
    pill.layer.cornerCurve = .continuous
    pill.layer.borderWidth = 1
    pill.layer.shadowColor = UIColor.black.cgColor
    pill.layer.shadowOpacity = 0.1
    pill.layer.shadowRadius = 3
    pill.layer.shadowOffset = CGSize(width: 0, height: 1)
    addSubview(pill)
    glyph.contentMode = .scaleAspectFit
    glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
    pill.addSubview(glyph)
    label.font = LodyTextStyle.bodyEmphasis.uiFont
    label.adjustsFontForContentSizeCategory = true
    label.lineBreakMode = .byTruncatingTail
    pill.addSubview(label)
    render(.accept)
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast, .preferredContentSizeCategory]) { (view: SessionReferenceDropOverlay, _) in
      view.render(view.verdict)
    }
  }
  required init?(coder: NSCoder) { fatalError() }

  func show(in host: UIView, frame: CGRect) {
    let attached = superview === host
    if !attached {
      removeFromSuperview()
      host.addSubview(self)
      showing = false
      alpha = 0
    }
    if self.frame != frame { self.frame = frame }
    host.bringSubviewToFront(self)
    guard !showing else { return }
    showing = true
    UIView.animate(withDuration: LodyMotion.fast, delay: 0, options: [.beginFromCurrentState]) { self.alpha = 1 }
  }

  func hide() {
    guard showing, superview != nil else { return }
    showing = false
    UIView.animate(withDuration: LodyMotion.fast, delay: 0, options: [.beginFromCurrentState], animations: { self.alpha = 0 }) { _ in
      if !self.showing { self.removeFromSuperview() }
    }
  }

  func render(_ verdict: SessionReferenceDropVerdict) {
    self.verdict = verdict
    let traits = traitCollection
    let dark = traits.userInterfaceStyle == .dark
    let tint = (verdict.accepts ? UIColor.lodyAccent : LodyUIColor.textTertiary).resolvedColor(with: traits)
    // Desktop: the outline at 55% (45% dark) and the wash at 12% (16% dark) of the accent.
    outline.strokeColor = tint.withAlphaComponent(dark ? 0.45 : 0.55).cgColor
    outline.fillColor = tint.withAlphaComponent(dark ? 0.16 : 0.12).cgColor
    pill.backgroundColor = UIColor.lodyBackground.resolvedColor(with: traits).withAlphaComponent(0.9)
    pill.layer.borderColor = tint.withAlphaComponent(0.25).cgColor
    glyph.tintColor = tint
    label.textColor = verdict.accepts ? LodyUIColor.textPrimary : LodyUIColor.textSecondary
    if label.text != verdict.message {
      label.text = verdict.message
      setNeedsLayout()
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    outline.frame = bounds
    let frame = bounds.insetBy(dx: LodySpacing.md, dy: LodySpacing.md)
    guard !frame.isNull, frame.width > 0, frame.height > 0 else {
      outline.path = nil
      pill.isHidden = true
      return
    }
    pill.isHidden = false
    let cornerRadius = min(16, min(frame.width, frame.height) / 2)
    outline.path = UIBezierPath(roundedRect: frame, cornerRadius: cornerRadius).cgPath
    let glyphSize = CGSize(width: 16, height: 16)
    let maxWidth = min(320, max(0, frame.width - 2 * LodySpacing.lg))
    let maxLabel = max(0, maxWidth - 2 * LodySpacing.lg - glyphSize.width - LodySpacing.sm)
    let labelSize = label.sizeThatFits(CGSize(width: maxLabel, height: .greatestFiniteMagnitude))
    let labelWidth = min(labelSize.width, maxLabel)
    let height = labelSize.height + 2 * LodySpacing.sm
    let width = min(frame.width, LodySpacing.lg + glyphSize.width + LodySpacing.sm + labelWidth + LodySpacing.lg)
    pill.frame = CGRect(x: frame.midX - width / 2, y: frame.midY - height / 2, width: width, height: height)
    pill.layer.cornerRadius = height / 2
    pill.layer.shadowPath = UIBezierPath(roundedRect: pill.bounds, cornerRadius: height / 2).cgPath
    glyph.frame = CGRect(x: LodySpacing.lg, y: (height - glyphSize.height) / 2, width: glyphSize.width, height: glyphSize.height)
    let availableLabel = max(0, width - glyph.frame.maxX - LodySpacing.sm - LodySpacing.lg)
    label.frame = CGRect(x: glyph.frame.maxX + LodySpacing.sm, y: (height - labelSize.height) / 2, width: min(labelWidth, availableLabel), height: labelSize.height)
  }
}
