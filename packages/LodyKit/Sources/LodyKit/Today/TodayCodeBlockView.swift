import LodyDesignSystem
import UIKit

/// Pure folding logic for Today code blocks (§4: fold beyond 20 lines with "Show all").
enum TodayCodeFolding {
  static let maxCollapsedLines = 20

  struct Result: Equatable, Sendable {
    let displayedText: String
    let totalLines: Int
    let isFoldable: Bool
    let isFolded: Bool
  }

  static func fold(_ text: String, expanded: Bool) -> Result {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    let totalLines = max(1, lines.count)
    let foldable = totalLines > maxCollapsedLines
    guard foldable && !expanded else {
      return Result(displayedText: text, totalLines: totalLines, isFoldable: foldable, isFolded: false)
    }
    let slice = lines.prefix(maxCollapsedLines).joined(separator: "\n")
    return Result(displayedText: slice, totalLines: totalLines, isFoldable: true, isFolded: true)
  }
}

/// Native UIKit code block renderer for Today `kind == .code` nodes (§4):
/// monospace system font, language label, copy button, horizontal scroll without wrapping,
/// fold beyond 20 lines with "Show all", and inline plain-text editing when active.
@MainActor
final class TodayCodeBlockView: UIView {
  private static let headerHeight: CGFloat = 38
  private static let footerHeight: CGFloat = 44
  private static let bodyVerticalPadding: CGFloat = 10
  private static let bodyHorizontalPadding: CGFloat = 12
  private static let minBodyHeight: CGFloat = 24

  private let cardView = UIView()
  private let headerView = UIView()
  private let langLabel = UILabel()
  private let copyButton = UIButton(type: .system)
  private let headerSeparator = UIView()
  private let scrollView = UIScrollView()
  private let codeLabel = UILabel()
  private let editorContainer = UIView()
  private let footerSeparator = UIView()
  private let toggleFoldButton = UIButton(type: .system)

  private var footerHeightConstraint: NSLayoutConstraint!
  private var codeWidthConstraint: NSLayoutConstraint!

  private var fullCode: String = ""
  private var isEditingCode = false

  var onTapCopy: ((String) -> Void)?
  var onTapEdit: ((Int) -> Void)?
  var onToggleExpanded: (() -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear

    cardView.backgroundColor = TodayPalette.cardFill
    cardView.layer.cornerRadius = 8
    cardView.layer.cornerCurve = .continuous
    cardView.layer.borderWidth = 1.0 / max(1, UIScreen.main.scale)
    cardView.layer.borderColor = TodayPalette.separator.cgColor
    cardView.clipsToBounds = true
    cardView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(cardView)

    headerView.backgroundColor = .clear
    headerView.translatesAutoresizingMaskIntoConstraints = false
    cardView.addSubview(headerView)

    langLabel.font = Self.headerFont()
    langLabel.textColor = TodayPalette.secondaryLabel
    langLabel.numberOfLines = 1
    langLabel.lineBreakMode = .byTruncatingTail
    langLabel.translatesAutoresizingMaskIntoConstraints = false
    headerView.addSubview(langLabel)

    var copyConfig = UIButton.Configuration.plain()
    copyConfig.image = UIImage(
      systemName: "doc.on.doc",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)
    )
    copyConfig.baseForegroundColor = TodayPalette.secondaryLabel
    copyConfig.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
    copyButton.configuration = copyConfig
    copyButton.accessibilityLabel = String(localized: "today.action.copy", bundle: .lody)
    copyButton.accessibilityIdentifier = "today-code-copy"
    copyButton.translatesAutoresizingMaskIntoConstraints = false
    copyButton.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.onTapCopy?(self.fullCode)
    }, for: .touchUpInside)
    headerView.addSubview(copyButton)

    headerSeparator.backgroundColor = TodayPalette.separator
    headerSeparator.translatesAutoresizingMaskIntoConstraints = false
    cardView.addSubview(headerSeparator)

    scrollView.backgroundColor = .clear
    scrollView.showsHorizontalScrollIndicator = true
    scrollView.showsVerticalScrollIndicator = false
    scrollView.alwaysBounceHorizontal = false
    scrollView.alwaysBounceVertical = false
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    cardView.addSubview(scrollView)

    codeLabel.numberOfLines = 0
    codeLabel.lineBreakMode = .byClipping
    codeLabel.isUserInteractionEnabled = true
    codeLabel.translatesAutoresizingMaskIntoConstraints = false
    let tapCode = UITapGestureRecognizer(target: self, action: #selector(handleCodeTap))
    codeLabel.addGestureRecognizer(tapCode)
    let tapScroll = UITapGestureRecognizer(target: self, action: #selector(handleCodeTap))
    scrollView.addGestureRecognizer(tapScroll)
    scrollView.addSubview(codeLabel)

    editorContainer.backgroundColor = .clear
    editorContainer.isHidden = true
    editorContainer.translatesAutoresizingMaskIntoConstraints = false
    cardView.addSubview(editorContainer)

    footerSeparator.backgroundColor = TodayPalette.separator
    footerSeparator.isHidden = true
    footerSeparator.translatesAutoresizingMaskIntoConstraints = false
    cardView.addSubview(footerSeparator)

    var foldConfig = UIButton.Configuration.plain()
    foldConfig.baseForegroundColor = TodayPalette.accent
    foldConfig.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
    toggleFoldButton.configuration = foldConfig
    toggleFoldButton.isHidden = true
    toggleFoldButton.accessibilityIdentifier = "today-code-toggle-fold"
    toggleFoldButton.translatesAutoresizingMaskIntoConstraints = false
    toggleFoldButton.addAction(UIAction { [weak self] _ in
      self?.onToggleExpanded?()
    }, for: .touchUpInside)
    cardView.addSubview(toggleFoldButton)

    let hairline = 1.0 / max(1, UIScreen.main.scale)
    footerHeightConstraint = toggleFoldButton.heightAnchor.constraint(equalToConstant: 0)
    codeWidthConstraint = codeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 40)

    NSLayoutConstraint.activate([
      cardView.topAnchor.constraint(equalTo: topAnchor),
      cardView.bottomAnchor.constraint(equalTo: bottomAnchor),
      cardView.leadingAnchor.constraint(equalTo: leadingAnchor),
      cardView.trailingAnchor.constraint(equalTo: trailingAnchor),

      headerView.topAnchor.constraint(equalTo: cardView.topAnchor),
      headerView.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
      headerView.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
      headerView.heightAnchor.constraint(equalToConstant: Self.headerHeight),

      langLabel.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: Self.bodyHorizontalPadding),
      langLabel.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
      langLabel.trailingAnchor.constraint(lessThanOrEqualTo: copyButton.leadingAnchor, constant: -8),

      copyButton.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -2),
      copyButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
      copyButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
      copyButton.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.headerHeight),

      headerSeparator.topAnchor.constraint(equalTo: headerView.bottomAnchor),
      headerSeparator.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
      headerSeparator.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
      headerSeparator.heightAnchor.constraint(equalToConstant: hairline),

      scrollView.topAnchor.constraint(equalTo: headerSeparator.bottomAnchor),
      scrollView.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
      scrollView.bottomAnchor.constraint(equalTo: footerSeparator.topAnchor),

      codeLabel.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: Self.bodyVerticalPadding),
      codeLabel.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -Self.bodyVerticalPadding),
      codeLabel.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: Self.bodyHorizontalPadding),
      codeLabel.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -Self.bodyHorizontalPadding),
      codeWidthConstraint,

      editorContainer.topAnchor.constraint(equalTo: headerSeparator.bottomAnchor, constant: Self.bodyVerticalPadding - 3),
      editorContainer.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: Self.bodyHorizontalPadding),
      editorContainer.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -Self.bodyHorizontalPadding),
      editorContainer.bottomAnchor.constraint(equalTo: footerSeparator.topAnchor, constant: -(Self.bodyVerticalPadding - 3)),

      footerSeparator.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
      footerSeparator.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
      footerSeparator.heightAnchor.constraint(equalToConstant: hairline),
      footerSeparator.bottomAnchor.constraint(equalTo: toggleFoldButton.topAnchor),

      toggleFoldButton.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
      toggleFoldButton.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
      toggleFoldButton.bottomAnchor.constraint(equalTo: cardView.bottomAnchor),
      footerHeightConstraint,
    ])

    lodyObserveTraitChanges([.userInterfaceStyle]) { (view: TodayCodeBlockView, _) in
      view.cardView.layer.borderColor = TodayPalette.separator.cgColor
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(
    row: TodayNodeRow,
    isExpanded: Bool,
    isEditing: Bool,
    availableWidth: CGFloat,
    activeEditor: TodayActiveEditorView?
  ) {
    fullCode = row.text
    isEditingCode = isEditing

    let trimmedLang = row.lang?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    langLabel.text = trimmedLang.isEmpty
      ? String(localized: "today.code.languageFallback", bundle: .lody)
      : trimmedLang
    langLabel.accessibilityLabel = langLabel.text

    let folded = TodayCodeFolding.fold(row.text, expanded: isExpanded)

    if isEditing, let activeEditor {
      scrollView.isHidden = true
      editorContainer.isHidden = false
      footerSeparator.isHidden = true
      toggleFoldButton.isHidden = true
      footerHeightConstraint.constant = 0

      if activeEditor.superview !== editorContainer {
        activeEditor.removeFromSuperview()
        activeEditor.translatesAutoresizingMaskIntoConstraints = false
        editorContainer.addSubview(activeEditor)
        NSLayoutConstraint.activate([
          activeEditor.topAnchor.constraint(equalTo: editorContainer.topAnchor),
          activeEditor.bottomAnchor.constraint(equalTo: editorContainer.bottomAnchor),
          activeEditor.leadingAnchor.constraint(equalTo: editorContainer.leadingAnchor),
          activeEditor.trailingAnchor.constraint(equalTo: editorContainer.trailingAnchor),
        ])
      }
      activeEditor.syncExternalRow(row, maxWidth: max(80, availableWidth - Self.bodyHorizontalPadding * 2))
    } else {
      detachEditor()
      editorContainer.isHidden = true
      scrollView.isHidden = false

      let displayText = folded.displayedText.isEmpty ? " " : folded.displayedText
      let attributed = Self.attributedCode(displayText)
      codeLabel.attributedText = attributed

      let measured = Self.measureCodeContentSize(displayText)
      let minWidth = max(40, availableWidth - Self.bodyHorizontalPadding * 2)
      codeWidthConstraint.constant = max(minWidth, measured.width)
      scrollView.setContentOffset(.zero, animated: false)

      if folded.isFoldable {
        footerSeparator.isHidden = false
        toggleFoldButton.isHidden = false
        footerHeightConstraint.constant = Self.footerHeight
        var cfg = toggleFoldButton.configuration ?? .plain()
        if folded.isFolded {
          cfg.title = String.localizedStringWithFormat(
            String(localized: "today.code.showAllLines", bundle: .lody),
            folded.totalLines
          )
        } else {
          cfg.title = String(localized: "today.code.showLess", bundle: .lody)
        }
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
          var out = incoming
          out.font = .dynamic(of: 13, weight: .medium)
          return out
        }
        toggleFoldButton.configuration = cfg
      } else {
        footerSeparator.isHidden = true
        toggleFoldButton.isHidden = true
        footerHeightConstraint.constant = 0
      }
    }

    accessibilityIdentifier = "today-code-block-\(row.id)"
  }

  func detachEditor() {
    for subview in editorContainer.subviews {
      subview.removeFromSuperview()
    }
  }

  @objc private func handleCodeTap() {
    guard !isEditingCode else { return }
    onTapEdit?((fullCode as NSString).length)
  }

  static func codeFont() -> UIFont {
    let base = UIFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
    return UIFontMetrics(forTextStyle: .footnote).scaledFont(for: base)
  }

  static func headerFont() -> UIFont {
    let base = UIFont.monospacedSystemFont(ofSize: 12, weight: .medium)
    return UIFontMetrics(forTextStyle: .caption1).scaledFont(for: base)
  }

  static func attributedCode(_ text: String) -> NSAttributedString {
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = 3
    paragraph.lineBreakMode = .byClipping
    return NSAttributedString(
      string: text,
      attributes: [
        .font: codeFont(),
        .foregroundColor: TodayPalette.label,
        .paragraphStyle: paragraph,
      ]
    )
  }

  static func measureCodeContentSize(_ text: String) -> CGSize {
    let display = text.isEmpty ? " " : text
    let attr = attributedCode(display)
    let rect = attr.boundingRect(
      with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
      options: [.usesLineFragmentOrigin, .usesFontLeading],
      context: nil
    )
    return CGSize(width: ceil(rect.width) + 2, height: max(minBodyHeight, ceil(rect.height)))
  }

  static func measureHeight(
    text: String,
    isExpanded: Bool,
    editingEditor: TodayActiveEditorView? = nil,
    availableWidth: CGFloat
  ) -> CGFloat {
    if let editingEditor {
      let innerWidth = max(80, availableWidth - bodyHorizontalPadding * 2)
      let editorHeight = max(minBodyHeight, editingEditor.measuredHeight(forWidth: innerWidth))
      return headerHeight + 1 + (bodyVerticalPadding - 3) * 2 + editorHeight
    }
    let folded = TodayCodeFolding.fold(text, expanded: isExpanded)
    let bodySize = measureCodeContentSize(folded.displayedText)
    let footer: CGFloat = folded.isFoldable ? (1 + footerHeight) : 0
    return headerHeight + 1 + bodyVerticalPadding * 2 + bodySize.height + footer
  }
}
