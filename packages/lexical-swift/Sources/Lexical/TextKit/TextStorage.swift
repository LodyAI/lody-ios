/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import UIKit

public class TextStorage: NSTextStorage {

  internal typealias CharacterLocation = Int
  @objc internal var decoratorPositionCache: [NodeKey: CharacterLocation] = [:]

  private var backingAttributedString: NSMutableAttributedString
  var mode: TextStorageEditingMode
  weak var editor: Editor?

  private var editingDepth = 0
  private var deferredPostEditWork: [() -> Void] = []
  private var isFlushingDeferredPostEditWork = false

  /// True while an outer `NSTextStorage` editing transaction (such as UIKit's
  /// `coordinateEditing:` during Apple Intelligence Writing Tools or keyboard
  /// replacements) still has unprocessed changes that TextKit 2's
  /// `NSTextContentStorage` has not yet synchronized.
  internal var hasActiveEditingTransaction: Bool {
    editingDepth > 0 || !editedMask.isEmpty
  }

  override public init() {
    backingAttributedString = NSMutableAttributedString()
    mode = TextStorageEditingMode.none
    super.init()
  }

  override open func beginEditing() {
    editingDepth += 1
    super.beginEditing()
  }

  override open func endEditing() {
    super.endEditing()
    if editingDepth > 0 {
      editingDepth -= 1
    }
    flushDeferredPostEditWorkIfIdle()
  }

  override open func processEditing() {
    super.processEditing()
    if editingDepth == 0 && !deferredPostEditWork.isEmpty {
      DispatchQueue.main.async { [weak self] in
        self?.flushDeferredPostEditWorkIfIdle()
      }
    }
  }

  internal func scheduleAfterEditingTransaction(_ work: @escaping () -> Void) {
    if !hasActiveEditingTransaction {
      work()
      return
    }
    deferredPostEditWork.append(work)
  }

  private func flushDeferredPostEditWorkIfIdle() {
    guard !hasActiveEditingTransaction, !isFlushingDeferredPostEditWork, !deferredPostEditWork.isEmpty else {
      return
    }
    isFlushingDeferredPostEditWork = true
    defer { isFlushingDeferredPostEditWork = false }
    while !deferredPostEditWork.isEmpty && !hasActiveEditingTransaction {
      let pending = deferredPostEditWork
      deferredPostEditWork.removeAll()
      for work in pending {
        work()
      }
    }
  }

  convenience init(editor: Editor) {
    self.init()
    self.editor = editor
    self.backingAttributedString = NSMutableAttributedString()
    self.mode = TextStorageEditingMode.none
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("\(#function) has not been implemented")
  }

  override open var string: String {
    return backingAttributedString.string
  }

  override open func attributes(
    at location: Int,
    effectiveRange range: NSRangePointer?
  ) -> [NSAttributedString.Key: Any] {
    if backingAttributedString.length <= location {
      editor?.log(.NSTextStorage, .error, "Index out of range")
      return [:]
    }
    return backingAttributedString.attributes(at: location, effectiveRange: range)
  }

  override open func replaceCharacters(in range: NSRange, with attrString: NSAttributedString) {
    if mode == .none {
      // If mode is none (i.e. an update that hasn't gone through either controller or non-controlled mode yet),
      // we discard attribute information here. This applies to e.g. autocomplete, but it lets us handle it
      // using Lexical's own attribute persistence logic rather than UIKit's. The reason for doing it this way
      // is to avoid UIKit stomping on our custom attributes.
      editor?.log(.NSTextStorage, .verboseIncludingUserContent, "Replace characters mode=none, string length \(self.backingAttributedString.length), range \(range), replacement \(attrString.string)")
      performControllerModeUpdate(attrString.string, range: range)
      return
    }
    // Since we're in either controller or non-controlled mode, call super -- this will in turn call
    // both replaceCharacters and replaceAttributes.
    super.replaceCharacters(in: range, with: attrString)
  }

  override open func replaceCharacters(in range: NSRange, with str: String) {
    if mode == .none {
      performControllerModeUpdate(str, range: range)
      return
    }

    // Mode is not none, so this change has already passed through Lexical
    beginEditing()
    backingAttributedString.replaceCharacters(in: range, with: str)
    edited(.editedCharacters, range: range, changeInLength: (str as NSString).length - range.length)
    endEditing()
  }

  private func performControllerModeUpdate(_ str: String, range: NSRange) {
    mode = .controllerMode
    defer {
      mode = .none
    }

    do {
      guard let editor, let frontend = editor.frontend else { return }

      let nativeSelection = NativeSelection(range: range, affinity: .forward)
      try editor.update {
        guard let editorState = getActiveEditorState() else {
          return
        }
        if !(try getSelection() is RangeSelection) {
          guard let newSelection = RangeSelection(nativeSelection: nativeSelection) else {
            return
          }
          editorState.selection = newSelection
        }

        guard let selection = try getSelection() as? RangeSelection else {
          return // we should have a range selection by now, so this is unexpected
        }
        try selection.applyNativeSelection(nativeSelection)
        try selection.insertText(str)
      }
      try editor.read {
        guard let updatedSelection = try getSelection() as? RangeSelection else {
          return
        }
        let updatedNativeSelection = try createNativeSelection(from: updatedSelection, editor: editor)
        if hasActiveEditingTransaction {
          let rangeToIntercept = updatedNativeSelection.range
          scheduleAfterEditingTransaction { [weak frontend] in
            frontend?.interceptNextSelectionChangeAndReplaceWithRange = rangeToIntercept
          }
        } else {
          frontend.interceptNextSelectionChangeAndReplaceWithRange = updatedNativeSelection.range
        }
      }

      if hasActiveEditingTransaction {
        scheduleAfterEditingTransaction { [weak frontend] in
          frontend?.showPlaceholderText()
        }
      } else {
        frontend.showPlaceholderText()
      }
    } catch {
      print("\(error)")
    }
    return
  }

  override open func setAttributes(_ attrs: [NSAttributedString.Key: Any]?, range: NSRange) {
    if mode != .controllerMode {
      return
    }

    beginEditing()
    backingAttributedString.setAttributes(attrs, range: range)
    edited(.editedAttributes, range: range, changeInLength: 0)
    endEditing()
  }

  public var extraLineFragmentAttributes: [NSAttributedString.Key: Any]? {
    didSet {
      beginEditing()
      if backingAttributedString.length > 0 {
        edited(.editedAttributes, range: NSRange(location: backingAttributedString.length - 1, length: 1), changeInLength: 0)
      }
      endEditing()
    }
  }
}
