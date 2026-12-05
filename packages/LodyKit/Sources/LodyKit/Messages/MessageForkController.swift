import LodyCore
import LodyDesignSystem
import UIKit

@MainActor
final class MessageForkController: UIViewController {
  typealias ForkAction = @MainActor (
    _ action: RuntimeContract.ForkSessionParamsAction,
    _ targetSessionId: String?
  ) async throws -> RuntimeContract.ForkSessionResult

  /// Single state machine: `forking` and `loading` cannot copy, and `fallback` has no path back
  /// to `ready`, structurally preventing uncertain-fork replays.
  private enum State: Equatable {
    case loading
    case ready(copying: Bool = false)
    case forking
    case fallback(message: String, copying: Bool = false)
  }

  private let target = UUID().uuidString.lowercased()
  private let copyContext: @MainActor () async -> Bool
  private let fork: ForkAction

  private let scrollView = UIScrollView()
  private let rootStack = UIStackView()
  private let loadingContainer = UIView()
  private let loadingSpinner = UIActivityIndicatorView(style: .medium)

  private let optionsCard = UIView()
  private let forkRow = ForkOptionRow(
    icon: LodyIcon.branch.uiImage ?? UIImage(systemName: "arrow.triangle.branch"),
    title: String(localized: "message.fork.newTab", bundle: .lody),
    subtitle: String(localized: "message.fork.explanation", bundle: .lody),
    accessibilityIdentifier: "message-fork-new-tab"
  )
  private let copyRow = ForkOptionRow(
    icon: LodyIcon.copy.uiImage ?? UIImage(systemName: "doc.on.doc"),
    title: String(localized: "message.fork.copyContext", bundle: .lody),
    subtitle: String(localized: "message.fork.copyContextHint", bundle: .lody),
    accessibilityIdentifier: "message-fork-copy-row"
  )

  private let fallbackContainer = UIStackView()
  private let noticeLabel = UILabel()
  private let fallbackCopyButton = UIButton(type: .system)
  private let fallbackHintLabel = UILabel()

  private var state: State = .loading
  private var loadTask: Task<Void, Never>?
  private var copyTask: Task<Void, Never>?

  init(
    sessionId: String,
    entryId: String,
    copyContext: @escaping @MainActor () async -> Bool,
    fork: ForkAction? = nil
  ) {
    self.copyContext = copyContext
    self.fork = fork ?? { action, targetSessionId in
      guard let runtime = DataRuntime.current, runtime.sessionId == sessionId else {
        throw OutboxError.scopeExpired
      }
      return try await runtime.workspaceCall(RuntimeContract.Calls.ForkSession.self) { workspace, _ in
        RuntimeContract.ForkSessionParams(
          workspaceId: workspace,
          sourceSessionId: sessionId,
          sourceTurnId: entryId,
          action: action,
          targetSessionId: targetSessionId
        )
      }
    }
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "message.fork.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    loadTask?.cancel()
    copyTask?.cancel()
  }

  static func unavailableMessage(for reason: RuntimeContract.ForkSessionRejectReason?) -> String {
    let key: String
    switch reason {
    case .unsupportedProvider:
      key = "message.fork.unsupportedProvider"
    case .archived:
      key = "message.fork.archived"
    case .readOnly:
      key = "message.fork.readOnly"
    case .notReady:
      key = "message.fork.syncing"
    case .turnUnavailable, nil:
      key = "message.fork.turnUnavailable"
    }
    return String(localized: String.LocalizationValue(key), bundle: .lody)
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyBackground
    view.accessibilityIdentifier = "message-fork-sheet"

    configureViews()
    installConstraints()
    render()
    loadAvailability()
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    if isBeingDismissed || parent?.isBeingDismissed == true {
      loadTask?.cancel()
      copyTask?.cancel()
    }
  }

  private func configureViews() {
    scrollView.alwaysBounceVertical = false
    scrollView.showsHorizontalScrollIndicator = false

    rootStack.axis = .vertical
    rootStack.spacing = 16

    loadingSpinner.hidesWhenStopped = true
    loadingSpinner.accessibilityIdentifier = "message-fork-loading"

    optionsCard.backgroundColor = .lodyInset
    optionsCard.layer.cornerRadius = 16
    optionsCard.layer.cornerCurve = .continuous
    optionsCard.clipsToBounds = true

    forkRow.addAction(UIAction { [weak self] _ in self?.sendFork() }, for: .touchUpInside)
    copyRow.addAction(UIAction { [weak self] _ in self?.copyContextMarkdown() }, for: .touchUpInside)

    let cardStack = UIStackView(arrangedSubviews: [forkRow, LodyFormGroup.hairline(leading: 64), copyRow])
    cardStack.axis = .vertical
    cardStack.spacing = 0
    cardStack.translatesAutoresizingMaskIntoConstraints = false
    optionsCard.addSubview(cardStack)
    NSLayoutConstraint.activate([
      cardStack.topAnchor.constraint(equalTo: optionsCard.topAnchor),
      cardStack.leadingAnchor.constraint(equalTo: optionsCard.leadingAnchor),
      cardStack.trailingAnchor.constraint(equalTo: optionsCard.trailingAnchor),
      cardStack.bottomAnchor.constraint(equalTo: optionsCard.bottomAnchor),
    ])

    noticeLabel.numberOfLines = 0
    noticeLabel.font = .preferredFont(forTextStyle: .subheadline)
    noticeLabel.adjustsFontForContentSizeCategory = true
    noticeLabel.textColor = .secondaryLabel
    noticeLabel.accessibilityIdentifier = "message-fork-notice"

    var copyConfig = UIButton.Configuration.lodyProminent(font: .dynamic(of: 15, weight: .semibold))
    copyConfig.cornerStyle = .capsule
    copyConfig.title = String(localized: "message.fork.copyContext", bundle: .lody)
    copyConfig.image = LodyIcon.copy.uiImage?
      .preparingThumbnail(of: CGSize(width: LodyIconSize.sm, height: LodyIconSize.sm))?
      .withRenderingMode(.alwaysTemplate)
      ?? UIImage(systemName: "doc.on.doc")
    copyConfig.imagePadding = 8
    copyConfig.contentInsets = .init(top: 14, leading: 20, bottom: 14, trailing: 20)
    fallbackCopyButton.configuration = copyConfig
    fallbackCopyButton.accessibilityIdentifier = "message-fork-copy-markdown"
    fallbackCopyButton.addAction(UIAction { [weak self] _ in self?.copyContextMarkdown() }, for: .touchUpInside)

    fallbackHintLabel.numberOfLines = 0
    fallbackHintLabel.font = .preferredFont(forTextStyle: .footnote)
    fallbackHintLabel.adjustsFontForContentSizeCategory = true
    fallbackHintLabel.textColor = .tertiaryLabel
    fallbackHintLabel.textAlignment = .center
    fallbackHintLabel.text = String(localized: "message.fork.copyContextHint", bundle: .lody)

    fallbackContainer.axis = .vertical
    fallbackContainer.spacing = 16
    fallbackContainer.setCustomSpacing(10, after: fallbackCopyButton)
    fallbackContainer.addArrangedSubview(noticeLabel)
    fallbackContainer.addArrangedSubview(fallbackCopyButton)
    fallbackContainer.addArrangedSubview(fallbackHintLabel)

    loadingContainer.addSubview(loadingSpinner)
    loadingSpinner.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      loadingSpinner.centerXAnchor.constraint(equalTo: loadingContainer.centerXAnchor),
      loadingSpinner.topAnchor.constraint(equalTo: loadingContainer.topAnchor, constant: 28),
      loadingSpinner.bottomAnchor.constraint(equalTo: loadingContainer.bottomAnchor, constant: -28),
    ])

    rootStack.addArrangedSubview(loadingContainer)
    rootStack.addArrangedSubview(optionsCard)
    rootStack.addArrangedSubview(fallbackContainer)
  }

  private func installConstraints() {
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    rootStack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(scrollView)
    scrollView.addSubview(rootStack)

    NSLayoutConstraint.activate([
      scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      scrollView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
      scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

      rootStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 12),
      rootStack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: 20),
      rootStack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -20),
      rootStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -24),
      fallbackCopyButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 50),
    ])
  }

  private func render() {
    let isForking = state == .forking
    isModalInPresentation = isForking
    parent?.isModalInPresentation = isForking

    switch state {
    case .loading:
      loadingContainer.isHidden = false
      loadingSpinner.startAnimating()
      optionsCard.isHidden = true
      fallbackContainer.isHidden = true
    case .ready(let copying):
      loadingContainer.isHidden = true
      loadingSpinner.stopAnimating()
      optionsCard.isHidden = false
      fallbackContainer.isHidden = true
      forkRow.isEnabled = !copying
      forkRow.isBusy = false
      copyRow.isEnabled = !copying
      copyRow.isBusy = copying
    case .forking:
      loadingContainer.isHidden = true
      loadingSpinner.stopAnimating()
      optionsCard.isHidden = false
      fallbackContainer.isHidden = true
      forkRow.isEnabled = false
      forkRow.isBusy = true
      copyRow.isEnabled = false
      copyRow.isBusy = false
    case .fallback(let message, let copying):
      loadingContainer.isHidden = true
      loadingSpinner.stopAnimating()
      optionsCard.isHidden = true
      fallbackContainer.isHidden = false
      noticeLabel.text = message
      fallbackCopyButton.isEnabled = !copying
      fallbackCopyButton.configuration?.showsActivityIndicator = copying
    }
  }

  private func loadAvailability() {
    loadTask?.cancel()
    loadTask = Task { [weak self] in
      guard let self else { return }
      do {
        switch try await self.fork(.read, nil) {
        case .ready:
          guard !Task.isCancelled else { return }
          self.state = .ready()
        case .rejected(let rejected):
          guard !Task.isCancelled else { return }
          self.state = .fallback(message: Self.unavailableMessage(for: rejected.reason))
        case .created, .unknown:
          guard !Task.isCancelled else { return }
          self.state = .fallback(message: Self.unavailableMessage(for: nil))
        }
      } catch {
        guard !Task.isCancelled else { return }
        self.state = .fallback(message: Self.unavailableMessage(for: .notReady))
      }
      self.render()
    }
  }

  private func sendFork() {
    guard case .ready(copying: false) = state else { return }
    state = .forking
    render()

    Task { [weak self] in
      guard let self else { return }
      do {
        switch try await self.fork(.send, self.target) {
        case .created:
          self.isModalInPresentation = false
          self.parent?.isModalInPresentation = false
          LodyShell.shared.openSessionFromExternal(self.target)
          return
        case .rejected(let rejected):
          self.state = .fallback(message: Self.unavailableMessage(for: rejected.reason))
        case .ready, .unknown:
          self.state = .fallback(message: String(localized: "message.action.unknown", bundle: .lody))
        }
      } catch {
        self.state = .fallback(message: String(localized: "message.action.unknown", bundle: .lody))
      }
      self.render()
    }
  }

  private func copyContextMarkdown() {
    switch state {
    case .ready(copying: false):
      state = .ready(copying: true)
    case .fallback(let message, copying: false):
      state = .fallback(message: message, copying: true)
    case .loading, .forking, .ready(copying: true), .fallback(_, copying: true):
      return
    }
    render()

    copyTask?.cancel()
    copyTask = Task { [weak self] in
      guard let self else { return }
      let copied = await self.copyContext()
      guard !Task.isCancelled else { return }
      if copied {
        LodyShell.shared.close(from: self)
        return
      }
      switch self.state {
      case .ready(copying: true):
        self.state = .ready(copying: false)
      case .fallback(let message, copying: true):
        self.state = .fallback(message: message, copying: false)
      default:
        break
      }
      self.render()
    }
  }
}

@MainActor
private final class ForkOptionRow: UIControl {
  private let iconBadge = UIView()
  private let iconView = UIImageView()
  private let titleLabel = UILabel()
  private let subtitleLabel = UILabel()
  private let chevronView = UIImageView()
  private let spinner = UIActivityIndicatorView(style: .medium)

  var isBusy = false {
    didSet {
      chevronView.isHidden = isBusy
      if isBusy { spinner.startAnimating() } else { spinner.stopAnimating() }
    }
  }

  override var isHighlighted: Bool {
    didSet {
      backgroundColor = isHighlighted ? .lodyInsetSelected : .clear
    }
  }

  override var isEnabled: Bool {
    didSet {
      alpha = isEnabled ? 1.0 : 0.55
    }
  }

  init(icon: UIImage?, title: String, subtitle: String, accessibilityIdentifier: String) {
    super.init(frame: .zero)
    backgroundColor = .clear
    isAccessibilityElement = true
    accessibilityTraits = .button
    accessibilityLabel = title
    accessibilityHint = subtitle
    self.accessibilityIdentifier = accessibilityIdentifier

    iconBadge.backgroundColor = .tertiarySystemFill
    iconBadge.layer.cornerRadius = 10
    iconBadge.layer.cornerCurve = .continuous
    iconBadge.isUserInteractionEnabled = false

    iconView.image = icon?.withRenderingMode(.alwaysTemplate)
    iconView.tintColor = .label
    iconView.contentMode = .scaleAspectFit
    iconView.isUserInteractionEnabled = false

    titleLabel.text = title
    titleLabel.font = .dynamic(of: 15, weight: .semibold)
    titleLabel.textColor = .label
    titleLabel.numberOfLines = 0
    titleLabel.isUserInteractionEnabled = false

    subtitleLabel.text = subtitle
    subtitleLabel.font = .preferredFont(forTextStyle: .footnote)
    subtitleLabel.adjustsFontForContentSizeCategory = true
    subtitleLabel.textColor = .secondaryLabel
    subtitleLabel.numberOfLines = 0
    subtitleLabel.isUserInteractionEnabled = false

    chevronView.image = UIImage(
      systemName: "chevron.right",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
    )
    chevronView.tintColor = .tertiaryLabel
    chevronView.contentMode = .scaleAspectFit
    chevronView.setContentHuggingPriority(.required, for: .horizontal)
    chevronView.setContentCompressionResistancePriority(.required, for: .horizontal)
    chevronView.isUserInteractionEnabled = false

    spinner.hidesWhenStopped = true
    spinner.isUserInteractionEnabled = false

    let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
    textStack.axis = .vertical
    textStack.spacing = 3
    textStack.isUserInteractionEnabled = false

    let trailing = UIView()
    trailing.isUserInteractionEnabled = false
    for subview in [chevronView, spinner] {
      subview.translatesAutoresizingMaskIntoConstraints = false
      trailing.addSubview(subview)
    }

    iconView.translatesAutoresizingMaskIntoConstraints = false
    iconBadge.addSubview(iconView)

    let rowStack = UIStackView(arrangedSubviews: [iconBadge, textStack, trailing])
    rowStack.axis = .horizontal
    rowStack.alignment = .center
    rowStack.spacing = 12
    rowStack.isUserInteractionEnabled = false
    rowStack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(rowStack)

    NSLayoutConstraint.activate([
      heightAnchor.constraint(greaterThanOrEqualToConstant: 60),
      iconBadge.widthAnchor.constraint(equalToConstant: 36),
      iconBadge.heightAnchor.constraint(equalToConstant: 36),
      iconView.widthAnchor.constraint(equalToConstant: 17),
      iconView.heightAnchor.constraint(equalToConstant: 17),
      iconView.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
      iconView.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),

      trailing.widthAnchor.constraint(equalToConstant: 20),
      trailing.heightAnchor.constraint(equalToConstant: 20),
      chevronView.centerXAnchor.constraint(equalTo: trailing.centerXAnchor),
      chevronView.centerYAnchor.constraint(equalTo: trailing.centerYAnchor),
      spinner.centerXAnchor.constraint(equalTo: trailing.centerXAnchor),
      spinner.centerYAnchor.constraint(equalTo: trailing.centerYAnchor),

      rowStack.topAnchor.constraint(equalTo: topAnchor, constant: 14),
      rowStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
      rowStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
      rowStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
}
