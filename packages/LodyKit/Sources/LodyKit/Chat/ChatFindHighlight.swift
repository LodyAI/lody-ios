import ChatKit
import Litext
import UIKit

/// Draw on the rendered text geometry. Never mutate Markdown content, syntax
/// colors, selection or streaming text, and never use source-string offsets.
@MainActor enum ChatFindHighlight {
  @discardableResult
  static func apply(to root: UIView, query: String, active: Int?, reveal: Bool = false) -> CGRect? {
    var ordinal = 0
    var activeRect: CGRect?
    func walk(_ view: UIView) {
      view.layer.sublayers?.filter { $0.name == "lody-find" }.forEach { $0.removeFromSuperlayer() }
      var ranges: [NSRange] = []
      var rectangles: @MainActor (NSRange) -> [CGRect] = { _ in [] }
      if !query.isEmpty, let label = view as? TextLabelView {
        ranges = TextSearch.ranges(in: label.attributedText.string, query: query)
        ranges.removeAll { range in
          var excluded = false
          label.attributedText.enumerateAttribute(FileMarkdownView.searchExcluded, in: range) { value, _, _ in
            if value != nil { excluded = true }
          }
          return excluded
        }
        if !ranges.isEmpty {
          let layout = TextLabel.Layout(attributedString: label.attributedText)
          layout.containerSize = label.bounds.size
          rectangles = { range in
            layout.rects(for: range).map { CGRect(x: $0.minX, y: label.bounds.height - $0.maxY, width: $0.width, height: $0.height) }
          }
        }
      } else if !query.isEmpty, let text = view as? CKTextView {
        ranges = TextSearch.ranges(in: text.attributedTextValue.string, query: query)
        rectangles = { text.rectangles(for: $0) }
      }
      for range in ranges {
        let selected = ordinal == active
        ordinal += 1
        let path = UIBezierPath()
        for rect in rectangles(range) {
          path.append(UIBezierPath(roundedRect: rect, cornerRadius: 2))
          if selected, activeRect == nil {
            // Code blocks and tables can scroll horizontally inside a chat row.
            var parent = reveal ? view.superview : nil
            while let ancestor = parent, ancestor !== root {
              if let scroll = ancestor as? UIScrollView {
                scroll.scrollRectToVisible(view.convert(rect, to: scroll), animated: false)
              }
              parent = ancestor.superview
            }
            activeRect = view.convert(rect, to: root)
          }
        }
        let layer = CAShapeLayer()
        layer.name = "lody-find"
        layer.path = path.cgPath
        let color = UIColor.systemBlue.resolvedColor(with: view.traitCollection)
        layer.fillColor = color.withAlphaComponent(selected ? 0.28 : 0.13).cgColor
        layer.strokeColor = selected ? color.cgColor : nil
        layer.lineWidth = selected ? 1 : 0
        view.layer.addSublayer(layer)
      }
      for child in view.subviews { walk(child) }
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    walk(root)
    CATransaction.commit()
    return activeRect
  }
}

/// Transient highlight for navigating from a sent quote back to its original
/// passage, kept on its own layer name so it never interferes with Find.
@MainActor enum ChatQuoteHighlight {
  static let layerName = "lody-quote-highlight"

  static func clear(from root: UIView) {
    func walk(_ view: UIView) {
      view.layer.sublayers?.filter { $0.name == layerName }.forEach { $0.removeFromSuperlayer() }
      for child in view.subviews { walk(child) }
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    walk(root)
    CATransaction.commit()
  }

  static func fadeOut(in root: UIView, duration: CFTimeInterval = 0.5) {
    let actualDuration = UIAccessibility.isReduceMotionEnabled ? 0 : duration
    func walk(_ view: UIView) {
      for layer in view.layer.sublayers ?? [] where layer.name == layerName {
        if actualDuration > 0 {
          let animation = CABasicAnimation(keyPath: "opacity")
          animation.fromValue = layer.opacity
          animation.toValue = 0
          animation.duration = actualDuration
          animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
          layer.add(animation, forKey: "fadeOut")
        }
        layer.opacity = 0
      }
      for child in view.subviews { walk(child) }
    }
    walk(root)
  }

  private static func isIgnoredScalar(_ scalar: UnicodeScalar) -> Bool {
    scalar == "\u{FFFC}"
      || scalar == "\u{200B}"
      || scalar == "\u{200C}"
      || scalar == "\u{200D}"
      || scalar == "\u{FEFF}"
  }

  /// Normalizes whitespace runs to a single space for matching rendered text against
  /// a quote snapshot (including Markdown-reconstructed snapshots from Web).
  static func normalized(_ text: String) -> String {
    var cleaned = String.UnicodeScalarView()
    cleaned.reserveCapacity(text.unicodeScalars.count)
    for scalar in text.unicodeScalars where !isIgnoredScalar(scalar) {
      cleaned.append(scalar)
    }
    return String(cleaned)
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
      .split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
  }

  private static func normalizedRange(in text: String, query: String) -> NSRange? {
    let needle = normalized(query)
    guard !needle.isEmpty else { return nil }
    var compact = ""
    var map: [(start: Int, end: Int)] = []
    compact.reserveCapacity(text.count)
    map.reserveCapacity(text.unicodeScalars.count)
    var lastWasSpace = true
    var utf16Offset = 0
    for scalar in text.unicodeScalars {
      let step = scalar.utf16.count
      let nextOffset = utf16Offset + step
      if isIgnoredScalar(scalar) {
        utf16Offset = nextOffset
        continue
      }
      if CharacterSet.whitespacesAndNewlines.contains(scalar) {
        if !lastWasSpace {
          compact.unicodeScalars.append(" ")
          map.append((utf16Offset, nextOffset))
          lastWasSpace = true
        }
      } else {
        compact.unicodeScalars.append(scalar)
        map.append((utf16Offset, nextOffset))
        lastWasSpace = false
      }
      utf16Offset = nextOffset
    }
    if compact.unicodeScalars.last == " " {
      compact.unicodeScalars.removeLast()
      map.removeLast()
    }
    guard let match = compact.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) else {
      return nil
    }
    let scalars = compact.unicodeScalars
    guard let lowerScalar = match.lowerBound.samePosition(in: scalars),
          let upperScalar = match.upperBound.samePosition(in: scalars) else {
      return nil
    }
    let startOffset = scalars.distance(from: scalars.startIndex, to: lowerScalar)
    let endOffset = scalars.distance(from: scalars.startIndex, to: upperScalar)
    guard startOffset < map.count, endOffset > startOffset, endOffset - 1 < map.count else {
      return nil
    }
    let loc = map[startOffset].start
    let endLoc = map[endOffset - 1].end
    return NSRange(location: loc, length: max(1, endLoc - loc))
  }

  @discardableResult
  static func apply(to root: UIView, snapshot: String, reveal: Bool = false) -> CGRect? {
    clear(from: root)
    let plainSnapshot = SessionProse.text(snapshot, role: "assistant")
    let candidates = [plainSnapshot, snapshot].filter { !normalized($0).isEmpty }
    var activeRect: CGRect?
    var matchedAny = false

    func hasAttribute(_ key: NSAttributedString.Key, in attributed: NSAttributedString, range: NSRange) -> Bool {
      guard range.location >= 0, NSMaxRange(range) <= attributed.length else { return false }
      var found = false
      attributed.enumerateAttribute(key, in: range) { value, _, stop in
        if value != nil {
          found = true
          stop.pointee = true
        }
      }
      return found
    }

    func findMatch(in attributed: NSAttributedString, excluding key: NSAttributedString.Key) -> NSRange? {
      let text = attributed.string
      for query in candidates {
        if let range = TextSearch.ranges(in: text, query: query).first(where: { !hasAttribute(key, in: attributed, range: $0) }) {
          return range
        }
        if let range = normalizedRange(in: text, query: query), !hasAttribute(key, in: attributed, range: range) {
          return range
        }
      }
      let lines = plainSnapshot
        .components(separatedBy: .newlines)
        .map { normalized($0) }
        .filter { $0.count >= 2 }
      if let first = lines.first,
         let range = normalizedRange(in: text, query: first),
         !hasAttribute(key, in: attributed, range: range) {
        return range
      }
      return nil
    }

    func walk(_ view: UIView) {
      var range: NSRange?
      var rectangles: @MainActor (NSRange) -> [CGRect] = { _ in [] }
      if let label = view as? TextLabelView {
        range = findMatch(in: label.attributedText, excluding: FileMarkdownView.searchExcluded)
        if range != nil {
          let layout = TextLabel.Layout(attributedString: label.attributedText)
          layout.containerSize = label.bounds.size
          rectangles = { match in
            layout.rects(for: match).map {
              CGRect(x: $0.minX, y: label.bounds.height - $0.maxY, width: $0.width, height: $0.height)
            }
          }
        }
      } else if let text = view as? CKTextView {
        range = findMatch(in: text.attributedTextValue, excluding: .lodyQuoteBar)
        rectangles = { text.rectangles(for: $0) }
      }
      if let range {
        let rects = rectangles(range)
        if !rects.isEmpty {
          matchedAny = true
          let path = UIBezierPath()
          for rect in rects {
            path.append(UIBezierPath(roundedRect: rect, cornerRadius: 3))
            if activeRect == nil {
              var parent = reveal ? view.superview : nil
              while let ancestor = parent, ancestor !== root {
                if let scroll = ancestor as? UIScrollView {
                  scroll.scrollRectToVisible(view.convert(rect, to: scroll), animated: false)
                }
                parent = ancestor.superview
              }
              activeRect = view.convert(rect, to: root)
            }
          }
          let layer = CAShapeLayer()
          layer.name = layerName
          layer.path = path.cgPath
          let tint = UIColor.systemYellow.resolvedColor(with: view.traitCollection)
          let alpha: CGFloat = view.traitCollection.userInterfaceStyle == .dark ? 0.28 : 0.34
          layer.fillColor = tint.withAlphaComponent(alpha).cgColor
          view.layer.addSublayer(layer)
        }
      }
      for child in view.subviews { walk(child) }
    }

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    walk(root)
    if !matchedAny, root.bounds.width > 0, root.bounds.height > 0 {
      let layer = CAShapeLayer()
      layer.name = layerName
      layer.path = UIBezierPath(roundedRect: root.bounds.insetBy(dx: 8, dy: 2), cornerRadius: 8).cgPath
      let tint = UIColor.systemYellow.resolvedColor(with: root.traitCollection)
      let alpha: CGFloat = root.traitCollection.userInterfaceStyle == .dark ? 0.16 : 0.20
      layer.fillColor = tint.withAlphaComponent(alpha).cgColor
      root.layer.insertSublayer(layer, at: 0)
      activeRect = root.bounds
    }
    CATransaction.commit()
    return activeRect
  }
}

// UI Verify reads rendered highlight geometry through accessibility; a debugger attach left the app unresponsive.
final class ChatFindProbe: UIView {
  override init(frame: CGRect) {
    super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    isUserInteractionEnabled = false
    isAccessibilityElement = true
    accessibilityIdentifier = "chat-find-probe"
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var accessibilityValue: String? {
    get {
      var result: [[String: Any]] = []
      var queue = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows) as [UIView]
      while !queue.isEmpty {
        let view = queue.removeFirst()
        for case let shape as CAShapeLayer in view.layer.sublayers ?? [] where shape.name == "lody-find" {
          let rect = view.convert(shape.path?.boundingBoxOfPath ?? .zero, to: nil)
          result.append([
            "active": shape.strokeColor != nil, "x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height,
          ])
        }
        queue += view.subviews
      }
      return (try? JSONSerialization.data(withJSONObject: result)).map { String(decoding: $0, as: UTF8.self) }
    }
    set {}
  }
}
