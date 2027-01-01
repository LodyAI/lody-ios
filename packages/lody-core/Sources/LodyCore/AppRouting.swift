import Foundation

public enum AppLink: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  case session(workspace: String?, session: String)
  case today(workspace: String, userId: String, date: String, focus: String? = nil)
  case share
  case page(String, [String: String])
  case e2eeInvite(workspace: String?, inviteId: String, offerJson: String?, secret: String?)
  case e2eePairing(code: String)

  /// Never include invitation tokens, secrets, offer payloads, or pairing codes.
  public var description: String {
    switch self {
    case .session(let workspace, let session):
      return "AppLink.session(workspace: \(workspace ?? "nil"), session: \(session))"
    case .today(let workspace, let userId, let date, let focus):
      return "AppLink.today(workspace: \(workspace), userId: \(userId), date: \(date), focus: \(focus ?? "nil"))"
    case .share:
      return "AppLink.share"
    case .page(let id, _):
      return "AppLink.page(\(id))"
    case .e2eeInvite(_, _, let offerJson, let secret):
      return "AppLink.e2eeInvite(hasOffer: \(offerJson != nil), hasSecret: \(secret != nil))"
    case .e2eePairing:
      return "AppLink.e2eePairing(code: <redacted>)"
    }
  }

  public var debugDescription: String { description }

  /// Strips any `#...` fragment so `#s=` secrets never survive into logs, diagnostics, or fallback URLs.
  public static func stripFragment(_ raw: String) -> String {
    guard let hashIndex = raw.firstIndex(of: "#") else { return raw }
    return String(raw[..<hashIndex])
  }

  /// Invitation credentials also occur in query items and the web join path.
  public static func redactURL(_ raw: String) -> String {
    let stripped = stripFragment(raw)
    let lower = stripped.lowercased()
    if lower.hasPrefix("lody://invite/") { return "lody://invite/<redacted>" }
    if lower.hasPrefix("https://lody.ai/join/") { return "https://lody.ai/join/<redacted>" }
    if lower.hasPrefix("lody://pair") {
      return "lody://pair/<redacted>"
    }
    return stripped
  }

  /// Top-level `lody.ai` paths that are never workspace slugs (mirrors `@lody/shared` `RESERVED_WORKSPACE_SLUGS`).
  private static let reservedWorkspaceSlugs: Set<String> = [
    "blog", "changelog", "docs", "es", "fr", "ja", "ko", "ru", "zh", "zh-hant",
    "account-deletion", "download", "home", "price", "privacy", "support", "terms",
    "app", "complete-email", "desktop", "device", "invite", "login", "workspace",
    "agent", "agents", "archive", "archives", "chat", "diff", "flock", "machine", "machines",
    "notification", "notifications", "project", "projects", "repositories", "repository",
    "repo", "repos", "session", "sessions", "setting", "settings", "task", "tasks",
    "thread", "threads", "workflow", "workflows",
    "account", "accounts", "admin", "auth", "billing", "callback", "callbacks", "console",
    "create", "dashboard", "delete", "edit", "email", "forgot-password", "inbox", "join",
    "logout", "magic-link", "me", "member", "members", "new", "oauth", "org", "orgs",
    "owner", "organization", "organizations", "password", "profile", "profiles", "recovery",
    "register", "reset-password", "root", "saml", "search", "sign-in", "sign-up", "signin",
    "signup", "sso", "team", "teams", "user", "users", "verify", "workspaces",
    "about", "affiliates", "article", "articles", "brand", "careers", "case-studies",
    "community", "contact", "customer", "customers", "demo", "doc", "documentation",
    "downloads", "enterprise", "faq", "features", "guide", "guides", "help", "jobs",
    "learn", "legal", "lody", "mobile", "news", "newsletter", "partner", "partners",
    "plans", "post", "posts", "press", "pricing", "privacy-policy", "product", "releases",
    "resources", "roadmap", "sales", "security", "solutions", "status", "terms-of-service",
    "tos", "update", "updates",
    "apple", "bitbucket", "cli", "discord", "git", "github", "gitlab", "google",
    "integrations", "linear", "notion", "slack",
    "api", "assets", "build", "cdn", "css", "debug", "dist", "events", "feed", "files",
    "fonts", "graphql", "health", "healthz", "hooks", "img", "images", "internal", "js",
    "mail", "media", "metrics", "ping", "private", "public", "rpc", "smtp", "sse",
    "static", "storage", "system", "trpc", "upload", "uploads", "version", "webhook",
    "webhooks", "websocket", "www", "ws",
    "401", "403", "404", "500", "502", "503", "ads", "app-ads",
    "apple-app-site-association", "favicon", "humans", "og-image", "robots",
    "security-txt", "sitemap", "well-known", ".well-known",
    "cn", "de", "en", "en-us", "id", "it", "nl", "pt", "pt-br", "vi", "zh-cn", "zh-hans",
  ]

  /// Whether the site itself uses this name, so no workspace can have it.
  public static func isReservedWorkspaceSlug(_ slug: String) -> Bool {
    reservedWorkspaceSlugs.contains(slug.lowercased())
  }

  public static func parse(_ raw: String) -> AppLink? {
    guard raw.count <= 16384,
          !raw.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 || $0 == "\\" || CharacterSet.whitespacesAndNewlines.contains($0) })
    else { return nil }

    let (withoutFragment, rawFragment) = splitFragment(raw)
    let lowered = withoutFragment.lowercased()
    if lowered.hasPrefix("https://") {
      return parseWebURL(withoutFragment, rawFragment: rawFragment)
    }
    guard lowered.hasPrefix("lody://") else { return nil }
    let tail = String(withoutFragment.dropFirst(7))
    let path = String(tail.prefix { $0 != "?" })
    let pieces = path.split(separator: "/", omittingEmptySubsequences: false)
    let segments = pieces.first == "" ? Array(pieces.dropFirst()) : pieces

    if segments.count == 2, segments[0].lowercased() == "invite", segments[1].lowercased() == "open" {
      return parseDesktopInviteLink(withoutFragment, rawFragment: rawFragment)
    }
    if !segments.isEmpty, segments[0].lowercased() == "pair" {
      return parsePairingLink(withoutFragment, segments: segments, rawFragment: rawFragment)
    }
    if segments.count == 2, segments[0] == "session" {
      guard rawFragment == nil else { return nil }
      return parseCanonicalSessionLink(withoutFragment, rawSession: String(segments[1]))
    }
    if segments.count == 3, segments[1] == "sessions",
       let workspace = segment(String(segments[0])), let session = segment(String(segments[2])) {
      return .session(workspace: workspace, session: session)
    }
    if segments.count == 2, segments[0] == "share", UUID(uuidString: String(segments[1])) != nil { return .share }
    if segments.count == 3, segments[0] == "today" {
      guard rawFragment == nil else { return nil }
      return parseCanonicalTodayLink(
        withoutFragment,
        encodedUser: String(segments[1]),
        rawDate: String(segments[2])
      )
    }
    let query = URLComponents(string: withoutFragment)?.queryItems?.reduce(into: [String: String]()) { $0[$1.name] = $1.value ?? "" } ?? [:]
    if segments.count == 1, ["activity", "diagnostics", "debug"].contains(String(segments[0])) {
      return .page(String(segments[0]), query)
    }
    if segments.count == 2, segments[0] == "project", let id = segment(String(segments[1])) {
      return .page("project", ["projectId": id])
    }
    return nil
  }

  /// Splits `raw` at the first `#` so `#s=` / `#e2ee=` fragments are extracted and immediately stripped.
  private static func splitFragment(_ raw: String) -> (withoutFragment: String, fragment: String?) {
    guard let hashIndex = raw.firstIndex(of: "#") else { return (raw, nil) }
    let base = String(raw[..<hashIndex])
    let fragment = String(raw[raw.index(after: hashIndex)...])
    return (base, fragment)
  }

  private static func parseFragmentParams(_ fragment: String?, uniqueKeys: Set<String> = []) -> [String: String]? {
    guard let fragment, !fragment.isEmpty else { return [:] }
    var result: [String: String] = [:]
    for pair in fragment.split(separator: "&", omittingEmptySubsequences: true) {
      let rawPair = String(pair)
      if let eq = rawPair.firstIndex(of: "=") {
        let key = String(rawPair[..<eq])
        let rawValue = String(rawPair[rawPair.index(after: eq)...])
        guard !key.isEmpty, let decoded = rawValue.removingPercentEncoding else { continue }
        if uniqueKeys.contains(key), let previous = result[key], previous != decoded { return nil }
        result[key] = decoded
      }
    }
    return result
  }

  private static func nonEmptySecret(_ value: String?) -> String? {
    guard let value, !value.isEmpty, value.count <= 2048 else { return nil }
    return value
  }

  /// The join form accepts a link or a bare identifier. Never retry a rejected
  /// link as a token, which would forward the entire URL including its secret.
  public static func parseInviteInput(_ raw: String) -> AppLink? {
    if safeIdentifier(raw) {
      return .e2eeInvite(workspace: nil, inviteId: raw, offerJson: nil, secret: nil)
    }
    guard let link = parse(raw), case .e2eeInvite = link else { return nil }
    return link
  }

  private static func decodeOffer(_ raw: String) -> [String: Any]? {
    if let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] {
      return object
    }
    // Also accept base64url-encoded JSON member offers.
    var padded = raw.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    let rem = padded.count % 4
    if rem != 0 { padded += String(repeating: "=", count: 4 - rem) }
    guard let decoded = Data(base64Encoded: padded) else { return nil }
    return try? JSONSerialization.jsonObject(with: decoded) as? [String: Any]
  }

  /// Parses `lody://invite/open?memberOffer=...#s=...` (with optional `workspace` and `inviteId`/`token`).
  private static func parseDesktopInviteLink(_ withoutFragment: String, rawFragment: String?) -> AppLink? {
    guard let components = URLComponents(string: withoutFragment),
          components.scheme?.lowercased() == "lody",
          components.host?.lowercased() == "invite",
          components.user == nil,
          components.password == nil,
          components.port == nil else { return nil }
    return parseInvite(components, rawFragment: rawFragment)
  }

  private static func parseInvite(
    _ components: URLComponents, rawFragment: String?, pathToken: String? = nil
  ) -> AppLink? {
    guard let fragment = parseFragmentParams(rawFragment, uniqueKeys: ["e2ee", "s"]) else { return nil }
    var offerJson = fragment["e2ee"]
    var tokens = Set<String>()
    var workspaces = Set<String>()
    if let pathToken { tokens.insert(pathToken) }
    for item in components.queryItems ?? [] {
      let value = item.value ?? ""
      switch item.name {
      case "inviteId", "token", "id": tokens.insert(value)
      case "workspace": workspaces.insert(value)
      case "memberOffer" where pathToken == nil:
        guard offerJson == nil || offerJson == value else { return nil }
        offerJson = value
      default: break
      }
    }

    if let offerJson {
      guard let offer = decodeOffer(offerJson) else { return nil }
      if let workspace = offer["workspaceId"] {
        guard let workspace = workspace as? String else { return nil }
        workspaces.insert(workspace)
      }
      // Legacy web links can carry an invitation record ID distinct from the
      // path token. A v2 offer's token must agree with every explicit token.
      if let token = offer["token"] {
        guard let token = token as? String else { return nil }
        if offer["version"] as? Int == 2 {
          guard token.utf8.count == 64, token.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        }
        tokens.insert(token)
      }
      if pathToken == nil || offer["token"] != nil {
        for key in ["invitationId", "inviteId", "requestId"] where offer[key] != nil {
          guard let id = offer[key] as? String else { return nil }
          tokens.insert(id)
        }
      }
    }
    guard tokens.count == 1, let token = tokens.first, safeIdentifier(token),
          workspaces.count <= 1, workspaces.allSatisfy(safeIdentifier) else { return nil }
    return .e2eeInvite(workspace: workspaces.first, inviteId: token,
                       offerJson: offerJson, secret: nonEmptySecret(fragment["s"]))
  }

  /// Parses `lody://pair/<code>` (plus optional `?code=...` or `#code=...` / `#s=...` with fragment stripped).
  private static func parsePairingLink(_ withoutFragment: String, segments: [Substring], rawFragment: String?) -> AppLink? {
    guard let components = URLComponents(string: withoutFragment),
          components.scheme?.lowercased() == "lody",
          components.host?.lowercased() == "pair",
          components.user == nil,
          components.password == nil,
          components.port == nil else { return nil }
    let rawCode: String?
    if segments.count == 2 {
      rawCode = String(segments[1]).removingPercentEncoding
    } else if segments.count == 1 {
      let query = components.queryItems?.reduce(into: [String: String]()) { $0[$1.name] = $1.value ?? "" } ?? [:]
      let fragmentParams = parseFragmentParams(rawFragment) ?? [:]
      rawCode = query["code"] ?? fragmentParams["code"] ?? fragmentParams["s"]
    } else {
      return nil
    }
    guard let candidate = rawCode, validPairingCode(candidate) else { return nil }
    return .e2eePairing(code: candidate)
  }

  private static func validPairingCode(_ raw: String) -> Bool {
    guard raw.count >= 8, raw.count <= 64 else { return false }
    let allowed = raw.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    guard allowed else { return false }
    let stripped = raw.replacingOccurrences(of: "-", with: "")
    return stripped.count >= 8
  }

  /// Parses `https://lody.ai/join/<token>#e2ee=...&s=...`, `https://lody.ai/<workspaceSlug>/sessions/<sessionId>`,
  /// and `https://[*.]lody.ai/<workspaceSlug>/today?member=<user>&date=<YYYY-MM-DD>&workspace=<id>[&focus=<focus>]`.
  private static func parseWebURL(_ withoutFragment: String, rawFragment: String?) -> AppLink? {
    guard let components = URLComponents(string: withoutFragment),
          components.scheme?.lowercased() == "https",
          let host = components.host?.lowercased(),
          isTrustedTodayWebHost(host),
          components.user == nil,
          components.password == nil,
          components.port == nil else { return nil }

    let rawPath = components.percentEncodedPath
    guard rawPath.hasPrefix("/") else { return nil }
    var trimmed = String(rawPath.dropFirst())
    if trimmed.hasSuffix("/") {
      trimmed.removeLast()
    }
    let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
    if segments.count == 2, segments[1] == "today" {
      guard rawFragment == nil,
            segment(String(segments[0])) != nil else { return nil }
      return parseTodayWebQuery(components.queryItems)
    }

    guard host == "lody.ai" else { return nil }

    if segments.count == 2, segments[0].lowercased() == "join" {
      return parseInvite(components, rawFragment: rawFragment, pathToken: String(segments[1]))
    }

    guard segments.count == 3, segments[1] == "sessions" else { return nil }

    guard let workspace = segment(String(segments[0])),
          !isReservedWorkspaceSlug(workspace) else { return nil }
    let routeSessionId = String(segments[2])
    guard safeIdentifier(routeSessionId) else { return nil }

    var targetSessionId = routeSessionId
    if let tab = components.queryItems?.first(where: { $0.name == "tab" })?.value {
      let normalized = tab.trimmingCharacters(in: .whitespacesAndNewlines)
      if normalized.hasPrefix("session:") {
        let candidate = String(normalized.dropFirst("session:".count))
        if safeIdentifier(candidate) {
          targetSessionId = candidate
        }
      }
    }
    return .session(workspace: workspace, session: targetSessionId)
  }

  /// Parses canonical `lody://session/<sessionId>[?workspace=<workspaceId>[&tab=<tabSessionId>]]`.
  private static func parseCanonicalSessionLink(_ raw: String, rawSession: String) -> AppLink? {
    guard !raw.contains("%"), !raw.contains("#"), safeIdentifier(rawSession),
          let components = URLComponents(string: raw),
          components.scheme?.lowercased() == "lody",
          components.host?.lowercased() == "session",
          components.user == nil,
          components.password == nil,
          components.port == nil,
          components.fragment == nil else { return nil }

    var workspaceId: String?
    var tabSessionId: String?
    for item in components.queryItems ?? [] {
      guard let value = item.value, safeIdentifier(value) else { return nil }
      switch item.name {
      case "workspace":
        guard workspaceId == nil else { return nil }
        workspaceId = value
      case "tab":
        guard tabSessionId == nil else { return nil }
        tabSessionId = value
      default:
        return nil
      }
    }
    return .session(workspace: workspaceId, session: tabSessionId ?? rawSession)
  }

  private static func isTrustedTodayWebHost(_ host: String) -> Bool {
    if host == "lody.ai" { return true }
    guard host.hasSuffix(".lody.ai") else { return false }
    let prefix = host.dropLast(".lody.ai".count)
    guard !prefix.isEmpty else { return false }
    return prefix.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
      !label.isEmpty && label.allSatisfy { ch in
        ch.isASCII && ((ch >= "a" && ch <= "z") || (ch >= "0" && ch <= "9") || ch == "-")
      }
    }
  }

  private static func parseTodayWebQuery(_ items: [URLQueryItem]?) -> AppLink? {
    guard let items else { return nil }
    var seen: Set<String> = []
    var member: String?
    var date: String?
    var workspace: String?
    var focus: String?
    for item in items {
      guard seen.insert(item.name).inserted, let value = item.value else { return nil }
      switch item.name {
      case "member":
        guard !value.isEmpty else { return nil }
        member = value
      case "date":
        guard let valid = validTodayDate(value) else { return nil }
        date = valid
      case "workspace":
        guard safeIdentifier(value) else { return nil }
        workspace = value
      case "focus":
        guard let valid = validTodayFocus(value) else { return nil }
        focus = valid
      default:
        return nil
      }
    }
    guard let workspace, let member, let date else { return nil }
    return .today(workspace: workspace, userId: member, date: date, focus: focus)
  }

  /// Parses canonical `lody://today/<enc userId>/<YYYY-MM-DD>?workspace=<id>[&focus=<enc focus>]`.
  private static func parseCanonicalTodayLink(
    _ withoutFragment: String,
    encodedUser: String,
    rawDate: String
  ) -> AppLink? {
    guard let components = URLComponents(string: withoutFragment),
          components.scheme?.lowercased() == "lody",
          components.host?.lowercased() == "today",
          components.user == nil,
          components.password == nil,
          components.port == nil,
          components.fragment == nil,
          let userId = canonicalEncodedSegment(encodedUser),
          let date = validTodayDate(rawDate),
          let rawQuery = components.percentEncodedQuery,
          !rawQuery.isEmpty else { return nil }

    var workspace: String?
    var focus: String?
    var seen: Set<String> = []
    for pair in rawQuery.split(separator: "&", omittingEmptySubsequences: false) {
      let rawPair = String(pair)
      guard let eq = rawPair.firstIndex(of: "=") else { return nil }
      let key = String(rawPair[..<eq])
      let rawValue = String(rawPair[rawPair.index(after: eq)...])
      guard seen.insert(key).inserted else { return nil }
      switch key {
      case "workspace":
        guard safeIdentifier(rawValue) else { return nil }
        workspace = rawValue
      case "focus":
        guard let decoded = rawValue.removingPercentEncoding,
              encodeURIComponent(decoded) == rawValue,
              let valid = validTodayFocus(decoded) else { return nil }
        focus = valid
      default:
        return nil
      }
    }
    guard let workspace else { return nil }
    return .today(workspace: workspace, userId: userId, date: date, focus: focus)
  }

  /// Validates a Today focus target: `"day"` or a Loro TreeID (`<counter>@<peer>`).
  public static func validTodayFocus(_ raw: String) -> String? {
    if raw == "day" { return raw }
    guard let at = raw.firstIndex(of: "@") else { return nil }
    let counter = raw[..<at]
    let peer = raw[raw.index(after: at)...]
    guard !counter.isEmpty, !peer.isEmpty,
          !peer.contains("@"),
          counter.allSatisfy({ $0.isASCII && $0.isNumber }),
          peer.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
    return raw
  }

  public static func validTodayDate(_ raw: String) -> String? {
    let parts = raw.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
          let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
          (1...12).contains(month), (1...31).contains(day) else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let components = DateComponents(year: year, month: month, day: day)
    guard let date = calendar.date(from: components) else { return nil }
    let verified = calendar.dateComponents([.year, .month, .day], from: date)
    guard verified.year == year, verified.month == month, verified.day == day else { return nil }
    return raw
  }

  public static func encodeURIComponent(_ value: String) -> String {
    var out = ""
    let hex = Array("0123456789ABCDEF".utf8)
    for byte in value.utf8 {
      let unreserved = (byte >= 0x41 && byte <= 0x5A) // A-Z
        || (byte >= 0x61 && byte <= 0x7A) // a-z
        || (byte >= 0x30 && byte <= 0x39) // 0-9
        || byte == 0x2D || byte == 0x5F || byte == 0x2E || byte == 0x21
        || byte == 0x7E || byte == 0x2A || byte == 0x27 || byte == 0x28 || byte == 0x29
      if unreserved {
        out.append(Character(UnicodeScalar(byte)))
      } else {
        out.append("%")
        out.append(Character(UnicodeScalar(hex[Int(byte >> 4)])))
        out.append(Character(UnicodeScalar(hex[Int(byte & 0x0F)])))
      }
    }
    return out
  }

  private static func canonicalEncodedSegment(_ raw: String) -> String? {
    guard let decoded = raw.removingPercentEncoding, !decoded.isEmpty,
          decoded != ".", decoded != "..",
          !decoded.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 || $0 == "/" || $0 == "\\" }),
          encodeURIComponent(decoded) == raw else { return nil }
    return decoded
  }

  private static func segment(_ raw: String) -> String? {
    guard let value = raw.removingPercentEncoding, !value.isEmpty, value != ".", value != "..",
      !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 || $0 == "/" || $0 == "\\" }) else { return nil }
    return value
  }

  private static func safeIdentifier(_ raw: String) -> Bool {
    guard !raw.isEmpty, raw.count <= 200 else { return false }
    return raw.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
  }
}

public enum NotificationNavigation {
  public struct Context {
    public var ready: Bool
    public var userId: String
    public var workspaces: [(id: String, slug: String?)]
    public var selectedId: String
    public var loading: Bool
    public var connected: Bool
    public var sessionIds: Set<String>
    public var e2eeWorkspaceIds: Set<String>
    public var unlockedE2EEWorkspaceIds: Set<String>
    public var pendingE2EEWorkspaceIds: Set<String>

    public init(ready: Bool, userId: String, workspaces: [(String, String?)], selectedId: String,
                loading: Bool, connected: Bool, sessionIds: Set<String>,
                e2eeWorkspaceIds: Set<String> = [],
                unlockedE2EEWorkspaceIds: Set<String> = [], pendingE2EEWorkspaceIds: Set<String> = []) {
      self.ready = ready; self.userId = userId; self.workspaces = workspaces; self.selectedId = selectedId
      self.loading = loading; self.connected = connected; self.sessionIds = sessionIds
      self.e2eeWorkspaceIds = e2eeWorkspaceIds
      self.unlockedE2EEWorkspaceIds = unlockedE2EEWorkspaceIds
      self.pendingE2EEWorkspaceIds = pendingE2EEWorkspaceIds
    }
  }

  public enum Failure: String, Sendable { case wrongAccount, unknownRoute, noWorkspace, sessionMissing, encryptedWorkspace }
  public enum Destination: Equatable, Sendable { case wait, discard(Failure), workspace(String), unlockWorkspace(String), session(String) }

  public static func resolve(route: String, recipient: String?, context: Context) -> Destination {
    guard context.ready else { return .wait }
    guard !context.userId.isEmpty, (recipient == nil || recipient == context.userId) else { return .discard(.wrongAccount) }
    guard route.hasPrefix("/"), !route.contains("?"), !route.contains("#"),
      case .session(let slug, let session) = AppLink.parse("lody://" + route) else { return .discard(.unknownRoute) }
    return resolve(workspace: slug, session: session, recipient: recipient, context: context)
  }

  public static func resolve(workspace: String?, session: String, recipient: String?, context: Context) -> Destination {
    guard context.ready else { return .wait }
    guard !context.userId.isEmpty, (recipient == nil || recipient == context.userId) else { return .discard(.wrongAccount) }
    let targetWorkspaceId: String
    if let workspace {
      guard let matched = context.workspaces.first(where: {
        $0.id == workspace || ($0.slug?.caseInsensitiveCompare(workspace) == .orderedSame)
      }) else { return .discard(.noWorkspace) }
      targetWorkspaceId = matched.id
    } else {
      guard !context.selectedId.isEmpty else { return .wait }
      targetWorkspaceId = context.selectedId
    }
    if targetWorkspaceId != context.selectedId { return .workspace(targetWorkspaceId) }
    if context.pendingE2EEWorkspaceIds.contains(targetWorkspaceId) { return .wait }
    if context.e2eeWorkspaceIds.contains(targetWorkspaceId),
       !context.unlockedE2EEWorkspaceIds.contains(targetWorkspaceId) {
      return .unlockWorkspace(targetWorkspaceId)
    }
    if context.sessionIds.contains(session) { return .session(session) }
    if context.loading || !context.connected { return .wait }
    return .discard(.sessionMissing)
  }
}

public enum ShareWorkspaceAdmission: Equatable, Sendable {
  case plaintext
  case encrypted
  case unknown
}

public enum ShareDeliveryKind: Equatable, Sendable {
  /// Confirmed Send with a complete draft: enters Outbox immediately without waiting on catalog sync.
  case directOutbox
  /// Explicit Edit in App or incomplete configuration: waits for catalog load before opening the form.
  case editForm
}

public enum ShareInboxRouting {
  public enum Step: Equatable, Sendable {
    case discard
    case discardUnsupported
    case skip
    case workspace(String)
    case wait
    case deliver
  }

  public static func resolve(user: String, workspaces: [String], selected: String, loading: Bool,
                             entryUser: String, entryWorkspace: String,
                             workspaceAdmission: ShareWorkspaceAdmission = .plaintext,
                             delivery: ShareDeliveryKind = .editForm) -> Step {
    guard user == entryUser, workspaces.contains(entryWorkspace) else { return .discard }
    switch workspaceAdmission {
    case .encrypted: return .discardUnsupported
    case .unknown: return .skip
    case .plaintext: break
    }
    if selected != entryWorkspace { return .workspace(entryWorkspace) }
    if delivery == .editForm && loading { return .wait }
    return .deliver
  }
}
