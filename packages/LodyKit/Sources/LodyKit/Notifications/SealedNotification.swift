import CryptoKit
import Foundation

/// Opens an encrypted-workspace push (E2EE content purpose 11, Content Frame v1; public formats
/// spec §12.1). Holds only the 32-byte notification subkey of one workspace epoch, never the
/// epoch key. AEAD only: the sender signature is not checked, so the text is display-only.
/// Compiled into both the app and the notification service extension; imports no UI code.
enum SealedNotification {
  struct Content: Equatable {
    let title: String
    let body: String
  }

  private static let prefixBytes = 39
  private static let nonceBytes = 24
  private static let signatureBytes = 96
  private static let tagBytes = 16
  private static let overhead = 175
  private static let maxTitleBytes = 240
  private static let maxBodyBytes = 600

  /// Epoch from the frame header, used to select the stored key; nil when malformed.
  static func epoch(of frame: Data) -> UInt32? {
    let bytes = [UInt8](frame)
    guard bytes.count >= overhead + 16, bytes[0] == 1 else { return nil }
    return bytes[1...4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
  }

  static func open(key: Data, genesisHex: String, frame: Data, recipientUserId: String, eventId: String) -> Content? {
    let bytes = [UInt8](frame)
    guard let epoch = epoch(of: frame), key.count == 32, genesisHex.count == 64,
      let genesis = hexBytes(genesisHex), bytes[5] == 0, bytes[6] == 0,
      let binding = binding(recipientUserId: recipientUserId, eventId: eventId)
    else { return nil }
    let resource = Array("notification".utf8)
    let context = genesis + u32(epoch) + u16(0) + u16(resource.count) + resource + [11]
    let aad = Array("lody-content-aad-bound/v1\u{0}".utf8) + context + u16(binding.count) + binding
      + Array(bytes[0..<prefixBytes])
    let nonce = Array(bytes[prefixBytes..<(prefixBytes + nonceBytes)])
    let sealed = Array(bytes[(prefixBytes + nonceBytes)..<(bytes.count - signatureBytes)])
    guard sealed.count >= tagBytes,
      let plaintext = xchacha20Poly1305Open(key: key, nonce24: nonce, aad: aad, sealed: sealed)
    else { return nil }
    return parse(plaintext)
  }

  static func binding(recipientUserId: String, eventId: String) -> [UInt8]? {
    let recipient = Array(recipientUserId.utf8)
    let event = Array(eventId.utf8)
    guard !recipient.isEmpty, recipient.count <= 256, !event.isEmpty, event.count <= 256 else { return nil }
    return Array("lody-notification/v1\u{0}".utf8) + u16(recipient.count) + recipient + u16(event.count) + event
  }

  private static func parse(_ plaintext: [UInt8]) -> Content? {
    guard let object = try? JSONSerialization.jsonObject(with: Data(plaintext)) as? [String: Any],
      (object["v"] as? Int) == 1, let title = object["title"] as? String, let body = object["body"] as? String,
      title.utf8.count <= maxTitleBytes, body.utf8.count <= maxBodyBytes
    else { return nil }
    return Content(title: title, body: body)
  }

  /// XChaCha20-Poly1305: HChaCha20 subkey, then CryptoKit's IETF ChaCha20-Poly1305.
  static func xchacha20Poly1305Open(key: Data, nonce24: [UInt8], aad: [UInt8], sealed: [UInt8]) -> [UInt8]? {
    let subkey = hChaCha20(key: [UInt8](key), nonce16: Array(nonce24[0..<16]))
    let nonce12 = [UInt8](repeating: 0, count: 4) + Array(nonce24[16..<24])
    guard let nonce = try? ChaChaPoly.Nonce(data: Data(nonce12)) else { return nil }
    let ciphertext = Data(sealed[0..<(sealed.count - tagBytes)])
    let tag = Data(sealed[(sealed.count - tagBytes)...])
    guard let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag),
      let opened = try? ChaChaPoly.open(box, using: SymmetricKey(data: Data(subkey)), authenticating: Data(aad))
    else { return nil }
    return [UInt8](opened)
  }

  static func hChaCha20(key: [UInt8], nonce16: [UInt8]) -> [UInt8] {
    func word(_ b: [UInt8], _ i: Int) -> UInt32 {
      UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
    }
    var s = [UInt32](repeating: 0, count: 16)
    s[0] = 0x6170_7865; s[1] = 0x3320_646e; s[2] = 0x7962_2d32; s[3] = 0x6b20_6574
    for i in 0..<8 { s[4 + i] = word(key, i * 4) }
    for i in 0..<4 { s[12 + i] = word(nonce16, i * 4) }
    func rotl(_ v: UInt32, _ n: UInt32) -> UInt32 { (v << n) | (v >> (32 - n)) }
    func quarter(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
      s[a] = s[a] &+ s[b]; s[d] = rotl(s[d] ^ s[a], 16)
      s[c] = s[c] &+ s[d]; s[b] = rotl(s[b] ^ s[c], 12)
      s[a] = s[a] &+ s[b]; s[d] = rotl(s[d] ^ s[a], 8)
      s[c] = s[c] &+ s[d]; s[b] = rotl(s[b] ^ s[c], 7)
    }
    for _ in 0..<10 {
      quarter(0, 4, 8, 12); quarter(1, 5, 9, 13); quarter(2, 6, 10, 14); quarter(3, 7, 11, 15)
      quarter(0, 5, 10, 15); quarter(1, 6, 11, 12); quarter(2, 7, 8, 13); quarter(3, 4, 9, 14)
    }
    var out = [UInt8]()
    for i in [0, 1, 2, 3, 12, 13, 14, 15] {
      for shift in stride(from: 0, to: 32, by: 8) { out.append(UInt8((s[i] >> UInt32(shift)) & 0xff)) }
    }
    return out
  }

  private static func u16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
  private static func u32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> UInt32(24 - 8 * $0)) & 0xff) } }
  static func hexBytes(_ s: String) -> [UInt8]? {
    let chars = Array(s.utf8)
    guard chars.count % 2 == 0 else { return nil }
    var out = [UInt8]()
    for i in stride(from: 0, to: chars.count, by: 2) {
      guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
      out.append(hi << 4 | lo)
    }
    return out
  }
  private static func nibble(_ c: UInt8) -> UInt8? {
    switch c {
    case 48...57: return c - 48
    case 97...102: return c - 87
    default: return nil
    }
  }
}

/// Subkeys in the Keychain shared through the App Group so the notification extension can read
/// them. Only the notification subkey is stored, never an epoch key, and items are
/// `AfterFirstUnlock` (before the first unlock after boot the extension shows the generic text).
enum SealedNotificationKeys {
  static let accessGroup = "group.ai.lody.mobile"
  private static let service = "ai.lody.sealed-notification-keys.v1"

  /// Every installed key whose epoch matches; the frame carries no workspace, so callers try each.
  static func candidates(epoch: UInt32) -> [(genesisHex: String, key: Data)] {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccessGroup as String: accessGroup,
      kSecMatchLimit as String: kSecMatchLimitAll,
      kSecReturnAttributes as String: true,
      kSecReturnData as String: true,
    ]
    var result: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
      let rows = result as? [[String: Any]]
    else { return [] }
    return rows.compactMap { row in
      guard let account = row[kSecAttrAccount as String] as? String, let data = row[kSecValueData as String] as? Data
      else { return nil }
      let parts = account.split(separator: ":")
      guard parts.count == 2, UInt32(parts[1]) == epoch else { return nil }
      return (String(parts[0]), data)
    }
  }

  /// Install the subkey a custody holder derived (`deriveNotificationKey` in the public e2ee-core).
  /// `workspaceId` is stored as the item label so one workspace's keys can be replaced or removed.
  static func put(genesisHex: String, epoch: UInt32, key: Data, workspaceId: String = "") throws {
    guard key.count == 32, genesisHex.count == 64 else { throw NSError(domain: "LodySealedKeys", code: 1) }
    let base: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccessGroup as String: accessGroup,
      kSecAttrAccount as String: "\(genesisHex):\(epoch)",
    ]
    var update: [String: Any] = [kSecValueData as String: key]
    if !workspaceId.isEmpty { update[kSecAttrLabel as String] = workspaceId }
    var status = SecItemUpdate(base as CFDictionary, update as CFDictionary)
    if status == errSecItemNotFound {
      var add = base
      add[kSecValueData as String] = key
      if !workspaceId.isEmpty { add[kSecAttrLabel as String] = workspaceId }
      add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      status = SecItemAdd(add as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw NSError(domain: "LodySealedKeys", code: Int(status)) }
  }

  /// Makes `keys` the workspace's whole set: installs them, then drops any other epoch it held.
  /// An empty set removes the workspace (revoked or deleted).
  static func replace(workspaceId: String, genesisHex: String, keys: [(epoch: UInt32, key: Data)]) throws {
    for item in keys { try put(genesisHex: genesisHex, epoch: item.epoch, key: item.key, workspaceId: workspaceId) }
    let keep = Set(keys.map { "\(genesisHex):\($0.epoch)" })
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccessGroup as String: accessGroup,
      kSecAttrLabel as String: workspaceId,
      kSecMatchLimit as String: kSecMatchLimitAll,
      kSecReturnAttributes as String: true,
    ]
    var result: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
      let rows = result as? [[String: Any]]
    else { return }
    for row in rows {
      guard let account = row[kSecAttrAccount as String] as? String, !keep.contains(account) else { continue }
      SecItemDelete([
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccessGroup as String: accessGroup,
        kSecAttrAccount as String: account,
      ] as CFDictionary)
    }
  }

  /// One workspace was deleted or revoked: forget its keys.
  static func remove(workspaceId: String) {
    SecItemDelete([
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccessGroup as String: accessGroup,
      kSecAttrLabel as String: workspaceId,
    ] as CFDictionary)
  }

  /// Account teardown: forget every key.
  static func clear() {
    SecItemDelete([
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccessGroup as String: accessGroup,
    ] as CFDictionary)
  }
}

/// Lock-screen choice (owner decision D1), shared with the extension through the App Group.
enum SealedNotificationPreference {
  private static let key = "sealedLockScreenContent"
  private static var defaults: UserDefaults? { UserDefaults(suiteName: SealedNotificationKeys.accessGroup) }
  /// On until the user turns it off. Off means the extension leaves the generic text in place.
  static var showContent: Bool { defaults?.object(forKey: key) as? Bool ?? true }
  static func save(_ enabled: Bool) { defaults?.set(enabled, forKey: key) }
}

/// Monotonic mirror of encrypted workspace IDs and SHA-256-hashed lowercased slugs (never plaintext
/// names or slugs) in App Group defaults so the notification service extension can fail closed when
/// an unsealed push arrives for an encrypted workspace by ID or route slug.
enum SealedNotificationWorkspaces {
  private static let idsKey = "encryptedWorkspaceIds"
  private static let slugHashesKey = "encryptedWorkspaceSlugHashes"
  private static let plaintextIdsKey = "plaintextWorkspaceIds"
  private static var defaults: UserDefaults? { UserDefaults(suiteName: SealedNotificationKeys.accessGroup) }

  static func slugHash(_ slug: String) -> String? {
    let normalized = slug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !normalized.isEmpty else { return nil }
    let digest = SHA256.hash(data: Data(normalized.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  static var encryptedIds: Set<String> {
    guard let raw = defaults?.array(forKey: idsKey) as? [String] else { return [] }
    return Set(raw.filter { !$0.isEmpty })
  }

  static var encryptedSlugHashes: Set<String> {
    guard let raw = defaults?.array(forKey: slugHashesKey) as? [String] else { return [] }
    return Set(raw.filter { !$0.isEmpty })
  }

  static func isEncrypted(_ workspaceId: String) -> Bool {
    !workspaceId.isEmpty && encryptedIds.contains(workspaceId)
  }

  /// The signed-in account's verified standard workspaces, replaced as a whole.
  static func setPlaintext(_ workspaceIds: Set<String>) {
    guard let defaults, Set(defaults.stringArray(forKey: plaintextIdsKey) ?? []) != workspaceIds else { return }
    defaults.set(workspaceIds.sorted(), forKey: plaintextIdsKey)
  }

  static func isPlaintext(_ workspaceId: String) -> Bool {
    !isEncrypted(workspaceId) && defaults?.stringArray(forKey: plaintextIdsKey)?.contains(workspaceId) == true
  }

  /// A Live Activity push has no encryption mark, and it can arrive for a workspace this phone has
  /// not read yet. With the lock-screen switch off, only a known standard workspace shows its titles.
  static func hidesActivityContent(
    _ workspaceId: String,
    showContent: Bool = SealedNotificationPreference.showContent,
    isPlaintext: (String) -> Bool = SealedNotificationWorkspaces.isPlaintext
  ) -> Bool {
    !showContent && !isPlaintext(workspaceId)
  }

  static func isEncryptedSlugHash(_ hash: String) -> Bool {
    !hash.isEmpty && encryptedSlugHashes.contains(hash)
  }

  static func markEncrypted(workspaceId: String, slug: String? = nil) {
    recordEncrypted([workspaceId])
    if let slug, let hash = slugHash(slug) {
      recordEncryptedSlugHashes([hash])
    }
  }

  static func recordEncrypted(_ workspaceId: String) {
    recordEncrypted([workspaceId])
  }

  static func recordEncrypted(_ workspaceIds: Set<String>) {
    let incoming = workspaceIds.filter { !$0.isEmpty }
    guard !incoming.isEmpty, let defaults else { return }
    let existing = encryptedIds
    let merged = existing.union(incoming)
    guard merged.count != existing.count else { return }
    defaults.set(merged.sorted(), forKey: idsKey)
  }

  static func recordEncryptedSlugHashes(_ hashes: Set<String>) {
    let incoming = hashes.filter { !$0.isEmpty }
    guard !incoming.isEmpty, let defaults else { return }
    let existing = encryptedSlugHashes
    let merged = existing.union(incoming)
    guard merged.count != existing.count else { return }
    defaults.set(merged.sorted(), forKey: slugHashesKey)
  }
}

/// What the extension should display for one push.
enum SealedPush {
  static var genericTitle: String {
    String(localized: "notification.sealed.title", defaultValue: "Lody", bundle: .main)
  }
  static var genericBody: String {
    String(localized: "notification.sealed.body", defaultValue: "New notification", bundle: .main)
  }

  static func payload(from userInfo: [AnyHashable: Any]) -> [AnyHashable: Any]? {
    if userInfo["lodySealed"] != nil {
      return userInfo
    }
    if let custom = userInfo["custom"] as? [AnyHashable: Any],
       let additional = custom["a"] as? [AnyHashable: Any],
       additional["lodySealed"] != nil {
      return additional
    }
    return nil
  }

  /// Extracts only an explicit `workspaceId` field from OneSignal `custom.a` or direct APNs `userInfo`.
  /// Never falls back to route slugs (e.g. `/<slug>/sessions/<id>`), which cannot be reliably matched
  /// against encrypted workspace IDs in the Notification Service Extension.
  static func explicitWorkspaceId(from userInfo: [AnyHashable: Any]) -> String? {
    let custom = userInfo["custom"] as? [AnyHashable: Any]
    let data = custom?["a"] as? [AnyHashable: Any] ?? userInfo
    if let direct = data["workspaceId"] as? String {
      let trimmed = direct.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty { return trimmed }
    }
    return nil
  }

  /// Extracts a workspace identifier (or route workspace slug) from OneSignal `custom.a` or direct APNs `userInfo`.
  static func workspaceId(from userInfo: [AnyHashable: Any]) -> String? {
    if let explicit = explicitWorkspaceId(from: userInfo) {
      return explicit
    }
    let custom = userInfo["custom"] as? [AnyHashable: Any]
    let data = custom?["a"] as? [AnyHashable: Any] ?? userInfo
    if let route = data["route"] as? String {
      return workspaceId(fromRoute: route)
    }
    return nil
  }

  static func workspaceId(fromRoute route: String) -> String? {
    guard route.hasPrefix("/"), route.utf8.count <= 2048 else { return nil }
    let withoutFragment = route.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
    let parts = withoutFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
    let path = String(parts[0])
    let segments = path.split(separator: "/", omittingEmptySubsequences: true)
    if segments.count == 3, segments[1] == "sessions" {
      return String(segments[0])
    }
    if segments.count == 4, segments[0] == "w", segments[2] == "s" {
      return String(segments[1])
    }
    if segments.count == 2, segments[0] == "session", parts.count == 2,
       let items = URLComponents(string: "lody://session?\(parts[1])")?.queryItems,
       let ws = items.first(where: { $0.name == "workspace" })?.value,
       !ws.isEmpty {
      return ws
    }
    return nil
  }

  /// Extracts a workspace segment from a `route` or `url` field in OneSignal `custom.a` or direct APNs `userInfo`.
  static func routeWorkspaceSegment(from userInfo: [AnyHashable: Any]) -> String? {
    let custom = userInfo["custom"] as? [AnyHashable: Any]
    let data = custom?["a"] as? [AnyHashable: Any] ?? userInfo
    if let route = data["route"] as? String, let seg = workspaceId(fromRoute: route) {
      return seg
    }
    if let urlString = data["url"] as? String ?? userInfo["url"] as? String,
       let url = URL(string: urlString) {
      let pathWithQuery = url.query.map { "\(url.path)?\($0)" } ?? url.path
      if let seg = workspaceId(fromRoute: pathWithQuery) {
        return seg
      }
    }
    return nil
  }

  /// True when the extension must replace title/subtitle/body with generic text if sealed decryption fails
  /// or `lodySealed` is missing:
  /// - Any `lodySealed` payload fails closed.
  /// - An explicit `workspaceId` fails closed iff it is a known encrypted workspace ID.
  /// - Otherwise a parsed route workspace segment fails closed iff it matches a known encrypted
  ///   workspace ID or a hashed encrypted workspace slug (preserving plaintext `/<slug>/sessions/<id>` pushes).
  /// - An unsealed push with neither `workspaceId` nor a recognizable route workspace segment fails closed.
  static func requiresFailClosedFallback(
    userInfo: [AnyHashable: Any],
    isEncryptedWorkspace: (String) -> Bool = SealedNotificationWorkspaces.isEncrypted,
    isEncryptedSlugHash: (String) -> Bool = SealedNotificationWorkspaces.isEncryptedSlugHash
  ) -> Bool {
    if payload(from: userInfo) != nil { return true }
    if let id = explicitWorkspaceId(from: userInfo) {
      return isEncryptedWorkspace(id)
    }
    if let seg = routeWorkspaceSegment(from: userInfo) {
      if isEncryptedWorkspace(seg) { return true }
      if let hash = SealedNotificationWorkspaces.slugHash(seg), isEncryptedSlugHash(hash) {
        return true
      }
      return false
    }
    return true
  }

  /// The decrypted text, or nil to keep the relay's generic fallback unchanged.
  static func resolve(
    userInfo: [AnyHashable: Any],
    showContent: Bool = SealedNotificationPreference.showContent,
    candidatesForEpoch: (UInt32) -> [(genesisHex: String, key: Data)] = SealedNotificationKeys.candidates
  ) -> SealedNotification.Content? {
    guard showContent, let payload = payload(from: userInfo),
      let sealed = payload["lodySealed"] as? String,
      let recipient = payload["recipientUserId"] as? String, let eventId = payload["eventId"] as? String,
      let frame = base64URLDecode(sealed), let epoch = SealedNotification.epoch(of: frame)
    else { return nil }
    for candidate in candidatesForEpoch(epoch) {
      if let content = SealedNotification.open(
        key: candidate.key, genesisHex: candidate.genesisHex, frame: frame, recipientUserId: recipient, eventId: eventId)
      { return content }
    }
    return nil
  }

  static func base64URLDecode(_ text: String) -> Data? {
    var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while s.count % 4 != 0 { s += "=" }
    return Data(base64Encoded: s)
  }
}
