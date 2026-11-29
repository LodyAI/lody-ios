import Foundation

public enum AppLink: Equatable, Sendable {
  case session(workspace: String, session: String)
  case today(workspace: String, userId: String, date: String)
  case share
  case page(String, [String: String])

  public static func parse(_ raw: String) -> AppLink? {
    guard raw.count <= 2048, raw.lowercased().hasPrefix("lody://") else { return nil }
    let tail = String(raw.dropFirst(7))
    let path = String(tail.prefix { $0 != "?" && $0 != "#" })
    let pieces = path.split(separator: "/", omittingEmptySubsequences: false)
    let segments = pieces.first == "" ? Array(pieces.dropFirst()) : pieces
    if segments.count == 3, segments[1] == "sessions",
       let workspace = segment(String(segments[0])), let session = segment(String(segments[2])) {
      return .session(workspace: workspace, session: session)
    }
    if segments.count == 2, segments[0] == "share", UUID(uuidString: String(segments[1])) != nil { return .share }
    let query = URLComponents(string: raw)?.queryItems?.reduce(into: [String: String]()) { $0[$1.name] = $1.value ?? "" } ?? [:]
    if segments.count == 3, segments[0] == "today",
       let userId = canonicalEncodedSegment(String(segments[1])),
       let date = validTodayDate(String(segments[2])),
       let rawWorkspace = query["workspace"], let workspace = segment(rawWorkspace) {
      return .today(workspace: workspace, userId: userId, date: date)
    }
    if segments.count == 1, ["activity", "diagnostics", "debug"].contains(String(segments[0])) {
      return .page(String(segments[0]), query)
    }
    if segments.count == 2, segments[0] == "project", let id = segment(String(segments[1])) {
      return .page("project", ["projectId": id])
    }
    return nil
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

    public init(ready: Bool, userId: String, workspaces: [(String, String?)], selectedId: String,
                loading: Bool, connected: Bool, sessionIds: Set<String>) {
      self.ready = ready; self.userId = userId; self.workspaces = workspaces; self.selectedId = selectedId
      self.loading = loading; self.connected = connected; self.sessionIds = sessionIds
    }
  }

  public enum Failure: String, Sendable { case wrongAccount, unknownRoute, noWorkspace, sessionMissing }
  public enum Destination: Equatable, Sendable { case wait, discard(Failure), workspace(String), session(String) }

  public static func resolve(route: String, recipient: String?, context: Context) -> Destination {
    guard context.ready else { return .wait }
    guard !context.userId.isEmpty, (recipient == nil || recipient == context.userId) else { return .discard(.wrongAccount) }
    guard route.hasPrefix("/"), !route.contains("?"), !route.contains("#"),
      case .session(let slug, let session) = AppLink.parse("lody://" + route) else { return .discard(.unknownRoute) }
    guard let workspace = context.workspaces.first(where: { $0.id == slug || $0.slug == slug }) else { return .discard(.noWorkspace) }
    if workspace.id != context.selectedId { return .workspace(workspace.id) }
    if context.sessionIds.contains(session) { return .session(session) }
    if context.loading || !context.connected { return .wait }
    return .discard(.sessionMissing)
  }
}

public enum ShareInboxRouting {
  public enum Step: Equatable, Sendable { case discard, workspace(String), wait, deliver }

  public static func resolve(user: String, workspaces: [String], selected: String, loading: Bool,
                             entryUser: String, entryWorkspace: String) -> Step {
    guard user == entryUser, workspaces.contains(entryWorkspace) else { return .discard }
    if selected != entryWorkspace { return .workspace(entryWorkspace) }
    if loading { return .wait }
    return .deliver
  }
}
