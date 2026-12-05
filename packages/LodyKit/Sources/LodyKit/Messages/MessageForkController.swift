import LodyCore
import LodyDesignSystem
import UIKit

@MainActor
struct MessageForkService {
  var readFork: @MainActor () async throws -> RuntimeContract.ForkSessionResult
  var sendFork: @MainActor (_ targetSessionId: String) async throws -> RuntimeContract.ForkSessionResult
  var copyContext: @MainActor () async throws -> RuntimeContract.ConversationMarkdownResult
  var writeClipboard: @MainActor (_ text: String) -> Void = { UIPasteboard.general.string = $0 }

  static func live(
    sessionId: String,
    entryId: String,
    workspaceId: String,
    participants: [String: String],
    copyService: SessionCopyService
  ) -> MessageForkService {
    func callFork(
      _ action: RuntimeContract.ForkSessionParamsAction,
      targetSessionId: String? = nil
    ) async throws -> RuntimeContract.ForkSessionResult {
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

    return MessageForkService(
      readFork: {
        try await callFork(.read)
      },
      sendFork: { targetSessionId in
        try await callFork(.send, targetSessionId: targetSessionId)
      },
      copyContext: {
        let incompleteNotice = String(localized: "session.copy.markdownIncomplete", bundle: .lody)
        let params = RuntimeContract.ConversationMarkdownParams(
          workspaceId: workspaceId,
          sessionId: sessionId,
          participants: participants,
          incompleteNotice: incompleteNotice,
          throughMessageId: entryId
        )
        return try await copyService.markdown(params)
      }
    )
  }
}

@MainActor
final class MessageForkController: UIViewController {
  private enum Phase: Equatable {
    case loading
    case ready
    case forking
    case fallback(message: String)
  }

  private let sessionId: String
  private let entryId: String
  private let target = UUID().uuidString.lowercased()
  private let service: MessageForkService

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

  private var phase: Phase = .loading
  private var attempted = false
  private var copying = false
  private var loadTask: Task<Void, Never>?
  private var copyTask: Task<Void, Never>?

  init(sessionId: String, entryId: String, service: MessageForkService) {
    self.sessionId = sessionId
    self.entryId = entryId
    self.service = service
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

    let divider = UIView()
    divider.backgroundColor = .separator
    divider.translatesAutoresizingMaskIntoConstraints = false
    divider.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale).isActive = true

    let dividerInset = UIView()
    dividerInset.addSubview(divider)
    NSLayoutConstraint.activate([
      divider.leadingAnchor.constraint(equalTo: dividerInset.leadingAnchor, constant: 64),
      divider.trailingAnchor.constraint(equalTo: dividerInset.trailingAnchor),
      divider.topAnchor.constraint(equalTo: dividerInset.topAnchor),
      divider.bottomAnchor.constraint(equalTo: dividerInset.bottomAnchor),
    ])

    let cardStack = UIStackView(arrangedSubviews: [forkRow, dividerInset, copyRow])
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

    fallbackCopyButton.accessibilityIdentifier = "message-fork-copy-markdown"
    fallbackCopyButton.addAction(UIAction { [weak self] _ in self?.copyContextMarkdown() }, for: .touchUpInside)
    applyFallbackCopyButtonConfiguration()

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

  private func applyFallbackCopyButtonConfiguration() {
    var config = UIButton.Configuration.lodyProminent(font: .dynamic(of: 15, weight: .semibold))
    config.cornerStyle = .capsule
    config.title = String(localized: "message.fork.copyContext", bundle: .lody)
    config.image = Self.symbolImage(LodyIcon.copy.uiImage ?? UIImage(systemName: "doc.on.doc"), size: 16)
    config.imagePadding = 8
    config.contentInsets = .init(top: 14, leading: 20, bottom: 14, trailing: 20)
    config.showsActivityIndicator = copying
    fallbackCopyButton.configuration = config
  }

  private func render() {
    let isForking = phase == .forking
    isModalInPresentation = isForking
    parent?.isModalInPresentation = isForking

    switch phase {
    case .loading:
      loadingContainer.isHidden = false
      loadingSpinner.startAnimating()
      optionsCard.isHidden = true
      fallbackContainer.isHidden = true
    case .ready:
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
    case .fallback(let message):
      loadingContainer.isHidden = true
      loadingSpinner.stopAnimating()
      optionsCard.isHidden = true
      fallbackContainer.isHidden = false
      noticeLabel.text = message
      fallbackCopyButton.isEnabled = !copying
      applyFallbackCopyButtonConfiguration()
    }
  }

  private func loadAvailability() {
    loadTask?.cancel()
    loadTask = Task { [weak self] in
      guard let self else { return }
      do {
        let result = try await self.service.readFork()
        guard !Task.isCancelled else { return }
        if result.state == .ready {
          self.phase = .ready
        } else {
          self.phase = .fallback(message: Self.unavailableMessage(for: result.reason))
        }
      } catch {
        guard !Task.isCancelled else { return }
        self.phase = .fallback(message: Self.unavailableMessage(for: .notReady))
      }
      self.render()
    }
  }

  private func sendFork() {
    guard !attempted, !copying, phase == .ready else { return }
    attempted = true
    phase = .forking
    render()

    Task { [weak self] in
      guard let self else { return }
      do {
        let result = try await self.service.sendFork(self.target)
        if result.state == .created {
          self.isModalInPresentation = false
          self.parent?.isModalInPresentation = false
          LodyShell.shared.openSessionFromExternal(self.target)
          return
        }
        if result.state == .rejected {
          self.phase = .fallback(message: Self.unavailableMessage(for: result.reason))
        } else {
          self.phase = .fallback(message: String(localized: "message.action.unknown", bundle: .lody))
        }
      } catch {
        self.phase = .fallback(message: String(localized: "message.action.unknown", bundle: .lody))
      }
      self.render()
    }
  }

  private func copyContextMarkdown() {
    guard !copying, phase != .forking else { return }
    copying = true
    render()

    copyTask?.cancel()
    copyTask = Task { [weak self] in
      guard let self else { return }
      do {
        let result = try await self.service.copyContext()
        guard !Task.isCancelled else { return }
        self.copying = false
        switch result {
        case .empty:
          self.render()
          LodyToastOverlay.shared.show(
            message: String(localized: "session.copy.markdownEmpty", bundle: .lody),
            kind: .neutral
          )
        case .ready(let ready):
          self.service.writeClipboard(ready.markdown)
          let confirmation = SessionController.describeMarkdown(ready)
          LodyShell.shared.close(from: self)
          LodyToastOverlay.shared.show(message: confirmation, kind: .neutral)
        }
      } catch {
        guard !Task.isCancelled else { return }
        self.copying = false
        self.render()
        LodyToastOverlay.shared.show(
          message: String(localized: "session.copy.markdownFailed", bundle: .lody),
          kind: .error
        )
      }
    }
  }

  fileprivate static func symbolImage(_ source: UIImage?, size: CGFloat) -> UIImage? {
    guard let source else { return nil }
    let targetSize = CGSize(width: size, height: size)
    return UIGraphicsImageRenderer(size: targetSize).image { _ in
      source.draw(in: CGRect(origin: .zero, size: targetSize))
    }.withRenderingMode(.alwaysTemplate)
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

    iconView.image = MessageForkController.symbolImage(icon, size: 17)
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
