import UserNotifications
import OneSignalExtension

final class NotificationService: UNNotificationServiceExtension {
  private var handler: ((UNNotificationContent) -> Void)?
  private var request: UNNotificationRequest?
  private var content: UNMutableNotificationContent?
  private var diagnosticFields: [String: String] = [:]
  private var requiresGenericFallback = false

  override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
    self.request = request
    handler = contentHandler
    let custom = request.content.userInfo["custom"] as? [String: Any]
    diagnosticFields = ["message": custom?["i"] as? String ?? ""]
    DiagnosticsStore.shared.record("notification", "extension_received", fields: diagnosticFields)
    DiagnosticsStore.shared.flush()
    guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
      DiagnosticsStore.shared.record("notification", "extension_fallback", fields: diagnosticFields)
      DiagnosticsStore.shared.flush()
      contentHandler(request.content)
      return
    }
    self.content = content
    let userInfo = request.content.userInfo
    // Encrypted workspace: the relay supplied generic text and a sealed frame. Decrypt locally;
    // any failure (or the lock-screen setting off) replaces title/body with local generic text.
    if SealedPush.payload(from: userInfo) != nil {
      if let opened = SealedPush.resolve(userInfo: userInfo) {
        content.title = opened.title
        content.subtitle = ""
        content.body = opened.body
      } else {
        requiresGenericFallback = true
        content.title = SealedPush.genericTitle
        content.subtitle = ""
        content.body = SealedPush.genericBody
      }
      DiagnosticsStore.shared.record("notification", "extension_sealed", fields: diagnosticFields)
      DiagnosticsStore.shared.flush()
      contentHandler(content)
      return
    }
    // Fail closed if an unsealed push targets a known encrypted workspace or omits workspaceId.
    if SealedPush.requiresFailClosedFallback(userInfo: userInfo) {
      requiresGenericFallback = true
      content.title = SealedPush.genericTitle
      content.subtitle = ""
      content.body = SealedPush.genericBody
      DiagnosticsStore.shared.record("notification", "extension_fallback", fields: diagnosticFields)
      DiagnosticsStore.shared.flush()
      contentHandler(content)
      return
    }
    let fields = diagnosticFields
    OneSignalExtension.didReceiveNotificationExtensionRequest(request, with: content, withContentHandler: { content in
      DiagnosticsStore.shared.record("notification", "extension_completed", fields: fields)
      DiagnosticsStore.shared.flush()
      contentHandler(content)
    })
  }

  override func serviceExtensionTimeWillExpire() {
    guard let request, let content, let handler else { return }
    DiagnosticsStore.shared.record("notification", "extension_expiring", fields: diagnosticFields)
    DiagnosticsStore.shared.flush()
    if requiresGenericFallback {
      content.title = SealedPush.genericTitle
      content.subtitle = ""
      content.body = SealedPush.genericBody
      handler(content)
      return
    }
    OneSignalExtension.serviceExtensionTimeWillExpireRequest(request, with: content)
    handler(content)
  }
}
