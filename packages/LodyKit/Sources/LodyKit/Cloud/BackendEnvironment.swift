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
  /// Official Lody Cloud Loro Streams gateway. `worker` (`https://api.lody.ai`) serves
  /// attachments and installer scripts, not Loro Streams (returning 404 on Streams routes),
  /// whereas self-hosted builds can use a separate gateway or their Worker.
  static let defaultOfficialStreamsSync = "https://api.streams-api-x.loro.dev"
  static let streamsSync = resolvedStreamsSync(worker: worker, site: site, gateway: values["LODY_MOBILE_STREAMS_URL"])
  /// True only for standard production builds targeting official Lody Cloud.
  static let isOfficialCloud: Bool = {
    let normalizedConvex = convex.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let normalizedSite = site.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let normalizedWorker = worker.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    return storageSuffix.isEmpty
      && normalizedConvex == "https://convex.lody.ai"
      && normalizedSite == "https://backend.lody.ai"
      && normalizedWorker == "https://api.lody.ai"
  }()
  static let storageSuffix = values["STORAGE_SUFFIX"] ?? ""
  static let postHogKey = values["POSTHOG_KEY"] ?? ""
  static let postHogHost = values["POSTHOG_HOST"] ?? ""

  static func resolvedStreamsSync(
    worker: String = worker,
    site: String = site,
    gateway: String? = nil
  ) -> String {
    let trimmedWorker = worker.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedSite = site.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedWorker = trimmedWorker.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let normalizedSite = trimmedSite.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let isOfficialSite = normalizedSite == "https://backend.lody.ai"
    if normalizedWorker == "https://api.lody.ai" || normalizedWorker.isEmpty {
      if isOfficialSite {
        return defaultOfficialStreamsSync
      }
      // A self-hosted build that only overrides Convex URLs leaves CF_WORKER_URL at the
      // production default ("https://api.lody.ai"). Return empty so MobileClientConfig passes
      // nil and Rust uses the self-host grant's own sync_url instead of official Lody Cloud.
      return ""
    }
    return gateway ?? trimmedWorker
  }
}
