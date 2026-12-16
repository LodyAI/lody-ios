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
  static let marker = "\u{F0000}lody-genui-inline:"
  private static let separator: Character = "\u{1F}"

  struct InlineTag: Equatable {
    let tag: String
    let props: [String: String]
    let text: String
  }

  static func encode(_ tag: InlineTag) -> String {
    var object: [String: GenuiValue] = [:]
    for (key, value) in tag.props { object[key] = .string(value) }
    let json = GenuiJSON.stringify(.object(object)) ?? "{}"
    return marker + tag.tag + String(separator) + json + String(separator) + tag.text
  }

  static func decode(_ text: String) -> InlineTag? {
    guard text.hasPrefix(marker) else { return nil }
    let parts = String(text.dropFirst(marker.count))
      .split(separator: separator, maxSplits: 2, omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    var props: [String: String] = [:]
    if case .object(let fields) = (try? GenuiJSON.parse(String(parts[1]))) ?? .undefined {
      for (key, value) in fields { props[key] = value.jsString }
    }
    return InlineTag(tag: String(parts[0]), props: props, text: String(parts[2]))
  }

  /// Parse one self-closing or opening inline tag from raw inline HTML. Rejects
  /// expressions, spreads and element children (literal props only), matching the
  /// inline contract.
  static func parseTag(_ source: String) -> (tag: String, props: [String: String])? {
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("<"), trimmed.hasSuffix(">") else { return nil }
    let candidate: String
    if trimmed.hasSuffix("/>") {
      candidate = trimmed
    } else {
      candidate = String(trimmed.dropLast()) + "/>"
    }
    guard let fragment = try? GenuiParser.parseView(candidate), fragment.children.count == 1,
      case .element(let element) = fragment.children[0], GenuiCatalog.inlineTags.contains(element.tag)
    else { return nil }
    var props: [String: String] = [:]
    for prop in element.props {
      switch prop {
      case .spread:
        return nil
      case .attribute(let attribute):
        switch attribute.value {
        case .expression:
          return nil
        case .literal(let value):
          switch value {
          case .string(let text):
            props[attribute.name] = text
          case .number(let number):
            props[attribute.name] = GenuiNumberFormat.string(number)
          case .boolean(let flag):
            props[attribute.name] = flag ? "true" : "false"
          default:
            return nil
          }
        }
      }
    }
    return (element.tag, props)
  }

  /// The tag name of a closing inline HTML node (`</Badge>`), if any.
  static func closingTag(_ source: String) -> String? {
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("</"), trimmed.hasSuffix(">") else { return nil }
    let name = String(trimmed.dropFirst(2).dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? nil : name
  }

  static func attachment(_ text: String, label: TextLabelView, theme: MarkdownTheme) -> TextLabel.Attachment? {
    guard let tag = decode(text) else { return nil }
    switch tag.tag {
    case "Badge":
      return GenuiInlineBadgeAttachment(tag: tag, label: label)
    case "Icon":
      return GenuiInlineIconAttachment(tag: tag)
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

  init(tag: GenuiInlineMarkdown.InlineTag, label: TextLabelView) {
    self.tag = tag
    self.label = label
    super.init()
    descent = 3
    pill.update(
      text: tag.text,
      tone: LodyFormBadgeTone(GenuiCatalog.BadgeTone(raw: tag.props["tone"] ?? "neutral")))
    view = pill
  }

  private func pillSize() -> CGSize {
    guard !pill.isHidden else { return .zero }
    let measured = pill.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
    return CGSize(width: ceil(measured.width), height: ceil(measured.height))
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
  private var side: CGFloat = 0

  init(tag: GenuiInlineMarkdown.InlineTag) {
    self.tag = tag
    super.init()
    descent = 2
    let requested = Double(tag.props["size"] ?? "") ?? 14
    side = CGFloat(max(8, min(40, requested.isFinite ? requested : 14)))
    if let symbol = GenuiCatalog.symbol(for: tag.props["name"] ?? "") {
      imageView.image = UIImage(systemName: symbol)
      imageView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: side, weight: .regular)
      imageView.tintColor = GenuiIconView.color(for: GenuiCatalog.IconColor(tag.props["color"] ?? ""))
      imageView.contentMode = .scaleAspectFit
    } else {
      side = 0
    }
    view = imageView
  }

  override var size: CGSize {
    get { CGSize(width: side, height: side) }
    set {}
  }

  override func attributedStringRepresentation() -> NSAttributedString {
    NSAttributedString(string: "")
  }
}
