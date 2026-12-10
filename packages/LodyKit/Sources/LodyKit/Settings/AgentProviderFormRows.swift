import UIKit

enum LodyFormBadgeTone {
  case neutral, accent, warning, success, destructive

  var foreground: UIColor {
    switch self {
    case .neutral: return .lodySecondary
    case .accent: return .lodyAccent
    case .warning: return .systemOrange
    case .success: return .systemGreen
    case .destructive: return .systemRed
    }
  }

  var background: UIColor {
    switch self {
    case .neutral: return .tertiarySystemFill
    case .accent: return UIColor.lodyAccent.withAlphaComponent(0.12)
    case .warning: return UIColor.systemOrange.withAlphaComponent(0.14)
    case .success: return UIColor.systemGreen.withAlphaComponent(0.14)
    case .destructive: return UIColor.systemRed.withAlphaComponent(0.12)
    }
  }
}

/// Compact pill badge used on rows, inline inputs and cards to express state without prose.
@MainActor
final class LodyFormPill: UIView {
  private let iconView = UIImageView()
  private let label = UILabel()
  private let stack = UIStackView()

  override init(frame: CGRect) {
    super.init(frame: frame)
    layer.cornerRadius = 10
    layer.cornerCurve = .continuous
    isUserInteractionEnabled = false
    iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
    iconView.contentMode = .scaleAspectFit
    iconView.setContentHuggingPriority(.required, for: .horizontal)
    label.font = .dynamic(of: 12, weight: .medium)
    label.lineBreakMode = .byTruncatingTail
    label.setContentCompressionResistancePriority(.required, for: .horizontal)
    label.setContentHuggingPriority(.required, for: .horizontal)
    stack.axis = .horizontal
    stack.alignment = .center
    stack.spacing = 4
    stack.addArrangedSubview(iconView)
    stack.addArrangedSubview(label)
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
      stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
    ])
    isHidden = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func update(text: String?, symbol: String? = nil, tone: LodyFormBadgeTone = .neutral) {
    let clean = text ?? ""
    let hasSymbol = !(symbol ?? "").isEmpty
    isHidden = clean.isEmpty && !hasSymbol
    guard !isHidden else { return }
    label.text = clean
    label.isHidden = clean.isEmpty
    label.textColor = tone.foreground
    if let symbol, !symbol.isEmpty {
      iconView.image = UIImage(systemName: symbol)
      iconView.tintColor = tone.foreground
      iconView.isHidden = false
    } else {
      iconView.image = nil
      iconView.isHidden = true
    }
    backgroundColor = tone.background
  }
}

/// A tappable navigation or action row: optional leading SF Symbol, short title, trailing value or
/// pill badge, and a chevron.
@MainActor
final class LodyFormValueRow: UIControl {
  private let iconView = UIImageView()
  private let titleLabel = UILabel()
  private let valueLabel = UILabel()
  private let pill = LodyFormPill()
  private let chevron = UIImageView(image: UIImage(systemName: "chevron.right"))
  private var placeholder = false
  private var destructive = false
  private var iconTint: UIColor?

  init(id: String, title: String, symbol: String? = nil, stacked: Bool = false, destructive: Bool = false) {
    self.destructive = destructive
    super.init(frame: .zero)
    accessibilityIdentifier = id
    isAccessibilityElement = true
    accessibilityLabel = title
    iconView.contentMode = .scaleAspectFit
    iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)
    iconView.setContentHuggingPriority(.required, for: .horizontal)
    iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
    if let symbol, !symbol.isEmpty {
      iconView.image = UIImage(systemName: symbol)
    } else {
      iconView.isHidden = true
    }
    titleLabel.text = title
    titleLabel.font = .dynamic(of: 15)
    titleLabel.numberOfLines = 0
    valueLabel.font = .dynamic(of: stacked ? 13 : 14)
    valueLabel.numberOfLines = stacked ? 2 : 1
    valueLabel.lineBreakMode = stacked ? .byTruncatingTail : .byTruncatingMiddle
    valueLabel.textAlignment = stacked ? .natural : .right
    chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
    chevron.tintColor = .lodyTertiary
    chevron.contentMode = .center
    chevron.setContentHuggingPriority(.required, for: .horizontal)
    chevron.setContentCompressionResistancePriority(.required, for: .horizontal)
    titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    titleLabel.setContentCompressionResistancePriority(.defaultHigh + 1, for: .horizontal)
    valueLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
    valueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let content: UIStackView
    if stacked {
      let top = UIStackView(arrangedSubviews: [iconView, titleLabel, pill, chevron])
      top.spacing = 10
      top.alignment = .center
      content = UIStackView(arrangedSubviews: [top, valueLabel])
      content.axis = .vertical
      content.spacing = 4
    } else {
      content = UIStackView(arrangedSubviews: [iconView, titleLabel, valueLabel, pill, chevron])
      content.spacing = 10
      content.alignment = .center
    }
    content.isUserInteractionEnabled = false
    content.translatesAutoresizingMaskIntoConstraints = false
    addSubview(content)
    let margin = LodyFormGroup.margin
    NSLayoutConstraint.activate([
      heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
      iconView.widthAnchor.constraint(equalToConstant: 22),
      content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: margin),
      content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -margin),
      content.topAnchor.constraint(equalTo: topAnchor, constant: 11),
      content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -11),
    ])
    refresh()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isEnabled: Bool { didSet { refresh() } }
  override var isHighlighted: Bool { didSet { backgroundColor = isHighlighted ? .lodyLine : .clear } }

  func setTitle(_ title: String) {
    titleLabel.text = title
    accessibilityLabel = title
  }

  func setSymbol(_ symbol: String?, tint: UIColor? = nil) {
    iconTint = tint
    if let symbol, !symbol.isEmpty {
      iconView.image = UIImage(systemName: symbol)
      iconView.isHidden = false
    } else {
      iconView.image = nil
      iconView.isHidden = true
    }
    refresh()
  }

  func update(
    value: String = "",
    placeholder: Bool = false,
    badge: String? = nil,
    badgeSymbol: String? = nil,
    badgeTone: LodyFormBadgeTone = .neutral,
    chevron showsChevron: Bool = true
  ) {
    valueLabel.text = value
    valueLabel.isHidden = value.isEmpty
    self.placeholder = placeholder
    pill.update(text: badge, symbol: badgeSymbol, tone: badgeTone)
    chevron.isHidden = !showsChevron
    accessibilityValue = [value, badge ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
    refresh()
  }

  private func refresh() {
    if destructive {
      titleLabel.textColor = isEnabled ? .systemRed : UIColor.systemRed.withAlphaComponent(0.4)
      iconView.tintColor = titleLabel.textColor
    } else {
      titleLabel.textColor = isEnabled ? .lodyInk : .lodySecondary
      if let iconTint {
        iconView.tintColor = isEnabled ? iconTint : .lodyTertiary
      } else {
        iconView.tintColor = isEnabled ? .lodySecondary : .lodyTertiary
      }
    }
    if placeholder || !isEnabled {
      valueLabel.textColor = .lodyTertiary
    } else {
      valueLabel.textColor = .lodySecondary
    }
    chevron.alpha = isEnabled ? 1 : 0.35
    accessibilityTraits = isEnabled ? .button : [.button, .notEnabled]
  }
}

/// An unmistakable inline text input row inside a form group: icon + label header (with optional
/// status pill such as a write-only "Saved" badge) above a rounded input field with clear button
/// and optional reveal toggle for secrets.
@MainActor
final class LodyFormInlineFieldRow: UIView, UITextFieldDelegate {
  var onChanged: ((String) -> Void)?
  private let iconView = UIImageView()
  private let titleLabel = UILabel()
  private let pill = LodyFormPill()
  private let fieldContainer = UIView()
  private let textField = UITextField()
  private let revealButton = UIButton(type: .system)
  private let limit: Int
  private var isSecret = false
  private var revealed = false

  init(
    id: String,
    title: String,
    symbol: String,
    placeholder: String = "",
    limit: Int = 4096,
    monospace: Bool = false,
    secure: Bool = false,
    url: Bool = false
  ) {
    self.limit = limit
    self.isSecret = secure
    super.init(frame: .zero)
    iconView.image = UIImage(systemName: symbol)
    iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)
    iconView.tintColor = .lodySecondary
    iconView.contentMode = .scaleAspectFit
    iconView.setContentHuggingPriority(.required, for: .horizontal)

    titleLabel.text = title
    titleLabel.font = .dynamic(of: 13, weight: .medium)
    titleLabel.textColor = .lodySecondary
    titleLabel.numberOfLines = 1

    let headerRow = UIStackView(arrangedSubviews: [iconView, titleLabel, UIView(), pill])
    headerRow.axis = .horizontal
    headerRow.alignment = .center
    headerRow.spacing = 6

    fieldContainer.backgroundColor = .tertiarySystemFill
    fieldContainer.layer.cornerRadius = 10
    fieldContainer.layer.cornerCurve = .continuous
    fieldContainer.layer.borderWidth = 1
    fieldContainer.layer.borderColor = UIColor.separator.withAlphaComponent(0.22).cgColor

    textField.accessibilityIdentifier = id
    textField.accessibilityLabel = title
    textField.placeholder = placeholder
    textField.font = monospace ? .monospacedSystemFont(ofSize: 14, weight: .regular) : .dynamic(of: 15)
    textField.textColor = .lodyInk
    textField.autocorrectionType = .no
    textField.autocapitalizationType = .none
    textField.clearButtonMode = .whileEditing
    textField.returnKeyType = .done
    textField.delegate = self
    if secure {
      textField.isSecureTextEntry = true
      textField.textContentType = nil
    }
    if url {
      textField.keyboardType = .URL
    }
    textField.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.onChanged?(self.textField.text ?? "")
    }, for: .editingChanged)

    revealButton.setImage(UIImage(systemName: "eye"), for: .normal)
    revealButton.tintColor = .lodySecondary
    revealButton.isHidden = !secure
    revealButton.setContentHuggingPriority(.required, for: .horizontal)
    revealButton.accessibilityLabel = AgentProviderSections.text("toggleVisibility")
    revealButton.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.revealed.toggle()
      self.textField.isSecureTextEntry = !self.revealed
      self.revealButton.setImage(UIImage(systemName: self.revealed ? "eye.slash" : "eye"), for: .normal)
    }, for: .touchUpInside)

    let inputStack = UIStackView(arrangedSubviews: [textField, revealButton])
    inputStack.axis = .horizontal
    inputStack.alignment = .center
    inputStack.spacing = 6
    inputStack.translatesAutoresizingMaskIntoConstraints = false
    fieldContainer.addSubview(inputStack)

    let outer = UIStackView(arrangedSubviews: [headerRow, fieldContainer])
    outer.axis = .vertical
    outer.spacing = 6
    outer.translatesAutoresizingMaskIntoConstraints = false
    addSubview(outer)

    let margin = LodyFormGroup.margin
    NSLayoutConstraint.activate([
      inputStack.leadingAnchor.constraint(equalTo: fieldContainer.leadingAnchor, constant: 12),
      inputStack.trailingAnchor.constraint(equalTo: fieldContainer.trailingAnchor, constant: -10),
      inputStack.topAnchor.constraint(equalTo: fieldContainer.topAnchor, constant: 2),
      inputStack.bottomAnchor.constraint(equalTo: fieldContainer.bottomAnchor, constant: -2),
      fieldContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 42),
      revealButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),
      revealButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
      outer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: margin),
      outer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -margin),
      outer.topAnchor.constraint(equalTo: topAnchor, constant: 10),
      outer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
    ])
    lodyObserveTraitChanges([.userInterfaceStyle]) { row, _ in
      row.updateBorderColor()
    }
  }

  private func updateBorderColor() {
    if textField.isFirstResponder {
      fieldContainer.layer.borderColor = UIColor.lodyAccent.withAlphaComponent(0.6).cgColor
    } else {
      fieldContainer.layer.borderColor = UIColor.separator.withAlphaComponent(0.22).cgColor
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  var text: String {
    get { textField.text ?? "" }
    set {
      if textField.text != newValue { textField.text = newValue }
    }
  }

  var isEnabled: Bool {
    get { textField.isEnabled }
    set {
      textField.isEnabled = newValue
      revealButton.isEnabled = newValue
      textField.textColor = newValue ? .lodyInk : .lodySecondary
      fieldContainer.alpha = newValue ? 1 : 0.6
    }
  }

  func setPlaceholder(_ placeholder: String) {
    textField.placeholder = placeholder
  }

  func setBadge(text: String?, symbol: String? = nil, tone: LodyFormBadgeTone = .neutral) {
    pill.update(text: text, symbol: symbol, tone: tone)
  }

  func focus() {
    textField.becomeFirstResponder()
  }

  func textFieldDidBeginEditing(_ textField: UITextField) {
    fieldContainer.layer.borderColor = UIColor.lodyAccent.withAlphaComponent(0.6).cgColor
  }

  func textFieldDidEndEditing(_ textField: UITextField) {
    fieldContainer.layer.borderColor = UIColor.separator.withAlphaComponent(0.22).cgColor
  }

  func textFieldShouldReturn(_ textField: UITextField) -> Bool {
    textField.resignFirstResponder()
    return true
  }

  func textField(_ field: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
    (field.text ?? "").utf16.count - range.length + string.utf16.count <= limit
  }
}

/// Inline segmented switch row for 2-3 mutually exclusive choices (e.g. Official / Custom, ChatGPT / API Key).
@MainActor
final class LodyFormSegmentedRow: UIView {
  var onSelect: ((String) -> Void)?
  private let iconView = UIImageView()
  private let titleLabel = UILabel()
  private let control = UISegmentedControl()
  private var ids: [String] = []

  init(id: String, title: String, symbol: String) {
    super.init(frame: .zero)
    accessibilityIdentifier = id
    iconView.image = UIImage(systemName: symbol)
    iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)
    iconView.tintColor = .lodySecondary
    iconView.setContentHuggingPriority(.required, for: .horizontal)

    titleLabel.text = title
    titleLabel.font = .dynamic(of: 13, weight: .medium)
    titleLabel.textColor = .lodySecondary

    let headerRow = UIStackView(arrangedSubviews: [iconView, titleLabel, UIView()])
    headerRow.axis = .horizontal
    headerRow.alignment = .center
    headerRow.spacing = 6

    control.accessibilityIdentifier = id + ":control"
    control.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      let index = self.control.selectedSegmentIndex
      guard index >= 0, index < self.ids.count else { return }
      self.onSelect?(self.ids[index])
    }, for: .valueChanged)

    let outer = UIStackView(arrangedSubviews: [headerRow, control])
    outer.axis = .vertical
    outer.spacing = 8
    outer.translatesAutoresizingMaskIntoConstraints = false
    addSubview(outer)

    let margin = LodyFormGroup.margin
    NSLayoutConstraint.activate([
      outer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: margin),
      outer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -margin),
      outer.topAnchor.constraint(equalTo: topAnchor, constant: 10),
      outer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  var isEnabled: Bool {
    get { control.isEnabled }
    set { control.isEnabled = newValue }
  }

  func update(options: [(id: String, title: String)], selectedID: String?) {
    let nextIDs = options.map(\.id)
    if nextIDs != ids {
      ids = nextIDs
      control.removeAllSegments()
      for (index, option) in options.enumerated() {
        control.insertSegment(withTitle: option.title, at: index, animated: false)
      }
    }
    if let selectedID, let index = ids.firstIndex(of: selectedID) {
      if control.selectedSegmentIndex != index { control.selectedSegmentIndex = index }
    } else if !ids.isEmpty {
      control.selectedSegmentIndex = 0
    }
  }
}

/// Read-only icon + title + trailing pill badge row (e.g. locked account mode or Desktop-only notice).
@MainActor
final class LodyFormBadgeRow: UIView {
  private let iconView = UIImageView()
  private let titleLabel = UILabel()
  private let pill = LodyFormPill()

  init(id: String, title: String, symbol: String) {
    super.init(frame: .zero)
    accessibilityIdentifier = id
    isAccessibilityElement = true
    accessibilityLabel = title
    iconView.image = UIImage(systemName: symbol)
    iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)
    iconView.tintColor = .lodySecondary
    iconView.contentMode = .scaleAspectFit
    iconView.setContentHuggingPriority(.required, for: .horizontal)

    titleLabel.text = title
    titleLabel.font = .dynamic(of: 15)
    titleLabel.textColor = .lodySecondary
    titleLabel.numberOfLines = 0

    let row = UIStackView(arrangedSubviews: [iconView, titleLabel, UIView(), pill])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 10
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)

    let margin = LodyFormGroup.margin
    NSLayoutConstraint.activate([
      heightAnchor.constraint(greaterThanOrEqualToConstant: 46),
      iconView.widthAnchor.constraint(equalToConstant: 22),
      row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: margin),
      row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -margin),
      row.topAnchor.constraint(equalTo: topAnchor, constant: 10),
      row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func update(title: String? = nil, badge: String, badgeSymbol: String? = nil, tone: LodyFormBadgeTone = .neutral) {
    if let title {
      titleLabel.text = title
      accessibilityLabel = title
    }
    pill.update(text: badge, symbol: badgeSymbol, tone: tone)
    accessibilityValue = badge
  }
}

/// Edits or adds one environment variable. Saved values are never shown: an existing variable is
/// kept, replaced with a new value or removed; Add takes a new name and its value.
@MainActor
final class AgentProviderEnvSheet: LodyFormController {
  enum Choice: String { case keep = "envKeep", replace = "envReplace", remove = "envRemove" }

  private let name: String?
  private let saved: Bool
  private let isValidName: (String) -> Bool
  private let done: (String, Choice, String) -> Void
  private var choice: Choice
  private let keyField = LodyFormInlineFieldRow(
    id: "provider-env-key",
    title: AgentProviderSections.text("envKey"),
    symbol: "tag",
    placeholder: "API_KEY",
    limit: 128,
    monospace: true
  )
  private let valueField = LodyFormInlineFieldRow(
    id: "provider-env-value",
    title: AgentProviderSections.text("envValue"),
    symbol: "lock",
    placeholder: "••••••••",
    limit: 32000,
    monospace: true,
    secure: true
  )
  private let actionSegment = LodyFormSegmentedRow(
    id: "provider-env-mode",
    title: AgentProviderSections.text("envAction"),
    symbol: "slider.horizontal.3"
  )
  private var valueRowContainer: UIView?
  private lazy var doneItem = Self.barButton(symbol: "checkmark", label: AgentProviderSections.text("done"), prominent: true) { [weak self] in
    self?.finish()
  }

  init(name: String?, saved: Bool, choice: Choice, isValidName: @escaping (String) -> Bool,
       done: @escaping (String, Choice, String) -> Void) {
    self.name = name
    self.saved = saved
    self.choice = name == nil ? .replace : choice
    self.isValidName = isValidName
    self.done = done
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    keyField.onChanged = { [weak self] _ in self?.render() }
    valueField.onChanged = { [weak self] _ in self?.render() }
    actionSegment.onSelect = { [weak self] raw in
      guard let self, let next = Choice(rawValue: raw) else { return }
      self.choice = next
      if next != .replace { self.valueField.text = "" }
      self.render()
    }
    if name == nil {
      stack.addArrangedSubview(LodyFormGroup(keyField, valueField))
    } else {
      let group = LodyFormGroup(actionSegment, valueField)
      valueRowContainer = valueField
      stack.addArrangedSubview(group)
    }
    render()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    if !isPushedInNavigation {
      let cancel = Self.barButton(symbol: "xmark", label: String(localized: "common.cancel", bundle: .lody)) { [weak self] in
        self?.closeForm()
      }
      header?.leftBarButtonItems = [cancel]
    }
    header?.rightBarButtonItems = [doneItem]
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if name == nil { keyField.focus() }
  }

  private var choices: [Choice] { saved ? [.keep, .replace, .remove] : [.replace, .remove] }

  private func render() {
    guard isViewLoaded else { return }
    actionSegment.update(
      options: choices.map { ($0.rawValue, AgentProviderSections.text($0.rawValue)) },
      selectedID: choice.rawValue
    )
    if let valueRowContainer {
      LodyFormGroup.setRow(valueRowContainer, hidden: choice != .replace)
    }
    let keyTrimmed = keyField.text.trimmingCharacters(in: .whitespacesAndNewlines)
    doneItem.isEnabled = name != nil || isValidName(keyTrimmed)
  }

  private func finish() {
    guard doneItem.isEnabled else { return }
    let entered = choice == .replace ? valueField.text : ""
    valueField.text = ""
    let finalKey = name ?? keyField.text.trimmingCharacters(in: .whitespacesAndNewlines)
    done(finalKey, choice, entered)
    closeForm()
  }
}
