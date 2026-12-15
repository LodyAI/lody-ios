import Lexical
import UIKit

extension NodeType {
  static let lodyReference = NodeType(rawValue: "lody-reference")
}

extension NSAttributedString.Key {
  /// The tint of the rounded chip drawn behind a reference (files, skills, Agent Roles, …).
  static let lodyReferenceChip = NSAttributedString.Key("lodyReferenceChip")
}

// Display text, wire token and portable copy text travel together through editing, undo, copy/paste and draft restoration.
final class ChatReferenceNode: TextNode {
  var referenceToken: String?
  var copyText: String?
  private enum CodingKeys: String, CodingKey { case referenceToken, copyText }

  required init(text: String, key: NodeKey?) {
    super.init(text: text, key: key)
    mode = .token
  }

  required init(from decoder: Decoder) throws {
    try super.init(from: decoder)
    let container = try decoder.container(keyedBy: CodingKeys.self)
    referenceToken = try container.decodeIfPresent(String.self, forKey: .referenceToken)
    copyText = try container.decodeIfPresent(String.self, forKey: .copyText)
  }

  override func encode(to encoder: Encoder) throws {
    try super.encode(to: encoder)
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encodeIfPresent(referenceToken, forKey: .referenceToken)
    try container.encodeIfPresent(copyText, forKey: .copyText)
  }

  override class func getType() -> NodeType { .lodyReference }

  override func clone() -> Self {
    let node = Self(text: getText_dangerousPropertyAccess(), key: key)
    node.referenceToken = referenceToken
    node.copyText = copyText
    return node
  }

  func resolvedWireToken(legacy: [String: String]) -> String {
    referenceToken ?? legacy[getTextContent()] ?? getTextContent()
  }

  func resolvedCopyText(legacy: [String: String]) -> String {
    if let copyText, !copyText.isEmpty { return copyText }
    return ChatReferenceCopy.derivedCopyText(token: resolvedWireToken(legacy: legacy), label: getTextContent())
  }

  override func getAttributedStringAttributes(theme: Theme) -> [NSAttributedString.Key: Any] {
    var attributes = super.getAttributedStringAttributes(theme: theme)
    attributes[.foregroundColor] = UIColor.lodyAccent
    attributes[.lodyReferenceChip] = Self.chipFill
    return attributes
  }

  /// Shared with the transcript's user bubbles (`ChatMessageContent`), so a sent reference keeps
  /// the chip it had in the composer.
  static let chipFill = UIColor.lodyAccent.withAlphaComponent(0.14)

  /// Draws each line's run of a reference as a rounded chip, so a chosen reference reads apart
  /// from the typed text (web's mention chip) rather than as accent-coloured text alone.
  static func registerChipDrawing(in editor: Editor) {
    try? editor.registerCustomDrawing(customAttribute: .lodyReferenceChip, layer: .background, granularity: .characterRuns) {
      _, value, _, _, _, _, rect, _ in
      guard let fill = value as? UIColor, rect.width > 0 else { return }
      let chip = rect.insetBy(dx: -2, dy: 1)
      fill.setFill()
      UIBezierPath(roundedRect: chip, cornerRadius: min(6, chip.height / 2)).fill()
    }
  }
}
