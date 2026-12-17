import AVFoundation
import NaturalLanguage
import UIKit

/// Reads one finished agent answer aloud with the system synthesizer. Only one message
/// speaks at a time; speech ends in the foreground and never continues in the background.
@MainActor
final class MessageSpeaker: NSObject, AVSpeechSynthesizerDelegate {
  static let shared = MessageSpeaker()
  static let didChange = Notification.Name("LodyMessageSpeakerDidChange")

  private(set) var entryID: String?
  private let synthesizer = AVSpeechSynthesizer()
  // Held so its identity cannot be reused before its delegate callback is matched.
  private var last: AVSpeechUtterance?

  override private init() {
    super.init()
    synthesizer.delegate = self
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(stopNotification), name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.addObserver(self, selector: #selector(stopNotification), name: ComposerDictator.willStart, object: nil)
    center.addObserver(self, selector: #selector(interrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
    center.addObserver(self, selector: #selector(routeChanged(_:)), name: AVAudioSession.routeChangeNotification, object: nil)
  }

  func toggle(entryID: String, text: String) {
    if self.entryID == entryID { stop() } else { speak(entryID: entryID, text: text) }
  }

  func speak(entryID: String, text: String) {
    configured(entryID: entryID, text: text) { MessageSpeech.language(of: text) }
  }

  /// Plays a short line with the whole saved configuration: language, voice and rate.
  func previewSettings() {
    let language = LodyPreferences.readAloudLanguage ?? MessageSpeech.fallbackLanguage()
    configured(entryID: Self.previewID, text: MessageSpeech.sample(language: language)) { language }
  }

  /// Plays a short line with one installed voice, as heard when it is chosen.
  func preview(voice identifier: String, language: String) {
    play(entryID: Self.previewID, text: MessageSpeech.sample(language: language),
      voice: { AVSpeechSynthesisVoice(identifier: identifier) }, prefersSystem: false)
  }
  static let previewID = "read-aloud-preview"

  private func configured(entryID: String, text: String, language detected: () -> String) {
    let configured = LodyPreferences.readAloudLanguage
    let chosen = MessageSpeech.chosenVoice(
      language: configured, voice: LodyPreferences.readAloudVoice, voices: MessageSpeech.installedVoices()
    ).flatMap(AVSpeechSynthesisVoice.init(identifier:))
    let language = configured ?? detected()
    // A voice or rate chosen in Lody wins over the system Read & Speak settings.
    play(entryID: entryID, text: text, voice: { chosen ?? MessageSpeech.voice(language: language) },
      prefersSystem: chosen == nil && MessageSpeech.rate(LodyPreferences.readAloudRate) == nil)
  }

  private func play(entryID: String, text: String, voice: () -> AVSpeechSynthesisVoice?, prefersSystem: Bool) {
    stop()
    let paragraphs = MessageSpeech.paragraphs(text)
    guard !paragraphs.isEmpty, UIApplication.shared.applicationState != .background else { return }
    // UI verification holds the speaking state silently until Stop, independent of speech length.
    if LodyUIVerify.enabled {
      self.entryID = entryID
      NotificationCenter.default.post(name: Self.didChange, object: self)
      return
    }
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .spokenAudio, options: .duckOthers)
      try session.setActive(true)
    } catch { return }
    let voice = voice()
    for paragraph in paragraphs {
      let utterance = AVSpeechUtterance(string: paragraph)
      utterance.voice = voice
      utterance.prefersAssistiveTechnologySettings = prefersSystem
      if let rate = MessageSpeech.rate(LodyPreferences.readAloudRate) { utterance.rate = rate }
      synthesizer.speak(utterance)
      last = utterance
    }
    self.entryID = entryID
    NotificationCenter.default.post(name: Self.didChange, object: self)
  }

  func stop() {
    guard entryID != nil else { return }
    entryID = nil
    last = nil
    synthesizer.stopSpeaking(at: .immediate)
    deactivate()
    NotificationCenter.default.post(name: Self.didChange, object: self)
  }

  private func deactivate() {
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  private func finished(_ utterance: ObjectIdentifier) {
    guard let last, utterance == ObjectIdentifier(last) else { return }
    stop()
  }

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    let id = ObjectIdentifier(utterance)
    Task { @MainActor in self.finished(id) }
  }

  @objc private func stopNotification() { stop() }

  @objc nonisolated private func interrupted(_ note: Notification) {
    guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
      AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
    Task { @MainActor in self.stop() }
  }

  // Unplugging headphones must not move speech to the speaker.
  @objc nonisolated private func routeChanged(_ note: Notification) {
    guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
      AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
    Task { @MainActor in self.stop() }
  }
}

/// Language and voice choice, kept free of synthesizer state.
enum MessageSpeech {
  struct Voice: Equatable {
    let identifier: String
    let language: String
    let quality: Int
    var novelty = false
    var name = ""
  }

  /// Speaking rates offered in Lody; nil follows the system Read & Speak rate.
  static let rates = ["slow", "normal", "fast", "faster"]
  static func rate(_ key: String?) -> Float? {
    guard let key else { return nil }
    return ["slow": 0.42, "normal": AVSpeechUtteranceDefaultSpeechRate, "fast": 0.56, "faster": 0.62][key]
  }

  /// The voice chosen in Lody, only while a fixed language is chosen and that voice is still installed.
  static func chosenVoice(language: String?, voice: String?, voices: [Voice]) -> String? {
    guard let language, let voice,
      let match = voices.first(where: { $0.identifier == voice && !$0.novelty }),
      normalized(match.language) == normalized(language) else { return nil }
    return match.identifier
  }

  /// Installed voice languages: the user's own languages first in their order, then the rest by name.
  static func languages(from voices: [Voice], preferred: [String], locale: Locale) -> (suggested: [String], others: [String]) {
    var seen = Set<String>()
    let all = voices.filter { !$0.novelty }.map(\.language).filter { seen.insert(normalized($0)).inserted }
    func rank(_ language: String) -> Int? { preferred.firstIndex { base($0) == base(normalized(language)) } }
    func name(_ language: String) -> String { locale.localizedString(forIdentifier: language) ?? language }
    let suggested = all.filter { rank($0) != nil }.sorted {
      let (l, r) = (rank($0)!, rank($1)!)
      if l != r { return l < r }
      return name($0).localizedStandardCompare(name($1)) == .orderedAscending
    }
    let others = all.filter { rank($0) == nil }.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
    return (suggested, others)
  }

  /// Installed voices for exactly `language`, best quality first.
  static func voices(for language: String, from voices: [Voice]) -> [Voice] {
    voices.filter { !$0.novelty && normalized($0.language) == normalized(language) }.sorted {
      if $0.quality != $1.quality { return $0.quality > $1.quality }
      return $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
  }

  /// A short line in the voice's own language for previewing it, read from that language's catalog.
  static func sample(language: String) -> String {
    let lowered = normalized(language)
    var localization = base(lowered)
    if localization == "zh" {
      let traditional = ["zh-tw", "zh-hk", "zh-mo", "zh-hant"].contains { lowered.hasPrefix($0) }
      localization = traditional ? "zh-Hant" : "zh-Hans"
    }
    if let path = Bundle.lody.path(forResource: localization, ofType: "lproj"), let bundle = Bundle(path: path) {
      let sample = bundle.localizedString(forKey: "native.chat.speech.sample", value: "", table: nil)
      if !sample.isEmpty, sample != "native.chat.speech.sample" { return sample }
    }
    return Locale(identifier: language).localizedString(forIdentifier: language) ?? language
  }

  static func paragraphs(_ text: String) -> [String] {
    text.components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
  }

  /// BCP 47 language for the dominant script of `text`, falling back to the user's languages.
  static func language(of text: String, preferred: [String] = Locale.preferredLanguages) -> String {
    let recognizer = NLLanguageRecognizer()
    recognizer.processString(String(text.prefix(2000)))
    switch recognizer.dominantLanguage {
    case .simplifiedChinese?: return "zh-CN"
    case .traditionalChinese?:
      return preferred.contains { $0.hasPrefix("zh") && $0.hasSuffix("HK") } ? "zh-HK" : "zh-TW"
    case let language? where language != .undetermined:
      let code = language.rawValue
      return preferred.first { base($0) == code } ?? code
    default:
      return fallbackLanguage(preferred: preferred)
    }
  }

  /// The language used when a message's own language cannot be detected.
  static func fallbackLanguage(preferred: [String] = Locale.preferredLanguages) -> String { preferred.first ?? "en-US" }

  /// A language's name without its region, such as "Simplified Chinese" for zh-Hans-CN.
  static func displayName(_ language: String, locale: Locale) -> String {
    let parsed = Locale.Language.Components(identifier: language)
    let id = [parsed.languageCode?.identifier, parsed.script?.identifier].compactMap { $0 }.joined(separator: "-")
    return locale.localizedString(forIdentifier: id.isEmpty ? language : id) ?? language
  }

  /// The best voice for `language`: matching region first, then Premium, Enhanced and the
  /// system default voice. Novelty and Personal Voices are never chosen.
  static func pick(language: String, from voices: [Voice], systemDefault: String?) -> String? {
    let wanted = scriptless(language)
    let code = base(wanted)
    func rank(_ voice: Voice) -> (Int, Int, Int) {
      (scriptless(voice.language) == wanted ? 1 : 0, voice.quality, voice.identifier == systemDefault ? 1 : 0)
    }
    return voices
      .filter { !$0.novelty && base(normalized($0.language)) == code }
      .max { rank($0) < rank($1) }?
      .identifier
  }

  static func installedVoices() -> [Voice] {
    AVSpeechSynthesisVoice.speechVoices().map { voice in
      var novelty = false
      if #available(iOS 17.0, *) { novelty = !voice.voiceTraits.isDisjoint(with: [.isNoveltyVoice, .isPersonalVoice]) }
      return Voice(identifier: voice.identifier, language: voice.language, quality: voice.quality.rawValue, novelty: novelty, name: voice.name)
    }
  }

  static func voice(language: String) -> AVSpeechSynthesisVoice? {
    let options = installedVoices()
    let fallback = AVSpeechSynthesisVoice(language: language)
    guard let id = pick(language: language, from: options, systemDefault: fallback?.identifier) else { return fallback }
    return AVSpeechSynthesisVoice(identifier: id) ?? fallback
  }

  private static func normalized(_ language: String) -> String { language.replacingOccurrences(of: "_", with: "-").lowercased() }
  // zh-Hans-CN and the voice language zh-CN name the same region.
  private static func scriptless(_ language: String) -> String {
    normalized(language).split(separator: "-").enumerated().filter { $0.offset == 0 || $0.element.count != 4 }.map(\.element).joined(separator: "-")
  }
  private static func base(_ language: String) -> String {
    String(language.split(separator: "-").first ?? "").lowercased()
  }
}
