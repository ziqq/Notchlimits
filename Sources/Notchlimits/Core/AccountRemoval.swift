import Foundation
import CryptoKit
import Security
import Darwin

/// Remove credentials and managed profile directories; preserve the main CLI config.
enum AccountRemoval {
    private static let claudeRetirementLock = NSLock()
    private static let cliRetirementLock = NSLock()
    private static let cliRetirementsKey = "pendingCLIRetirements"

    /// Discovery must not replay a receipt during a manual account operation.
    static func recoverInterruptedClaudeRemovals() {
        guard claudeRetirementLock.try() else { return }
        defer { claudeRetirementLock.unlock() }
        CLISelection$Claude.recoverInterruptedRetirement()
        AppSwitcher$Claude.recoverInterruptedRemovals()
    }

    static func withClaudeRetirement<T>(_ operation: () throws -> T) rethrows -> T {
        claudeRetirementLock.lock()
        defer { claudeRetirementLock.unlock() }
        return try operation()
    }

    struct ClaudeRemoval {
        let service: String
        let retainedFile: DirectoryIdentity?
    }

    struct CLIActionLogin {
        fileprivate let columnID: String
        fileprivate let source: AccountSource
        fileprivate let directory: URL
        fileprivate let owner: DirectoryIdentity
        fileprivate let files: [String: String]
    }

    private struct CLIRemovalReceipt: Codable {
        let columnID: String
        let directory: String
        let id: UUID
        let files: [String: String]

        func stagedName(at index: Int) -> String { ".notchlimits-removed-\(id.uuidString)-\(index)" }
    }

    private struct CLIReceiptNames {
        let prepared: String
        let committed: String

        init(authName: String?) {
            let base: String
            if let authName {
                let digest = SHA256.hash(data: Data(authName.utf8))
                base = ".notchlimits-grok-removal-" + digest.map { String(format: "%02x", $0) }.joined()
            } else {
                base = ".notchlimits-kimi-removal"
            }
            prepared = base + ".prepared"
            committed = base + ".committed"
        }
    }

    static func isKimiCredential(_ name: String) -> Bool {
        name == "kimi-code.json" || (name.hasPrefix("kimi-code-") && name.hasSuffix(".json"))
    }

    static func cliActionLogin(for account: DiscoveredAccount) throws -> CLIActionLogin? {
        guard let directory = account.source.cliCredentialDirectory else { return nil }
        let name: String?
        if case .grokAuth(let auth) = account.source { name = auth.lastPathComponent }
        else { name = nil }

        return try withCLICredentialDirectory(directory) { descriptor, owner in
            guard owner == account.cliCredentialOwner else { throw Failure.busy }
            let names = CLIReceiptNames(authName: name)
            try replayCLIRemoval(descriptor, names: names, authName: name)
            let files = try cliCredentialFiles(in: directory, descriptor: descriptor, name: name)
            guard !files.isEmpty, owner.matches(directory) else { throw Failure.busy }
            return CLIActionLogin(columnID: account.id, source: account.source,
                                  directory: directory, owner: owner, files: files)
        }
    }

    private static func withCLICredentialDirectory<T>(_ directory: URL,
                                                     _ operation: (Int32, DirectoryIdentity) throws -> T) throws -> T {
        let descriptor = open(directory.resolvingSymlinksInPath().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.busy }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
        defer { _ = flock(descriptor, LOCK_UN) }
        guard let owner = DirectoryIdentity.capture(descriptor: descriptor), owner.matches(directory)
        else { throw Failure.busy }
        return try operation(descriptor, owner)
    }

    private static func cliCredentialFiles(in directory: URL, descriptor: Int32, name: String?) throws -> [String: String] {
        let names: [String]
        if let name {
            names = [name]
        } else {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter(isKimiCredential)
        }
        var proofs: [String: String] = [:]
        for name in names {
            guard let proof = cliFileProof(descriptor, name) else { throw Failure.busy }
            proofs[name] = proof
        }
        return proofs
    }

    private static func cliFileProof(_ descriptor: Int32, _ name: String) -> String? {
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG else { return nil }
        return cliIdentity(info) + ":\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
    }

    private static func cliIdentity(_ info: stat) -> String {
        "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
    }

    /// Discovery must replay the receipt before treating missing credentials as a logout.
    static func recoverCLIRemoval(in directory: URL, authName: String? = nil) throws {
        let names = CLIReceiptNames(authName: authName)
        if DirectoryIdentity.missingPath(directory.appendingPathComponent(names.prepared)) != nil,
           DirectoryIdentity.missingPath(directory.appendingPathComponent(names.committed)) != nil { return }
        try withCLICredentialDirectory(directory) { descriptor, _ in
            try replayCLIRemoval(descriptor, names: names, authName: authName)
        }
    }

    private static func removeCLILogin(_ login: CLIActionLogin) throws {
        let directory = login.directory
        let authName: String?
        if case .grokAuth(let auth) = login.source { authName = auth.lastPathComponent }
        else { authName = nil }
        let names = CLIReceiptNames(authName: authName)

        try withCLICredentialDirectory(directory) { descriptor, owner in
            guard owner == login.owner else { throw Failure.busy }
            try replayCLIRemoval(descriptor, names: names, authName: authName)
            guard try cliCredentialFiles(in: directory, descriptor: descriptor, name: authName) == login.files,
                  owner.matches(directory)
            else { throw Failure.busy }
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw cliPOSIXError() }
            let receipt = CLIRemovalReceipt(columnID: login.columnID, directory: cliIdentity(info),
                                            id: UUID(), files: login.files)
            try saveCLIReceipt(receipt, descriptor: descriptor, name: names.prepared)

            do {
                for (index, name) in login.files.keys.sorted().enumerated() {
                    let staged = receipt.stagedName(at: index)
                    let proof = login.files[name]
                    guard cliFileProof(descriptor, name) == proof, owner.matches(directory) else { throw Failure.busy }
                    try renameCLIFile(descriptor, from: name, to: staged)
                    guard cliFileProof(descriptor, staged) == proof else {
                        // A newer login won the rename race. Restore it exclusively.
                        try renameCLIFile(descriptor, from: staged, to: name)
                        throw Failure.busy
                    }
                }
                guard owner.matches(directory) else { throw Failure.busy }
                try renameCLIFile(descriptor, from: names.prepared, to: names.committed)
            } catch {
                try? finishCLIReceipt(receipt, descriptor: descriptor, name: names.prepared, restoring: true)
                throw error
            }
            try finishCLIReceipt(receipt, descriptor: descriptor, name: names.committed, restoring: false)
        }
    }

    private static func saveCLIReceipt(_ receipt: CLIRemovalReceipt, descriptor: Int32, name: String) throws {
        let data = try JSONEncoder().encode(receipt)
        let temporary = name + "-" + receipt.id.uuidString
        let file = openat(descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw cliPOSIXError() }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { _ = unlinkat(descriptor, temporary, 0) }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try renameCLIFile(descriptor, from: temporary, to: name)
    }

    private static func replayCLIRemoval(_ descriptor: Int32, names: CLIReceiptNames, authName: String?) throws {
        for (name, restoring) in [(names.prepared, true), (names.committed, false)] {
            let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if file < 0 {
                if errno == ENOENT { continue }
                throw cliPOSIXError()
            }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            var metadata = stat()
            var directory = stat()
            guard fstat(file, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
                  let data = try handle.read(upToCount: 1_048_577), data.count <= 1_048_576,
                  let receipt = try? JSONDecoder().decode(CLIRemovalReceipt.self, from: data),
                  receipt.columnID.hasPrefix(authName == nil ? "kimi:" : "grok:"),
                  !receipt.files.isEmpty,
                  receipt.files.keys.allSatisfy({ original in
                      !original.contains("/") && !original.contains("\0")
                          && (authName.map { $0 == original } ?? isKimiCredential(original))
                  }),
                  fstat(descriptor, &directory) == 0, receipt.directory == cliIdentity(directory)
            else { throw Failure.busy }
            try finishCLIReceipt(receipt, descriptor: descriptor, name: name, restoring: restoring)
        }
    }

    private static func finishCLIReceipt(_ receipt: CLIRemovalReceipt, descriptor: Int32, name: String,
                                         restoring: Bool) throws {
        for (index, original) in receipt.files.keys.sorted().enumerated() {
            let staged = receipt.stagedName(at: index)
            var info = stat()
            if fstatat(descriptor, staged, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { continue }
                throw cliPOSIXError()
            }
            if restoring {
                // A refresh may have replaced a file at the rename boundary.
                // Restore it only if the live name still has no newer login.
                if renameatx_np(descriptor, staged, descriptor, original, UInt32(RENAME_EXCL)) == 0 { continue }
                guard errno == EEXIST else { throw cliPOSIXError() }
            }
            guard cliFileProof(descriptor, staged) == receipt.files[original] else { throw Failure.busy }
            // If rollback lost to a newer login, retire the old column state
            // before removing the confirmed credential it could not restore.
            if restoring { try recordCLIRetirement(receipt) }
            if unlinkat(descriptor, staged, 0) != 0, errno != ENOENT { throw cliPOSIXError() }
        }
        if !restoring { try recordCLIRetirement(receipt) }
        if unlinkat(descriptor, name, 0) != 0, errno != ENOENT { throw cliPOSIXError() }
    }

    // Persist the retired ID before dropping the filesystem receipt so a new
    // login at the same path cannot load the old account's state after restart.
    private static func recordCLIRetirement(_ receipt: CLIRemovalReceipt) throws {
        cliRetirementLock.lock()
        defer { cliRetirementLock.unlock() }
        let defaults = UserDefaults.standard
        var pending = pendingCLIRetirements()
        pending[receipt.columnID] = receipt.id.uuidString
        defaults.set(pending, forKey: cliRetirementsKey)
        guard defaults.synchronize() else { throw Failure.busy }
    }

    static func pendingCLIRetirements() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: cliRetirementsKey) as? [String: String] ?? [:]
    }

    static func acknowledgeCLIRetirements(_ retired: [String: String]) {
        cliRetirementLock.lock()
        defer { cliRetirementLock.unlock() }
        var pending = pendingCLIRetirements()
        for (column, receipt) in retired where pending[column] == receipt { pending[column] = nil }
        let defaults = UserDefaults.standard
        defaults.set(pending, forKey: cliRetirementsKey)
        _ = defaults.synchronize()
    }

    private static func renameCLIFile(_ descriptor: Int32, from: String, to: String) throws {
        guard renameatx_np(descriptor, from, descriptor, to, UInt32(RENAME_EXCL)) == 0 else {
            throw cliPOSIXError()
        }
    }

    private static func cliPOSIXError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    struct ClaudeActionLogin {
        fileprivate let directoryWasMissing: Bool
        fileprivate let matches: (URL) -> Bool
        fileprivate let matchesKeychain: (URL) -> Bool
        fileprivate let matchesFallback: (URL) -> Bool
    }

    static func claudeActionLogin(for account: DiscoveredAccount) -> ClaudeActionLogin? {
        guard case .claudeKeychain(let service, let configDir) = account.source else { return nil }
        let directory = configDir ?? AuthStorage$Claude.configDirectory(for: service)
            ?? ProfileDirectories.home.appendingPathComponent(".claude")
        let directoryOwner = DirectoryIdentity.capture(directory)
        let wasMissing = DirectoryIdentity.missingPath(directory) != nil
        let matchesFallback = AuthStorage$Claude.captureRemovalFallback(in: directory)
        let revisionIsCurrent = AuthStorage$Claude.captureSelectionRevision(for: service)
        let expected = AuthStorage$Claude.desktopLoginProof(service: service, directory: directory, keychainOnly: false)
        let opaque = expected?.opaqueKeychain ?? (expected == nil ? AuthStorage$Claude.removalKeychainProof(service: service) : nil)
        let permitsRevisionCheck = expected == nil && opaque == nil && AuthStorage$Claude.contains(service: service)
            && revisionIsCurrent()
        let keychain = AuthStorage$Claude.desktopLoginProof(service: service, directory: directory, keychainOnly: true)
        let matchesKeychain = { (current: URL) -> Bool in
            if let item = opaque ?? keychain?.opaqueKeychain {
                return AuthStorage$Claude.removalKeychainProof(service: service) == item
            }
            guard let keychain,
                  let observed = AuthStorage$Claude.desktopLoginProof(service: service, directory: current, keychainOnly: true)
            else { return false }
            return observed.opaqueKeychain == nil && observed.login == keychain.login && observed.stub == keychain.stub
        }
        return ClaudeActionLogin(directoryWasMissing: wasMissing, matches: { current in
            if wasMissing {
                guard DirectoryIdentity.missingPath(current.appendingPathComponent(".credentials.json")) != nil else {
                    return false
                }
            } else {
                guard directoryOwner?.matches(current) == true else { return false }
            }
            if let opaque { return AuthStorage$Claude.removalKeychainProof(service: service) == opaque }
            guard let expected else { return permitsRevisionCheck && revisionIsCurrent() }
            guard expected.hasCredential,
                  let observed = AuthStorage$Claude.desktopLoginProof(service: service, directory: current, keychainOnly: false)
            else { return false }
            // The primary lock may have created a previously missing directory.
            if wasMissing { return observed.login == expected.login && observed.stub == expected.stub }
            return observed == expected
        }, matchesKeychain: matchesKeychain, matchesFallback: matchesFallback)
    }

    enum Failure: LocalizedError {
        case keychain(OSStatus), busy

        var errorDescription: String? {
            switch self {
            case .keychain(let status): return SecCopyErrorMessageString(status, nil) as String?
            case .busy: return L.t("remove.busy")
            }
        }
    }

    /// An extra profile directory belongs to Notchlimits.
    static func isExtraProfile(_ account: DiscoveredAccount) -> Bool {
        switch account.source {
        case .claudeKeychain(_, let configDir):
            return configDir.map { !ProfileDirectories.containsNativeHome($0) } ?? false
        case .codexHome(let url):
            return !ProfileDirectories.containsNativeHome(url) && url.path.hasPrefix(ProfileDirectories.codexRoot.path + "/")
        case .kimiHome, .grokAuth, .mock:
            return false
        }
    }

    /// Serialize removal with Desktop switching. Keep the exit barrier on the
    /// main actor and credential and directory work off it.
    @MainActor
    static func remove(_ account: DiscoveredAccount, requireIncomplete: Bool = false,
                       claudeRemoval: ((ClaudeRemoval) -> Void)? = nil,
                       expectedLogin: AuthSwap$Codex.ActionLogin? = nil,
                       expectedClaudeLogin: ClaudeActionLogin? = nil,
                       expectedCLILogin: CLIActionLogin? = nil,
                       completion: @escaping (Result<Void, Error>) -> Void) {
        let provider = account.provider
        guard AppSwitchState.inProgress.insert(provider).inserted else {
            completion(.failure(Failure.busy))
            return
        }
        let finish: (Result<Void, Error>) -> Void = { result in
            defer { AppSwitchState.inProgress.remove(provider) }
            completion(result)
        }
        if provider == .kimi || provider == .grok {
            DesktopApp.performAccountOperation({
                try remove(account, expectedCLILogin: expectedCLILogin)
            }, completion: finish)
            return
        }
        guard provider == .codex else {
            DesktopApp.performAccountOperation({
                try withClaudeRetirement {
                    var removal: ClaudeRemoval?
                    try remove(account, requireIncomplete: requireIncomplete, claudeRemoval: { removal = $0 },
                               expectedClaudeLogin: expectedClaudeLogin)
                    return removal
                }
            }) { result in
                if case .success(let removal?) = result { claudeRemoval?(removal) }
                finish(result.map { _ in () })
            }
            return
        }
        DesktopApp.performAccountOperation({
            let selectedLogin = expectedLogin ?? AuthSwap$Codex.actionLogin(for: account)
            _ = try AuthSwap$Codex.preflightAction(for: account, login: selectedLogin)
            return (selectedLogin, touchesCodexDesktop(account))
        }) { admission in
            switch admission {
            case .failure(let error): finish(.failure(error))
            case .success(let (selectedLogin, stopDesktop)):
                let removeAfterExit: (Result<Void, Error>) -> Void = { exit in
                    if case .failure = exit { finish(exit); return }
                    DesktopApp.performAccountOperation({
                        try remove(account, requireIncomplete: requireIncomplete, expectedLogin: selectedLogin)
                    }, completion: finish)
                }
                if stopDesktop {
                    let app = AppSwitcher$Codex()
                    DesktopApp.stop(bundleID: app.bundleID, appName: app.appName, completion: removeAfterExit)
                } else {
                    removeAfterExit(.success(()))
                }
            }
        }
    }

    private static func touchesCodexDesktop(_ account: DiscoveredAccount) -> Bool {
        [AuthSwap$Codex.defaultColumnID, AuthSwap$Codex.activeColumnID].contains(account.id)
    }

    @MainActor
    static func removeIncompleteClaudeProfile(at directory: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        guard AppSwitchState.inProgress.insert(.claude).inserted else {
            completion(.failure(Failure.busy))
            return
        }
        DesktopApp.performAccountOperation({
            try withClaudeRetirement { try removeIncompleteClaudeProfile(at: directory) }
        }) { result in
            defer { AppSwitchState.inProgress.remove(.claude) }
            completion(result)
        }
    }

    /// A stale unfinished-profile menu must not delete a newly completed login.
    static func removeIncompleteClaudeProfile(at directory: URL) throws {
        guard directory.path.hasPrefix(ProfileDirectories.claudeRoot.path + "/"),
              !ProfileDirectories.containsNativeHome(directory) else { throw Failure.busy }
        do {
            try AuthStorage$Claude.withRemovalLock(directory: directory, validating: { move, validate in
                guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent(".credentials.json").path) else {
                    throw Failure.busy
                }
                guard let services = AuthStorage$Claude.keychainServices(in: directory) else { throw Failure.busy }
                // Native CLI also writes non-login stubs. Remove those only
                // after proving that no OAuth login is present or unreadable.
                guard services.allSatisfy({ AuthStorage$Claude.hasNoLogin(service: $0, interactive: false) }) else {
                    throw Failure.busy
                }
                // Logout removes Keychain metadata but leaves the profile and
                // its Desktop session. Retire every supported path spelling.
                let desktopServices = Set(services + AuthStorage$Claude.profileServices(in: directory))
                try AppSwitcher$Claude.withDesktopRetirement(services: desktopServices, directory: directory,
                                                             validating: validate) { recordMove, _, _ in
                    try CLISelection$Claude.withRetiredSelection(services: desktopServices) { _, beforeMove in
                        try withProfileDirectory(directory, root: ProfileDirectories.claudeRoot, move: { try move($0, $1) },
                                                 beforeStaging: { source, staged in
                            try recordMove(staged)
                            _ = try beforeMove(source, staged)
                        }) { _ in
                            for service in services { try deleteKeychainEntry(service: service, validating: { try validate() }) }
                        }
                    }
                }
            })
        } catch is StorageLock$Claude.Failure {
            throw Failure.busy
        }
    }

    static func remove(_ account: DiscoveredAccount, requireIncomplete: Bool = false,
                       claudeRemoval: ((ClaudeRemoval) -> Void)? = nil,
                       expectedLogin: AuthSwap$Codex.ActionLogin? = nil,
                       expectedClaudeLogin: ClaudeActionLogin? = nil,
                       expectedCLILogin: CLIActionLogin? = nil) throws {
        switch account.source {
        case .claudeKeychain(let service, let configDir):
            let directory = configDir ?? AuthStorage$Claude.configDirectory(for: service)
            let owner = directory ?? (service == AuthStorage$Claude.baseService
                ? ProfileDirectories.home.appendingPathComponent(".claude") : nil)
            if expectedClaudeLogin?.directoryWasMissing == true {
                guard let owner, DirectoryIdentity.missingPath(owner) != nil else { throw Failure.busy }
            }
            do {
                try AuthStorage$Claude.withRemovalLock(service: service, configDir: directory, validating: { move, validate in
                    // A stale logical path must not authorize the replacement
                    // directory after the managed root has been redirected.
                    let current = service == AuthStorage$Claude.baseService
                        ? ProfileDirectories.home.appendingPathComponent(".claude")
                        : AuthStorage$Claude.configDirectory(for: service)
                    guard let owner, let current,
                          current.resolvingSymlinksInPath().path == owner.resolvingSymlinksInPath().path,
                          (service == AuthStorage$Claude.baseService && configDir == nil
                            ? AuthStorage$Claude.matchesPrimaryOwner(account)
                            : account.claudeConfigOwner?.matches(owner) == true),
                          let owners = AuthStorage$Claude.keychainServices(in: owner) else { throw Failure.busy }
                    guard expectedClaudeLogin?.matches(owner) != false else { throw Failure.busy }
                    try validate()
                    func validateSelectedKeychain(in directory: URL) throws {
                        guard expectedClaudeLogin?.matchesKeychain(directory) != false else { throw Failure.busy }
                        try validate()
                    }
                    func validateSelectedFallback(in directory: URL) throws {
                        guard expectedClaudeLogin?.matchesFallback(directory) != false else { throw Failure.busy }
                        try validate()
                    }
                    let shared = owners.contains { $0 != service }
                        || service != AuthStorage$Claude.baseService && ProfileDirectories.isClaudeBase(owner)
                    // A file-only login cannot claim the common fallback after
                    // another Keychain owner has appeared, including native main.
                    guard !shared || owners.contains(service) else { throw Failure.busy }
                    if !shared { try validateSelectedFallback(in: owner) }
                    var retainedFile: DirectoryIdentity?
                    let recoveryService = !shared && directory?.path.hasPrefix(ProfileDirectories.claudeRoot.path + "/") == true
                        ? service : nil
                    let protectsNativeFallback = !shared && service == AuthStorage$Claude.baseService && owners.contains(service)
                    try AppSwitcher$Claude.withDesktopRetirement(services: [service], directory: owner,
                                                                 keychainOnly: shared,
                                                                 protectsNativeFallback: protectsNativeFallback,
                                                                 validating: validate) { recordMove, recordDesktopRollback, nativeFallback in
                        try CLISelection$Claude.withRetiredSelection(services: [service],
                                                                    directoryRecoveryService: recoveryService) { fileRestored, beforeMove in
                            if shared {
                                // Other owners retain their shared configuration and fallback.
                                if FileManager.default.fileExists(atPath: owner.appendingPathComponent(".credentials.json").path) {
                                    guard let identity = DirectoryIdentity.capture(owner) else { throw Failure.busy }
                                    retainedFile = identity
                                }
                                let delete = {
                                    try deleteKeychainEntry(service: service, validating: { try validateSelectedKeychain(in: owner) })
                                }
                                if service == AuthStorage$Claude.baseService {
                                    try AuthStorage$Claude.withSharedPrimaryRemoval(delete)
                                } else {
                                    try delete()
                                }
                            } else if protectsNativeFallback {
                                try deleteClaudeCredentials(service: service, configDir: owner, isolateFallback: true,
                                                            fallbackProof: nativeFallback?.proof, fallbackName: nativeFallback?.name,
                                                            validating: validate,
                                                            validatingFallback: { try validateSelectedFallback(in: owner) },
                                                            validatingKeychain: { try validateSelectedKeychain(in: owner) })
                            } else {
                                var fallbackProof: String?
                                try withProfileDirectory(directory, root: ProfileDirectories.claudeRoot,
                                                         move: { try move($0, $1) },
                                                         beforeStaging: { source, staged in
                                    guard expectedClaudeLogin?.matches(owner) != false else { throw Failure.busy }
                                    try validateSelectedFallback(in: source)
                                    try recordMove(staged)
                                    fallbackProof = try beforeMove(source, staged)
                                }, restoringClaudeFile: recordDesktopRollback,
                                   restoredClaudeFileOwner: fileRestored) { moved in
                                    let isolated = recoveryService != nil && owners.contains(service)
                                        && moved?.lastPathComponent.hasPrefix(".removed-") == true
                                    try deleteClaudeCredentials(service: service, configDir: moved, isolateFallback: isolated,
                                                                fallbackProof: fallbackProof,
                                                                validating: validate,
                                                                validatingFallback: { try validateSelectedFallback(in: moved ?? owner) },
                                                                validatingKeychain: { try validateSelectedKeychain(in: moved ?? owner) })
                                }
                            }
                        }
                    }
                    claudeRemoval?(ClaudeRemoval(service: service, retainedFile: retainedFile))
                })
            } catch is StorageLock$Claude.Failure {
                throw Failure.busy
            }

        case .codexHome(let url):
            // Discovery presents a canonical base home only as primary. Reject
            // stale duplicate columns rather than deleting another logical owner.
            let isBase = AuthSwap$Codex.isBaseHome(url)
            guard !isBase || account.id == AuthSwap$Codex.defaultColumnID else { throw Failure.busy }
            guard isBase || !ProfileDirectories.containsNativeHome(url) else { throw Failure.busy }
            // Synchronous callers must also fail safely under a running Desktop.
            if touchesCodexDesktop(account) {
                guard !DesktopApp.isRunning(bundleID: AppSwitcher$Codex().bundleID) else { throw Failure.busy }
            }
            // Unlinking a managed alias removes its login without deleting the
            // independent owner's shared fallback or physical directory.
            var link = stat()
            let removesLink = !isBase && url.deletingLastPathComponent().path == ProfileDirectories.codexRoot.path
                && url.path.withCString({ Darwin.lstat($0, &link) }) == 0 && link.st_mode & S_IFMT == S_IFLNK
            try AuthSwap$Codex.removeAuth(home: url, columnID: account.id, removingProfileLink: removesLink,
                                        requireIncomplete: requireIncomplete, expectedAccount: account,
                                        expectedLogin: expectedLogin) { storage in
                if isBase {
                    try storage.delete()
                } else {
                    // Pin the managed entry's parent before any recovery I/O.
                    // Preserve a profile symlink as an entry, not its target.
                    let root = URL(fileURLWithPath: AuthStorage$Codex.canonicalPath(ProfileDirectories.codexRoot))
                    let managed = url.path.hasPrefix(ProfileDirectories.codexRoot.path + "/")
                    let directory = managed
                        ? root.appendingPathComponent(String(url.path.dropFirst(ProfileDirectories.codexRoot.path.count + 1)))
                        : storage.home
                    guard AuthStorage$Codex.canonicalPath(directory) == storage.home.path,
                          account.codexHomeOwner?.matches(directory) == true else { throw Failure.busy }
                    var info = stat()
                    if directory.path.withCString({ Darwin.lstat($0, &info) }) == 0,
                       info.st_mode & S_IFMT == S_IFDIR,
                       AuthSwap$Codex.directoryIsShared(home: storage.home, directory: directory) {
                        // Moving the physical directory would also move another
                        // native namespace's file/configuration. A symlink can
                        // be removed independently without moving that owner.
                        throw Failure.busy
                    }
                    let removal = try storage.beginRemoval()
                    let keyring = removal.keyring
                    var retainsOriginalFile = true
                    do {
                        try keyring?.validateFiles()
                        let removableDirectory = managed && storage.canRetireProfileDirectory() ? directory : nil
                        try withProfileDirectory(removableDirectory, root: root, expectedOwner: account.codexHomeOwner,
                                                 rollbackFile: { retainsOriginalFile = $0 },
                                                 codexAuthRestoreCheck: AuthStorage$Codex.profileAuthRestoreCheck,
                                                 restoredFileOwner: AuthSwap$Codex.recordRestoredFileOwner) { directory in
                            try removal.delete(fileHome: directory)
                        }
                        keyring?.finish()
                    } catch {
                        if var keyring, !keyring.restore(retainsOriginalFile: retainsOriginalFile) {
                            AuthSwap$Codex.retainRemovalRecovery(keyring)
                        }
                        throw error
                    }
                }
            }

        case .kimiHome, .grokAuth:
            guard let login = try expectedCLILogin ?? cliActionLogin(for: account),
                  login.columnID == account.id, login.source == account.source, login.owner == account.cliCredentialOwner else {
                throw Failure.busy
            }
            try removeCLILogin(login)
        case .mock:
            break
        }
    }

    /// Free the profile name before deleting credentials. A refused move leaves
    /// the login intact; a refused credential deletion restores the directory.
    /// Cleanup of a hidden, logged-out directory cannot block same-name re-addition.
    private static func withProfileDirectory(_ directory: URL?, root: URL,
                                             move: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) },
                                             beforeStaging: ((URL, URL) throws -> Void)? = nil,
                                             expectedOwner: DirectoryIdentity? = nil,
                                             rollbackFile: ((Bool) -> Void)? = nil,
                                             codexAuthRestoreCheck: ((URL, Int32) -> (() -> Bool)?)? = nil,
                                             restoredFileOwner: ((Int32, Int32) -> Void)? = nil,
                                             restoringClaudeFile: ((Int32, Int32) -> Void)? = nil,
                                             restoredClaudeFileOwner: ((Int32, Int32) -> Void)? = nil,
                                             operation: (URL?) throws -> Void) throws {
        let manager = FileManager.default
        let originalOwner = directory.flatMap { DirectoryIdentity.capture($0) }
        let parentOwner = directory.flatMap { DirectoryIdentity.capture($0.deletingLastPathComponent()) }
        if let directory, let expectedOwner {
            guard let current = DirectoryIdentity.capture(directory),
                  current.isSameDirectory(as: expectedOwner) else { throw Failure.busy }
        }
        guard let directory, directory.path.hasPrefix(root.path + "/"),
              manager.fileExists(atPath: directory.path) else { try operation(directory); return }
        guard !ProfileDirectories.containsNativeHome(directory) else { throw Failure.busy }
        let removed = directory.deletingLastPathComponent()
            .appendingPathComponent(".removed-" + UUID().uuidString, isDirectory: true)
        try beforeStaging?(directory, removed)
        try move(directory, removed)
        do {
            if let expectedOwner {
                guard let moved = DirectoryIdentity.capture(removed),
                      moved.isSameDirectory(as: expectedOwner) else { throw Failure.busy }
            }
            try operation(removed)
        } catch {
            rollbackFile?(false)
            do {
                try move(removed, directory)
                rollbackFile?(true)
            } catch let rollback as NSError {
                let lostLease = rollback is StorageLock$Claude.Failure
                let occupied = rollback.domain == NSCocoaErrorDomain
                    && rollback.code == CocoaError.fileWriteFileExists.rawValue
                guard lostLease || occupied else { throw rollback }
                if lostLease {
                    // Lost leases cannot authorize a reverse directory move.
                    // Merge into a verified parent without moving native locks.
                    guard let originalOwner, let moved = DirectoryIdentity.capture(removed),
                          moved.isSameDirectory(as: originalOwner),
                          parentOwner?.matches(directory.deletingLastPathComponent()) == true else { throw rollback }
                    if mkdir(directory.path, 0o700) != 0, errno != EEXIST {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    guard parentOwner?.matches(directory.deletingLastPathComponent()) == true,
                          DirectoryIdentity.capture(removed)?.isSameDirectory(as: originalOwner) == true else { throw rollback }
                }
                // A client may bootstrap the original directory while waiting
                // for OAuth locks. Restore missing entries atomically, keeping
                // replacement credentials and all native lock owners untouched.
                try restoreContents(from: removed, to: directory,
                                    codexAuthRestoreCheck: codexAuthRestoreCheck,
                                    authFileRestored: {
                                        rollbackFile?(true)
                                        restoredFileOwner?($0, $1)
                                    }, restoringClaudeFile: restoringClaudeFile, claudeFileRestored: restoredClaudeFileOwner)
            }
            throw error
        }
        try? manager.removeItem(at: removed)
    }

    private static func restoreContents(from source: URL, to destination: URL,
                                        isProfileRoot: Bool = true,
                                        codexAuthRestoreCheck: ((URL, Int32) -> (() -> Bool)?)? = nil,
                                        authFileRestored: ((Int32, Int32) -> Void)? = nil,
                                        restoringClaudeFile: ((Int32, Int32) -> Void)? = nil,
                                        claudeFileRestored: ((Int32, Int32) -> Void)? = nil) throws {
        let sourceFD = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard sourceFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = close(sourceFD) }
        let destinationFD = open(destination.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard destinationFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = close(destinationFD) }
        // Recover access before unrelated profile metadata can fail to merge.
        let authFiles: Set<String> = ["auth.json", ".credentials.json", "config.toml"]
        let names = try FileManager.default.contentsOfDirectory(atPath: source.path).sorted {
            if authFiles.contains($0) != authFiles.contains($1) { return authFiles.contains($0) }
            return $0 < $1
        }
        var restoredAuth: stat?
        var codexFiles: [(name: String, original: stat, canRestore: () -> Bool)] = []
        func finishCodexAuthRestore() throws {
            guard !codexFiles.isEmpty else { return }
            defer { codexFiles.removeAll() }
            // Keychain can change while rename publishes the staged files.
            if codexFiles.contains(where: { !$0.canRestore() }) {
                var failure: Error?
                for file in codexFiles.reversed() {
                    do {
                        try returnRestoredFile(file.name, original: file.original, from: destinationFD, to: sourceFD)
                    } catch {
                        if failure == nil { failure = error }
                    }
                }
                if let failure { throw failure }
            } else if restoredAuth != nil {
                authFileRestored?(sourceFD, destinationFD)
            }
        }
        for name in names {
            if !authFiles.contains(name) { try finishCodexAuthRestore() }
            let canRestore: (() -> Bool)?
            if isProfileRoot && (name == "auth.json" || name == "config.toml"), let codexAuthRestoreCheck {
                guard let check = codexAuthRestoreCheck(destination, destinationFD) else { continue }
                canRestore = check
            } else {
                canRestore = nil
            }
            // A new CLI file login uses implicit file storage when it has no
            // config. Keep the old settings staged instead of hiding that login
            // behind its previous owner's Keychain record.
            if isProfileRoot && name == "config.toml" {
                var current = stat()
                if fstatat(destinationFD, "auth.json", &current, AT_SYMLINK_NOFOLLOW) == 0 {
                    guard let restoredAuth, sameFile(current, as: restoredAuth) else { continue }
                } else if errno != ENOENT {
                    let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    try finishCodexAuthRestore()
                    throw error
                }
            }
            // Borrowed renewal leases still own these in the staged directory;
            // the adjacent legacy OAuth lock continues to fence native writers.
            if name.hasPrefix(".oauth_refresh.lock") || name.hasPrefix(".storage-write.lock") { continue }
            var stagedAuth = stat()
            if (isProfileRoot && name == "auth.json") || canRestore != nil,
               fstatat(sourceFD, name, &stagedAuth, AT_SYMLINK_NOFOLLOW) != 0 {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                try finishCodexAuthRestore()
                throw error
            }
            if isProfileRoot && name == ".credentials.json" { restoringClaudeFile?(sourceFD, destinationFD) }
            if renameatx_np(sourceFD, name, destinationFD, name, UInt32(RENAME_EXCL)) == 0 {
                if let canRestore { codexFiles.append((name, stagedAuth, canRestore)) }
                if isProfileRoot && name == "auth.json" {
                    restoredAuth = stagedAuth
                    if canRestore == nil { authFileRestored?(sourceFD, destinationFD) }
                }
                if isProfileRoot && name == ".credentials.json" {
                    AuthStorage$Claude.recordRestoredFileOwner(from: source, to: destination)
                    claudeFileRestored?(sourceFD, destinationFD)
                }
                continue
            }
            guard errno == EEXIST else {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                try finishCodexAuthRestore()
                throw error
            }
            if canRestore != nil { continue }
            let original = source.appendingPathComponent(name), current = destination.appendingPathComponent(name)
            let old = try original.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let new = try current.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if old.isDirectory == true, old.isSymbolicLink != true,
               new.isDirectory == true, new.isSymbolicLink != true {
                try restoreContents(from: original, to: current, isProfileRoot: false)
            }
            // Existing files belong to the concurrent client. Retain conflicting
            // backups in the hidden directory instead of overwriting either login.
        }
        try finishCodexAuthRestore()
    }

    private static func sameFile(_ current: stat, as original: stat) -> Bool {
        current.st_dev == original.st_dev && current.st_ino == original.st_ino && current.st_size == original.st_size
            && current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec
            && current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec
    }

    private static func returnRestoredFile(_ name: String, original: stat, from destination: Int32, to staged: Int32) throws {
        var current = stat()
        if fstatat(destination, name, &current, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return
        }
        guard sameFile(current, as: original) else { return }
        var returnedName = name
        if renameatx_np(destination, name, staged, returnedName, UInt32(RENAME_EXCL)) != 0 {
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            // Keep the staged occupant and withdraw our file under a private name.
            returnedName = ".rollback-" + UUID().uuidString + "-" + name
            guard renameatx_np(destination, name, staged, returnedName, UInt32(RENAME_EXCL)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        // Preserve a replacement caught between the identity check and rename.
        guard fstatat(staged, returnedName, &current, AT_SYMLINK_NOFOLLOW) == 0,
              !sameFile(current, as: original) else { return }
        if renameatx_np(staged, returnedName, destination, name, UInt32(RENAME_EXCL)) != 0, errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func claudeFallbackName(_ staged: URL) -> String {
        ".credentials-" + staged.lastPathComponent.dropFirst(".removed-".count) + ".removal"
    }

    static func resolveClaudeFallback(in staged: URL, matching proof: String, named checkpoint: String? = nil, restoring: Bool,
                                      validating validate: () throws -> Void) throws {
        guard let owner = DirectoryIdentity.capture(staged) else { throw Failure.busy }
        let descriptor = open(owner.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.busy }
        defer { close(descriptor) }
        let name = checkpoint ?? claudeFallbackName(staged)
        try validate()
        guard DirectoryIdentity.capture(descriptor: descriptor) == owner, owner.matches(staged),
              AppSwitcher$Claude.credentialFileProof(descriptor, name: name) == proof else { throw Failure.busy }
        if restoring {
            guard renameatx_np(descriptor, name, descriptor, ".credentials.json", UInt32(RENAME_EXCL)) == 0 else {
                if errno == EEXIST { return }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            guard unlinkat(descriptor, name, 0) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    private static func isolateClaudeFallback(in staged: URL, matching proof: String, named checkpoint: String?,
                                              validating validate: () throws -> Void) throws {
        guard let owner = DirectoryIdentity.capture(staged) else { throw Failure.busy }
        let descriptor = open(owner.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.busy }
        defer { close(descriptor) }
        let name = checkpoint ?? claudeFallbackName(staged)
        try validate()
        guard DirectoryIdentity.capture(descriptor: descriptor) == owner, owner.matches(staged),
              AppSwitcher$Claude.credentialFileProof(descriptor) == proof else { throw Failure.busy }
        guard renameatx_np(descriptor, ".credentials.json", descriptor, name, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if AppSwitcher$Claude.credentialFileProof(descriptor, name: name) != proof {
            // The actual entry moved at the boundary may be a newer login.
            // Put it back only if that name is still free.
            _ = renameatx_np(descriptor, name, descriptor, ".credentials.json", UInt32(RENAME_EXCL))
            throw Failure.busy
        }
    }

    private static func deleteClaudeCredentials(service: String, configDir: URL?, isolateFallback: Bool, fallbackProof: String?,
                                                fallbackName: String? = nil,
                                                validating validate: () throws -> Void,
                                                validatingFallback validateFallback: () throws -> Void,
                                                validatingKeychain validateKeychain: () throws -> Void) throws {
        let file = configDir?.appendingPathComponent(".credentials.json") ?? AuthStorage$Claude.credentialFile(service: service)
        let staged = isolateFallback ? configDir : nil
        let backup = staged == nil
            ? try file.flatMap { FileManager.default.fileExists(atPath: $0.path) ? try Data(contentsOf: $0) : nil } : nil
        // An unlink failure must leave Keychain and pending grants untouched.
        try validateFallback()
        if let staged {
            if let fallbackProof {
                try isolateClaudeFallback(in: staged, matching: fallbackProof, named: fallbackName, validating: validateFallback)
            } else if let file, DirectoryIdentity.missingPath(file) == nil { throw Failure.busy }
        } else if let file, backup != nil {
            try FileManager.default.removeItem(at: file)
        }
        do {
            try deleteKeychainEntry(service: service, validating: validateKeychain)
        } catch {
            if let staged, let fallbackProof {
                try resolveClaudeFallback(in: staged, matching: fallbackProof, named: fallbackName, restoring: true, validating: {})
            } else if let file, let backup {
                try restoreCredentialFile(backup, at: file)
            }
            throw error
        }
        if let staged, let fallbackProof {
            try? resolveClaudeFallback(in: staged, matching: fallbackProof, named: fallbackName, restoring: false, validating: validate)
        }
    }

    /// Publish a complete private backup only when no replacement file exists.
    private static func restoreCredentialFile(_ data: Data, at file: URL) throws {
        var template = Array(file.deletingLastPathComponent().appendingPathComponent(".credentials-restore-XXXXXX").path.utf8CString)
        let descriptor = mkstemp(&template)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let prepared = String(cString: template)
        defer { _ = unlink(prepared) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard renameatx_np(AT_FDCWD, prepared, AT_FDCWD, file.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func deleteKeychainEntry(service: String, validating validate: () throws -> Void) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        try validate()
        let status = AuthStorage$Claude.access {
            do { try validate() } catch { return errSecInteractionNotAllowed }
            return SecItemDelete(query as CFDictionary)
        }
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Failure.keychain(status)
        }
    }
}
