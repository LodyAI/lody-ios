import Foundation
import LodyCore
import UIKit
import UniformTypeIdentifiers

#if canImport(LodyMobileUniffi)
import LodyMobileUniffi
#endif

/// Bridge to UniFFI Today rich-node free functions (`today_image_display_box_for`, `today_node_link`),
/// with identical spec-compliant fallbacks when `LodyMobileUniffi` is not linked (WebView-only CI builds).
enum TodayRichBridge {
  static let webAppOrigin = "https://lody.ai"
  static let collapsedImageMaxHeight: Int = 480

  /// Width = `min(displayWidth ?? width, available)`, height by aspect (or unlocked `displayHeight`),
  /// capped at 480 pt until expanded (§4).
  static func imageDisplayBox(
    for image: TodayImageRef,
    availableWidth: Double,
    expanded: Bool
  ) -> TodayImageDisplayBox {
    let clampedAvailable = max(1.0, availableWidth)
    #if canImport(LodyMobileUniffi)
    let ffiImage = LodyMobileUniffi.MobileTodayImage(
      assetId: image.assetId,
      transport: image.transport == .local ? .local : .cloud,
      machineId: image.machineId,
      mime: image.mime,
      bytes: UInt64(max(0, image.bytes)),
      width: UInt64(max(1, image.width)),
      height: UInt64(max(1, image.height)),
      displayWidth: image.displayWidth,
      displayHeight: image.displayHeight,
      alt: image.alt,
      encrypted: image.encrypted,
      thumbhash: image.thumbhash
    )
    let box = LodyMobileUniffi.todayImageDisplayBoxFor(
      image: ffiImage,
      available: clampedAvailable,
      expanded: expanded
    )
    return TodayImageDisplayBox(
      width: Int(box.width),
      height: Int(box.height),
      fullHeight: Int(box.fullHeight),
      cropped: box.cropped
    )
    #else
    return fallbackImageDisplayBox(for: image, availableWidth: clampedAvailable, expanded: expanded)
    #endif
  }

  /// Pure-Swift §4 implementation kept aligned with `lody_core::today::today_image_display_box`.
  static func fallbackImageDisplayBox(
    for image: TodayImageRef,
    availableWidth: Double,
    expanded: Bool
  ) -> TodayImageDisplayBox {
    let safeWidth = Double(max(1, image.width))
    let safeHeight = Double(max(1, image.height))
    let wanted = image.displayWidth ?? safeWidth
    let width = max(1.0, min(wanted, availableWidth))
    let factor = width / wanted
    let naturalHeight = image.displayHeight ?? (wanted * safeHeight / safeWidth)
    let fullHeight = Int(max(1.0, (naturalHeight * factor).rounded()))
    let cropped = !expanded && fullHeight > collapsedImageMaxHeight
    return TodayImageDisplayBox(
      width: Int(width.rounded()),
      height: cropped ? collapsedImageMaxHeight : fullHeight,
      fullHeight: fullHeight,
      cropped: cropped
    )
  }

  /// Decodes a standard-base64 ThumbHash into RGBA pixels via `today_thumbhash_rgba` when Rust is linked.
  /// Returns `nil` when Rust is not linked (WebView-only CI build).
  static func thumbhashRGBA(for hash: String) throws -> TodayThumbHashBitmap? {
    let trimmed = hash.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw MobileClientError.failed(code: "invalid_input", message: "thumbhash is not a valid ThumbHash")
    }
    #if canImport(LodyMobileUniffi)
    do {
      let decoded = try LodyMobileUniffi.todayThumbhashRgba(hash: trimmed)
      return TodayThumbHashBitmap(
        width: Int(decoded.width),
        height: Int(decoded.height),
        rgba: decoded.rgba
      )
    } catch let err as LodyMobileUniffi.MobileClientError {
      switch err {
      case .Failed(let code, let message):
        throw MobileClientError.failed(code: code, message: message)
      }
    }
    #else
    return nil
    #endif
  }

  /// Convenience helper converting an optional ThumbHash string into a `UIImage`, returning `nil`
  /// when absent, invalid, or unavailable in WebView-only builds.
  static func thumbhashImage(for hash: String?) -> UIImage? {
    guard let hash, !hash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return nil
    }
    guard let bitmap = try? thumbhashRGBA(for: hash) else {
      return nil
    }
    return TodayImageDecoder.makeRGBAImage(width: bitmap.width, height: bitmap.height, rgba: bitmap.rgba)
  }

  /// Builds the "Copy link" clipboard payload (§2). Pass `webOrigin` and `workspaceSlug`
  /// for cloud workspaces; omit either to produce `lody://` as `plainText`.
  static func nodeLink(
    workspaceId: String,
    userId: String,
    date: String,
    nodeId: String,
    labelText: String,
    webOrigin: String?,
    workspaceSlug: String?
  ) throws -> TodayNodeLinkPayload {
    #if canImport(LodyMobileUniffi)
    do {
      let result = try LodyMobileUniffi.todayNodeLink(
        workspaceId: workspaceId,
        userId: userId,
        date: date,
        nodeId: nodeId,
        labelText: labelText,
        webOrigin: webOrigin,
        workspaceSlug: workspaceSlug
      )
      return TodayNodeLinkPayload(
        lodyUrl: result.lodyUrl,
        webUrl: result.webUrl,
        plainText: result.plainText,
        markdown: result.markdown,
        html: result.html,
        label: result.label
      )
    } catch let err as LodyMobileUniffi.MobileClientError {
      switch err {
      case .Failed(let code, let message):
        throw MobileClientError.failed(code: code, message: message)
      }
    }
    #else
    return try fallbackNodeLink(
      workspaceId: workspaceId,
      userId: userId,
      date: date,
      nodeId: nodeId,
      labelText: labelText,
      webOrigin: webOrigin,
      workspaceSlug: workspaceSlug
    )
    #endif
  }

  /// Pure-Swift §2 implementation kept aligned with `lody_mobile_uniffi::today_rich::today_node_link`.
  static func fallbackNodeLink(
    workspaceId: String,
    userId: String,
    date: String,
    nodeId: String,
    labelText: String,
    webOrigin: String?,
    workspaceSlug: String?
  ) throws -> TodayNodeLinkPayload {
    guard AppLink.validTodayDate(date) != nil else {
      throw MobileClientError.failed(code: "invalid_input", message: "date must be YYYY-MM-DD")
    }
    guard AppLink.validTodayFocus(nodeId) != nil else {
      throw MobileClientError.failed(code: "invalid_input", message: "node_id must be a Loro TreeID (counter@peer)")
    }
    let lodyUrl =
      "\(TodayDateHelper.buildLink(workspaceId: workspaceId, userId: userId, date: date))&focus=\(AppLink.encodeURIComponent(nodeId))"
    let webUrl: String?
    if let origin = webOrigin?.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
       let slug = workspaceSlug?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/"))),
       !origin.isEmpty,
       !slug.isEmpty {
      let query =
        "member=\(AppLink.encodeURIComponent(userId))&date=\(date)&workspace=\(AppLink.encodeURIComponent(workspaceId))&focus=\(AppLink.encodeURIComponent(nodeId))"
      webUrl = "\(origin)/\(AppLink.encodeURIComponent(slug))/today?\(query)"
    } else {
      webUrl = nil
    }
    let stripped = labelText.replacingOccurrences(of: "\u{FFFC}", with: "")
    let collapsed = stripped
      .split(whereSeparator: { $0.isWhitespace })
      .joined(separator: " ")
    let label = collapsed.isEmpty ? date : String(collapsed.prefix(80))
    let url = webUrl ?? lodyUrl
    let mdLabel = label
      .replacingOccurrences(of: "[", with: "")
      .replacingOccurrences(of: "]", with: "")
    let html = "<a href=\"\(escapeHTML(url))\">\(escapeHTML(label))</a>"
    return TodayNodeLinkPayload(
      lodyUrl: lodyUrl,
      webUrl: webUrl,
      plainText: url,
      markdown: "[\(mdLabel)](\(url))",
      html: html,
      label: label
    )
  }

  private static func escapeHTML(_ text: String) -> String {
    text
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
  }
}

/// Shared UI actions for Today rich nodes (Copy link pasteboard payload, full-screen image viewer).
@MainActor
enum TodayRichActions {
  static func pasteboardItem(for link: TodayNodeLinkPayload) -> [String: Any] {
    [
      UTType.plainText.identifier: link.plainText,
      UTType.html.identifier: link.html,
    ]
  }

  @discardableResult
  static func copyNodeLink(
    store: TodayStore,
    date: String,
    row: TodayNodeRow,
    pasteboard: UIPasteboard = .general
  ) -> TodayNodeLinkPayload? {
    let labelText = TodayRowRenderer.plainLabelText(
      for: row,
      source: store.source,
      sessionSnapshot: store.sessionSnapshot,
      memberName: { store.memberName(for: $0) }
    )
    let workspaceSlug = store.source.state.workspaces
      .first(where: { $0.id == store.workspaceId })?
      .slug?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let hasSlug = workspaceSlug.map { !$0.isEmpty } ?? false
    do {
      let payload = try TodayRichBridge.nodeLink(
        workspaceId: store.workspaceId,
        userId: store.ownerUserId,
        date: date,
        nodeId: row.id,
        labelText: labelText,
        webOrigin: hasSlug ? TodayRichBridge.webAppOrigin : nil,
        workspaceSlug: hasSlug ? workspaceSlug : nil
      )
      pasteboard.setItems([pasteboardItem(for: payload)])
      LodyToastOverlay.shared.show(
        message: String(localized: "today.toast.linkCopied", bundle: .lody),
        kind: .neutral
      )
      return payload
    } catch {
      let fallback = "\(TodayDateHelper.buildLink(workspaceId: store.workspaceId, userId: store.ownerUserId, date: date))&focus=\(AppLink.encodeURIComponent(row.id))"
      pasteboard.string = fallback
      LodyToastOverlay.shared.show(
        message: String(localized: "today.toast.linkCopied", bundle: .lody),
        kind: .neutral
      )
      return nil
    }
  }

  static func presentImageViewer(
    from controller: UIViewController,
    fileURL: URL?,
    inlineImage: UIImage,
    alt: String?,
    sourceView: UIView?
  ) {
    let name = alt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
      ? alt!
      : String(localized: "today.image.accessibilityLabel", bundle: .lody)
    guard let fileURL else {
      ChatImagePreview.present(from: controller, image: inlineImage, name: name, url: nil, sourceView: sourceView)
      return
    }
    Task { @MainActor [weak controller, weak sourceView] in
      let decoded = await Task.detached(priority: .userInitiated) {
        TodayImageDecoder.downsample(url: fileURL, maxPixelSize: TodayImageDecoder.defaultViewerMaxPixelCap)
      }.value
      guard let controller else { return }
      ChatImagePreview.present(
        from: controller,
        image: decoded ?? inlineImage,
        name: name,
        url: nil,
        sourceView: sourceView
      )
    }
  }
}
