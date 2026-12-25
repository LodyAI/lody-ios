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
  /// whereas self-hosted builds route Streams through their custom `CF_WORKER_URL` origin.
  static let defaultOfficialStreamsSync = "https://api.streams-api-x.loro.dev"
  static let streamsSync = resolvedStreamsSync(
    explicit: values["LORO_STREAMS_URL"],
    worker: worker,
    site: site
  )
  /// True only for standard production builds targeting official Lody Cloud without a custom Streams override.
  static let isOfficialCloud: Bool = {
    let explicit = values["LORO_STREAMS_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return storageSuffix.isEmpty && explicit.isEmpty && streamsSync == defaultOfficialStreamsSync
  }()
  static let storageSuffix = values["STORAGE_SUFFIX"] ?? ""
  static let postHogKey = values["POSTHOG_KEY"] ?? ""
  static let postHogHost = values["POSTHOG_HOST"] ?? ""

  static func resolvedStreamsSync(
    explicit: String? = nil,
    worker: String = worker,
    site: String = site
  ) -> String {
    if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
      return explicit
    }
    let trimmedWorker = worker.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedWorker = trimmedWorker.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let normalizedSite = site.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    if normalizedWorker == "https://api.lody.ai"
      || (normalizedWorker.isEmpty && normalizedSite == "https://backend.lody.ai") {
      return defaultOfficialStreamsSync
    }
    return trimmedWorker
  }
}
