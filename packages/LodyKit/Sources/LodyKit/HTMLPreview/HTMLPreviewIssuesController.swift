import UIKit

@MainActor
final class HTMLPreviewIssuesController: UIViewController {
  private let path: String
  private let issues: [[String: String]]
  private let send: @MainActor (String) async throws -> PreviewFeedbackResult
  private let openSession: @MainActor () -> Void
  private let list = LodyGroupedList(frame: .zero)
  private let footer = UIStackView()
  private let button = UIButton(configuration: .filled())
  private var sent = false

  init(
    path: String, issues: [[String: String]], send: @escaping @MainActor (String) async throws -> PreviewFeedbackResult,
    openSession: @escaping @MainActor () -> Void
  ) {
    self.path = path
    self.issues = issues
    self.send = send
    self.openSession = openSession
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "html.issues.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyBackground
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(list)
    list.setSections(issues.enumerated().map { index, issue in
      var row = LodyListRow()
      row.id = "html-issue-\(index)"
      row.title = HTMLPreviewText.issue(issue)
      row.subtitle = issue["path"] ?? ""
      row.subtitleMono = true
      row.wrapSubtitle = true
      row.image = "exclamationmark.triangle"
      row.imageTint = "warning"
      var section = LodyListSection()
      section.id = "issue-\(index)"
      section.header = issue["reference"] ?? ""
      section.rows = [row]
      return section
    })
    button.configuration?.title = String(localized: "html.feedback.send", bundle: .lody)
    button.configuration?.baseBackgroundColor = .systemBlue
    button.configuration?.baseForegroundColor = .white
    button.accessibilityIdentifier = "html-feedback-send"
    button.configuration?.cornerStyle = .capsule
    button.addAction(UIAction { [weak self] _ in self?.pressed() }, for: .primaryActionTriggered)
    footer.axis = .vertical
    footer.spacing = 12
    footer.addArrangedSubview(button)
    footer.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(footer)
    NSLayoutConstraint.activate([
      footer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      footer.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
      footer.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
      button.heightAnchor.constraint(greaterThanOrEqualToConstant: 50),
    ])
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    list.setBottomInset(view.bounds.maxY - footer.frame.minY)
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    guard let host = parent?.navigationItem else { return }
    let close = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in self?.close() })
    close.accessibilityIdentifier = "html-issues-close"
    close.accessibilityLabel = String(localized: "native.close", bundle: .lody)
    host.leftBarButtonItems = [close]
  }

  /// The sheet closes on the tap; the outcome is a notice that leads to the conversation.
  private func pressed() {
    guard !sent else { return }
    sent = true
    let report = HTMLPreviewText.report(path: path, issues: issues)
    close()
    Task { @MainActor [send, openSession] in
      let key: String
      let kind: LodyToastKind
      do {
        key = "html.feedback." + (try await send(report)).rawValue
        kind = .neutral
      } catch {
        key = error as? PreviewFeedbackError == .pendingSend ? "html.feedback.pending" : "html.feedback.failed"
        kind = .error
      }
      LodyToastOverlay.shared.show(
        message: String(localized: String.LocalizationValue(key), bundle: .lody), kind: kind,
        actionTitle: String(localized: "html.feedback.conversation", bundle: .lody), action: openSession
      )
    }
  }

  private func close() {
    (navigationController ?? self).presentingViewController?.dismiss(animated: true)
  }
}
