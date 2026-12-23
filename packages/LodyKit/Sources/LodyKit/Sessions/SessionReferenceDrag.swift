import LodyDesignSystem
import UIKit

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

  static let typeIdentifier = ChatComposerInput.droppedReferenceType

  /// The wire token its chip sends, as the @ panel's `@session:<id>`.
  var token: String { "@session:" + sessionId }

  init(scope: String, sessionId: String, title: String) {
    self.scope = scope
    self.sessionId = sessionId
    self.title = title
  }

  /// A listed conversation that can be referenced: known to the catalog, not archived and not an
  /// Outbox creation the computer has not made yet (draft Tabs are not in the catalog either).
  init?(_ session: SessionItem?, state: SessionListState) {
    guard let session, !state.key.isEmpty, !session.id.isEmpty, !session.archived,
          !state.pendingSessionIds.contains(session.id) else { return nil }
    self.init(scope: state.key, sessionId: session.id, title: session.title)
  }

  /// The chip's label and portable copy text, exactly as choosing the conversation from the @ panel.
  var segment: ChatComposerSegment {
    var title = self.title.trimmingCharacters(in: .whitespacesAndNewlines)
    if title.isEmpty { title = String(localized: "session.operation.untitled", bundle: .lody) }
    let resolved = ChatMentionItem(path: sessionId, name: title, kind: "session", subtitle: "", insertText: token).resolvedReference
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

  @MainActor func dragItem() -> UIDragItem {
    let item = UIDragItem(itemProvider: itemProvider())
    item.localObject = self
    return item
  }

  /// The payload of a SwiftUI `onDrag` source, which cannot attach a local object. The source arms
  /// it when the drag lifts; drop targets read it while the drop session carries the type.
  @MainActor private(set) static var armed: SessionReferenceDrag?

  /// The provider for a SwiftUI `onDrag`, arming its payload for synchronous drop proposals.
  @MainActor func armedItemProvider() -> NSItemProvider {
    Self.armed = self
    return itemProvider()
  }

  @MainActor static func disarm() { armed = nil }

  /// The conversations a drop session carries; empty for any other drag.
  @MainActor static func payloads(in session: UIDropSession) -> [SessionReferenceDrag] {
    guard session.localDragSession != nil else { return [] }
    let local = session.items.compactMap { $0.localObject as? SessionReferenceDrag }
    if !local.isEmpty { return local }
    if let armed, session.items.count == 1, session.hasItemsConforming(toTypeIdentifiers: [typeIdentifier]) {
      return [armed]
    }
    return []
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

/// The whole conversation page as a drop target for dragged conversations: the page shows the
/// drop overlay while a drag is over it and inserts the accepted conversations as chips.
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
  /// Called when a drag session ends (for example, to dismiss a panel that stepped aside).
  var onEnd: (() -> Void)?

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

  func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
    !SessionReferenceDrag.payloads(in: session).isEmpty
  }

  /// The verdict while a drag hovers, resolved when it enters: updates arrive every frame.
  private var hovering: SessionReferenceDropVerdict?

  private func resolve(_ session: UIDropSession) -> (accepted: [SessionReferenceDrag], verdict: SessionReferenceDropVerdict) {
    SessionReferenceDropVerdict.resolve(SessionReferenceDrag.payloads(in: session), verdict: verdict)
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter session: UIDropSession) {
    guard let host else { return }
    feedback.prepare()
    let verdict = resolve(session).verdict
    hovering = verdict
    overlay.render(verdict)
    overlay.show(in: host)
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
    let verdict = hovering ?? resolve(session).verdict
    hovering = verdict
    overlay.render(verdict)
    return UIDropProposal(operation: verdict.accepts ? .copy : .forbidden)
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) {
    hovering = nil
    overlay.hide()
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) {
    hovering = nil
    overlay.hide()
    SessionReferenceDrag.disarm()
    onEnd?()
  }

  func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
    hovering = nil
    overlay.hide()
    guard let host else { return }
    let resolved = resolve(session)
    guard !resolved.accepted.isEmpty, insert(resolved.accepted, session.location(in: host)) else { return }
    feedback.impactOccurred()
  }
}

extension SessionReferenceDropTarget: UITextDropDelegate {
  func textDroppableView(_ textDroppableView: UIView & UITextDroppable, proposalForDrop drop: UITextDropRequest) -> UITextDropProposal {
    guard !SessionReferenceDrag.payloads(in: drop.dropSession).isEmpty else {
      return UITextDropProposal(operation: drop.isSameView ? .move : .copy)
    }
    let verdict = hovering ?? resolve(drop.dropSession).verdict
    hovering = verdict
    overlay.render(verdict)
    if let host { overlay.show(in: host) }
    guard verdict.accepts else { return UITextDropProposal(operation: .forbidden) }
    let proposal = UITextDropProposal(operation: .copy)
    proposal.dropPerformer = .delegate
    proposal.dropProgressMode = .custom
    return proposal
  }

  func textDroppableView(_ textDroppableView: UIView & UITextDroppable, willPerformDrop drop: UITextDropRequest) {
    guard !SessionReferenceDrag.payloads(in: drop.dropSession).isEmpty else { return }
    hovering = nil
    overlay.hide()
    guard let host else { return }
    let resolved = resolve(drop.dropSession)
    let point = drop.dropSession.location(in: host)
    guard !resolved.accepted.isEmpty, insert(resolved.accepted, point) else { return }
    feedback.impactOccurred()
  }

  func textDroppableView(_ textDroppableView: UIView & UITextDroppable, dropSessionDidEnter session: UIDropSession) {
    guard !SessionReferenceDrag.payloads(in: session).isEmpty, let host else { return }
    feedback.prepare()
    let verdict = resolve(session).verdict
    hovering = verdict
    overlay.render(verdict)
    overlay.show(in: host)
  }

  func textDroppableView(_ textDroppableView: UIView & UITextDroppable, dropSessionDidExit session: UIDropSession) {
    guard !SessionReferenceDrag.payloads(in: session).isEmpty else { return }
    hovering = nil
    overlay.hide()
  }

  func textDroppableView(_ textDroppableView: UIView & UITextDroppable, dropSessionDidEnd session: UIDropSession) {
    guard !SessionReferenceDrag.payloads(in: session).isEmpty else { return }
    hovering = nil
    overlay.hide()
    SessionReferenceDrag.disarm()
    onEnd?()
  }
}

/// Web `ConversationDropOverlay`: an accent outline inside the page's safe area with a pill naming
/// what the drop does. It never takes touches.
private final class SessionReferenceDropOverlay: UIView {
  private let outline = CAShapeLayer()
  private let pill = UIView()
  private let glyph = UIImageView(image: UIImage(systemName: "at"))
  private let label = UILabel()
  private var verdict: SessionReferenceDropVerdict = .accept

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    autoresizingMask = [.flexibleWidth, .flexibleHeight]
    accessibilityIdentifier = "session-reference-drop"
    outline.lineWidth = LodyStroke.focus
    outline.lineDashPattern = [6, 4]
    layer.addSublayer(outline)
    pill.backgroundColor = LodyUIColor.bgRaised
    pill.layer.cornerCurve = .continuous
    pill.layer.shadowColor = UIColor.black.cgColor
    pill.layer.shadowOpacity = 0.12
    pill.layer.shadowRadius = 12
    pill.layer.shadowOffset = CGSize(width: 0, height: 4)
    addSubview(pill)
    glyph.contentMode = .scaleAspectFit
    glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: LodyTextStyle.subhead.uiFont)
    pill.addSubview(glyph)
    label.font = LodyTextStyle.subhead.uiFont
    label.adjustsFontForContentSizeCategory = true
    label.lineBreakMode = .byTruncatingTail
    pill.addSubview(label)
    render(.accept)
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast, .preferredContentSizeCategory]) { (view: SessionReferenceDropOverlay, _) in
      view.render(view.verdict)
    }
  }
  required init?(coder: NSCoder) { fatalError() }

  func show(in host: UIView) {
    if superview !== host {
      removeFromSuperview()
      frame = host.bounds
      host.addSubview(self)
    }
    host.bringSubviewToFront(self)
    alpha = 0
    UIView.animate(withDuration: LodyMotion.fast) { self.alpha = 1 }
  }

  func hide() {
    guard superview != nil else { return }
    UIView.animate(withDuration: LodyMotion.fast, animations: { self.alpha = 0 }) { _ in
      if self.alpha == 0 { self.removeFromSuperview() }
    }
  }

  func render(_ verdict: SessionReferenceDropVerdict) {
    self.verdict = verdict
    let tint = verdict.accepts ? UIColor.lodyAccent : LodyUIColor.textTertiary
    outline.strokeColor = tint.resolvedColor(with: traitCollection).cgColor
    outline.fillColor = tint.withAlphaComponent(verdict.accepts ? 0.06 : 0.04).resolvedColor(with: traitCollection).cgColor
    glyph.tintColor = tint
    label.textColor = verdict.accepts ? UIColor.lodyAccent : LodyUIColor.textSecondary
    if label.text != verdict.message {
      label.text = verdict.message
      setNeedsLayout()
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let frame = bounds.inset(by: safeAreaInsets).insetBy(dx: LodySpacing.sm, dy: LodySpacing.sm)
    outline.frame = bounds
    outline.path = UIBezierPath(roundedRect: frame, cornerRadius: LodyRadius.lg).cgPath
    let glyphSize = glyph.intrinsicContentSize
    let maxLabel = max(0, frame.width - 2 * LodySpacing.lg - glyphSize.width - LodySpacing.xs - 2 * LodySpacing.md)
    let labelSize = label.sizeThatFits(CGSize(width: maxLabel, height: .greatestFiniteMagnitude))
    let labelWidth = min(labelSize.width, maxLabel)
    let height = max(36, labelSize.height + 2 * LodySpacing.sm)
    let width = LodySpacing.md + glyphSize.width + LodySpacing.xs + labelWidth + LodySpacing.md
    pill.frame = CGRect(x: frame.midX - width / 2, y: frame.midY - height / 2, width: width, height: height)
    pill.layer.cornerRadius = height / 2
    glyph.frame = CGRect(x: LodySpacing.md, y: (height - glyphSize.height) / 2, width: glyphSize.width, height: glyphSize.height)
    label.frame = CGRect(x: glyph.frame.maxX + LodySpacing.xs, y: (height - labelSize.height) / 2, width: labelWidth, height: labelSize.height)
  }
}
