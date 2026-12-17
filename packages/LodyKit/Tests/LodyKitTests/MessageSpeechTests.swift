import AVFoundation
import Foundation
import XCTest
@testable import LodyKit

/// Read-aloud text cleanup, language detection and voice choice for agent answers.
final class MessageSpeechTests: XCTestCase {
  private func localized(_ key: String) -> String {
    String(localized: String.LocalizationValue(key), bundle: .lody)
  }

  func testProseKeepsTextWithoutMarkdownDelimiters() {
    let text = MarkdownSpeechText.string("# **Summary**\n\nThe *build* passed and ~~nothing~~ broke.\n\n> Quoted note\n\n---")
    XCTAssertEqual(text, "Summary\nThe build passed and nothing broke.\nQuoted note")
  }

  func testListsReadOneItemPerLineWithoutMarkers() {
    let text = MarkdownSpeechText.string("- first\n- second\n\n1. third\n\n- [x] done task")
    XCTAssertEqual(text, "first\nsecond\nthird\ndone task")
  }

  func testCodeBlocksAreSkippedWithALocalizedCue() {
    let text = MarkdownSpeechText.string("Before\n\n```swift\nlet secret = \"never read\"\n```\n\n```\nplain\n```\n\nAfter")
    XCTAssertFalse(text.contains("never read"))
    XCTAssertFalse(text.contains("plain"))
    let lines = text.components(separatedBy: "\n")
    XCTAssertEqual(lines, ["Before", String(format: localized("native.chat.speech.codeBlockLanguage"), "Swift"), localized("native.chat.speech.codeBlock"), "After"])
  }

  func testUnusualFenceInfoFallsBackToThePlainCue() {
    XCTAssertEqual(MarkdownSpeechText.codeCue("{.python title=x}"), localized("native.chat.speech.codeBlock"))
    XCTAssertEqual(MarkdownSpeechText.codeCue(nil), localized("native.chat.speech.codeBlock"))
    XCTAssertEqual(MarkdownSpeechText.codeCue("c++ linenos"), String(format: localized("native.chat.speech.codeBlockLanguage"), "C++"))
  }

  func testLinksReadTheirLabelAndBareURLsTheirHost() {
    let text = MarkdownSpeechText.string("See [the docs](https://example.com/a/b?token=1) or https://www.github.com/lodyai/lody-ios/pull/12 now. <https://apple.com/x>")
    XCTAssertEqual(text, "See the docs or github.com now. apple.com")
    XCTAssertFalse(text.contains("token"))
  }

  func testImagesAndHTMLAreSilent() {
    XCTAssertEqual(MarkdownSpeechText.string("Look ![diagram](https://img.invalid/x.png) here <span>raw</span>"), "Look  here raw")
  }

  func testInlineCodeIsReadUnlessLong() {
    XCTAssertEqual(MarkdownSpeechText.string("Run `pnpm check` first"), "Run pnpm check first")
    let long = String(repeating: "x", count: MarkdownSpeechText.inlineCodeLimit + 1)
    XCTAssertEqual(MarkdownSpeechText.string("Value `\(long)` set"), "Value \(localized("native.chat.speech.inlineCode")) set")
  }

  func testTablesReadOnlyTheirHeader() {
    let text = MarkdownSpeechText.string("| Name | Status |\n| --- | --- |\n| api | ok |\n| web | failed |")
    XCTAssertEqual(text, String(format: localized("native.chat.speech.table"), "Name, Status"))
    XCTAssertFalse(text.contains("failed"))
  }

  func testLongMessagesAreTruncatedWithACue() {
    let paragraph = String(repeating: "word ", count: 400)
    let source = Array(repeating: paragraph, count: 20).joined(separator: "\n\n")
    let text = MarkdownSpeechText.string(source)
    XCTAssertLessThanOrEqual(text.count, MarkdownSpeechText.limit + localized("native.chat.speech.truncated").count)
    XCTAssertTrue(text.hasSuffix(localized("native.chat.speech.truncated")))
  }

  func testChineseProseIsPreserved() {
    XCTAssertEqual(MarkdownSpeechText.string("**构建**已通过，详见 [文档](https://example.com)。"), "构建已通过，详见 文档。")
  }

  func testParagraphsDropPunctuationOnlyLines() {
    XCTAssertEqual(MessageSpeech.paragraphs("One\n\n  ---  \nTwo 2\n…"), ["One", "Two 2"])
  }

  func testLanguageDetection() {
    XCTAssertEqual(MessageSpeech.language(of: "构建已经通过，所有测试都成功了，可以合并这个改动。", preferred: ["en-US"]), "zh-CN")
    XCTAssertEqual(MessageSpeech.language(of: "The build passed and every test succeeded, so this change can merge.", preferred: ["en-GB", "zh-Hans-CN"]), "en-GB")
    XCTAssertEqual(MessageSpeech.language(of: "The build passed and every test succeeded, so this change can merge.", preferred: ["zh-Hans-CN"]), "en")
    XCTAssertEqual(MessageSpeech.language(of: "建置已經通過，所有測試都成功了，可以合併這個變更。", preferred: ["zh-Hant-HK"]), "zh-HK")
    XCTAssertEqual(MessageSpeech.language(of: "", preferred: ["ja-JP"]), "ja-JP")
  }

  func testFallbackLanguageAndItsDisplayName() {
    XCTAssertEqual(MessageSpeech.fallbackLanguage(preferred: ["zh-Hans-CN", "en-US"]), "zh-Hans-CN")
    XCTAssertEqual(MessageSpeech.fallbackLanguage(preferred: []), "en-US")
    let english = Locale(identifier: "en")
    XCTAssertEqual(MessageSpeech.displayName("en-US", locale: english), "English")
    XCTAssertEqual(MessageSpeech.displayName("zh-Hans-CN", locale: english), english.localizedString(forIdentifier: "zh-Hans"))
    XCTAssertEqual(MessageSpeech.displayName("zh-Hans-CN", locale: Locale(identifier: "zh-Hans")), "简体中文")
  }

  func testVoicePrefersRegionThenQualityThenSystemDefault() {
    let voices = [
      MessageSpeech.Voice(identifier: "en-us-default", language: "en-US", quality: 1),
      MessageSpeech.Voice(identifier: "en-us-other", language: "en-US", quality: 1),
      MessageSpeech.Voice(identifier: "en-gb-premium", language: "en-GB", quality: 3),
      MessageSpeech.Voice(identifier: "en-us-enhanced", language: "en-US", quality: 2),
      MessageSpeech.Voice(identifier: "en-us-novelty", language: "en-US", quality: 3, novelty: true),
      MessageSpeech.Voice(identifier: "zh-cn", language: "zh-CN", quality: 3),
    ]
    XCTAssertEqual(MessageSpeech.pick(language: "en-US", from: voices, systemDefault: "en-us-default"), "en-us-enhanced")
    XCTAssertEqual(MessageSpeech.pick(language: "en_GB", from: voices, systemDefault: nil), "en-gb-premium")
    XCTAssertEqual(MessageSpeech.pick(language: "en-AU", from: voices, systemDefault: nil), "en-gb-premium")
    XCTAssertEqual(MessageSpeech.pick(language: "en-US", from: Array(voices.prefix(2)), systemDefault: "en-us-default"), "en-us-default")
    XCTAssertNil(MessageSpeech.pick(language: "fr-FR", from: voices, systemDefault: nil))
  }

  private let installed = [
    MessageSpeech.Voice(identifier: "ava", language: "en-US", quality: 3, name: "Ava"),
    MessageSpeech.Voice(identifier: "samantha", language: "en-US", quality: 1, name: "Samantha"),
    MessageSpeech.Voice(identifier: "aaron", language: "en-US", quality: 1, name: "Aaron"),
    MessageSpeech.Voice(identifier: "daniel", language: "en-GB", quality: 2, name: "Daniel"),
    MessageSpeech.Voice(identifier: "tingting", language: "zh-CN", quality: 2, name: "Tingting"),
    MessageSpeech.Voice(identifier: "meijia", language: "zh-TW", quality: 1, name: "Meijia"),
    MessageSpeech.Voice(identifier: "thomas", language: "fr-FR", quality: 1, name: "Thomas"),
    MessageSpeech.Voice(identifier: "anna", language: "de-DE", quality: 1, name: "Anna"),
    MessageSpeech.Voice(identifier: "bells", language: "ja-JP", quality: 1, novelty: true, name: "Bells"),
  ]

  func testChosenVoiceNeedsAFixedLanguageAndAnInstalledMatchingVoice() {
    XCTAssertEqual(MessageSpeech.chosenVoice(language: "en-US", voice: "ava", voices: installed), "ava")
    XCTAssertNil(MessageSpeech.chosenVoice(language: nil, voice: "ava", voices: installed), "Automatic language ignores a stored voice")
    XCTAssertNil(MessageSpeech.chosenVoice(language: "en-GB", voice: "ava", voices: installed), "A voice for another language is not used")
    XCTAssertNil(MessageSpeech.chosenVoice(language: "en-US", voice: "deleted", voices: installed), "A removed voice falls back to automatic")
    XCTAssertNil(MessageSpeech.chosenVoice(language: "ja-JP", voice: "bells", voices: installed), "Novelty voices are never used")
  }

  func testLanguagesListTheUsersOwnFirstThenTheRestByName() {
    let groups = MessageSpeech.languages(from: installed, preferred: ["zh-Hans-CN", "en-GB"], locale: Locale(identifier: "en"))
    XCTAssertEqual(groups.suggested, ["zh-CN", "zh-TW", "en-GB", "en-US"])
    XCTAssertEqual(groups.others, ["fr-FR", "de-DE"])
    XCTAssertFalse((groups.suggested + groups.others).contains("ja-JP"), "A language with only novelty voices is not offered")
  }

  func testVoicesForALanguageListBestQualityFirstThenByName() {
    XCTAssertEqual(MessageSpeech.voices(for: "en-US", from: installed).map(\.identifier), ["ava", "aaron", "samantha"])
    XCTAssertEqual(MessageSpeech.voices(for: "en_GB", from: installed).map(\.identifier), ["daniel"])
    XCTAssertTrue(MessageSpeech.voices(for: "ja-JP", from: installed).isEmpty)
  }

  func testPreviewSampleUsesTheVoiceLanguage() {
    let english = MessageSpeech.sample(language: "en-US")
    let simplified = MessageSpeech.sample(language: "zh-CN")
    let traditional = MessageSpeech.sample(language: "zh-TW")
    XCTAssertTrue(english.contains("Lody") && simplified.contains("Lody") && traditional.contains("Lody"))
    XCTAssertNotEqual(english, simplified)
    XCTAssertNotEqual(simplified, traditional)
    XCTAssertEqual(MessageSpeech.sample(language: "de-DE"), "Deutsch (Deutschland)")
  }

  func testReadAloudSpeaksOnlyTheLastTextBlock() throws {
    let json = #"""
    [{"id":"answer","role":"assistant","status":"completed","finished":true,"items":[
      {"itemId":"t1","type":"text","text":"Let me look at the files."},
      {"itemId":"c1","type":"tool_call","kind":"read","title":"Read App.swift","status":"completed"},
      {"itemId":"t2","type":"text","text":"Interim note between steps."},
      {"itemId":"t3","type":"text","text":"Final answer: the build passes."},
      {"itemId":"t4","type":"text","text":"  "}
    ]}]
    """#
    let entries = try JSONDecoder().decode([ChatEntry].self, from: Data(json.utf8))
    let share = try XCTUnwrap(ChatMessageShare.content(in: ChatTranscript(entries: entries), entryID: "answer"))
    XCTAssertTrue(share.text.contains("Interim note"), "Copy keeps the whole visible answer")
    XCTAssertEqual(share.spokenText, "Final answer: the build passes.")
    XCTAssertEqual(ChatMessageShare(parts: [.init(text: "Only")], model: "").spokenText, "Only")
    XCTAssertEqual(ChatMessageShare(parts: [.init(text: "   ")], model: "").spokenText, "")
  }

  func testRatesFollowTheSystemUnlessChosen() {
    XCTAssertNil(MessageSpeech.rate(nil))
    XCTAssertNil(MessageSpeech.rate("unknown"))
    let rates = MessageSpeech.rates.compactMap(MessageSpeech.rate)
    XCTAssertEqual(rates.count, MessageSpeech.rates.count)
    XCTAssertEqual(rates, rates.sorted(), "Rates are offered from slow to fast")
    XCTAssertEqual(MessageSpeech.rate("normal"), AVSpeechUtteranceDefaultSpeechRate)
  }

  func testScriptTaggedLanguagesMatchTheirRegionVoice() {
    let voices = [
      MessageSpeech.Voice(identifier: "zh-tw-premium", language: "zh-TW", quality: 3),
      MessageSpeech.Voice(identifier: "zh-cn", language: "zh-CN", quality: 2),
    ]
    XCTAssertEqual(MessageSpeech.pick(language: "zh-Hans-CN", from: voices, systemDefault: nil), "zh-cn")
    XCTAssertEqual(MessageSpeech.pick(language: "zh-Hant-TW", from: voices, systemDefault: nil), "zh-tw-premium")
  }
}
