import Foundation
import LodyCore

/// A raw version identifies the body even before the owner has decided
/// its outcome. A competing ordinary claim can win a queued revision.
struct SessionInputEvidence: Equatable, Sendable {
  typealias Result = RuntimeContract.RetryPendingInputResultState
  let revision: String
  let user: String?
  let target: String?
  let result: Result?

  init?(revision: String?, user: String?, target: String?, result: String?) {
    guard let revision, !revision.isEmpty else { return nil }
    self.revision = revision
    self.user = user
    self.target = target
    self.result = result.flatMap(Result.init(rawValue:))
  }

  func verdict(revision: String?, user: String?, target requested: String?, queueSource: String? = nil) -> Result? {
    guard self.revision == revision, user == nil || self.user == user else { return nil }
    if target == requested { return result }
    // A settled Steer still carries its actual target. Only a versioned queue
    // transfer can instead land as an ordinary input, without a target.
    guard self.revision.hasPrefix("qr1:"), queueSource == self.revision, target == nil,
          result == .accepted || result == .settled || result == .deliveryUnknown else { return nil }
    return result
  }

  func verdict(for input: OutboxRecord) -> Result? {
    verdict(revision: input.inputRevision, user: input.send["inputUserId"]?.string, target: input.steerTarget,
            queueSource: input.ownedRequest == nil ? input.send["queueSourceCid"]?.string : nil)
  }
}

extension ChatEntry {
  var canReplaceLocalInput: Bool {
    status != "delivery_unknown" && SessionTranscriptFacts.settledUserStatuses.contains(status)
  }

  var inputEvidence: SessionInputEvidence? {
    SessionInputEvidence(revision: inputRevision, user: userId, target: inputTarget, result: inputResult)
  }

  var userAttachments: [ChatMessageAttachment] {
    items.compactMap { item -> ChatMessageAttachment? in
      if let image = item.image, item.type == "image" {
        return ChatMessageAttachment(
          id: image.id,
          fileName: image.fileName,
          image: image,
          storageSessionId: image.storageSessionId,
          encryption: image.encryption
        )
      }
      return item.type == "file" ? item.file : nil
    }
  }
}

/// The actual text and chips used by the transcript. A preview, a nonempty
/// string or an equal number of attachments cannot establish a handoff.
struct ChatInputText {
  let text: String
  let copyText: String
  let references: [ChatTextReference]

  init(_ entry: ChatEntry) {
    var text = ""
    var copyText = ""
    var references: [ChatTextReference] = []
    for item in entry.items where item.type == "text" {
      guard let value = item.text else { continue }
      if !text.isEmpty {
        text += "\n\n"
        copyText += "\n\n"
      }
      let offset = (text as NSString).length
      references += (item.references ?? []).map { reference in
        var shifted = reference
        shifted.start += offset; shifted.end += offset
        return shifted
      }
      text += value
      let itemCopy = item.copyText ?? ChatReferenceCopy.reconstruct(text: value, references: item.references ?? [])
      copyText += itemCopy
    }
    self.init(text: text, copyText: copyText, references: references)
  }

  init(_ turn: ChatPendingSend) {
    self.init(text: turn.displayText ?? turn.text, copyText: turn.copyText ?? turn.text,
              references: turn.displayText == nil ? [] : turn.references ?? [], quotes: turn.quotes ?? [])
  }

  /// A queue task is a preview (and may only be a filename). The editable
  /// text is the expanded body before the first quote. Never send the preview.
  init(queuedMain item: QueuedMessageItem) {
    let text = item.displayText as NSString
    if !item.quotes.isEmpty {
      if let first = item.references.first(where: { $0.kind == "message_quote" }),
         first.start >= 0, first.start <= text.length {
        let end = max(0, first.start - 2)
        self.init(text: text.substring(to: end), copyText: item.editText,
                  references: item.references.filter { $0.end <= end })
      } else {
        self.init(text: item.editText, copyText: item.editText, references: [])
      }
    } else {
      self.init(text: item.editText.isEmpty ? "" : item.displayText, copyText: item.editText, references: item.references)
    }
  }

  init(text: String, copyText: String, references: [ChatTextReference], quotes: [ChatMessageQuote] = []) {
    var body = text, copied = copyText, shown = references
    // Quote cards follow the text as the runtime will send them, drawn as history draws them.
    for quote in quotes {
      if !body.isEmpty { body += "\n\n" }
      let start = (body as NSString).length
      body += quote.text
      shown.append(ChatTextReference(start: start, end: (body as NSString).length, kind: "message_quote", target: quote.id, quote: quote.text))
      if !quote.comment.isEmpty { body += "\n\n" + quote.comment }
      if !copied.isEmpty { copied += "\n\n" }
      copied += ChatMessageQuote.wireFormat(quote.text)
      if !quote.comment.isEmpty { copied += "\n\n" + quote.comment }
    }
    self.text = body
    self.copyText = copied
    self.references = shown
  }

  var validReferences: Bool {
    let shown = text as NSString
    var end = 0
    for ref in references {
      guard ref.start >= end, ref.end > ref.start, ref.end <= shown.length else { return false }
      if ref.kind == "message_quote" {
        let range = NSRange(location: ref.start, length: ref.end - ref.start)
        guard let quote = ref.quote, shown.substring(with: range).utf8.elementsEqual(quote.utf8) else { return false }
      }
      end = ref.end
    }
    return true
  }

  func matches(_ other: Self) -> Bool {
    guard copyText.utf8.elementsEqual(other.copyText.utf8) else { return false }
    if references == other.references && text.utf8.elementsEqual(other.text.utf8) { return true }
    let quotes = references.filter { $0.kind == "message_quote" }
    let actual = other.references.filter { $0.kind == "message_quote" }
    guard quotes.count == actual.count, zip(quotes, actual).allSatisfy({
      $0.target == $1.target && $0.quote == $1.quote
    }) else { return false }
    // The editor marks chips as generic mentions. The runtime resolves
    // them and also annotates literal paths and issue numbers. Verify the
    // resolved targets against the portable wire text, not just the labels.
    let chips = references.filter { $0.kind != "message_quote" }
    guard chips.allSatisfy({ $0.kind == "mention" && $0.target == nil }),
          chips.count <= other.references.count - actual.count else { return false }
    let wire = ChatReferenceCopy.reconstruct(text: other.text, references: other.references)
    return wire.utf8.elementsEqual(copyText.utf8)
  }
}

/// A host revision binds the resolved request. The projected copy must
/// independently contain the body that the user can read and reopen.
struct ChatInputCopy {
  let id: String
  let revision: String?
  let userId: String?
  let target: String?
  private let body: ChatInputText
  private let attachments: [File]
  private let valid: Bool

  private struct File: Equatable {
    let kind: String
    let id: String
    let storage: String?
    let encryption: RuntimeContract.E2eeAttachmentManifest?

    init(_ attachment: ChatMessageAttachment) {
      kind = attachment.image == nil ? "file" : "image"
      id = attachment.id
      storage = attachment.storageSessionId
      encryption = attachment.encryption
    }

    init(_ item: QueuedMessageAttachment) {
      kind = item.type
      id = (item.type == "image" ? item.imageId : item.fileId) ?? ""
      storage = item.storageSessionId
      encryption = item.encryption
    }
  }

  init(_ turn: ChatPendingSend) {
    id = turn.inputId
    revision = turn.inputRevision
    userId = turn.inputUserId
    target = turn.guide == true ? turn.steerTarget : nil
    body = ChatInputText(turn)
    let files = turn.uploadedAttachments ?? turn.attachments.compactMap(\.queued)
    attachments = files.map(File.init)
    valid = files.count == turn.attachments.count && zip(files, turn.attachments).allSatisfy { $0.type == $1.kind }
  }

  init(_ entry: ChatEntry) {
    id = entry.id
    revision = entry.inputRevision
    userId = entry.userId
    target = entry.inputTarget
    body = ChatInputText(entry)
    attachments = entry.userAttachments.map(File.init)
    valid = entry.author?.kind != "agent" && attachments.count == entry.items.count(where: \.isAttachment)
  }

  init(_ item: QueuedMessageItem) {
    id = item.id
    revision = item.cid.hasPrefix("qr1:") ? item.cid : nil
    userId = item.userId
    target = nil
    let quotes = item.quotes.map { ChatMessageQuote(id: $0.id, text: $0.text, comment: $0.comment ?? "") }
    let main = ChatInputText(queuedMain: item)
    let full = ChatInputText(text: main.text, copyText: main.copyText, references: main.references, quotes: quotes)
    body = item.references.isEmpty ? full : ChatInputText(
      text: item.displayText, copyText: full.copyText, references: item.references)
    attachments = item.attachments.map(File.init)
    valid = !item.cid.isEmpty
  }

  var displayable: Bool {
    valid && body.validReferences && (!body.text.isEmpty || !attachments.isEmpty) && attachments.allSatisfy { !$0.id.isEmpty }
  }

  func conflicts(with other: Self, as source: String? = nil) -> Bool {
    if (source ?? id) != other.id { return true }
    if let revision, let peer = other.revision, revision != peer { return true }
    if let userId, let peer = other.userId, userId != peer { return true }
    if let target, let peer = other.target, target != peer { return true }
    return false
  }

  func matches(_ other: Self, as source: String? = nil) -> Bool {
    !conflicts(with: other, as: source) && revision == other.revision && (userId == nil || userId == other.userId)
      && displayable && other.displayable && attachments == other.attachments && body.matches(other.body)
  }
}
