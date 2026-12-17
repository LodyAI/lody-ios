import UIKit

/// Read-aloud language and voice chosen inside Lody, from the voices installed on this device.
@MainActor
enum ReadAloudSettings {
  static var locale: Locale { Locale(identifier: Bundle.lody.preferredLocalizations.first ?? "en") }

  static func languageName(_ language: String) -> String { locale.localizedString(forIdentifier: language) ?? language }

  static func qualityName(_ quality: Int) -> String {
    [2: text("readAloud.enhanced"), 3: text("readAloud.premium")][quality] ?? ""
  }

  /// The chosen voice, while it is still installed for the chosen language.
  static func chosenVoice(_ voices: [MessageSpeech.Voice]) -> MessageSpeech.Voice? {
    let id = MessageSpeech.chosenVoice(language: LodyPreferences.readAloudLanguage, voice: LodyPreferences.readAloudVoice, voices: voices)
    return voices.first { $0.identifier == id }
  }

  /// "Auto · Simplified Chinese" while following each message, else the language and any chosen voice.
  static func summary() -> String {
    guard let language = LodyPreferences.readAloudLanguage else {
      let fallback = MessageSpeech.displayName(MessageSpeech.fallbackLanguage(), locale: locale)
      return String(format: text("preferences.readAloudAuto"), fallback)
    }
    let name = languageName(language)
    guard let voice = chosenVoice(MessageSpeech.installedVoices()) else { return name }
    return name + " · " + voice.name
  }

  // iOS offers no public link to its voice page, so name the path instead of leaving the app.
  static func showSystemVoicesPath() {
    var path = text("preferences.readAloudVoicesLegacy")
    if #available(iOS 26.0, *) { path = text("preferences.readAloudVoices") }
    LodyToastOverlay.shared.show(message: path, kind: .neutral)
  }

  static func text(_ key: String) -> String { String(localized: String.LocalizationValue("settings." + key), bundle: .lody) }
}

@MainActor
final class ReadAloudSettingsController: UIViewController {
  private let list = LodyGroupedList(frame: .zero)
  private var observers: [NSObjectProtocol] = []

  init() {
    super.init(nibName: nil, bundle: nil)
    title = ReadAloudSettings.text("preferences.readAloudLanguage")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit { observers.forEach(NotificationCenter.default.removeObserver) }

  override func viewDidLoad() {
    super.viewDidLoad()
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.accessibilityIdentifier = "read-aloud-settings"
    list.forwarded = { [weak self] name, body in self?.event(name, body) }
    view.addSubview(list)
    // Voices downloaded in Settings appear when the app returns; preview follows the speaker.
    for name in [Notification.Name.lodyPreferencesDidChange, UIApplication.didBecomeActiveNotification, MessageSpeaker.didChange] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.render() }
      })
    }
    render()
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    if MessageSpeaker.shared.entryID == MessageSpeaker.previewID { MessageSpeaker.shared.stop() }
  }

  private func render() {
    let automatic = ReadAloudSettings.text("readAloud.automatic")
    let language = LodyPreferences.readAloudLanguage
    let languageValue = language.map(ReadAloudSettings.languageName) ?? automatic
    var rows: [LodyListRow] = [
      .item("read-aloud-language-picker", ReadAloudSettings.text("readAloud.language"),
        value: languageValue, image: "globe", disclosure: true, navigates: true, accessibilityValue: languageValue),
    ]
    if language != nil {
      let voice = ReadAloudSettings.chosenVoice(MessageSpeech.installedVoices())?.name ?? automatic
      rows.append(.item("read-aloud-voice-picker", ReadAloudSettings.text("readAloud.voice"), value: voice,
        image: "speaker.wave.2", disclosure: true, navigates: true, accessibilityValue: voice))
    }
    rows.append(rateRow())
    let previewing = MessageSpeaker.shared.entryID == MessageSpeaker.previewID
    let preview = ReadAloudSettings.text(previewing ? "readAloud.stopPreview" : "readAloud.preview")
    list.setSections([
      .group("read-aloud", rows),
      .group("preview", [.item("read-aloud-preview", preview, image: previewing ? "stop.circle" : "play.circle")]),
      .group("system", [.item("read-aloud-more-voices", ReadAloudSettings.text("readAloud.manageVoices"), image: "arrow.down.circle")]),
    ], animated: false)
  }

  private func rateRow() -> LodyListRow {
    let current = LodyPreferences.readAloudRate.flatMap { MessageSpeech.rates.contains($0) ? $0 : nil } ?? "system"
    func title(_ key: String) -> String { ReadAloudSettings.text("readAloud.rate." + key) }
    var row = LodyListRow.item("read-aloud-rate", ReadAloudSettings.text("readAloud.rate"), value: title(current),
      image: "gauge.with.dots.needle.50percent", accessibilityValue: title(current))
    row.options = (["system"] + MessageSpeech.rates).map { key in
      var option = LodyListAction()
      option.id = key
      option.title = title(key)
      option.selected = key == current
      return option
    }
    return row
  }

  private func event(_ name: String, _ body: [String: Any]) {
    guard let id = body["id"] as? String else { return }
    if name == "rowAction", id == "read-aloud-rate", let value = body["actionId"] as? String {
      LodyPreferences.saveReadAloudRate(value == "system" ? nil : value)
      return
    }
    guard name == "rowPress" else { return }
    switch id {
    case "read-aloud-preview":
      if MessageSpeaker.shared.entryID == MessageSpeaker.previewID { MessageSpeaker.shared.stop() } else { MessageSpeaker.shared.previewSettings() }
    case "read-aloud-language-picker":
      LodyShell.shared.pushNative(ReadAloudPickerController(kind: .language), title: ReadAloudSettings.text("readAloud.language"), from: self)
    case "read-aloud-voice-picker":
      LodyShell.shared.pushNative(ReadAloudPickerController(kind: .voice), title: ReadAloudSettings.text("readAloud.voice"), from: self)
    case "read-aloud-more-voices":
      ReadAloudSettings.showSystemVoicesPath()
    default:
      break
    }
  }
}

/// One checkmark list for the read-aloud language or, for a fixed language, its voice.
@MainActor
final class ReadAloudPickerController: UIViewController {
  enum Kind { case language, voice }

  private let kind: Kind
  private let list = LodyGroupedList(frame: .zero)
  private var observers: [NSObjectProtocol] = []

  init(kind: Kind) {
    self.kind = kind
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit { observers.forEach(NotificationCenter.default.removeObserver) }

  override func viewDidLoad() {
    super.viewDidLoad()
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.accessibilityIdentifier = kind == .language ? "read-aloud-languages" : "read-aloud-voices"
    list.forwarded = { [weak self] name, body in self?.event(name, body) }
    view.addSubview(list)
    for name in [Notification.Name.lodyPreferencesDidChange, UIApplication.didBecomeActiveNotification] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.render() }
      })
    }
    render()
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    if MessageSpeaker.shared.entryID == MessageSpeaker.previewID { MessageSpeaker.shared.stop() }
  }

  private func render() {
    let automatic = ReadAloudSettings.text("readAloud.automatic")
    let voices = MessageSpeech.installedVoices()
    let sections: [LodyListSection]
    switch kind {
    case .language:
      let current = LodyPreferences.readAloudLanguage
      let groups = MessageSpeech.languages(from: voices, preferred: Locale.preferredLanguages, locale: ReadAloudSettings.locale)
      func row(_ language: String) -> LodyListRow {
        .item("language:" + language, ReadAloudSettings.languageName(language), selected: language == current)
      }
      sections = [
        .group("automatic", [.item("language:auto", automatic, selected: current == nil)]),
        .group("suggested", groups.suggested.map(row)),
        .group("others", header: ReadAloudSettings.text("readAloud.otherLanguages"), groups.others.map(row)),
      ].filter { !$0.rows.isEmpty }
    case .voice:
      let language = LodyPreferences.readAloudLanguage ?? MessageSpeech.fallbackLanguage()
      let chosen = ReadAloudSettings.chosenVoice(voices)?.identifier
      sections = [
        .group("automatic", [.item("voice:auto", automatic, selected: chosen == nil)]),
        .group("voices", MessageSpeech.voices(for: language, from: voices).map { voice in
          let quality = ReadAloudSettings.qualityName(voice.quality)
          return .item("voice:" + voice.identifier, voice.name, value: quality, selected: voice.identifier == chosen, accessibilityValue: quality)
        }),
      ].filter { !$0.rows.isEmpty }
    }
    list.setSections(sections, animated: false)
  }

  private func event(_ name: String, _ body: [String: Any]) {
    guard name == "rowPress", let id = body["id"] as? String else { return }
    if id.hasPrefix("language:") {
      let language = String(id.dropFirst("language:".count))
      LodyPreferences.saveReadAloudLanguage(language == "auto" ? nil : language)
    } else if id == "voice:auto" {
      LodyPreferences.saveReadAloudVoice(nil)
      if MessageSpeaker.shared.entryID == MessageSpeaker.previewID { MessageSpeaker.shared.stop() }
    } else if id.hasPrefix("voice:"), let language = LodyPreferences.readAloudLanguage {
      let voice = String(id.dropFirst("voice:".count))
      LodyPreferences.saveReadAloudVoice(voice)
      MessageSpeaker.shared.preview(voice: voice, language: language)
    }
    render()
  }
}
