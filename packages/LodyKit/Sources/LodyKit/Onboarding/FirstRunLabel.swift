import LodyDesignSystem
import UIKit

@MainActor
func firstRunLabel(_ text: String, _ style: LodyTextStyle, _ color: UIColor, alignment: NSTextAlignment) -> UILabel {
  let label = UILabel()
  label.font = style.uiFont
  label.textColor = color
  label.attributedText = firstRunText(text, style, alignment: alignment)
  label.numberOfLines = 0
  label.adjustsFontForContentSizeCategory = true
  return label
}
