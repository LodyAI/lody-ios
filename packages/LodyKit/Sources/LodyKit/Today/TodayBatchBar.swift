import LodyDesignSystem
import UIKit

/// Safe-area-docked bottom batch action bar for multi-block selection mode (spec: Multi-block selection).
@MainActor
final class TodayBatchBar: UIView {
  enum Action {
    case cycleTodo
    case indent
    case outdent
    case moveUp
    case moveDown
    case convertToTask
    case moveToToday
    case copy
    case delete
    case done
  }

  var onAction: ((Action) -> Void)?

  private let separator = UIView()
  private let countLabel = UILabel()
  private let doneButton = UIButton(type: .system)
  private let actionsScroll = UIScrollView()
  private let actionsStack = UIStackView()
  private var convertButton: UIButton?
  private var moveTodayButton: UIButton?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = TodayPalette.elevatedSurface
    isHidden = true
    accessibilityIdentifier = "today-batch-bar"

    separator.backgroundColor = TodayPalette.separator
    separator.translatesAutoresizingMaskIntoConstraints = false
    addSubview(separator)

    countLabel.font = .dynamic(of: 13, weight: .semibold)
    countLabel.textColor = TodayPalette.secondaryLabel
    countLabel.translatesAutoresizingMaskIntoConstraints = false

    var doneConfig = UIButton.Configuration.plain()
    doneConfig.title = String(localized: "common.done", bundle: .lody)
    doneConfig.baseForegroundColor = TodayPalette.accent
    doneButton.configuration = doneConfig
    doneButton.accessibilityIdentifier = "today-batch-done"
    doneButton.addAction(UIAction { [weak self] _ in self?.onAction?(.done) }, for: .touchUpInside)

    let topBar = UIStackView(arrangedSubviews: [countLabel, UIView(), doneButton])
    topBar.axis = .horizontal
    topBar.alignment = .center
    topBar.translatesAutoresizingMaskIntoConstraints = false
    addSubview(topBar)

    actionsScroll.showsHorizontalScrollIndicator = false
    actionsScroll.translatesAutoresizingMaskIntoConstraints = false
    addSubview(actionsScroll)

    actionsStack.axis = .horizontal
    actionsStack.alignment = .center
    actionsStack.spacing = 6
    actionsStack.translatesAutoresizingMaskIntoConstraints = false
    actionsScroll.addSubview(actionsStack)

    let items: [(String, String, String, Bool, Action)] = [
      ("calendar", "today.batch.moveToToday", "today-batch-move-to-today", false, .moveToToday),
      ("checkmark.square", "today.toolbar.todo", "today-batch-todo", false, .cycleTodo),
      ("increase.indent", "today.toolbar.indent", "today-batch-indent", false, .indent),
      ("decrease.indent", "today.toolbar.outdent", "today-batch-outdent", false, .outdent),
      ("arrow.up", "today.toolbar.moveUp", "today-batch-up", false, .moveUp),
      ("arrow.down", "today.toolbar.moveDown", "today-batch-down", false, .moveDown),
      ("sparkles", "today.action.convertToTask", "today-batch-convert", false, .convertToTask),
      ("doc.on.doc", "today.action.copy", "today-batch-copy", false, .copy),
      ("trash", "today.action.delete", "today-batch-delete", true, .delete),
    ]
    for (symbol, key, id, destructive, action) in items {
      let btn = makeActionButton(symbol: symbol, titleKey: key, id: id, destructive: destructive, action: action)
      if action == .moveToToday {
        var config = btn.configuration
        config?.image = LodyIcon.calendarArrowUp.uiImage
        btn.configuration = config
        moveTodayButton = btn
        btn.isHidden = true
      }
      if action == .convertToTask { convertButton = btn }
      actionsStack.addArrangedSubview(btn)
    }

    NSLayoutConstraint.activate([
      separator.topAnchor.constraint(equalTo: topAnchor),
      separator.leadingAnchor.constraint(equalTo: leadingAnchor),
      separator.trailingAnchor.constraint(equalTo: trailingAnchor),
      separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),

      topBar.topAnchor.constraint(equalTo: topAnchor, constant: 4),
      topBar.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 16),
      topBar.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -8),
      topBar.heightAnchor.constraint(equalToConstant: 34),

      actionsScroll.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 2),
      actionsScroll.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
      actionsScroll.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
      actionsScroll.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -6),
      actionsScroll.heightAnchor.constraint(equalToConstant: 50),

      actionsStack.leadingAnchor.constraint(equalTo: actionsScroll.contentLayoutGuide.leadingAnchor, constant: 12),
      actionsStack.trailingAnchor.constraint(equalTo: actionsScroll.contentLayoutGuide.trailingAnchor, constant: -12),
      actionsStack.topAnchor.constraint(equalTo: actionsScroll.frameLayoutGuide.topAnchor),
      actionsStack.bottomAnchor.constraint(equalTo: actionsScroll.frameLayoutGuide.bottomAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func update(selectedCount: Int, canMoveToToday: Bool = false) {
    isHidden = selectedCount == 0
    moveTodayButton?.isHidden = !canMoveToToday
    countLabel.text = String.localizedStringWithFormat(
      String(localized: "today.batch.selectedCount", bundle: .lody),
      selectedCount
    )
    let canConvert = selectedCount == 1
    convertButton?.isEnabled = canConvert
    convertButton?.alpha = canConvert ? 1 : 0.38
  }

  private func makeActionButton(
    symbol: String,
    titleKey: String,
    id: String,
    destructive: Bool,
    action: Action
  ) -> UIButton {
    var config = UIButton.Configuration.filled()
    config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium))
    config.title = String(localized: String.LocalizationValue(titleKey), bundle: .lody)
    config.imagePadding = 5
    config.cornerStyle = .medium
    config.baseBackgroundColor = destructive ? UIColor.systemRed.withAlphaComponent(0.14) : TodayPalette.cardFill
    config.baseForegroundColor = destructive ? .systemRed : TodayPalette.label
    config.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10)
    config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var out = incoming
      out.font = .systemFont(ofSize: 13, weight: .medium)
      return out
    }
    let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.onAction?(action) })
    button.accessibilityIdentifier = id
    button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    return button
  }
}
