import UIKit

@MainActor
final class SimulatorController: UIViewController {
  private let store: SessionSimulator
  private let simulator = LodySimulatorView(frame: .zero)
  private let notice = LodyEmptyStateView()

  init(store: SessionSimulator) { self.store = store; super.init(nibName: nil, bundle: nil) }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad(); view.backgroundColor = .lodyBackground
    for child in [simulator, notice] as [UIView] {
      child.frame = view.bounds; child.autoresizingMask = [.flexibleWidth, .flexibleHeight]; view.addSubview(child)
    }
    store.watch(self) { [weak self] in self?.render() }; render()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    if let parent { simulator.adoptZoomTransition(on: parent) }
    if isViewLoaded { render() }
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if navigationController == nil { simulator.returnToPreview() }
  }

  private func loc(_ key: String) -> String { String(localized: String.LocalizationValue(key), bundle: .lody) }
  private func action(_ key: String, _ sym: String, _ id: String, disabled: Bool) -> UIAction {
    UIAction(title: loc(key), image: UIImage(systemName: sym), attributes: disabled ? .disabled : []) { [weak self] _ in self?.simulator.perform(id) }
  }
  private func barButton(_ sym: String, _ key: String, _ id: String, enabled: Bool) -> UIBarButtonItem {
    let b = UIBarButtonItem(image: UIImage(systemName: sym), primaryAction: UIAction { [weak self] _ in self?.simulator.perform(id) })
    b.accessibilityLabel = loc(key); b.isEnabled = enabled; return b
  }

  private func render() {
    let source = store.streamSource, empty = source == nil
    simulator.setSource(source); simulator.isHidden = empty; notice.isHidden = !empty
    if empty {
      var cfg = LodyEmptyConfiguration(); cfg.text = store.phaseText; cfg.secondaryText = store.message; notice.configuration = cfg
    }
    parent?.navigationItem.title = store.name
    let home = barButton("house", "simulator.action.home", "home", enabled: !empty)
    let menu = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: UIMenu(children: buildMenu(empty: empty)))
    menu.accessibilityLabel = loc("common.more")
    if store.platform == .android {
      parent?.navigationItem.rightBarButtonItems = [menu, home, barButton("arrow.uturn.backward", "simulator.action.back", "back", enabled: !empty)]
    } else {
      parent?.navigationItem.rightBarButtonItems = [menu, home]
    }
  }

  private func buildMenu(empty: Bool) -> [UIMenuElement] {
    if store.platform == .android {
      let quality = UIMenu(title: loc("simulator.quality.label"), image: UIImage(systemName: "slider.horizontal.3"),
        children: DevicePreviewQuality.allCases.map { tier in
          UIAction(title: loc("simulator.quality." + tier.rawValue), attributes: empty ? .disabled : [],
                   state: store.quality == tier ? .on : .off) { [weak self] _ in self?.store.setQuality(tier) }
        })
      return [
        UIMenu(options: .displayInline, children: [action("simulator.action.recents", "square.on.square", "app-switcher", disabled: empty)]),
        UIMenu(options: .displayInline, children: [
          action("simulator.action.rotateLeft", "rotate.left", "rotate-left", disabled: empty),
          action("simulator.action.rotateRight", "rotate.right", "rotate-right", disabled: empty),
        ]),
        UIMenu(options: .displayInline, children: [
          UIMenu(title: loc("simulator.action.appearance"), image: UIImage(systemName: "circle.lefthalf.filled"), children: [
            action("simulator.appearance.light", "sun.max", "appearance-light", disabled: empty),
            action("simulator.appearance.dark", "moon", "appearance-dark", disabled: empty),
          ]),
          UIAction(title: loc("simulator.action.pasteText"), image: UIImage(systemName: "doc.on.clipboard"), attributes: empty ? .disabled : []) { [weak self] _ in self?.pasteText() },
          quality,
        ]),
        lifecycleMenu(),
      ]
    }
    let groups = [
      [("app-switcher", "appSwitcher", "square.stack"), ("lock", "lock", "lock")],
      [("rotate-left", "rotateLeft", "rotate.left"), ("rotate-right", "rotateRight", "rotate.right"), ("shake", "shake", "iphone.radiowaves.left.and.right")],
      [("volume-up", "volumeUp", "speaker.plus"), ("volume-down", "volumeDown", "speaker.minus"), ("action", "actionButton", "button.programmable")],
    ]
    var menus: [UIMenuElement] = groups.map { UIMenu(options: .displayInline, children: $0.map { action("simulator.action." + $1, $2, $0, disabled: empty) }) }
    if store.deviceType.localizedCaseInsensitiveContains("iPhone") || store.deviceType.localizedCaseInsensitiveContains("iPad") {
      let op = store.preview?.operationId
      menus.append(UIAction(title: loc("simulator.action.toggleKeyboard"), image: UIImage(systemName: "keyboard"), attributes: empty ? .disabled : []) { [weak self] _ in
        if let self, op != nil, store.preview?.operationId == op { simulator.perform("software-keyboard") }
      })
    }
    menus.append(lifecycleMenu()); return menus
  }

  private func lifecycleMenu() -> UIMenu {
    let android = store.platform == .android
    var children: [UIMenuElement] = [
      UIAction(title: loc(android ? "emulator.chooseAnother" : "simulator.chooseAnother"),
               image: UIImage(systemName: android ? DevicePlatform.androidSymbol : "iphone.gen3")) { [weak self] _ in
        guard let self else { return }
        LodyShell.shared.presentNative(SimulatorPickerController(store: store) { [weak self] in self?.store.start($0) },
                                       title: loc(android ? "emulator.choose" : "simulator.choose"), grabber: true)
      },
      UIAction(title: loc("simulator.stop"), image: UIImage(systemName: "stop.circle"),
               attributes: store.canShutdownDevice ? [] : .destructive) { [weak self] _ in self?.stop(shutdownDevice: false) },
    ]
    if store.canShutdownDevice {
      children.append(UIAction(title: loc(android ? "emulator.stopAndShutdown" : "simulator.stopAndShutdown"),
                               image: UIImage(systemName: "power"), attributes: .destructive) { [weak self] _ in self?.stop(shutdownDevice: true) })
    }
    return UIMenu(options: .displayInline, children: children)
  }

  private func pasteText() {
    let alert = UIAlertController(title: loc("simulator.action.pasteText"), message: loc("simulator.pasteText.message"), preferredStyle: .alert)
    alert.addTextField(); alert.addAction(UIAlertAction(title: loc("common.cancel"), style: .cancel))
    alert.addAction(UIAlertAction(title: loc("simulator.pasteText.send"), style: .default) { [weak self, weak alert] _ in
      if let text = alert?.textFields?.first?.text, !text.isEmpty { self?.simulator.perform("text", text: text) }
    })
    present(alert, animated: true)
  }

  private func stop(shutdownDevice: Bool = false) {
    Task { [weak self] in
      guard let self else { return }
      do { try await store.stop(shutdownDevice: shutdownDevice); SettingsPage.pop(self) }
      catch { LodyToastOverlay.shared.show(message: error.localizedDescription, kind: .error) }
    }
  }
}

@MainActor
final class SimulatorPickerController: UIViewController {
  private let store: SessionSimulator, selected: (SessionSimulator.Device) -> Void, list = LodyGroupedList(frame: .zero)
  private var devices: [SessionSimulator.Device] = [], error = "", task: Task<Void, Never>?

  private let onResume: (@MainActor () -> Void)?
  private var appeared = false
  private var resumed = false

  init(store: SessionSimulator, onResume: (@MainActor () -> Void)? = nil, selected: @escaping (SessionSimulator.Device) -> Void) {
    self.onResume = onResume
    self.store = store; self.selected = selected; super.init(nibName: nil, bundle: nil)
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  isolated deinit { task?.cancel() }

  override func viewDidLoad() {
    super.viewDidLoad()
    SettingsPage.host(list, in: self) { [weak self] name, body in
      guard name == "rowPress", let self, let id = body["id"] as? String else { return }
      if id == "retry" { load(); return }
      guard let device = devices.first(where: { $0.id == id }), device.available, !device.occupied else { return }
      navigationController?.dismiss(animated: true) { [selected] in selected(device) }
    }
    load()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    appeared = true
    showResumedDevice()
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    appeared = false
  }

  private func showResumedDevice() {
    guard resumed, appeared, let onResume, let navigationController, !navigationController.isBeingDismissed else { return }
    resumed = false
    navigationController.dismiss(animated: true, completion: onResume)
  }

  private func load() {
    task?.cancel(); error = ""; list.setLoading(true)
    task = Task { [weak self, store] in
      do {
        if self?.onResume != nil, try await store.resume() {
          guard !Task.isCancelled, let self else { return }
          resumed = true
          showResumedDevice()
          return
        }
        guard !Task.isCancelled, self != nil else { return }
        let d = try await store.devices(); guard !Task.isCancelled, let self else { return }; self.devices = d
      } catch { guard !Task.isCancelled, let self else { return }; self.error = error.localizedDescription }
      self?.render()
    }
  }

  private func render() {
    list.setLoading(false)
    let loc = { (k: String) in String(localized: String.LocalizationValue(k), bundle: .lody) }
    var sections: [LodyListSection] = []
    if !error.isEmpty {
      var s = LodyListSection(); s.id = "error"; s.footer = error
      var r = LodyListRow(); r.id = "retry"; r.title = loc("common.retry"); r.action = true
      s.rows = [r]; sections.append(s)
    }
    let android = store.platform == .android
    if error.isEmpty, devices.isEmpty {
      var s = LodyListSection(); s.id = "empty"
      var r = LodyListRow(); r.id = "empty"; r.title = loc(android ? "emulator.empty" : "simulator.empty")
      s.rows = [r]; sections.append(s)
    }
    let grouped = Dictionary(grouping: devices) { d -> String in
      if !d.available { return "unavailable" }
      return d.state == "Booted" ? "booted" : "shutdown"
    }
    for key in ["booted", "shutdown", "unavailable"] {
      guard let group = grouped[key], !group.isEmpty else { continue }
      var s = LodyListSection(); s.id = key; s.header = loc("simulator.section." + key)
      s.rows = group.map { d in
        var r = LodyListRow(); r.id = d.id; r.title = d.name; r.subtitle = d.runtime
        if android { r.image = DevicePlatform.androidSymbol } else { r.image = d.deviceType.hasPrefix("iPad") ? "ipad" : "iphone" }
        r.value = loc(d.state == "Booted" ? "simulator.device.preview" : "simulator.device.boot")
        if d.occupied { r.value = loc("simulator.device.occupied") }
        if !d.available { r.value = d.unavailableReason ?? "" }
        r.action = d.available && !d.occupied; return r
      }
      sections.append(s)
    }
    list.setSections(sections)
  }
}
