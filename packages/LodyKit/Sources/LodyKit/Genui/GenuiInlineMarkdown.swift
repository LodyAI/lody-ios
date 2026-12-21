import LodyDesignSystem
import Litext
import MarkdownParser
import MarkdownView
import UIKit

// Leaf catalog tags (`Icon` and `Badge`) may appear directly in ordinary Markdown —
// inside a sentence or a table cell — with literal props and plain-text children
// only. Like the reference `remarkGenuiInline`, qualifying tags become inline
// attachments in the design system's badge/icon styling; expressions, events, nested
// markup or any other tag stay literal text.

@MainActor
enum GenuiInlineMarkdown {
  nonisolated static let marker = "\u{F0000}lody-genui-inline:"
  private nonisolated static let separator: Character = "\u{1F}"

  nonisolated struct InlineTag: Equatable {
    let tag: String
    let props: [String: String]
    let text: String
  }

  nonisolated static func encode(_ tag: InlineTag) -> String {
    let json = (try? JSONEncoder().encode(tag.props)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    return marker + tag.tag + String(separator) + json + String(separator) + tag.text
  }

  static func decode(_ text: String) -> InlineTag? {
    guard text.hasPrefix(marker) else { return nil }
    let parts = String(text.dropFirst(marker.count))
      .split(separator: separator, maxSplits: 2, omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    let props = (try? JSONDecoder().decode([String: String].self, from: Data(parts[1].utf8))) ?? [:]
    return InlineTag(tag: String(parts[0]), props: props, text: String(parts[2]))
  }

  /// Parse one self-closing or opening inline tag from raw inline HTML with Lody's own
  /// parser (web `remark-genui-inline` `tryParse`). Rejects expressions, spreads and
  /// element children (literal props only), matching the inline contract.
  nonisolated static func parseTag(_ source: String) -> (tag: String, props: [String: String], selfClosing: Bool)? {
    // Most inline HTML is not a catalog tag; skip the runtime for it.
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard GenuiCatalog.inlineTags.contains(where: { trimmed.hasPrefix("<" + $0) }),
      let parsed = GenuiBridge.shared.inlineTag(trimmed), GenuiCatalog.inlineTags.contains(parsed.tag)
    else {
      return nil
    }
    var props: [String: String] = [:]
    for (name, value) in parsed.props {
      switch value {
      case .string(let text): props[name] = text
      case .number(let number): props[name] = GenuiNumberFormat.string(number)
      case .boolean(let flag): props[name] = flag ? "true" : "false"
      default: return nil
      }
    }
    return (parsed.tag, props, parsed.selfClosing)
  }

  /// The tag name of a closing inline HTML node (`</Badge>`), if any.
  nonisolated static func closingTag(_ source: String) -> String? {
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("</"), trimmed.hasSuffix(">") else { return nil }
    let name = String(trimmed.dropFirst(2).dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? nil : name
  }

  static func attachment(_ text: String, label: TextLabelView, theme: MarkdownTheme) -> TextLabel.Attachment? {
    guard let tag = decode(text) else { return nil }
    switch tag.tag {
    case "Badge":
      return GenuiInlineBadgeAttachment(tag: tag, label: label, bodyFont: theme.fonts.body)
    case "Icon":
      return GenuiInlineIconAttachment(tag: tag, bodyFont: theme.fonts.body)
    default:
      return nil
    }
  }
}

@MainActor
private final class GenuiInlineBadgeAttachment: TextLabel.Attachment {
  private weak var label: TextLabelView?
  private let tag: GenuiInlineMarkdown.InlineTag
  private let pill = LodyFormPill()

  init(tag: GenuiInlineMarkdown.InlineTag, label: TextLabelView, bodyFont: UIFont) {
    self.tag = tag
    self.label = label
    super.init()
    pill.update(
      text: tag.text,
      tone: LodyFormBadgeTone(GenuiCatalog.BadgeTone(raw: tag.props["tone"] ?? "neutral")))
    let measuredHeight = pillSize().height
    descent = max(0, round((measuredHeight - bodyFont.capHeight) / 2))
    view = pill
  }

  private func pillSize() -> CGSize {
    guard !pill.isHidden else { return .zero }
    let measured = pill.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
    let available = availableWidth(in: label, fallback: 300)
    return CGSize(width: min(ceil(available), ceil(measured.width)), height: ceil(measured.height))
  }

  override var size: CGSize {
    get { pillSize() }
    set {}
  }

  override func attributedStringRepresentation() -> NSAttributedString {
    NSAttributedString(string: tag.text)
  }
}

@MainActor
private final class GenuiInlineIconAttachment: TextLabel.Attachment {
  private let tag: GenuiInlineMarkdown.InlineTag
  private let imageView = UIImageView()
  private var symbolSize: CGSize = .zero

  init(tag: GenuiInlineMarkdown.InlineTag, bodyFont: UIFont) {
    self.tag = tag
    super.init()
    let requested = Double(tag.props["size"] ?? "") ?? 14
    let side = CGFloat(max(8, min(40, requested.isFinite ? requested : 14)))
    let configuration = UIImage.SymbolConfiguration(pointSize: side, weight: .regular)
    if let symbol = GenuiCatalog.symbol(for: tag.props["name"] ?? ""),
       let image = UIImage(systemName: symbol, withConfiguration: configuration) {
      imageView.image = image
      imageView.preferredSymbolConfiguration = configuration
      imageView.tintColor = GenuiIconView.color(for: GenuiCatalog.IconColor(tag.props["color"] ?? ""))
      imageView.contentMode = .scaleAspectFit
      symbolSize = CGSize(width: max(side, ceil(image.size.width)), height: max(side, ceil(image.size.height)))
      descent = max(0, round((symbolSize.height - bodyFont.capHeight) / 2))
    } else {
      symbolSize = .zero
      descent = 0
    }
    view = imageView
  }

  override var size: CGSize {
    get { symbolSize }
    set {}
  }

  override func attributedStringRepresentation() -> NSAttributedString {
    NSAttributedString(string: "")
  }
}
