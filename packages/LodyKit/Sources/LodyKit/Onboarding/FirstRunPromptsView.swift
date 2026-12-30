import LodyDesignSystem
import UIKit

/// Things to send as the first task. A computer that was just set up has no
/// project, so prompts about code wait until one is chosen.
@MainActor
final class FirstRunPromptsView: UIStackView {
  private let pick: @MainActor (String) -> Void
  private var hasProject: Bool?

  init(pick: @escaping @MainActor (String) -> Void) {
    self.pick = pick
    super.init(frame: .zero)
    axis = .vertical
    alignment = .leading
    spacing = LodySpacing.sm
    accessibilityIdentifier = "first-run-prompts"
    show(project: false)
  }

  @available(*, unavailable)
  required init(coder: NSCoder) { fatalError() }

  func show(project: Bool) {
    guard hasProject != project else { return }
    hasProject = project
    arrangedSubviews.forEach { $0.removeFromSuperview() }
    for key in project ? ["organize", "tests", "entry"] : ["tools", "page"] {
      addArrangedSubview(button(FirstRunCarousel.text("firstRun.prompt.\(key)"), key: key))
    }
  }

  private func button(_ text: String, key: String) -> UIButton {
    var configuration = UIButton.Configuration.plain()
    configuration.attributedTitle = AttributedString(text, attributes: AttributeContainer([.font: LodyTextStyle.bodySmall.uiFont]))
    configuration.baseForegroundColor = LodyUIColor.textPrimary
    configuration.titleAlignment = .leading
    configuration.contentInsets = NSDirectionalEdgeInsets(top: LodySpacing.sm, leading: LodySpacing.lg, bottom: LodySpacing.sm, trailing: LodySpacing.lg)
    configuration.background.cornerRadius = LodySize.touchTarget / 2
    configuration.background.strokeColor = LodyUIColor.borderDefault
    configuration.background.strokeWidth = 1
    let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
      UISelectionFeedbackGenerator().selectionChanged()
      self?.pick(text)
    })
    button.accessibilityIdentifier = "first-run-prompt-\(key)"
    button.heightAnchor.constraint(greaterThanOrEqualToConstant: LodySize.touchTarget).isActive = true
    return button
  }
}
