import UIKit

@main
final class ShareProbeHostApp: UIResponder, UIApplicationDelegate {
  func application(_ application: UIApplication, configurationForConnecting session: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
    let configuration = UISceneConfiguration(name: "Share Source", sessionRole: session.role)
    configuration.delegateClass = ShareProbeHostScene.self
    return configuration
  }
}

final class ShareProbeHostScene: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?
  func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
    guard let scene = scene as? UIWindowScene else { return }
    let window = UIWindow(windowScene: scene)
    window.rootViewController = ShareProbeSource()
    window.makeKeyAndVisible()
    self.window = window
  }
}

final class ShareProbeSource: UIViewController {
  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    let stack = UIStackView()
    stack.axis = .vertical
    stack.spacing = 16
    stack.alignment = .center
    stack.translatesAutoresizingMaskIntoConstraints = false

    let textButton = UIButton(type: .system)
    textButton.setTitle("Share test text", for: .normal)
    textButton.accessibilityIdentifier = "share-probe-host.open"
    textButton.addTarget(self, action: #selector(shareText), for: .touchUpInside)
    textButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true

    let fileButton = UIButton(type: .system)
    fileButton.setTitle("Share text and file", for: .normal)
    fileButton.accessibilityIdentifier = "share-probe-host.open-attachment"
    fileButton.addTarget(self, action: #selector(shareAttachment), for: .touchUpInside)
    fileButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true

    stack.addArrangedSubview(textButton)
    stack.addArrangedSubview(fileButton)
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
    ])
  }

  @objc private func shareText() {
    guard presentedViewController == nil else { return }
    let activity = UIActivityViewController(activityItems: ["Lody share probe: Please reply with exactly OK."], applicationActivities: nil)
    activity.popoverPresentationController?.sourceView = view
    present(activity, animated: false)
  }

  @objc private func shareAttachment() {
    guard presentedViewController == nil else { return }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("share-probe-note.txt")
    try? Data("Attached share payload".utf8).write(to: file, options: .atomic)
    let activity = UIActivityViewController(
      activityItems: ["Lody share probe with file", file],
      applicationActivities: nil
    )
    activity.popoverPresentationController?.sourceView = view
    present(activity, animated: false)
  }
}
