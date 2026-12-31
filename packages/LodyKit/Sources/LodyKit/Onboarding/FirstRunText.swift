import LodyDesignSystem
import UIKit

/// A `UILabel` ignores a text style's line height and tracking; this carries both.
/// Set the label's own font and colour, which the text inherits.
@MainActor
func firstRunText(_ text: String, _ style: LodyTextStyle, alignment: NSTextAlignment) -> NSAttributedString {
  let paragraph = NSMutableParagraphStyle()
  paragraph.alignment = alignment
  paragraph.lineSpacing = max(0, style.lineHeight - UIFont.systemFont(ofSize: style.size).lineHeight)
  return NSAttributedString(string: text, attributes: [.kern: style.tracking, .paragraphStyle: paragraph])
}
