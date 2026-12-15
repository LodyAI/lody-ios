/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation
import MobileCoreServices
import UIKit
import UniformTypeIdentifiers

internal func setPasteboard(selection: BaseSelection, pasteboard: UIPasteboard) throws {
  guard let editor = getActiveEditor() else {
    throw LexicalError.invariantViolation("Could not get editor")
  }
  if let rangeSelection = selection as? RangeSelection, rangeSelection.isCollapsed() {
    return
  }
  let encodedData = try encodeSelectedNodes(editor: editor, selection: selection)
  guard !encodedData.isEmpty else { return }
  let plainText = try selection.getTextContent()

  if #available(iOS 14.0, *) {
    pasteboard.items = [[
      UTType.utf8PlainText.identifier: plainText,
      LexicalConstants.pasteboardIdentifier: encodedData,
    ]]
  } else {
    pasteboard.items = [[
      kUTTypeUTF8PlainText as String: plainText,
      LexicalConstants.pasteboardIdentifier: encodedData,
    ]]
  }
}

internal func insertDataTransferForRichText(selection: RangeSelection, pasteboard: UIPasteboard) throws {
  let itemSet: IndexSet?
  if #available(iOS 14.0, *) {
    itemSet = pasteboard.itemSet(
      withPasteboardTypes: [
        (UTType.utf8PlainText.identifier),
        (UTType.url.identifier),
        LexicalConstants.pasteboardIdentifier,
      ]
    )
  } else {
    itemSet = pasteboard.itemSet(
      withPasteboardTypes: [
        (kUTTypeUTF8PlainText as String),
        (kUTTypeURL as String),
        LexicalConstants.pasteboardIdentifier,
      ]
    )
  }

  if let pasteboardData = pasteboard.data(
    forPasteboardType: LexicalConstants.pasteboardIdentifier,
    inItemSet: itemSet)?.last
  {
    let deserializedNodes = try JSONDecoder().decode(SerializedNodeArray.self, from: pasteboardData)

    guard let editor = getActiveEditor() else { return }

    _ = try insertGeneratedNodes(editor: editor, nodes: deserializedNodes.nodeArray, selection: selection)
    return
  }

  if #available(iOS 14.0, *) {
    if let pasteboardRTFData = pasteboard.data(
      forPasteboardType: (UTType.rtf.identifier),
      inItemSet: itemSet)?.last
    {
      let attributedString = try NSAttributedString(
        data: pasteboardRTFData,
        options: [.documentType: NSAttributedString.DocumentType.rtf],
        documentAttributes: nil
      )
      try insertRTF(selection: selection, attributedString: attributedString)
      return
    }
  } else {
    if let pasteboardRTFData = pasteboard.data(
      forPasteboardType: (kUTTypeRTF as String),
      inItemSet: itemSet)?.last
    {
      let attributedString = try NSAttributedString(
        data: pasteboardRTFData,
        options: [.documentType: NSAttributedString.DocumentType.rtf],
        documentAttributes: nil
      )

      try insertRTF(selection: selection, attributedString: attributedString)
      return
    }
  }

  if #available(iOS 14.0, *) {
    if let pasteboardStringData = pasteboard.data(
      forPasteboardType: (UTType.utf8PlainText.identifier),
      inItemSet: itemSet)?.last
    {
      try insertPlainText(selection: selection, text: String(decoding: pasteboardStringData, as: UTF8.self))
      return
    }
  } else {
    if let pasteboardStringData = pasteboard.data(
      forPasteboardType: (kUTTypeUTF8PlainText as String),
      inItemSet: itemSet)?.last
    {
      try insertPlainText(selection: selection, text: String(decoding: pasteboardStringData, as: UTF8.self))
      return
    }
  }

  if let url = pasteboard.urls?.first as? URL {
    let string = url.absoluteString
    try insertPlainText(selection: selection, text: string)
    return
  }
}

internal func insertPlainText(selection: RangeSelection, text: String) throws {
  var stringArray: [String] = []
  let range = text.startIndex..<text.endIndex
  text.enumerateSubstrings(in: range, options: .byParagraphs) { subString, _, _, _ in
    stringArray.append(subString ?? "")
  }

  if stringArray.count == 1 {
    try selection.insertText(text)
  } else {
    var nodes: [Node] = []
    var i = 0
    for part in stringArray {
      let textNode = createTextNode(text: String(part))
      if i != 0 {
        let paragraphNode = createParagraphNode()
        try paragraphNode.append([textNode])
        nodes.append(paragraphNode)
      } else {
        nodes.append(textNode)
      }
      i += 1
    }

    _ = try selection.insertNodes(nodes: nodes, selectStart: false)
  }
}

internal func insertRTF(selection: RangeSelection, attributedString: NSAttributedString) throws {
  let paragraphs = attributedString.splitByNewlines()

  var nodes: [Node] = []
  var i = 0

  for paragraph in paragraphs {
    var extractedAttributes = [(attributes: [NSAttributedString.Key: Any], range: NSRange)]()
    paragraph.enumerateAttributes(in: NSRange(location: 0, length: paragraph.length)) { (dict, range, stopEnumerating) in
      extractedAttributes.append((attributes: dict, range: range))
    }

    var nodeArray: [Node] = []
    for attribute in extractedAttributes {
      let text = paragraph.attributedSubstring(from: attribute.range).string
      let textNode = createTextNode(text: text)

      if (attribute.attributes.first(where: { $0.key == .font })?.value as? UIFont)?
        .fontDescriptor.symbolicTraits.contains(.traitBold) ?? false
      {
        textNode.format.bold = true
      }

      if (attribute.attributes.first(where: { $0.key == .font })?.value as? UIFont)?
        .fontDescriptor.symbolicTraits.contains(.traitItalic) ?? false
      {
        textNode.format.italic = true
      }

      if let underlineAttribute = attribute.attributes[.underlineStyle] {
        if underlineAttribute as? NSNumber != 0 {
          textNode.format.underline = true
        }
      }

      if let strikethroughAttribute = attribute.attributes[.strikethroughStyle] {
        if strikethroughAttribute as? NSNumber != 0 {
          textNode.format.strikethrough = true
        }
      }

      nodeArray.append(textNode)
    }

    if i != 0 {
      let paragraphNode = createParagraphNode()
      try paragraphNode.append(nodeArray)
      nodes.append(paragraphNode)
    } else {
      nodes.append(contentsOf: nodeArray)
    }
    i += 1
  }

  _ = try selection.insertNodes(nodes: nodes, selectStart: false)
}

public func insertGeneratedNodes(editor: Editor, nodes: [Node], selection: RangeSelection) throws {
  return try basicInsertStrategy(nodes: nodes, selection: selection)
}

func basicInsertStrategy(nodes: [Node], selection: RangeSelection) throws {
  var topLevelBlocks = [Node]()
  var currentBlock: ElementNode?
  for (index, _) in nodes.enumerated() {
    let node = nodes[index]
    if ((node as? ElementNode)?.isInline() ?? false) || isTextNode(node) || isLineBreakNode(node) {
      if let currentBlock {
        try currentBlock.append([node])
      } else {
        let paragraphNode = createParagraphNode()
        topLevelBlocks.append(paragraphNode)
        try paragraphNode.append([node])
        currentBlock = paragraphNode
      }
    } else {
      topLevelBlocks.append(node)
      currentBlock = nil
    }
  }

  _ = try selection.insertNodes(nodes: topLevelBlocks, selectStart: false)
}

private func isUnselectedBoundaryTextNode(selection: BaseSelection, textNode: TextNode) throws -> Bool {
  guard let range = selection as? RangeSelection else { return false }
  if range.isCollapsed() { return true }
  let anchorNode = try range.anchor.getNode()
  let focusNode = try range.focus.getNode()
  let isAnchor = textNode == anchorNode
  let isFocus = textNode == focusNode
  guard isAnchor || isFocus else { return false }
  let isBackward = try range.isBackward()
  let (anchorOffset, focusOffset) = range.getCharacterOffsets(selection: range)
  if anchorNode == focusNode {
    return anchorOffset == focusOffset
  }
  let isFirst = textNode == (isBackward ? focusNode : anchorNode)
  if isFirst {
    let startOffset = isBackward ? focusOffset : anchorOffset
    return startOffset >= textNode.getTextContentSize()
  }
  let endOffset = isBackward ? anchorOffset : focusOffset
  return endOffset <= 0
}

func appendNodesToArray(
  editor: Editor,
  selection: BaseSelection?,
  currentNode: Node,
  targetArray: [Node] = [],
  temporaryKeys: inout [NodeKey]
) throws -> (shouldInclude: Bool, outArray: [Node]) {
  var array = targetArray
  var shouldInclude = selection != nil ? try currentNode.isSelected() : true
  if shouldInclude, let selection, let textNode = currentNode as? TextNode,
     try isUnselectedBoundaryTextNode(selection: selection, textNode: textNode)
  {
    shouldInclude = false
  }
  let shouldExclude = (currentNode as? ElementNode)?.excludeFromCopy() ?? false
  var clone = try cloneWithProperties(node: currentNode)
  (clone as? ElementNode)?.children = []

  if let textClone = clone as? TextNode {
    if let selection {
      clone = try sliceSelectedTextNodeContent(selection: selection, textNode: textClone)
    }
  }
  clone.parent = nil

  guard let key = try generateKey(node: clone) else {
    throw LexicalError.invariantViolation("Could not generate key")
  }
  clone.key = key
  temporaryKeys.append(key)

  let children = (currentNode as? ElementNode)?.getChildren() ?? []
  var cloneChildren: [Node] = []

  for childNode in children {
    let internalCloneChildren: [Node] = []
    let shouldIncludeChild = try appendNodesToArray(
      editor: editor,
      selection: selection,
      currentNode: childNode,
      targetArray: internalCloneChildren,
      temporaryKeys: &temporaryKeys
    )

    if !shouldInclude && shouldIncludeChild.shouldInclude && ((currentNode as? ElementNode)?.extractWithChild(child: childNode, selection: selection, destination: .clone) ?? false) {
      shouldInclude = true
    }

    cloneChildren.append(contentsOf: shouldIncludeChild.outArray)
  }

  for child in cloneChildren {
    (clone as? ElementNode)?.children.append(child.key)
  }

  if shouldInclude && !children.isEmpty && cloneChildren.isEmpty {
    shouldInclude = false
  }

  if shouldInclude && !shouldExclude {
    array.append(clone)
  } else if clone is ElementNode {
    array.append(contentsOf: cloneChildren)
  }

  return (shouldInclude, array)
}

/// Encodes the selected nodes as a detached `SerializedNodeArray` without leaking temporary
/// clones into `nodeMap` or marking nodes dirty (so `EditorHistoryPlugin` ignores Copy).
public func encodeSelectedNodes(editor: Editor, selection: BaseSelection?) throws -> Data {
  let previousDirtyType = editor.dirtyType
  let previousDirtyNodes = editor.dirtyNodes
  let previousCloneNotNeeded = editor.cloneNotNeeded
  var temporaryKeys: [NodeKey] = []
  defer {
    if let state = getActiveEditorState() {
      for key in temporaryKeys {
        state.nodeMap.removeValue(forKey: key)
      }
    }
    editor.dirtyType = previousDirtyType
    editor.dirtyNodes = previousDirtyNodes
    editor.cloneNotNeeded = previousCloneNotNeeded
  }
  guard let root = getRoot() else { return Data() }
  var nodes: [Node] = []
  for topLevelNode in root.getChildren() {
    let batch = try appendNodesToArray(
      editor: editor,
      selection: selection,
      currentNode: topLevelNode,
      temporaryKeys: &temporaryKeys
    ).outArray
    nodes.append(contentsOf: batch)
  }
  guard !nodes.isEmpty else { return Data() }
  return try JSONEncoder().encode(nodes)
}

public func generateArrayFromSelectedNodes(
  editor: Editor, selection: BaseSelection?
) throws -> (
  namespace: String,
  nodes: [Node]
) {
  var nodes: [Node] = []
  var temporaryKeys: [NodeKey] = []
  guard let root = getRoot() else {
    return ("", [])
  }
  for topLevelNode in root.getChildren() {
    var nodeArray: [Node] = []
    nodeArray = try appendNodesToArray(
      editor: editor,
      selection: selection,
      currentNode: topLevelNode,
      targetArray: nodeArray,
      temporaryKeys: &temporaryKeys
    ).outArray
    nodes.append(contentsOf: nodeArray)
  }
  return (
    namespace: "lexical",
    nodes
  )
}

// MARK: Extensions

extension NSAttributedString {
  public func splitByNewlines() -> [NSAttributedString] {
    var result = [NSAttributedString]()
    var rangeArray: [NSRange] = []

    (string as NSString).enumerateSubstrings(
      in: NSRange(location: 0, length: (string as NSString).length),
      options: .byParagraphs
    ) { subString, subStringRange, enclosingRange, stop in
      rangeArray.append(subStringRange)
    }

    for range in rangeArray {
      let attributedString = attributedSubstring(from: range)
      result.append(attributedString)
    }
    return result
  }
}
