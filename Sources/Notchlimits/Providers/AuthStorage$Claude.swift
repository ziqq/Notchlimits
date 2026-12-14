import Foundation
import Darwin
import CryptoKit
import Security

/// Доступ к записям Claude Code в Keychain.
///
/// Перечисление профилей запрашивает только атрибуты — это не трогает ACL и не
/// вызывает диалог. Диалог macOS показывает один раз при первом чтении самого
/// секрета; в нём нужно нажать «Разрешать всегда».
enum AuthStorage$Claude {

    static let baseService = "Claude Code-credentials"
    enum Backend { case keychain, file }

    struct Credentials {
        var backend: Backend = .keychain
        /// File records retain their physical owner; Keychain records belong to the service.
        var directory: DirectoryIdentity? = nil
        let accessToken: String
        let expiresAt: Date?
        /// План подписки из записи Keychain («pro», «max»…). Почты Anthropic
        /// нигде не отдаёт, поэтому в подзаголовок кладём хотя бы план.
        let plan: String?
        /// Токен обновления и его срок — ими продлевается доступ, когда
        /// accessToken протух, а перезапускать CLI некому.
        let refreshToken: String?
        let refreshTokenExpiresAt: Date?
        /// Права из записи: их же отправляем при обновлении, чтобы не сузить
        /// набор молча.
        let scopes: [String]

        var isRefreshable: Bool {
            guard let refreshToken, !refreshToken.isEmpty else { return false }
            guard let refreshTokenExpiresAt else { return true }
            return refreshTokenExpiresAt.timeIntervalSinceNow > 60
        }

        func hasSameTokens(as other: Credentials) -> Bool {
            backend == other.backend && directory == other.directory
                && accessToken == other.accessToken && refreshToken == other.refreshToken
        }
    }

    enum SaveResult {
        case saved, changed, failed
    }

    /// The secureStorage.mutate protocol was verified in Claude Code 2.1.278.
    /// Leave credential writes to older or unidentified CLI versions.
    static var supportsStorageLock: Bool {
        BinaryLocator.claudeVersion(fallback: "0").compare("2.1.278", options: .numeric) != .orderedAscending
    }

    /// Имена всех generic password с нашим префиксом.
    static func services() -> [String] { items().map(\.service) }

    /// Check existence without reading the secret or requesting authorization.
    static func contains(service: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
            || credentialFile(service: service).map { FileManager.default.fileExists(atPath: $0.path) } == true
    }

    /// Keep the fallback file and Classic Keychain generation from before a
    /// secret read. A replacement may leave the item date unchanged.
    private static func captureCredentialRevision(for service: String, directory: DirectoryIdentity? = nil) -> () -> Bool? {
        let keychainIsCurrent = AuthStorage$Codex.captureClassicKeychainRevision()
        let file = {
            directory.map { URL(fileURLWithPath: $0.path).appendingPathComponent(".credentials.json") }
                ?? credentialFile(service: service)
        }
        let revision = file().flatMap(fallbackIdentity)
        let fileIsCurrent = { file().flatMap(fallbackIdentity) == revision }
        return {
            if let keychainIsCurrent { return keychainIsCurrent(fileIsCurrent) }
            return fileIsCurrent() ? nil : false
        }
    }

    /// The unchanged-selection path needs no additional secret read.
    static func captureSelectionRevision(for service: String) -> () -> Bool {
        let revision = captureCredentialRevision(for: service)
        return { revision() == true }
    }

    static func validateSelectionLogin(service: String, ownsProfile: () -> Bool) -> Bool {
        let revision = captureCredentialRevision(for: service)
        guard !hasNoLogin(service: service, interactive: false, verifyingOwner: true), ownsProfile() else { return false }
        if let verified = revision() { return verified }
        return !hasNoLogin(service: service, interactive: false, verifyingOwner: true) && ownsProfile() && revision() != false
    }

    private static let removedPrimaryFallbackKey = "claudeRemovedPrimaryFallback"
    private static let pendingPrimaryFallbackKey = "claudePendingPrimaryFallbackRemoval"
    private static let primaryFallbackRemovalLock = NSLock()

    private struct SharedPrimaryRemoval: Codable {
        let fallback: [String: String]
        let login: DesktopLoginProof?
    }

    private static func pendingSharedPrimaryRemoval(_ defaults: UserDefaults) -> SharedPrimaryRemoval? {
        if let record = defaults.data(forKey: pendingPrimaryFallbackKey) {
            return try? PropertyListDecoder().decode(SharedPrimaryRemoval.self, from: record)
        }
        return (defaults.dictionary(forKey: pendingPrimaryFallbackKey) as? [String: String]).map {
            SharedPrimaryRemoval(fallback: $0, login: nil)
        }
    }

    /// Persist the retained owner's file before deleting the primary item.
    static func withSharedPrimaryRemoval(_ delete: () throws -> Void) throws {
        primaryFallbackRemovalLock.lock()
        defer { primaryFallbackRemovalLock.unlock() }
        let directory = ProfileDirectories.home.appendingPathComponent(".claude")
        let file = directory.appendingPathComponent(".credentials.json")
        let defaults = UserDefaults.standard
        let identity = fallbackIdentity(file)
        guard identity != nil || DirectoryIdentity.missingPath(file) != nil else { throw UnavailableCredentials() }
        let retained = identity ?? [:]
        let previous = defaults.object(forKey: pendingPrimaryFallbackKey)
        // An interrupted attempt still owns the same retained fallback across a retry.
        if pendingSharedPrimaryRemoval(defaults)?.fallback != retained {
            let checkpoint = SharedPrimaryRemoval(fallback: retained,
                                                 login: desktopLoginProof(service: baseService, directory: directory, keychainOnly: true))
            defaults.set(try PropertyListEncoder().encode(checkpoint), forKey: pendingPrimaryFallbackKey)
        }
        do {
            guard defaults.synchronize() else { throw UnavailableCredentials() }
            try delete()
        } catch {
            defaults.set(previous, forKey: pendingPrimaryFallbackKey)
            _ = defaults.synchronize()
            throw error
        }
        try finishSharedPrimaryRemoval(retained)
    }

    static func recoverSharedPrimaryRemoval() {
        guard primaryFallbackRemovalLock.try() else { return }
        defer { primaryFallbackRemovalLock.unlock() }
        let defaults = UserDefaults.standard
        guard let pending = pendingSharedPrimaryRemoval(defaults),
              let items = keychainItems() else { return }
        let directory = ProfileDirectories.home.appendingPathComponent(".claude")
        guard let current = desktopLoginProof(service: baseService, directory: directory, keychainOnly: true),
              current.hasCredential == items.contains(where: { $0[kSecAttrService as String] as? String == baseService })
        else { return }
        guard current.hasCredential else {
            try? finishSharedPrimaryRemoval(pending.fallback)
            return
        }
        guard let previous = pending.login, previous.hasCredential else { return }
        let isOriginal: Bool
        if let opaque = previous.opaqueKeychain {
            // An unrelated database write can invalidate an opaque proof.
            guard removalKeychainProof(service: baseService) == opaque else { return }
            isOriginal = true
        } else {
            guard current.opaqueKeychain == nil else { return }
            isOriginal = (current.login == previous.login && current.stub == previous.stub)
                || current.matchesRefreshGrant(previous)
        }
        if isOriginal {
            defaults.removeObject(forKey: pendingPrimaryFallbackKey)
            _ = defaults.synchronize()
        } else {
            try? finishSharedPrimaryRemoval(pending.fallback)
        }
    }

    private static func finishSharedPrimaryRemoval(_ retained: [String: String]) throws {
        let defaults = UserDefaults.standard
        defaults.set(retained.isEmpty ? nil : retained, forKey: removedPrimaryFallbackKey)
        guard defaults.synchronize() else { throw UnavailableCredentials() }
        defaults.removeObject(forKey: pendingPrimaryFallbackKey)
        _ = defaults.synchronize()
    }

    private static func fallbackIdentity(_ file: URL) -> [String: String]? {
        let path = file.resolvingSymlinksInPath().path
        var info = stat()
        guard path.withCString({ Darwin.lstat($0, &info) }) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return ["path": path,
                "device": String(info.st_dev), "inode": String(info.st_ino),
                "size": String(info.st_size),
                "birth": "\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)",
                "modified": "\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)",
                "changed": "\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"]
    }

    static func captureRemovalFallback(in directory: URL) -> (URL) -> Bool {
        let file = directory.appendingPathComponent(".credentials.json")
        if var expected = fallbackIdentity(file) {
            // Staging may rename the containing directory while keeping the file.
            expected["path"] = nil
            return { directory in
                var current = fallbackIdentity(directory.appendingPathComponent(".credentials.json"))
                current?["path"] = nil
                return current == expected
            }
        }
        let missing = DirectoryIdentity.missingPath(file) != nil
        return { directory in
            missing && DirectoryIdentity.missingPath(directory.appendingPathComponent(".credentials.json")) != nil
        }
    }

    /// Записи с датой последнего изменения. Только атрибуты — секрет не
    /// читается, диалога пароля не будет.
    static func items() -> [(service: String, modified: Date?)] {
        discoveredItems().items
    }

    static func discoveredItems() -> (items: [(service: String, modified: Date?)], keychainAvailable: Bool,
                                      profilesAvailable: Bool, unavailableFallbacks: Set<String>) {
        var found: [String: Date?] = [:]
        let keychain = keychainItems()
        for item in keychain ?? [] {
            guard let service = item[kSecAttrService as String] as? String,
                  service == baseService || service.hasPrefix(baseService + "-") else { continue }
            found[service] = item[kSecAttrModificationDate as String] as? Date
        }
        // Native macOS login falls back to this file when Keychain rejects a write.
        // Discovery inspects metadata only, just like Keychain enumeration.
        let profiles = ProfileDirectories.claudeProfileInventory()
        let directories = [ProfileDirectories.home.appendingPathComponent(".claude")]
            + (profiles ?? []).filter { !ProfileDirectories.isClaudeBase($0) }
        var unavailableFallbacks: Set<String> = []
        for directory in directories {
            let file = directory.appendingPathComponent(".credentials.json")
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) else {
                if DirectoryIdentity.missingPath(file) == nil { unavailableFallbacks.insert(directory.path) }
                continue
            }
            let service: String
            if directory == directories[0] {
                // Suppress only the unchanged fallback retained by explicit
                // primary removal. A new native file login is a primary owner.
                let defaults = UserDefaults.standard
                let retired = defaults.dictionary(forKey: removedPrimaryFallbackKey) as? [String: String]
                let pending = pendingSharedPrimaryRemoval(defaults)?.fallback
                if !found.keys.contains(baseService), let current = fallbackIdentity(file),
                   retired == current || pending == current {
                    guard let shared = found.keys.first(where: {
                        configDirectory(for: $0).map(ProfileDirectories.isClaudeBase) == true
                    }) else { continue }
                    service = shared
                } else {
                    service = baseService
                }
            } else {
                service = found.keys.first(where: { configDirectory(for: $0) == directory })
                    ?? baseService + "-" + String(sha256Hex(directory.path).prefix(8))
            }
            if found[service] == nil { found[service] = attributes[.modificationDate] as? Date }
        }
        let items = found
            .map { (service: $0.key, modified: $0.value) }
            .sorted { lhs, rhs in
                if lhs.service == baseService { return true }
                if rhs.service == baseService { return false }
                return lhs.service < rhs.service
            }
        return (items, keychain != nil, profiles != nil, unavailableFallbacks)
    }

    /// nil means ownership metadata is unavailable; destructive callers must defer.
    static func keychainServices(in directory: URL) -> [String]? {
        guard let items = keychainItems() else { return nil }
        let path = directory.resolvingSymlinksInPath().path
        return items.compactMap { item in
            guard let service = item[kSecAttrService as String] as? String,
                  service == baseService || service.hasPrefix(baseService + "-") else { return nil }
            let owner = service == baseService ? ProfileDirectories.home.appendingPathComponent(".claude")
                : configDirectory(for: service)
            return owner?.resolvingSymlinksInPath().path == path ? service : nil
        }
    }

    private static func keychainItems() -> [[String: Any]]? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { return nil }
        return result as? [[String: Any]]
    }

    /// A verified preferred Keychain entry owns the primary namespace even if
    /// its unused fallback directory changes. Metadata failures prove neither owner.
    static func primaryOwner() -> ClaudePrimaryOwner {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: baseService,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        if status == errSecSuccess { return .keychain }
        guard status == errSecItemNotFound else { return .unavailable }
        let directory = ProfileDirectories.home.appendingPathComponent(".claude")
        guard let owner = DirectoryIdentity.capture(directory),
              FileManager.default.fileExists(atPath: directory.appendingPathComponent(".credentials.json").path),
              owner.matches(directory) else { return .unavailable }
        return .file(owner)
    }

    static func matchesPrimaryOwner(_ account: DiscoveredAccount) -> Bool {
        let current = primaryOwner()
        guard current != .unavailable else { return false }
        if let expected = account.claudePrimaryOwner { return expected == current }
        // Direct callers capture the file directory in the model but do not
        // perform Keychain discovery. Revalidate the effective backend here.
        if case .file(let owner) = current { return account.claudeConfigOwner == owner }
        return current == .keychain
    }

    /// Запись есть, но входа в ней нет. Голый `claude` пишет в базовую запись
    /// служебное (`trustedDeviceToken`) даже без логина — это не аккаунт.
    static func hasNoLogin(service: String, interactive: Bool = true, verifyingOwner: Bool = false) -> Bool {
        guard let json = readItem(service: service, interactive: interactive, verifyingOwner: verifyingOwner).json else { return false }
        return isNoLogin(json)
    }

    /// Запись, обнулённая самим CLI после `invalid_grant` (пустые токены),
    /// — это аккаунт, которому нужен вход, а не служебная запись.
    static func isNoLogin(_ json: [String: Any]) -> Bool {
        json["claudeAiOauth"] == nil
    }

    // MARK: - Записи без входа

    private static let stubsKey = "claudeKeychainStubs"

    /// Запомнить запись без входа вместе с датой изменения: пока запись та же,
    /// колонкой её не показываем. Войдут в неё — дата сменится, и она снова
    /// станет аккаунтом.
    static func markNoLogin(service: String) {
        guard let modified = items().first(where: { $0.service == service })?.modified else { return }
        var stubs = UserDefaults.standard.dictionary(forKey: stubsKey) as? [String: Double] ?? [:]
        stubs[service] = modified.timeIntervalSince1970
        UserDefaults.standard.set(stubs, forKey: stubsKey)
    }

    static func isKnownNoLogin(service: String, modified: Date?) -> Bool {
        guard let modified,
              let stubs = UserDefaults.standard.dictionary(forKey: stubsKey) as? [String: Double],
              let seen = stubs[service] else { return false }
        // A late stub result or a same-timestamp native write can leave a marker
        // on a newer login. Confirm it without a dialog before hiding the owner;
        // denied or malformed preferred Keychain entries must remain visible.
        return seen == modified.timeIntervalSince1970
            && hasNoLogin(service: service, interactive: false, verifyingOwner: true)
    }

    /// Чтение секрета. Блокирующий вызов — только вне главного потока.
    static func credentials(service: String, interactive: Bool = true, verifyingOwner: Bool = false,
                            directory: DirectoryIdentity? = nil) -> Credentials? {
        let item = readItem(service: service, interactive: interactive, verifyingOwner: verifyingOwner, directory: directory)
        guard let json = item.json, var credentials = parse(json) else { return nil }
        credentials.backend = item.backend
        credentials.directory = item.directory
        return credentials
    }

    /// Recheck the exact usage login at publication without adopting a fallback
    /// when the preferred Keychain owner cannot be verified.
    static func isCurrent(_ expected: Credentials, service: String, directory: DirectoryIdentity? = nil) throws -> Bool {
        let stillCurrent = captureCredentialRevision(for: service, directory: directory)
        let item = readItem(service: service, interactive: false, verifyingOwner: true, directory: directory)
        guard let json = item.json else {
            if item.status == errSecItemNotFound { return false }
            throw UnavailableCredentials()
        }
        guard var current = parse(json) else { return false }
        current.backend = item.backend
        current.directory = item.directory
        guard current.hasSameTokens(as: expected) else { return false }
        if let verified = stillCurrent() { return verified }
        // A custom Keychain may allow reading the item without exposing its
        // database file. Confirm the fresh secret again in that environment.
        return credentials(service: service, interactive: false, verifyingOwner: true, directory: directory)
            .map { $0.hasSameTokens(as: expected) } == true && stillCurrent() != false
    }

    struct DesktopLoginProof: Codable, Equatable {
        let directory: String?
        let login: Data?
        /// Exact readable record without a usable OAuth token.
        let stub: Data?
        var opaqueKeychain: RemovalKeychainProof?
        var refreshGrant: Data?
        var clearedFileLogin: Bool?

        var hasCredential: Bool { login != nil || stub != nil || opaqueKeychain != nil }

        func matchesRefreshGrant(_ other: Self) -> Bool {
            guard let refreshGrant else { return false }
            return other.refreshGrant == refreshGrant
        }

        // Earlier receipts still prove an exact login without a grant digest.
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.directory == rhs.directory && lhs.login == rhs.login && lhs.stub == rhs.stub
                && lhs.opaqueKeychain == rhs.opaqueKeychain
        }
    }

    struct RemovalKeychainProof: Codable, Equatable {
        let reference: Data
        let modified: Date
        let database: [String]
    }

    /// The classic item reference identifies the namespace even when its ACL
    /// hides the secret. Bind it to the owning database to reject same-second writes.
    static func removalKeychainProof(service: String) -> RemovalKeychainProof? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
            kSecReturnPersistentRef as String: true
        ]
        func observe() -> RemovalKeychainProof? {
            var result: CFTypeRef?
            let status = access(interactive: false) { SecItemCopyMatching(query as CFDictionary, &result) }
            guard status == errSecSuccess, let attributes = result as? [String: Any],
                  let reference = attributes[kSecValuePersistentRef as String] as? Data,
                  let modified = attributes[kSecAttrModificationDate as String] as? Date,
                  let database = try? AuthStorage$Codex.classicKeychainDatabaseFingerprint(reference: reference)
            else { return nil }
            return RemovalKeychainProof(reference: reference, modified: modified, database: database)
        }
        guard let proof = observe(), observe() == proof else { return nil }
        return proof
    }

    static func removalKeychainIsAbsent(service: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true
        ]
        return access(interactive: false) { SecItemCopyMatching(query as CFDictionary, nil) } == errSecItemNotFound
    }

    static func desktopDirectoryProof(_ owner: DirectoryIdentity) -> String? {
        let directory = URL(fileURLWithPath: owner.path)
        var info = stat()
        guard owner.path.withCString({ Darwin.lstat($0, &info) }) == 0, owner.matches(directory) else { return nil }
        return "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
    }

    /// A missing proof means the owner or login could not be verified.
    static func desktopLoginProof(service: String, directory: URL, keychainOnly: Bool) -> DesktopLoginProof? {
        let owner = DirectoryIdentity.capture(directory)
        let directoryProof: String?
        if let owner {
            guard let proof = desktopDirectoryProof(owner) else { return nil }
            directoryProof = proof
        } else {
            guard DirectoryIdentity.missingPath(directory) != nil else { return nil }
            directoryProof = nil
        }
        func observe() -> DesktopLoginProof? {
            var item = readItem(service: service, interactive: false, backend: .keychain)
            if !keychainOnly, item.status == errSecItemNotFound {
                if let owner {
                    item = readFile(service: service, directory: owner)
                    if item.status == errSecItemNotFound,
                       DirectoryIdentity.missingPath(directory.appendingPathComponent(".credentials.json")) == nil { return nil }
                }
            }
            if item.status == errSecItemNotFound {
                return DesktopLoginProof(directory: directoryProof, login: nil, stub: nil)
            }
            guard let json = item.json else {
                guard item.backend == .keychain, let opaque = removalKeychainProof(service: service) else { return nil }
                return DesktopLoginProof(directory: directoryProof, login: nil, stub: nil, opaqueKeychain: opaque)
            }
            let backend = item.backend == .keychain ? "keychain" : "file"
            guard let login = parse(json) else {
                // Native invalid_grant clears the tokens but leaves the login
                // visible. Prove the exact record for removal and recovery.
                let stub = isNoLogin(json)
                let oauth = json["claudeAiOauth"] as? [String: Any]
                guard stub || oauth?["accessToken"] as? String == "",
                      let data = try? JSONSerialization.data(withJSONObject: json, options: .sortedKeys) else { return nil }
                return DesktopLoginProof(directory: directoryProof, login: nil,
                                         stub: Data(SHA256.hash(data: Data(backend.utf8) + data)),
                                         clearedFileLogin: !stub && item.backend == .file ? true : nil)
            }
            guard let tokens = try? JSONEncoder().encode([backend, login.accessToken, login.refreshToken]) else { return nil }
            let grant = login.refreshToken.flatMap { try? JSONEncoder().encode([backend, $0]) }
            return DesktopLoginProof(directory: directoryProof, login: Data(SHA256.hash(data: tokens)), stub: nil,
                                     refreshGrant: grant.map { Data(SHA256.hash(data: $0)) })
        }
        let stillCurrent = captureCredentialRevision(for: service, directory: owner)
        guard let first = observe(), observe() == first, stillCurrent() != false,
              owner.map({ $0.matches(directory) }) ?? (DirectoryIdentity.missingPath(directory) != nil) else { return nil }
        return first
    }

    /// Capture the existing no-login check together with its publication proof.
    static func unresolvedUsage(service: String) -> (credentials: Credentials?, noLogin: Bool,
                                                     isCurrent: () throws -> Bool) {
        let observed = readItem(service: service, interactive: false, verifyingOwner: true)
        var credentials = observed.json.flatMap(parse)
        credentials?.backend = observed.backend
        credentials?.directory = observed.directory
        return (credentials, observed.json.map(isNoLogin) ?? false, {
            let stillCurrent = captureCredentialRevision(for: service)
            let current = readItem(service: service, interactive: false, verifyingOwner: true)
            if observed.json == nil, observed.status != errSecItemNotFound,
               current.json == nil, current.status == observed.status,
               current.backend == observed.backend, current.directory == observed.directory {
                // An unchanged unresolved owner keeps its existing status and polling interval.
                guard stillCurrent() != false else { throw UnavailableCredentials() }
                return true
            }
            guard current.json != nil || current.status == errSecItemNotFound else {
                throw UnavailableCredentials()
            }
            guard observed.json != nil || observed.status == errSecItemNotFound, stillCurrent() != false else {
                return false
            }
            guard let old = observed.json, let new = current.json else {
                return observed.json == nil && current.json == nil
            }
            let oldOAuth = old["claudeAiOauth"] as? NSObject
            let newOAuth = new["claudeAiOauth"] as? NSObject
            return observed.backend == current.backend && observed.directory == current.directory
                && (oldOAuth == nil ? newOAuth == nil : oldOAuth?.isEqual(newOAuth) == true)
        })
    }

    private struct UnavailableCredentials: LocalizedError {
        var errorDescription: String? { L.t("error.keychainWrite") }
    }

    /// Код ответа Keychain на чтение секрета — для диагностики (NOTCHLIMITS_PROBE).
    static func readStatus(service: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        return access { SecItemCopyMatching(query as CFDictionary, &result) }
    }

    private static func readItem(service: String, interactive: Bool,
                                 backend: Backend? = nil,
                                 verifyingOwner: Bool = false,
                                 directory: DirectoryIdentity? = nil) -> (json: [String: Any]?, status: OSStatus, backend: Backend, directory: DirectoryIdentity?) {
        if backend == .file { return readFile(service: service, directory: directory) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        let status = access(interactive: interactive) { SecItemCopyMatching(query as CFDictionary, &result) }
        let json = (result as? Data).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        // Usage may follow the native fallback on read errors. Refresh must
        // establish that the preferred owner is absent before spending a file grant.
        if backend == nil, status != errSecSuccess || json == nil,
           !verifyingOwner || status == errSecItemNotFound {
            let file = readFile(service: service, directory: directory)
            if file.json != nil { return file }
        }
        return (status == errSecSuccess ? json : nil, status, .keychain, nil)
    }

    static func credentialFile(service: String) -> URL? {
        storageDirectory(service: service)?.appendingPathComponent(".credentials.json")
    }

    private static func readFile(service: String, directory: DirectoryIdentity? = nil) -> (json: [String: Any]?, status: OSStatus, backend: Backend, directory: DirectoryIdentity?) {
        guard let owner = directory ?? storageDirectory(service: service).flatMap(DirectoryIdentity.capture) else {
            return (nil, errSecItemNotFound, .file, nil)
        }
        let root = URL(fileURLWithPath: owner.path, isDirectory: true)
        guard owner.matches(root) else { return (nil, errSecAuthFailed, .file, owner) }
        let file = root.appendingPathComponent(".credentials.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            return (nil, errSecItemNotFound, .file, owner)
        }
        guard let data = try? Data(contentsOf: file),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              owner.matches(root) else {
            return (nil, errSecAuthFailed, .file, owner)
        }
        return (json, errSecSuccess, .file, owner)
    }

    private static let interactionLock = NSRecursiveLock()
    private static var interactionSuppressed = false

    /// Cache verification runs on the UI thread and must not wait for a Keychain prompt.
    static func withAvailableKeychainLock<T>(_ operation: () throws -> T?) rethrows -> T? {
        guard interactionLock.try() else { return nil }
        defer { interactionLock.unlock() }
        return try operation()
    }

    /// Claude uses classic login Keychain items. LAContext's interaction flag
    /// does not govern their legacy ACL dialogs. Serialize the process-wide
    /// legacy interaction setting with all secret reads and restore it afterward.
    static func access(interactive: Bool = true, _ operation: () -> OSStatus) -> OSStatus {
        access(interactive: interactive, unavailable: { errSecInteractionNotAllowed }, operation)
    }

    /// Admission can read other items while a mutation owns the interaction gate.
    static func access<T>(interactive: Bool, unavailable: () throws -> T,
                          _ operation: () throws -> T) rethrows -> T {
        // Recovery and ownership checks on the UI thread can retry later.
        if !interactive && Thread.isMainThread {
            guard interactionLock.try() else { return try unavailable() }
        } else {
            interactionLock.lock()
        }
        defer { interactionLock.unlock() }
        guard !interactive, !interactionSuppressed else { return try operation() }
        var allowed: DarwinBoolean = false
        guard SecKeychainGetUserInteractionAllowed(&allowed) == errSecSuccess,
              SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else {
            return try unavailable()
        }
        interactionSuppressed = true
        defer {
            interactionSuppressed = false
            _ = SecKeychainSetUserInteractionAllowed(allowed.boolValue)
        }
        return try operation()
    }

    /// Разбор записи. Вынесен отдельно — так его покрывает самопроверка,
    /// не трогая Keychain.
    static func parse(_ json: [String: Any]) -> Credentials? {
        guard let oauth = json["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty
        else { return nil }

        let plan = (oauth["subscriptionType"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let refresh = (oauth["refreshToken"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Credentials(accessToken: token,
                           expiresAt: millis(oauth["expiresAt"]),
                           plan: plan,
                           refreshToken: refresh,
                           refreshTokenExpiresAt: millis(oauth["refreshTokenExpiresAt"]),
                           scopes: (oauth["scopes"] as? [String]) ?? [])
    }

    /// Сроки в записи хранятся в миллисекундах.
    private static func millis(_ value: Any?) -> Date? {
        guard let millis = (value as? NSNumber)?.doubleValue, millis > 0 else { return nil }
        return Date(timeIntervalSince1970: millis / 1000)
    }

    /// Записать обновлённые токены обратно в запись CLI.
    ///
    /// Hold the CLI's shared storage lock from read to write and merge into the
    /// current JSON. Discard a stale response if the login changed, preserving
    /// unknown fields. This blocking operation must run off the main thread.
    @discardableResult
    static func save(service: String, tokens: OAuth$Claude.Tokens,
                     expected: Credentials, renewalLock: RefreshLock$Claude? = nil) -> SaveResult {
        var expected = expected
        if expected.backend == .file, let restored = renewalLock?.fileDirectory {
            expected.directory = restored
        }
        guard let storageLock = storageLock(service: service, createParent: renewalLock == nil,
                                          directory: expected.directory) else { return .failed }
        defer { storageLock.release() }
        let item = readItem(service: service, interactive: renewalLock == nil, backend: expected.backend,
                            directory: expected.directory)
        guard var json = item.json else { return item.status == errSecItemNotFound ? .changed : .failed }
        guard var current = parse(json) else { return .changed }
        current.backend = item.backend
        current.directory = item.directory
        guard current.hasSameTokens(as: expected),
              var oauth = json["claudeAiOauth"] as? [String: Any] else { return .changed }

        oauth["accessToken"] = tokens.accessToken
        oauth["expiresAt"] = tokens.expiresAt.timeIntervalSince1970 * 1000
        // Ротация необязательна: если сервер не прислал новый токен обновления,
        // прежний остаётся действующим и трогать его нельзя.
        if let refreshToken = tokens.refreshToken { oauth["refreshToken"] = refreshToken }
        if let refreshExpiry = tokens.refreshTokenExpiresAt {
            oauth["refreshTokenExpiresAt"] = refreshExpiry.timeIntervalSince1970 * 1000
        }
        if let scopes = tokens.scopes, !scopes.isEmpty { oauth["scopes"] = scopes }

        json["claudeAiOauth"] = oauth
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return .failed }

        return write(data, service: service, backend: item.backend, storageLock: storageLock,
                     renewalLock: renewalLock, directory: item.directory) ? .saved : .failed
    }

    /// Можно ли писать в запись: перезаписываем её же содержимым. Проверяем
    /// ДО продления — сервер отзывает прежний refresh-токен, и если новый
    /// потом не записать, в Keychain останется мёртвый, а CLI, наткнувшись
    /// на него, обнулит вход. Блокирующий вызов — только вне главного потока.
    static func canWrite(service: String, renewalLock: RefreshLock$Claude? = nil,
                         expected: Credentials? = nil) -> Bool {
        guard let storageLock = storageLock(service: service, createParent: renewalLock == nil,
                                          directory: expected?.directory) else { return false }
        defer { storageLock.release() }
        let item = readItem(service: service, interactive: renewalLock == nil, verifyingOwner: true,
                            directory: expected?.directory)
        guard let json = item.json,
              let data = try? JSONSerialization.data(withJSONObject: json) else { return false }
        if let expected {
            guard var current = parse(json) else { return false }
            current.backend = item.backend
            current.directory = item.directory
            guard current.hasSameTokens(as: expected) else { return false }
        }
        return write(data, service: service, backend: item.backend, storageLock: storageLock,
                     renewalLock: renewalLock, directory: item.directory)
    }

    private static func write(_ data: Data, service: String, backend: Backend,
                              storageLock: StorageLock$Claude, renewalLock: RefreshLock$Claude?,
                              directory: DirectoryIdentity?) -> Bool {
        if backend == .file {
            guard storageLock.isHeld, renewalLock?.isHeld != false,
                  let directory,
                  directory.matches(URL(fileURLWithPath: directory.path, isDirectory: true)) else { return false }
            let file = URL(fileURLWithPath: directory.path, isDirectory: true).appendingPathComponent(".credentials.json")
            let retired = UserDefaults.standard.dictionary(forKey: removedPrimaryFallbackKey) as? [String: String]
            let advancesRetirement = renewalLock?.isHeld == true
                && retired != nil && fallbackIdentity(file) == retired
            let previousData = advancesRetirement ? try? Data(contentsOf: file) : nil
            func advanceRetirement(unchanged: Bool) {
                guard advancesRetirement, storageLock.isHeld, renewalLock?.isHeld == true,
                      let retired, let current = fallbackIdentity(file),
                      UserDefaults.standard.dictionary(forKey: removedPrimaryFallbackKey) as? [String: String] == retired else { return }
                if unchanged {
                    guard current["device"] == retired["device"], current["inode"] == retired["inode"],
                          let previousData, (try? Data(contentsOf: file)) == previousData else { return }
                }
                // Our verified write is not a native re-login. A failed write
                // may change only permissions; keep that exact old file retired too.
                UserDefaults.standard.set(current, forKey: removedPrimaryFallbackKey)
            }
            do {
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                let prepared = file.deletingLastPathComponent()
                    .appendingPathComponent(".credentials-" + UUID().uuidString + ".json")
                guard FileManager.default.createFile(atPath: prepared.path, contents: nil,
                                                     attributes: [.posixPermissions: 0o600]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                defer { try? FileManager.default.removeItem(at: prepared) }
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: prepared.path)
                try data.write(to: prepared)
                // A suspended process can lose native leases during file I/O.
                // Publish only after preparation and a final owner/lease check.
                guard directory.matches(file.deletingLastPathComponent()),
                      storageLock.isHeld, renewalLock?.isHeld != false else {
                    throw StorageLock$Claude.Failure.lost
                }
                guard rename(prepared.path, file.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                advanceRetirement(unchanged: false)
                return true
            } catch {
                advanceRetirement(unchanged: true)
                return false
            }
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        return access(interactive: false) {
            guard storageLock.isHeld, renewalLock?.isHeld != false else { return errSecInteractionNotAllowed }
            return SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        } == errSecSuccess
    }

    static func refreshLock(service: String, directory: DirectoryIdentity? = nil) -> RefreshLock$Claude? {
        guard supportsStorageLock,
              let root = directory.map({ URL(fileURLWithPath: $0.path, isDirectory: true) })
                ?? storageDirectory(service: service),
              directory?.matches(root) != false,
              let lease = try? RefreshLock$Claude(directory: root, createParent: directory == nil && service == baseService) else { return nil }
        guard directory?.matches(root) != false else { lease.release(); return nil }
        return lease
    }

    /// Called only after rollback restores this file with an exclusive rename.
    static func recordRestoredFileOwner(from source: URL, to destination: URL) {
        RefreshLock$Claude.recordRestoredFileOwner(from: source, to: destination)
    }

    static func withRemovalLock(service: String, configDir: URL?,
                                operation: (_ move: @escaping (URL, URL) throws -> Void) throws -> Void) throws {
        try withRemovalLock(service: service, configDir: configDir, validating: { move, _ in
            try operation(move)
        })
    }

    static func withRemovalLock(service: String, configDir: URL?,
                                validating operation: (_ move: @escaping (URL, URL) throws -> Void,
                                                       _ validate: @escaping () throws -> Void) throws -> Void) throws {
        guard let directory = configDir ?? storageDirectory(service: service) else { throw UnknownRemovalDirectory() }
        try withRemovalLock(directory: directory, createParent: service == baseService, validating: operation)
    }

    static func withRemovalLock(directory: URL, createParent: Bool = false,
                                operation: (_ move: @escaping (URL, URL) throws -> Void) throws -> Void) throws {
        try withRemovalLock(directory: directory, createParent: createParent, validating: { move, _ in
            try operation(move)
        })
    }

    static func withRemovalLock(directory: URL, createParent: Bool = false, exclusiveMove: Bool = false,
                                validating operation: (_ move: @escaping (URL, URL) throws -> Void,
                                                       _ validate: @escaping () throws -> Void) throws -> Void) throws {
        try RefreshLock$Claude.withRemovalLock(directory: directory, createParent: createParent) { lease in
            let storage = try StorageLock$Claude(directory: directory, createParent: false)
            defer { storage.release() }
            let validate = {
                guard lease.isHeld, storage.isHeld else { throw StorageLock$Claude.Failure.lost }
            }
            try validate()
            try operation({ from, to in
                try lease.moveDirectory(from: from, to: to, storage: storage, exclusive: exclusiveMove)
            }, validate)
        }
    }

    private struct UnknownRemovalDirectory: LocalizedError {
        var errorDescription: String? { L.t("error.cliProfile") }
    }

    private static func storageLock(service: String, createParent: Bool,
                                    directory: DirectoryIdentity? = nil) -> StorageLock$Claude? {
        guard supportsStorageLock,
              let root = directory.map({ URL(fileURLWithPath: $0.path, isDirectory: true) })
                ?? storageDirectory(service: service),
              directory?.matches(root) != false else { return nil }
        // Renewal already owns this directory. Do not recreate it after removal.
        guard let lease = try? StorageLock$Claude(directory: root,
                                                createParent: directory == nil && createParent && service == baseService) else { return nil }
        guard directory?.matches(root) != false else { lease.release(); return nil }
        return lease
    }

    private static func storageDirectory(service: String) -> URL? {
        service == baseService ? ProfileDirectories.home.appendingPathComponent(".claude")
                               : configDirectory(for: service)
    }

    /// Сырой blob записи Keychain — для копий keychain→keychain (свитчер
    /// аккаунтов), чтобы токены не попадали на диск.
    static func rawData(service: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        guard access({ SecItemCopyMatching(query as CFDictionary, &result) }) == errSecSuccess,
              let data = result as? Data else { return nil }
        return data
    }

    /// Записать сырой blob (создать запись или обновить существующую).
    @discardableResult
    static func writeRaw(service: String, data: Data) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        let updated = access { SecItemUpdate(base as CFDictionary,
                                             [kSecValueData as String: data] as CFDictionary) }
        if updated == errSecSuccess { return true }
        if updated == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            return access { SecItemAdd(add as CFDictionary, nil) } == errSecSuccess
        }
        return false
    }

    /// Папка профиля для записи с суффиксом-хэшем.
    /// claude хэширует путь CLAUDE_CONFIG_DIR, поэтому хэш не вычисляем «вперёд»,
    /// а сверяем известные папки профилей с суффиксом записи.
    static func profileName(for service: String) -> String {
        guard service != baseService else { return ProfileDirectories.primaryName }
        let suffix = String(service.dropFirst(baseService.count + 1))
        guard !suffix.isEmpty else { return ProfileDirectories.primaryName }
        if let directory = configDirectory(for: service) { return directory.lastPathComponent }
        return String(suffix.prefix(8))
    }

    /// Папка профиля, соответствующая записи (нужна для подписи и меню).
    static func configDirectory(for service: String) -> URL? {
        profileLocation(for: service)?.directory
    }

    /// Preserve the exact config string: the CLI hashes it before resolving paths.
    static func configPath(for service: String) -> String? {
        guard let path = profileLocation(for: service)?.path,
              service == profileService(forConfigPath: path) else { return nil }
        return path
    }

    static func profileService(forConfigPath path: String) -> String {
        baseService + "-" + sha256Hex(path).prefix(8)
    }

    /// Include native and legacy namespaces before an unfinished directory moves.
    static func profileServices(in directory: URL) -> [String] {
        Array(Set(pathVariants(directory).flatMap { path in
            let hash = sha256Hex(path)
            return [baseService + "-" + String(hash.prefix(8)), baseService + "-" + hash]
        }))
    }

    private static func profileLocation(for service: String) -> (directory: URL, path: String)? {
        guard service.hasPrefix(baseService + "-") else { return nil }
        let suffix = String(service.dropFirst(baseService.count + 1))
        guard !suffix.isEmpty else { return nil }
        for directory in ProfileDirectories.claudeProfiles() {
            for variant in pathVariants(directory) {
                let hex = sha256Hex(variant)
                if hex.hasPrefix(suffix) || suffix.hasPrefix(hex) {
                    return (directory, variant.precomposedStringWithCanonicalMapping)
                }
            }
        }
        return nil
    }

    private static func pathVariants(_ url: URL) -> [String] {
        let paths = [url.path, url.standardizedFileURL.path, url.resolvingSymlinksInPath().path]
        return Array(Set(paths.flatMap { [$0, $0 + "/"] }))
    }

    private static func sha256Hex(_ string: String) -> String {
        SHA256.hash(data: Data(string.precomposedStringWithCanonicalMapping.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Где живут дополнительные профили CLI.
enum ProfileDirectories {
    /// Как подписан основной профиль у обоих провайдеров: заголовки колонок
    /// не должны расходиться на «main» и «default».
    static let primaryName = "main"

    static var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    static var claudeRoot: URL { home.appendingPathComponent(".claude-profiles") }
    static var codexRoot: URL { home.appendingPathComponent(".codex-profiles") }

    static func isClaudeBase(_ directory: URL) -> Bool {
        directory.resolvingSymlinksInPath().path == home.appendingPathComponent(".claude").resolvingSymlinksInPath().path
    }

    static func containsNativeHome(_ directory: URL) -> Bool {
        let path = directory.resolvingSymlinksInPath().path
        let prefix = path.hasSuffix("/") ? path : path + "/"
        return [home.appendingPathComponent(".claude"), AuthSwap$Codex.baseHome].contains {
            let native = $0.resolvingSymlinksInPath().path
            return native == path || native.hasPrefix(prefix)
        }
    }

    static func claudeProfiles() -> [URL] {
        claudeProfileInventory() ?? []
    }

    static func claudeProfileInventory() -> [URL]? {
        // Foundation enumeration can reject a symlink as its root. Enumerate
        // the physical directory but retain the original CLI config spelling.
        subdirectoryInventory(of: claudeRoot.resolvingSymlinksInPath())?.map {
            claudeRoot.appendingPathComponent($0.lastPathComponent, isDirectory: true)
        }
    }
    static func codexProfiles() -> [URL] {
        codexProfileInventory() ?? []
    }

    static func codexProfileInventory() -> [URL]? {
        subdirectoryInventory(of: codexRoot.resolvingSymlinksInPath())?.map {
            codexRoot.appendingPathComponent($0.lastPathComponent, isDirectory: true)
        }
    }

    static func subdirectories(of root: URL) -> [URL] {
        subdirectoryInventory(of: root) ?? []
    }

    private static func subdirectoryInventory(of root: URL) -> [URL]? {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return DirectoryIdentity.missingPath(root) == nil ? nil : [] }
        return entries
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
