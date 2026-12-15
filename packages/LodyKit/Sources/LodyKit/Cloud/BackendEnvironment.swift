import Foundation

/// Build-owned endpoints. No deep link, preference or remote response can override these.
enum BackendEnvironment {
  private static let values = Bundle.main.object(forInfoDictionaryKey: "LodyBackends") as? [String: String] ?? [:]
  // Preserve the existing per-install identifier across registration and Rust restarts.
  static let installationId: String = {
    let key = "lody.push.installation.v1"
    if let saved = UserDefaults.standard.string(forKey: key), UUID(uuidString: saved) != nil { return saved }
    let id = UUID().uuidString
    UserDefaults.standard.set(id, forKey: key)
    return id
  }()

  static let convex = values["CONVEX_URL"] ?? "https://convex.lody.ai"
  static let site = values["CONVEX_SITE_URL"] ?? "https://backend.lody.ai"
  static let worker = values["CF_WORKER_URL"] ?? "https://api.lody.ai"
  static let storageSuffix = values["STORAGE_SUFFIX"] ?? ""
  static let postHogKey = values["POSTHOG_KEY"] ?? ""
  static let postHogHost = values["POSTHOG_HOST"] ?? ""
}
