// The harness prepends Authentication.swift's synthetic OS/network boundaries.
private enum CLIRepairFault {
    static var scenario = ""
}

func unlinkat(_ descriptor: Int32, _ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32 {
    let name = String(cString: path)
    let staged = name.hasPrefix(".notchlimits-removed-")
    if CLIRepairFault.scenario == "unlink-fails", staged, name.hasSuffix("-1") {
        errno = EACCES
        return -1
    }
    let result = Darwin.unlinkat(descriptor, path, flags)
    if result == 0, CLIRepairFault.scenario == "commit-cut", staged { Darwin._exit(75) }
    return result
}

private struct QueuedCodexUsage: UsageProvider {
    let beforePublication: () throws -> Void

    func fetch(_ account: DiscoveredAccount) async -> FetchOutcome {
        await Provider$Codex().fetch(account)
    }

    func fetchValidated(_ account: DiscoveredAccount) async -> UsageFetchResult {
        let result = await Provider$Codex().fetchValidated(account)
        guard case .success = result.outcome, let isCurrent = result.isCurrent else { return result }
        return UsageFetchResult(outcome: result.outcome, isCurrent: {
            try beforePublication()
            return try isCurrent()
        }, loginID: result.loginID)
    }
}

private struct ExpiredUsage: UsageProvider {
    func fetch(_ account: DiscoveredAccount) async -> FetchOutcome { .reauth("Sign in again") }
}

@MainActor
private final class PausedCLIUsage: UsageProvider {
    private(set) var fetchCount = 0
    private var firstPoll: CheckedContinuation<Void, Never>?

    func fetch(_ account: DiscoveredAccount) async -> FetchOutcome {
        fetchCount += 1
        if fetchCount == 1 {
            await withCheckedContinuation { firstPoll = $0 }
        }
        return .failure("Synthetic CLI result")
    }

    func finishFirstPoll() {
        firstPoll?.resume()
        firstPoll = nil
    }
}

@main
enum Lifecycle$Authentication {
    static func main() async {
        do {
            let parts = CommandLine.arguments[1].split(separator: ":").map(String.init)
            switch parts[0] {
            case "usage-child": try await usageChild()
            case "create": try nativeCreation()
            case "switch": try await nativeSwitch(mode: parts[1], change: parts[2], late: parts[3] == "late")
            case "renew": try await nativeRenewal(mode: parts[1], change: parts[2])
            case "usage": try await usageLogin(codex: parts[1] == "codex", mode: parts[2], change: parts[3])
            case "usage-keychain-owner": try await queuedKeychainUsage(replaceOwner: parts[1] == "replace")
            case "usage-recovery-scan": try incompleteRecoveryDiscovery()
            case "usage-panel-swap-busy": try await openPanelDuringCodexRead()
            case "usage-unavailable-reauth": try await hideUnavailableRelogin()
            case "usage-unavailable-failure": try await hideUnavailableRelogin(warm: true)
            case "claude-polling-privacy": try await claudePollingPrivacy(resumeDuringPoll: parts[1] == "resume-after-denied-get")
            case "codex-polling-privacy": try await codexPollingPrivacy(phase: parts[1])
            case "usage-unavailable-backoff": try await preserveUsageBackoff()
            case "usage-claude-inventory-outage": try await preserveManagedClaudeUsage()
            case "usage-cli-file-outage": try preserveCLIUsage()
            case "remove-cli-during-poll": try await removeCLILoginDuringPoll(mode: parts[1], kimi: parts[2] == "kimi")
            case "cli-removal-replay": try replayCLIRemoval(phase: parts[1])
            case "cli-removal-symlink": try removeSymlinkedCLILogin(kimi: parts[1] == "kimi")
            case "remove-cli-login": try removeCLILogin(kimi: parts[1] == "kimi")
            default: throw Failure(description: "Unknown authentication lifecycle scenario")
            }
        } catch { print("FAIL: \(error)"); exit(1) }
    }

    private static func login(_ home: URL, account: String, mode: String, expired: Bool = false) throws {
        try Fixture.codexLogin(home, account: account, mode: mode == "auto-file" ? "auto" : mode, expired: expired)
        if mode == "auto-file" {
            guard let data = Fixture.codexKeychain.removeValue(forKey: Fixture.codexKey(home)) else {
                throw Failure(description: "Missing auto fallback fixture")
            }
            try data.write(to: home.appendingPathComponent("auth.json"))
        }
    }

    private static func pause(_ path: URL, afterCopyback: Bool = false) {
        Fixture.pauseAuthReadPath = path.appendingPathComponent("auth.json").path
        if afterCopyback {
            Fixture.authReadRequiresPath = AuthSwap$Codex.stashHome.appendingPathComponent("config.toml").path
        }
    }

    private static func waitForRead() async throws {
        for _ in 0..<400 {
            Fixture.lock.lock(); let paused = Fixture.authReadPaused; Fixture.lock.unlock()
            if paused { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw Failure(description: "The production auth read did not reach the OS gate")
    }

    private static func releaseRead() {
        Fixture.lock.lock(); Fixture.releaseAuthRead = true; Fixture.lock.unlock()
    }

    private static func changeNative(_ change: String, link: URL, old: URL, fresh: URL, source: URL) throws {
        let manager = Foundation.FileManager.default
        switch change {
        case "retarget", "promote":
            try manager.removeItem(at: link)
            try manager.createSymbolicLink(at: link, withDestinationURL: change == "promote" ? source : fresh)
        case "replace":
            try manager.moveItem(at: old, to: old.appendingPathExtension("retired"))
            try login(old, account: "replacement-native", mode: "file")
        case "mode": try Fixture.codexMode(old, "keyring")
        case "stable": break
        default: throw Failure(description: "Unknown native mutation")
        }
    }

    private static func setupNative(mode: String) throws -> (URL, URL, URL, URL) {
        Fixture.keychainExists = false
        let old = Fixture.root.appendingPathComponent("native-old")
        let fresh = Fixture.root.appendingPathComponent("native-new")
        let link = Fixture.root.appendingPathComponent("native-link")
        let source = ProfileDirectories.codexRoot.appendingPathComponent("incoming")
        try login(old, account: "old-native", mode: mode)
        try login(fresh, account: "new-native", mode: mode)
        try Foundation.FileManager.default.createSymbolicLink(at: link, withDestinationURL: old)
        Fixture.codexHome = link.path
        return (old, fresh, link, source)
    }

    private static func nativeSwitch(mode: String, change: String, late: Bool) async throws {
        let (old, fresh, link, source) = try setupNative(mode: mode)
        try login(source, account: "incoming", mode: "file")
        let original = try AuthSwap$Codex.authData(home: old)
        let newLogin = try AuthSwap$Codex.authData(home: fresh)
        let incoming = try AuthSwap$Codex.authData(home: source)
        pause(source, afterCopyback: late)
        let task = Task.detached { () -> Bool in
            do { try AuthSwap$Codex.activate(columnID: "codex:incoming", home: source); return true }
            catch { return false }
        }
        defer { releaseRead() }
        try await waitForRead()
        try changeNative(change, link: link, old: old, fresh: fresh, source: source)
        releaseRead()
        let succeeded = await task.value
        let previousHome = change == "replace" ? old.appendingPathExtension("retired") : old
        print("SWITCH mode=\(mode) change=\(change) late=\(late) succeeded=\(succeeded)")
        if change == "stable" {
            try expect(succeeded && AuthSwap$Codex.activeColumnID == "codex:incoming",
                       "An unchanged native owner could not switch")
            try expect(try AuthSwap$Codex.authData(home: old) == incoming
                       && AuthSwap$Codex.authData(home: AuthSwap$Codex.stashHome) == original,
                       "A stable switch did not preserve the original login in its backup")
        } else {
            let previous = try change == "mode"
                ? AuthStorage$Codex(home: previousHome, mode: .file).load()?.data
                : AuthSwap$Codex.authData(home: previousHome)
            try expect(previous == original,
                       "A changed native context overwrote the original native credentials")
            try expect(!succeeded && AuthSwap$Codex.activeColumnID == AuthSwap$Codex.defaultColumnID,
                       "A changed native context published a stale switch or active marker")
            if change == "retarget" {
                try expect(try AuthSwap$Codex.authData(home: AuthSwap$Codex.stashHome) != newLogin,
                           "Copyback used an unrelated replacement native login")
            }
        }
        try expect(try AuthSwap$Codex.authData(home: fresh) == newLogin
                   && AuthSwap$Codex.authData(home: source) == incoming,
                   "Switching changed an independent native login or incoming profile")
        try expect(Fixture.refreshCalls == 0, "Switching issued a refresh POST")
        // A failed attempt releases the lock and leaves a later explicit switch usable.
        if change == "retarget" {
            try Foundation.FileManager.default.removeItem(at: link)
            try Foundation.FileManager.default.createSymbolicLink(at: link, withDestinationURL: old)
            try AuthSwap$Codex.activate(columnID: "codex:incoming", home: source)
            try expect(try AuthSwap$Codex.authData(home: AuthSwap$Codex.stashHome) == original,
                       "Retry lost the original native login or retained a failed reservation")
        }
    }

    private static func nativeCreation() throws {
        let (old, _, link, source) = try setupNative(mode: "file")
        try login(source, account: "incoming", mode: "file")
        let original = try AuthSwap$Codex.authData(home: old)
        let retired = old.appendingPathExtension("retired")
        var replacement: Data?
        Fixture.beforeDirectoryCreate = { url in
            guard url.path == old.path || url.path == link.path else { return }
            Fixture.beforeDirectoryCreate = nil
            try Foundation.FileManager.default.moveItem(at: old, to: retired)
            try login(old, account: "replacement-native", mode: "file")
            replacement = try Data(contentsOf: old.appendingPathComponent("auth.json"))
        }
        var succeeded = false
        do { try AuthSwap$Codex.activate(columnID: "codex:incoming", home: source); succeeded = true }
        catch {}
        try expect(replacement != nil, "The directory creation boundary was not reached")
        try expect(try AuthSwap$Codex.authData(home: old) == replacement
                   && AuthSwap$Codex.authData(home: retired) == original && !succeeded,
                   "Directory creation re-adopted a replacement native owner and overwrote its login")
        try expect(AuthSwap$Codex.activeColumnID == AuthSwap$Codex.defaultColumnID,
                   "A refused native creation published the active selection")
    }

    private static func nativeRenewal(mode: String, change: String) async throws {
        let (old, fresh, link, source) = try setupNative(mode: mode)
        try login(source, account: "sleeping", mode: "file", expired: true)
        let original = try AuthSwap$Codex.authData(home: source)
        pause(source)
        let task = Task {
            await Renewal$Codex.shared.renew(columnID: "codex:incoming", home: source, force: false)
        }
        defer { releaseRead() }
        try await waitForRead()
        try changeNative(change, link: link, old: old, fresh: fresh, source: source)
        releaseRead()
        let result = await task.value
        print("RENEW mode=\(mode) change=\(change) posts=\(Fixture.refreshCalls) result=\(result)")
        if change == "stable" {
            try expect(Fixture.refreshCalls == 1 && result == .renewed,
                       "A sleeping independent login no longer renews automatically")
        } else {
            try expect(Fixture.refreshCalls == 0 && result != .renewed,
                       "A changed native context admitted a refresh POST")
            try expect(try AuthSwap$Codex.authData(home: source) == original,
                       "A refused renewal changed the now-native or sleeping login")
            if change == "promote" || change == "retarget" {
                try Foundation.FileManager.default.removeItem(at: link)
                try Foundation.FileManager.default.createSymbolicLink(at: link, withDestinationURL: old)
                let retry = await Renewal$Codex.shared.renew(columnID: "codex:incoming", home: source, force: false)
                try expect(retry == .renewed && Fixture.refreshCalls == 1,
                           "Refused admission stranded a reservation or quarantined an unspent grant")
            }
        }
    }

    @MainActor
    private static func queuedKeychainUsage(replaceOwner: Bool) async throws {
        Fixture.keychainExists = false
        Fixture.manualPollingTimer = true
        let home = ProfileDirectories.codexRoot.appendingPathComponent("queued-keychain")
        let id = AuthSwap$Codex.profileColumnID(home.lastPathComponent)
        let window = "main.primary_window"
        try login(home, account: "queued-keychain", mode: "keyring")
        guard let original = try AuthSwap$Codex.authData(home: home), let owner = DirectoryIdentity.capture(home) else {
            throw Failure(description: "Missing initial Keychain login or profile directory")
        }
        Fixture.usageErrorBody = Data(#"{"rate_limit":{"primary_window":{"used_percent":85,"limit_window_seconds":18000}}}"#.utf8)
        var reachedPublication = false
        let provider = QueuedCodexUsage(beforePublication: {
            guard !reachedPublication else { return }
            if replaceOwner {
                try Foundation.FileManager.default.moveItem(at: home, to: Fixture.root.appendingPathComponent("old-queued-keychain"))
                try Fixture.codexMode(home, "keyring")
            }
            try expect(owner.matches(home) != replaceOwner && AuthSwap$Codex.authData(home: home) == original,
                       "The publication boundary did not preserve Keychain data while checking the physical owner")
            reachedPublication = true
        })
        let store = UsageStore(providers: [.codex: provider], discovery: RoutedUsageDiscovery(accountID: id))
        store.start()
        for _ in 0..<400 {
            if reachedPublication { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try expect(reachedPublication, "The successful usage response never reached its publication check")
        let published = try currentUsageColumn(store, id: id)
        let cached = UsageCache().load(id: id)
        if replaceOwner {
            try expect(!published.hasData && cached == nil && history(id, window).isEmpty && Fixture.notifications.isEmpty,
                       "Queued usage was published after its Keychain-backed directory was replaced")
            Fixture.usageErrorBody = Data(#"{"rate_limit":{"primary_window":{"used_percent":40,"limit_window_seconds":18000}}}"#.utf8)
            store.refreshAll()
            try await waitForUsage(store, id: id, value: 40)
            try expect(history(id, window) == [40] && Fixture.notifications.isEmpty,
                       "The new directory could not establish usage independently")
        } else {
            try expect(published.windows.first?.utilization == 85 && cached?.windows == published.windows
                       && history(id, window) == [85] && Fixture.notifications.count == 1,
                       "The unchanged Keychain owner did not publish its successful result")
        }
        try expect(Fixture.usageCalls == (replaceOwner ? 2 : 1) && Fixture.refreshCalls == 0,
                   "Publication caused an extra usage poll or refresh")
    }

    @MainActor
    private static func usageLogin(codex: Bool, mode: String, change requested: String) async throws {
        let restart = requested.hasPrefix("restart-")
        let change = restart ? String(requested.dropFirst("restart-".count)) : requested
        Fixture.manualPollingTimer = true
        let id: String
        let home: URL
        let provider: any UsageProvider
        let kind: Provider = codex ? .codex : .claude
        let window = codex ? "main.primary_window" : "five_hour"
        if codex {
            Fixture.keychainExists = false
            home = ProfileDirectories.codexRoot.appendingPathComponent("usage-login")
            id = "codex:usage-login"
            try login(home, account: "old-usage", mode: mode)
            guard let original = try AuthSwap$Codex.authData(home: home),
                  let epoch = AuthSwap$Codex.usageLogin(original) else {
                throw Failure(description: "Missing original Codex usage epoch")
            }
            Fixture.seedUsageEpoch(epoch, columnID: id)
            provider = Provider$Codex()
        } else {
            home = Fixture.storageDirectory
            id = "claude:" + Fixture.service
            try Foundation.FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            Fixture.keychainExists = mode == "keyring"
            if Fixture.keychainExists {
                Fixture.keychain = Fixture.claudeLogin("old-usage", expired: false)
                Fixture.discoveredClaudeService = Fixture.service
            } else {
                try JSONSerialization.data(withJSONObject: Fixture.claudeLogin("old-usage", expired: false))
                    .write(to: home.appendingPathComponent(".credentials.json"))
            }
            guard let original = AuthStorage$Claude.credentials(service: Fixture.service) else {
                throw Failure(description: "Missing original Claude usage epoch")
            }
            Fixture.seedClaudeUsageEpoch(original, columnID: id)
            provider = Provider$Claude()
        }
        let owner = DirectoryIdentity.capture(home)
        let seedWindow = LimitWindow(key: window, title: "Usage", utilization: 7, resetsAt: nil)
        _ = UsageHistory().record(columnID: id, window: seedWindow, now: Date().addingTimeInterval(-300))
        var seed = AccountColumn(id: id, provider: kind, profileName: "Usage")
        seed.windows = [LimitWindow(key: window, title: "Usage", utilization: 96, resetsAt: nil)]
        ThresholdNotifier().evaluate(column: seed)
        Fixture.notifications = []
        let metadataOutage = change.hasPrefix("warm-metadata")
        let fileOutage = change == "warm-file-outage"
        let discovery: any AccountDiscovery = metadataOutage || fileOutage ? Discovery$Real() : RoutedUsageDiscovery(accountID: id)
        let store = UsageStore(providers: [kind: provider], discovery: discovery)
        store.setCustomName("Preserved name", for: id)
        store.setHidden(id, hidden: true)
        store.start()
        try await waitForUsage(store, id: id, value: 12)
        try expect(history(id, window) == [7, 12] && Fixture.refreshCalls == 0,
                   "The first completed production poll did not establish the original usage epoch")

        if fileOutage {
            try checkUsageFileOutage(store, id: id, window: window, home: home, codex: codex)
            return
        } else if metadataOutage {
            try checkUsageMetadataOutage(store, id: id, window: window, home: home, codex: codex,
                                         logout: change == "warm-metadata-logout",
                                         fallback: change == "warm-metadata-fallback")
            return
        } else if change.hasPrefix("warm-") {
            try await checkWarmUsage(store, id: id, window: window, home: home, mode: mode,
                                     codex: codex, phase: String(change.dropFirst("warm-".count)))
            return
        }

        if change == "denied" {
            // Even a readable fallback with the same tokens cannot prove who
            // owns the preferred Keychain login while selected reads are denied.
            if codex {
                guard let credentials = Fixture.codexKeychain[Fixture.codexKey(home)] else {
                    throw Failure(description: "Missing preferred Codex login")
                }
                try credentials.write(to: home.appendingPathComponent("auth.json"))
            } else {
                try JSONSerialization.data(withJSONObject: Fixture.keychain)
                    .write(to: home.appendingPathComponent(".credentials.json"))
            }
        } else if change == "unowned" {
            UserDefaults.standard.removeObject(forKey: "usageLoginEpochs")
        } else if change != "stable" {
            if codex {
                if change == "renew" {
                    let result = await Renewal$Codex.shared.renew(columnID: id, home: home, force: true)
                    try expect(result == .renewed, "The continuing Codex session did not renew")
                } else if change == "metadata" {
                    var root = try JSONSerialization.jsonObject(with: AuthSwap$Codex.authData(home: home)!) as! [String: Any]
                    root["last_refresh"] = "metadata-only"
                    let storage = try AuthStorage$Codex(home: home)
                    try storage.save(JSONSerialization.data(withJSONObject: root), backend: mode == "auto-file" ? .file : nil)
                } else {
                    try login(home, account: "new-usage", mode: mode, expired: change == "reauth")
                    if change == "reauth" {
                        var root = try JSONSerialization.jsonObject(with: AuthSwap$Codex.authData(home: home)!) as! [String: Any]
                        var tokens = root["tokens"] as! [String: Any]
                        tokens.removeValue(forKey: "refresh_token")
                        root["tokens"] = tokens
                        try AuthStorage$Codex(home: home).save(JSONSerialization.data(withJSONObject: root),
                                                              backend: mode == "auto-file" ? .file : nil)
                    }
                }
            } else {
                let name = change == "renew" || change == "metadata" ? "old-usage" : "new-usage"
                var credentials = Fixture.claudeLogin(name, expired: change == "renew" || change == "reauth")
                if change == "metadata" { credentials["unknown"] = "new-metadata" }
                if change == "reauth" {
                    var oauth = credentials["claudeAiOauth"] as! [String: Any]
                    oauth.removeValue(forKey: "refreshToken")
                    credentials["claudeAiOauth"] = oauth
                }
                if mode == "keyring" { Fixture.keychain = credentials }
                else {
                    try JSONSerialization.data(withJSONObject: credentials)
                        .write(to: home.appendingPathComponent(".credentials.json"))
                }
            }
        }
        try expect(DirectoryIdentity.capture(home) == owner, "Usage mutation replaced its physical directory")
        if !codex && change == "renew" {
            Fixture.usageStatus = 401
            store.refreshAll()
            for _ in 0..<400 {
                if case .reauth = store.columns.first?.status { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try expect(Fixture.refreshCalls == 0, "Claude refreshed before its live token was rejected")
        }
        Fixture.usageErrorBody = Data(#"{"five_hour":{"utilization":85},"rate_limit":{"primary_window":{"used_percent":85,"limit_window_seconds":18000}}}"#.utf8)
        Fixture.usageStatus = change == "failure" ? 429 : 200
        if restart {
            let snapshot: [String: Any] = ["defaults": UserDefaults.standard.dictionaryRepresentation(),
                                           "claude": Fixture.keychain, "codex": Fixture.codexKeychain]
            let file = Fixture.root.appendingPathComponent("usage-restart.plist")
            try PropertyListSerialization.data(fromPropertyList: snapshot, format: .binary, options: 0).write(to: file)
            let child = Foundation.Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["usage-child", Fixture.root.path, codex ? "codex" : "claude", mode, change]
            let output = Pipe()
            child.standardOutput = output
            child.standardError = output
            try child.run()
            child.waitUntilExit()
            let text = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            try expect(child.terminationStatus == 0, "A fresh process violated usage login ownership: " + text)
            return
        }
        store.rediscover(force: true)
        store.refreshAll()
        if change == "failure" || change == "reauth" {
            for _ in 0..<400 {
                if case .waiting = store.columns.first?.status { break }
                if case .reauth = store.columns.first?.status { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try expect(store.columns.first?.windows.isEmpty == true
                       && UsageCache().load(id: id) == nil && history(id, window).isEmpty,
                       "A replacement login's error retained the old account's usage/cache/history")
        } else {
            try await waitForUsage(store, id: id, value: 85)
            let replaced = change == "replace"
            print("USAGE codex=\(codex) mode=\(mode) change=\(change) history=\(history(id, window)) notifications=\(Fixture.notifications.count)")
            try expect(history(id, window) == (replaced ? [85] : [7, 12, 85]),
                       "A new login inherited another account's history, or the same session lost its history")
            try expect(Fixture.notifications.count == (replaced ? 1 : 0),
                       "A new login inherited fired thresholds, or a continuing session notified twice")
            try expect(Fixture.refreshCalls == (change == "renew" ? 1 : 0),
                       "Usage issued an unexpected refresh POST")
        }
        try expect(store.customNames[id] == "Preserved name" && store.hidden.contains(id),
                   "Retiring usage removed the user's name or visibility preference")
    }

    @MainActor
    private static func checkUsageFileOutage(_ store: UsageStore, id: String, window: String,
                                             home: URL, codex: Bool) throws {
        let previous = try currentUsageColumn(store, id: id)
        let defaults = UserDefaults.standard
        let epochs = defaults.dictionary(forKey: "usageLoginEpochs") as? [String: String]
        let thresholds = defaults.dictionary(forKey: "notifiedThresholds") as? [String: String]
        var outages: [(URL, mode_t)] = [(home, 0), (home, 0o111)]
        if codex {
            let config = home.appendingPathComponent("config.toml")
            let manager = Foundation.FileManager.default
            try manager.removeItem(at: config)
            try manager.createSymbolicLink(at: config, withDestinationURL: home.appendingPathComponent("missing.toml"))
            store.rediscover(force: true)
            try expect(try currentUsageColumn(store, id: id).updatedAt == previous.updatedAt,
                       "A missing configuration symlink target changed the default file login")
            outages.append((ProfileDirectories.codexRoot, 0o111))
        }
        for (directory, permissions) in outages {
            try expect(chmod(directory.path, permissions) == 0, "Could not restrict the fixture directory")
            defer { _ = chmod(directory.path, 0o700) }
            store.refreshStale()
            let unavailable = try currentUsageColumn(store, id: id)
            try expect(unavailable.status == .unavailable && !unavailable.hasData && store.account(for: id) == nil,
                       "Restricted profile was removed, published or remained actionable")
            try expect(UsageCache().load(id: id)?.updatedAt == previous.updatedAt && history(id, window) == [7, 12]
                       && defaults.dictionary(forKey: "usageLoginEpochs") as? [String: String] == epochs
                       && defaults.dictionary(forKey: "notifiedThresholds") as? [String: String] == thresholds,
                       "Restricted access retired the existing login's usage state")
            try expect(chmod(directory.path, 0o700) == 0, "Could not restore the fixture directory")
            store.rediscover(force: true)
            let restored = try currentUsageColumn(store, id: id)
            try expect(restored.status == .ok && restored.fromCache && restored.windows == previous.windows
                       && history(id, window) == [7, 12] && Fixture.usageCalls == 1,
                       "The same login did not recover its cache after access returned")
        }
        let file = home.appendingPathComponent(codex ? "auth.json" : ".credentials.json")
        try Foundation.FileManager.default.removeItem(at: file)
        store.rediscover(force: true)
        try expect(!store.columns.contains { $0.id == id } && UsageCache().load(id: id) == nil
                   && history(id, window).isEmpty,
                   "Confirmed file removal did not retire usage")
    }

    @MainActor
    private static func openPanelDuringCodexRead() async throws {
        Fixture.keychainExists = false
        let id = "codex:panel-usage"
        let home = ProfileDirectories.codexRoot.appendingPathComponent("panel-usage")
        try login(home, account: "panel-usage", mode: "file")
        let store = UsageStore(providers: [:], discovery: Discovery$Real())
        store.rediscover(force: true)
        try expect(store.account(for: id) != nil, "Missing initial Codex account")
        guard let snapshot = try AuthSwap$Codex.authSnapshot(columnID: id, home: home) else {
            throw Failure(description: "Missing initial Codex snapshot")
        }
        let owner = AuthSwap$Codex.loginOwner(columnID: id, home: home)
        pause(home)
        let reader = Task.detached { try AuthSwap$Codex.authData(columnID: id, home: home) }
        defer { releaseRead() }
        try await waitForRead()
        let finished = DispatchSemaphore(value: 0)
        let timeout = Task.detached {
            let result = finished.wait(timeout: .now() + 2)
            releaseRead()
            return result == .success
        }
        store.refreshStale()
        var deferredProofs = 0
        do { _ = try AuthSwap$Codex.isCurrent(snapshot, columnID: id, home: home) }
        catch AuthSwap$Codex.Failure.busy { deferredProofs += 1 }
        do { _ = try AuthSwap$Codex.isCurrent(owner, columnID: id, home: home) }
        catch AuthSwap$Codex.Failure.busy { deferredProofs += 1 }
        finished.signal()
        let returnedBeforeRelease = await timeout.value
        try expect(returnedBeforeRelease, "The panel or publication proof waited for a Codex credential read")
        try expect(deferredProofs == 2, "Contention was treated as a definitive result of the publication proof")
        try expect(try currentUsageColumn(store, id: id).status == .unavailable && store.account(for: id) == nil,
                   "A deferred Codex scan dropped the account or left it actionable")
        _ = try await reader.value
        store.rediscover(force: true)
        try expect(store.account(for: id) != nil, "Discovery did not recover after the Codex read")
    }

    @MainActor
    private static func hideUnavailableRelogin(warm: Bool = false) async throws {
        Fixture.keychainExists = false
        Fixture.manualPollingTimer = true
        let id = "codex:expired"
        let home = ProfileDirectories.codexRoot.appendingPathComponent("expired")
        try login(home, account: "expired", mode: "keyring")
        let provider: UsageProvider = warm ? Provider$Codex() : ExpiredUsage()
        let problem: ColumnStatus = warm ? .failed(L.t("error.http", 503)) : .reauth("Sign in again")
        let store = UsageStore(providers: [.codex: provider], discovery: Discovery$Real())
        store.start()
        func waitForProblem(_ message: String) async throws {
            for _ in 0..<400 {
                if try currentUsageColumn(store, id: id).status == problem { return }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            throw Failure(description: message)
        }
        if warm {
            try await waitForUsage(store, id: id, value: 12)
            Fixture.usageStatus = 503
            store.refreshAll()
        }
        try await waitForProblem("The initial poll did not display the expected error")
        guard let tick = Fixture.pollingTick else { throw Failure(description: "Missing scheduler tick") }
        Fixture.denyCodexMetadata = !warm
        Fixture.denyCodexRead = warm
        store.rediscover(force: true)
        try expect(try currentUsageColumn(store, id: id).status == .unavailable,
                   "Temporary unavailability left the old error visible")
        if warm {
            // Metadata still lists the account, but the usage owner is unreadable.
            let reads = Fixture.codexSecretReads
            tick()
            try await Task.sleep(nanoseconds: 50_000_000)
            try expect(Fixture.codexSecretReads == reads, "The recheck ran before the owner was readable")
        }
        Fixture.denyCodexRead = false
        Fixture.denyCodexMetadata = false
        store.rediscover(force: true)
        tick()
        // A fresh cache and the previous poll deadline must not hide the error.
        try await waitForProblem("The recovered profile did not recheck the error promptly")
        if warm {
            try expect(try currentUsageColumn(store, id: id).fromCache && Fixture.usageCalls == 3,
                       "Recovery did not preserve cached data or ran more than one recheck")
        }
    }

    @MainActor
    private static func claudePollingPrivacy(resumeDuringPoll: Bool) async throws {
        let id = "claude:" + Fixture.service
        Fixture.manualPollingTimer = true
        Fixture.discoveredClaudeService = Fixture.service
        Fixture.keychain = Fixture.claudeLogin("expired-for-poll", expired: true)
        try Foundation.FileManager.default.createDirectory(at: Fixture.oauthDirectory, withIntermediateDirectories: true)
        Fixture.response = .heldRenewed
        defer { Fixture.releaseRefresh() }
        let provider = Provider$Claude()
        let probe = UsageCompletionProbe(provider)

        try expect(Provider$Claude.isPollingEnabled, "Polling should be enabled for existing installations")
        let store = UsageStore(providers: [.claude: provider], discovery: Discovery$Real())
        store.setPollingEnabled(false, for: .claude)
        let restarted = UsageStore(providers: [.claude: probe], discovery: Discovery$Real())
        restarted.start()
        restarted.refreshAll()
        restarted.refreshStale()
        Fixture.pollingTick?()
        if let account = restarted.account(for: id) { _ = await provider.fetch(account) }
        try expect(try currentUsageColumn(restarted, id: id).status == .paused
                   && Fixture.refreshCalls == 0 && Fixture.usageCalls == 0,
                   "Disabled polling reached the usage or OAuth endpoint")

        restarted.setPollingEnabled(true, for: .claude)
        for _ in 0..<400 {
            if Fixture.refreshCalls > 0 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try expect(Fixture.refreshCalls == 1 && Fixture.usageCalls == 0
                   && Fixture.claudeRefreshHeaders["Accept-Language"] == "*"
                   && Fixture.claudeRefreshHeaders["User-Agent"] == "Notchlimits",
                   "The resumed refresh sent extra metadata or did not start")
        restarted.setPollingEnabled(false, for: .claude)
        if resumeDuringPoll {
            Fixture.onDeniedUsage = { restarted.setPollingEnabled(true, for: .claude) }
        }
        Fixture.releaseRefresh()
        for _ in 0..<400 {
            if await probe.completed == 1 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        Fixture.onDeniedUsage = nil
        let completed = await probe.completed
        try expect(completed == 1 && AuthStorage$Claude.parse(Fixture.keychain)?.refreshToken == "synthetic-rotated"
                   && Fixture.usageCalls == 0, "Pausing lost a rotated token or sent a follow-up usage request")

        if resumeDuringPoll {
            try expect(Provider$Claude.isPollingEnabled, "The rejected GET did not trigger resumption")
        } else {
            restarted.setPollingEnabled(true, for: .claude)
        }
        for _ in 0..<400 {
            if restarted.columns.first(where: { $0.id == id })?.windows.first?.utilization == 12 { break }
            Fixture.pollingTick?()
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await waitForUsage(restarted, id: id, value: 12)
        try expect(Fixture.refreshCalls == 1 && Fixture.usageCalls == 1
                   && Fixture.claudeUsageHeaders["Accept-Language"] == "*"
                   && Fixture.claudeUsageHeaders["User-Agent"]?.hasPrefix("claude-code/") == true
                   && Fixture.claudeUsageHeaders["Authorization"]?.hasPrefix("Bearer ") == true,
                   "Resuming did not fetch once with the expected usage headers")
    }

    @MainActor
    private static func codexPollingPrivacy(phase: String) async throws {
        let id = "codex:privacy"
        let home = ProfileDirectories.codexRoot.appendingPathComponent("privacy")
        Fixture.keychainExists = false
        Fixture.manualPollingTimer = true
        try login(home, account: "privacy", mode: "file", expired: true)
        let original = Renewal$Codex.refreshToken(home.appendingPathComponent("auth.json"))
        let provider = Provider$Codex()
        let probe = UsageCompletionProbe(provider)
        let store = UsageStore(providers: [.codex: provider], discovery: Discovery$Real())
        try expect(Provider$Codex.isPollingEnabled && original != nil, "Polling should be enabled for existing installations")
        store.setPollingEnabled(false, for: .codex)
        let restarted = UsageStore(providers: [.codex: probe], discovery: Discovery$Real())
        restarted.start()
        restarted.refreshAll()
        restarted.refreshStale()
        Fixture.pollingTick?()
        guard let account = restarted.account(for: id) else { throw Failure(description: "Missing sleeping profile") }
        _ = await provider.fetch(account)
        _ = await Renewal$Codex.shared.renew(columnID: id, home: home, force: true)
        try expect(try currentUsageColumn(restarted, id: id).status == .paused
                   && Fixture.refreshCalls == 0 && Fixture.usageCalls == 0,
                   "Disabled Codex polling started a usage request or OAuth renewal")

        if phase == "before-send" {
            Provider$Codex.isPollingEnabled = true
            var pausedAtAdmission = false
            Fixture.beforeDefaultsSynchronization = {
                guard !(UserDefaults.standard.dictionary(forKey: "codexRefreshAttempts") ?? [:]).isEmpty else { return }
                Fixture.beforeDefaultsSynchronization = nil
                Provider$Codex.isPollingEnabled = false
                pausedAtAdmission = true
            }
            _ = await Renewal$Codex.shared.renew(columnID: id, home: home, force: true)
            try expect(pausedAtAdmission && Fixture.refreshCalls == 0
                       && (UserDefaults.standard.dictionary(forKey: "codexRefreshAttempts") ?? [:]).isEmpty
                       && Renewal$Codex.refreshToken(home.appendingPathComponent("auth.json")) == original,
                       "Pausing before POST sent or quarantined an unspent grant")
        } else {
            Fixture.response = .heldRenewed
            defer { Fixture.releaseRefresh() }
            restarted.setPollingEnabled(true, for: .codex)
            for _ in 0..<400 {
                if Fixture.refreshCalls > 0 { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try expect(Fixture.refreshCalls == 1 && Fixture.usageCalls == 0, "Expected a single waiting OAuth request")
            restarted.setPollingEnabled(false, for: .codex)
            if phase == "resume-after-denied-get" {
                Fixture.onDeniedUsage = {
                    restarted.setPollingEnabled(true, for: .codex)
                }
            }
            Fixture.releaseRefresh()
            // The rotated file can become readable before the first poll has finished.
            for _ in 0..<400 {
                if await probe.completed == 1 { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            Fixture.onDeniedUsage = nil
            let completed = await probe.completed
            try expect(completed == 1
                       && Renewal$Codex.refreshToken(home.appendingPathComponent("auth.json")) == "synthetic-rotated"
                       && Fixture.usageCalls == 0, "Pausing lost a rotated token or sent a follow-up usage request")
        }

        if phase == "resume-after-denied-get" {
            try expect(Provider$Codex.isPollingEnabled, "The rejected GET did not trigger resumption")
        } else {
            restarted.setPollingEnabled(true, for: .codex)
        }
        for _ in 0..<400 {
            if restarted.columns.first(where: { $0.id == id })?.windows.first?.utilization == 12 { break }
            Fixture.pollingTick?()
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await waitForUsage(restarted, id: id, value: 12)
        try expect(Fixture.refreshCalls == 1 && Fixture.usageCalls == 1
                   && Fixture.codexRefreshHeaders["Accept-Language"] == "*"
                   && Fixture.codexRefreshHeaders["User-Agent"] == "Notchlimits"
                   && Fixture.codexUsageHeaders["Accept-Language"] == "*"
                   && Fixture.codexUsageHeaders["User-Agent"]?.hasPrefix("codex_cli_rs/") == true
                   && Fixture.codexUsageHeaders["ChatGPT-Account-ID"] == "privacy",
                   "Codex resumed with the wrong account, token, or request metadata")
    }

    @MainActor
    private static func preserveUsageBackoff() async throws {
        Fixture.keychainExists = false
        Fixture.manualPollingTimer = true
        Fixture.usageStatus = 429
        let id = "codex:backoff"
        let home = ProfileDirectories.codexRoot.appendingPathComponent("backoff")
        try login(home, account: "backoff", mode: "keyring")
        let store = UsageStore(providers: [.codex: Provider$Codex()], discovery: Discovery$Real())
        store.start()
        for _ in 0..<400 {
            if case .waiting = try currentUsageColumn(store, id: id).status { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let waiting = try currentUsageColumn(store, id: id).status
        guard case .waiting = waiting else { throw Failure(description: "The first poll did not trigger backoff") }
        Fixture.denyCodexMetadata = true
        store.rediscover(force: true)
        try expect(try currentUsageColumn(store, id: id).status == .unavailable, "The profile did not become unavailable")
        Fixture.denyCodexMetadata = false
        store.refreshStale()
        try await Task.sleep(nanoseconds: 50_000_000)
        try expect(try currentUsageColumn(store, id: id).status == waiting && Fixture.usageCalls == 1,
                   "Reopening the recovered profile discarded its backoff deadline")
    }

    @MainActor
    private static func preserveManagedClaudeUsage() async throws {
        Fixture.manualPollingTimer = true
        let manager = Foundation.FileManager.default
        let root = ProfileDirectories.claudeRoot
        let home = root.appendingPathComponent("work")
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        try manager.createDirectory(at: Fixture.storageDirectory, withIntermediateDirectories: true)
        let service = AuthStorage$Claude.profileService(forConfigPath: home.path)
        Fixture.claudeEntries = [service: Fixture.claudeLogin("managed", expired: false)]
        let id = "claude:" + service
        let store = UsageStore(providers: [.claude: Provider$Claude()], discovery: Discovery$Real())
        store.start()
        try await waitForUsage(store, id: id, value: 12)
        let previous = try currentUsageColumn(store, id: id)
        try expect(chmod(root.path, 0o111) == 0, "Could not restrict the managed Claude inventory")
        defer { _ = chmod(root.path, 0o700) }
        store.rediscover(force: true)
        try expect(try currentUsageColumn(store, id: id).status == .unavailable && store.account(for: id) == nil,
                   "A listed Keychain login adopted the primary route after inventory access failed")
        try expect(UsageCache().load(id: id)?.updatedAt == previous.updatedAt && history(id, "five_hour") == [12],
                   "Incomplete inventory retired the managed Keychain login's usage")
        try expect(chmod(root.path, 0o700) == 0, "Could not restore the managed Claude inventory")
        store.rediscover(force: true)
        let restored = try currentUsageColumn(store, id: id)
        try expect(restored.fromCache && restored.windows == previous.windows && history(id, "five_hour") == [12],
                   "Managed Claude usage did not recover when the inventory returned")
    }

    @MainActor
    private static func removeCLILogin(kimi: Bool) throws {
        Fixture.keychainExists = false
        let manager = Foundation.FileManager.default
        let home = ProfileDirectories.home
        let profile = home.appendingPathComponent(kimi ? ".kimi-code" : ".grok")
        let directory = kimi ? profile.appendingPathComponent("credentials") : profile
        let names = kimi ? ["kimi-code.json", "kimi-code-work.json"] : ["auth.json"]
        let selected = names.map { directory.appendingPathComponent($0) }
        let peer = home.appendingPathComponent(kimi ? ".kimi-code-profiles/peer/credentials/kimi-code.json"
                                                   : ".grok-profiles/peer/auth.json")
        let retained = [peer, profile.appendingPathComponent("config.toml"), directory.appendingPathComponent("other.json")]
        for file in selected + retained {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: file)
        }

        let provider: Provider = kimi ? .kimi : .grok
        let store = UsageStore(providers: [:], discovery: Discovery$Real())
        store.rediscover(force: true)
        guard let account = store.discoveredAccounts.first(where: { $0.provider == provider && $0.profileName == "main" }) else {
            throw Failure(description: "Could not discover the CLI login")
        }
        let menu = RegressionProfileMenu(store: store)
        menu.beforeConfirmation = { try! Data("{\"replacement\": true}".utf8).write(to: selected[0], options: .atomic) }
        menu.remove(column: account.id)
        try expect(menu.failure != nil && selected.allSatisfy { manager.fileExists(atPath: $0.path) },
                   "A confirmation removed credentials that had since been replaced")

        let window = LimitWindow(key: "usage", title: "Usage", utilization: 50, resetsAt: nil)
        var cached = AccountColumn(id: account.id, provider: provider, profileName: account.profileName)
        cached.windows = [window]
        cached.updatedAt = Date()
        UsageCache().save(cached)
        _ = UsageHistory().record(columnID: account.id, window: window, now: Date())
        menu.beforeConfirmation = {}
        menu.failure = nil
        menu.remove(column: account.id)
        store.rediscover(force: true)
        try expect(menu.failure == nil && selected.allSatisfy { !manager.fileExists(atPath: $0.path) }
                   && retained.allSatisfy { manager.fileExists(atPath: $0.path) },
                   "Removal did not restrict itself to the selected credentials")
        try expect(store.account(for: account.id) == nil && !store.columns.contains { $0.id == account.id }
                   && store.discoveredAccounts.contains { $0.provider == provider && $0.profileName == "peer" }
                   && UsageCache().load(id: account.id) == nil && history(account.id, window.key).isEmpty,
                   "Rediscovery retained the removed account or lost its peer")
    }

    @MainActor
    private static func replayCLIRemoval(phase: String) throws {
        Fixture.keychainExists = false
        let manager = Foundation.FileManager.default
        let home = ProfileDirectories.home
        let directory = home.appendingPathComponent(".kimi-code/credentials")
        let first = directory.appendingPathComponent("kimi-code-work.json")
        let second = directory.appendingPathComponent("kimi-code.json")
        let peer = home.appendingPathComponent(".kimi-code-profiles/peer/credentials/kimi-code.json")
        let original = Data("{\"login\":\"original\"}".utf8)
        let replacement = Data("{\"login\":\"replacement\"}".utf8)
        let checkpoint = home.appendingPathComponent("cli-removal-defaults.plist")
        let window = LimitWindow(key: "usage", title: "Usage", utilization: 50, resetsAt: nil)
        let retiredName = "Previous login"
        let replayWithReplacement = phase == "commit-replay" || phase == "prepare-replacement-replay"

        if !phase.hasSuffix("-replay") {
            for file in [first, second, peer] {
                try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try original.write(to: file)
            }
        }
        if replayWithReplacement {
            let replaced = phase == "commit-replay" ? second : first
            try expect(!manager.fileExists(atPath: replaced.path),
                       "The cut left the selected credential at its live path")
            try replacement.write(to: replaced)
            let data = try Data(contentsOf: checkpoint)
            guard let defaults = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                throw Failure(description: "Invalid CLI removal defaults checkpoint")
            }
            for (key, value) in defaults { UserDefaults.standard.set(value, forKey: key) }
        }

        let store = UsageStore(providers: [:], discovery: Discovery$Real())
        if replayWithReplacement {
            let names = UserDefaults.standard.dictionary(forKey: "columnNames") as? [String: String]
            guard let id = names?.first(where: { $0.value == retiredName })?.key else {
                throw Failure(description: "Missing retired CLI preferences at restart")
            }
            try expect(store.hasHiddenColumns && UsageCache().load(id: id) != nil && history(id, window.key) == [50],
                       "The restart did not load the retired login's persisted state")
        }
        store.rediscover(force: true)
        guard let account = store.discoveredAccounts.first(where: { $0.provider == .kimi && $0.profileName == "main" }) else {
            throw Failure(description: "Could not discover the original, restored or replacement CLI login")
        }
        func repairFiles() throws -> [String] {
            try manager.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(".notchlimits-") }
        }

        switch phase {
        case "prepare-replay":
            try expect(try Data(contentsOf: first) == original && Data(contentsOf: second) == original,
                       "Prepared recovery did not restore both original credentials")
        case "commit-replay", "prepare-replacement-replay":
            if phase == "commit-replay" {
                try expect(try Data(contentsOf: second) == replacement && !manager.fileExists(atPath: first.path),
                           "Committed recovery changed a newer login or restored the retired credentials")
            } else {
                try expect(try Data(contentsOf: first) == replacement && Data(contentsOf: second) == original,
                           "Prepared recovery changed a newer login or its untouched sibling")
            }
            let current = try currentUsageColumn(store, id: account.id)
            try expect(!store.hasHiddenColumns && current.customName == nil && current.windows.isEmpty
                       && UsageCache().load(id: account.id) == nil && history(account.id, window.key).isEmpty,
                       "A replacement login inherited the retired account's persisted state")
        case "prepare-cut", "commit-cut", "prepare-replacement-cut", "unlink-fails":
            if phase == "commit-cut" || phase == "prepare-replacement-cut" {
                var cached = AccountColumn(id: account.id, provider: account.provider, profileName: account.profileName)
                cached.windows = [window]
                cached.updatedAt = Date()
                UsageCache().save(cached)
                _ = UsageHistory().record(columnID: account.id, window: window, now: Date())
                store.setCustomName(retiredName, for: account.id)
                store.setHidden(account.id, hidden: true)
                // The fixture models UserDefaults in memory, so carry its pre-crash values across processes.
                let values = UserDefaults.standard.dictionaryRepresentation()
                let data = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
                try data.write(to: checkpoint)
            }
            CLIRepairFault.scenario = phase == "prepare-replacement-cut" ? "prepare-cut" : phase
            defer { CLIRepairFault.scenario = "" }
            let menu = RegressionProfileMenu(store: store)
            menu.remove(column: account.id)
            guard phase == "unlink-fails" else { throw Failure(description: "The removal cut was not reached") }
            try expect(menu.failure != nil && !manager.fileExists(atPath: first.path) && !manager.fileExists(atPath: second.path),
                       "The second unlink fault did not reach committed cleanup")
            try expect(try repairFiles().filter({ $0.hasPrefix(".notchlimits-removed-") }).count == 1,
                       "Committed cleanup did not retain its remaining credential for retry")
            try expect(try currentUsageColumn(store, id: account.id).status == .unavailable,
                       "Discovery treated an incomplete removal as a proven logout")
            CLIRepairFault.scenario = ""
            store.rediscover(force: true)
            try expect(!store.columns.contains { $0.id == account.id },
                       "Completed cleanup did not retire the removed account")
        default:
            throw Failure(description: "Unknown CLI replay phase")
        }

        try expect(try repairFiles().isEmpty, "Completed replay left staged credentials or a receipt")
        try expect(try Data(contentsOf: peer) == original
                   && store.discoveredAccounts.contains { $0.provider == .kimi && $0.profileName == "peer" },
                   "CLI removal replay changed an independent profile")
    }

    @MainActor
    private static func removeSymlinkedCLILogin(kimi: Bool) throws {
        Fixture.keychainExists = false
        let manager = Foundation.FileManager.default
        let home = ProfileDirectories.home
        let link = home.appendingPathComponent(kimi ? ".kimi-code/credentials" : ".grok")
        let originalDirectory = home.appendingPathComponent(kimi ? "original-storage" : ".grok-profiles/alias")
        let replacementDirectory = home.appendingPathComponent("replacement-storage")
        let name = kimi ? "kimi-code.json" : "auth.json"
        let original = originalDirectory.appendingPathComponent(name)
        let replacement = replacementDirectory.appendingPathComponent(name)
        let originalData = Data("{\"login\":\"original\"}".utf8)
        let replacementData = Data("{\"login\":\"replacement\"}".utf8)
        for directory in [link.deletingLastPathComponent(), originalDirectory, replacementDirectory] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try originalData.write(to: original)
        try replacementData.write(to: replacement)
        try manager.createSymbolicLink(at: link, withDestinationURL: originalDirectory)
        if kimi {
            let alias = home.appendingPathComponent(".kimi-code-profiles/alias/credentials")
            try manager.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: alias, withDestinationURL: originalDirectory)
        }

        let provider: Provider = kimi ? .kimi : .grok
        let store = UsageStore(providers: [:], discovery: Discovery$Real())
        store.rediscover(force: true)
        let accounts = store.discoveredAccounts.filter { $0.provider == provider }
        guard accounts.count == 1, let account = accounts.first, account.profileName == "main" else {
            throw Failure(description: "The symbolic link did not produce exactly one discovered CLI account")
        }
        func retarget(to directory: URL) throws {
            try manager.removeItem(at: link)
            try manager.createSymbolicLink(at: link, withDestinationURL: directory)
        }

        let menu = RegressionProfileMenu(store: store)
        var retargeted = false
        menu.beforeConfirmation = {
            do {
                try retarget(to: replacementDirectory)
                retargeted = true
            } catch {}
        }
        menu.remove(column: account.id)
        try expect(retargeted && menu.failure != nil, "A confirmation succeeded after the CLI alias was retargeted")
        try expect(try Data(contentsOf: original) == originalData && Data(contentsOf: replacement) == replacementData,
                   "Retargeting the alias caused the old or new login to be removed")

        try retarget(to: originalDirectory)
        store.rediscover(force: true)
        menu.beforeConfirmation = {}
        menu.failure = nil
        menu.remove(column: account.id)
        try expect(menu.failure == nil && !manager.fileExists(atPath: original.path)
                   && !store.discoveredAccounts.contains { $0.provider == provider },
                   "A stable CLI alias did not remove its selected account")
        try expect(try Data(contentsOf: replacement) == replacementData
                   && manager.destinationOfSymbolicLink(atPath: link.path) == originalDirectory.path,
                   "Removing a login also removed the alias or touched the other target")
    }

    @MainActor
    private static func removeCLILoginDuringPoll(mode: String, kimi: Bool) async throws {
        Fixture.keychainExists = false
        let manager = Foundation.FileManager.default
        let provider: Provider = kimi ? .kimi : .grok
        let path = kimi ? ".kimi-code/credentials/kimi-code.json" : ".grok/auth.json"
        let home = ProfileDirectories.home
        let credential = home.appendingPathComponent(path)
        let directory = credential.deletingLastPathComponent()
        let original = home.appendingPathComponent("original-storage")
        let replacement = home.appendingPathComponent("replacement-storage")
        try manager.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        if mode == "retarget" {
            try manager.createDirectory(at: original, withIntermediateDirectories: true)
            try manager.createDirectory(at: replacement, withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: directory, withDestinationURL: original)
        } else {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let previous = Data("{}".utf8)
        let refreshed = Data("{\"refreshed\": true}".utf8)
        try previous.write(to: credential)

        let poller = PausedCLIUsage()
        defer { poller.finishFirstPoll() }
        let store = UsageStore(providers: [provider: poller], discovery: Discovery$Real())
        store.refreshStale()
        guard let account = store.discoveredAccounts.first(where: { $0.provider == provider }) else {
            throw Failure(description: "Could not discover the CLI login")
        }
        func waitFor(_ description: String, _ condition: () -> Bool) async throws {
            for _ in 0..<400 {
                if condition() { return }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            throw Failure(description: description)
        }
        try await waitFor("Panel open did not start the CLI poll") { poller.fetchCount == 1 }

        // Discovery can drop and recreate the column while its process remains active.
        try manager.removeItem(at: credential)
        store.rediscover(force: true)
        try expect(store.account(for: account.id) == nil, "Discovery kept the missing CLI login")
        try previous.write(to: credential)
        store.rediscover(force: true)

        let menu = RegressionProfileMenu(store: store)
        if mode == "cancel" { menu.confirmationResponse = .alertSecondButtonReturn }
        var showedConfirmation = false
        var confirmedAfterRefresh = false
        menu.beforeConfirmation = {
            showedConfirmation = true
            confirmedAfterRefresh = (try? Data(contentsOf: credential)) == refreshed
            store.refreshAll()
        }
        menu.remove(column: account.id)
        try expect(menu.accountConfirmationPending && menu.failure == nil,
                   "Removal did not wait for the active CLI process")
        if mode == "replace" {
            try manager.moveItem(at: directory, to: original)
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        } else if mode == "retarget" {
            try manager.removeItem(at: directory)
            try manager.createSymbolicLink(at: directory, withDestinationURL: replacement)
        }
        try refreshed.write(to: credential, options: .atomic)
        poller.finishFirstPoll()
        try await waitFor("The CLI removal dialog did not finish") { !menu.accountConfirmationPending }
        if mode == "replace" || mode == "retarget" {
            try expect(menu.failure != nil && !showedConfirmation, "Removal accepted a replacement CLI directory")
            try expect(try Data(contentsOf: credential) == refreshed
                       && Data(contentsOf: original.appendingPathComponent(credential.lastPathComponent)) == previous,
                       "Removal changed the original or replacement CLI login")

            store.rediscover(force: true)
            menu.failure = nil
            menu.beforeConfirmation = {}
            menu.remove(column: account.id)
            try await waitFor("The replacement CLI removal dialog did not finish") { !menu.accountConfirmationPending }
            let preserved = try Data(contentsOf: original.appendingPathComponent(credential.lastPathComponent))
            try expect(menu.failure == nil && !manager.fileExists(atPath: credential.path) && preserved == previous,
                       "A fresh selection could not remove the replacement independently")
            return
        }
        try expect(confirmedAfterRefresh && menu.failure == nil,
                   "Removal did not capture the CLI credentials after the poll drained")

        if mode == "cancel" {
            try expect(try Data(contentsOf: credential) == refreshed, "Cancellation removed CLI credentials")
            store.refreshAll()
            try await waitFor("Cancel left subsequent CLI polls paused") { poller.fetchCount == 2 }
        } else {
            try expect(!manager.fileExists(atPath: credential.path) && store.account(for: account.id) == nil,
                       "A new poll during confirmation blocked the admitted CLI removal")
        }
    }

    @MainActor
    private static func preserveCLIUsage() throws {
        Fixture.keychainExists = false
        let manager = Foundation.FileManager.default
        let home = ProfileDirectories.home
        let kimi = home.appendingPathComponent(".kimi-code-profiles")
        let grok = home.appendingPathComponent(".grok-profiles")
        let kimiCredentials = kimi.appendingPathComponent("work/credentials")
        let grokProfile = grok.appendingPathComponent("work")
        let files = [kimiCredentials.appendingPathComponent("kimi-code.json"), grokProfile.appendingPathComponent("auth.json")]
        for file in files {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: file)
        }

        let store = UsageStore(providers: [:], discovery: Discovery$Real())
        store.rediscover(force: true)
        let profiles = store.discoveredAccounts.filter { $0.profileName == "work" && ($0.provider == .kimi || $0.provider == .grok) }
        try expect(Set(profiles.map(\.provider)) == [.kimi, .grok], "Missing synthetic CLI profiles")
        let window = LimitWindow(key: "outage", title: "Usage", utilization: 85, resetsAt: nil)
        let now = Date()
        for profile in profiles {
            var column = AccountColumn(id: profile.id, provider: profile.provider, profileName: profile.profileName)
            column.windows = [window]
            column.updatedAt = now
            UsageCache().save(column)
            _ = UsageHistory().record(columnID: profile.id, window: window, now: now)
            ThresholdNotifier().evaluate(column: column)
        }
        let thresholds = UserDefaults.standard.dictionary(forKey: "notifiedThresholds") as? [String: String]
        store.rediscover(force: true)
        let outages: [(URL, mode_t, Provider)] = [
            (kimi, 0o111, .kimi), (grok, 0o111, .grok), (kimiCredentials, 0o111, .kimi), (grokProfile, 0, .grok),
        ]
        for (directory, permissions, affected) in outages {
            try expect(chmod(directory.path, permissions) == 0, "Could not restrict CLI fixture access")
            defer { _ = chmod(directory.path, 0o700) }
            store.rediscover(force: true)
            for profile in profiles {
                let column = try currentUsageColumn(store, id: profile.id)
                let inaccessible = profile.provider == affected
                try expect((column.status == .unavailable) == inaccessible && column.hasData != inaccessible,
                           "An incomplete CLI scan lost the profile or affected another provider")
                try expect(UsageCache().load(id: profile.id)?.windows == [window] && history(profile.id, window.key) == [85],
                           "An incomplete CLI scan retired the saved usage")
            }
            try expect(UserDefaults.standard.dictionary(forKey: "notifiedThresholds") as? [String: String] == thresholds,
                       "An incomplete CLI scan reset notification thresholds")
            try expect(chmod(directory.path, 0o700) == 0, "Could not restore CLI fixture access")
            store.rediscover(force: true)
            for profile in profiles {
                let restored = try currentUsageColumn(store, id: profile.id)
                try expect(restored.status == .ok && restored.windows == [window], "Restored CLI profile did not recover usage")
            }
        }

        for file in files { try manager.removeItem(at: file) }
        store.rediscover(force: true)
        for profile in profiles {
            try expect(!store.columns.contains { $0.id == profile.id } && UsageCache().load(id: profile.id) == nil
                       && history(profile.id, window.key).isEmpty,
                       "Confirmed absence did not retire the CLI profile's usage")
        }
    }

    @MainActor
    private static func incompleteRecoveryDiscovery() throws {
        Fixture.keychainExists = false
        let stage = Fixture.root.appendingPathComponent(".duplicate-usage-stage")
        let retained = Fixture.root.appendingPathComponent("usage-retained")
        try login(stage, account: "available-stage", mode: "file")
        try login(retained, account: "unavailable-retained", mode: "keyring")
        func owner(_ home: URL) throws -> String {
            var info = stat()
            guard Darwin.lstat(home.path, &info) == 0 else {
                throw Failure(description: "Missing duplicate-cleanup fixture directory")
            }
            return "file:\(info.st_dev):\(info.st_ino)"
        }
        let defaults = UserDefaults.standard
        let stageID = "usage-stage"
        let id = "codex-recovery:" + stageID
        let window = LimitWindow(key: "main.primary_window", title: "Usage", utilization: 85, resetsAt: nil)
        // Model a pending duplicate cleanup whose source no longer exists.
        let checkpoint = ["home": stage.path, "owner": try owner(stage), "cleanupSource": "previous-source",
                          "cleanupRetainedID": "retained-owner", "cleanupRetainedHome": retained.path,
                          "cleanupRetainedOwner": try owner(retained), "cleanupBackend": "file"]
        defaults.set(["profiles": [stageID: checkpoint]], forKey: "codexAppRecoveredBackups")
        guard let data = try AuthSwap$Codex.authData(home: stage), let epoch = AuthSwap$Codex.usageLogin(data) else {
            throw Failure(description: "Missing readable staged login")
        }
        Fixture.seedUsageEpoch(epoch, columnID: id)
        var cached = AccountColumn(id: id, provider: .codex, profileName: stage.lastPathComponent)
        cached.windows = [window]
        cached.updatedAt = Date()
        UsageCache().save(cached)
        _ = UsageHistory().record(columnID: id, window: window, now: Date())
        ThresholdNotifier().evaluate(column: cached)
        Fixture.notifications = []
        Fixture.denyCodexRead = true
        let store = UsageStore(providers: [:], discovery: Discovery$Real())
        store.rediscover(force: true)
        try expect(try currentUsageColumn(store, id: id).fromCache,
                   "Complete discovery did not expose the file-backed stage")
        // An unreadable primary-return receipt defers replay of this other cleanup.
        defaults.set(Data("unreadable checkpoint".utf8), forKey: "codexAppPrimaryReturn")
        store.rediscover(force: true)
        try expect(UsageCache().load(id: id)?.windows == [window] && history(id, window.key) == [85],
                   "Incomplete primary-return discovery retired the readable stage's usage")
        try expect(try !currentUsageColumn(store, id: id).hasData,
                   "Incomplete recovery exposed the unverified stage")
        defaults.removeObject(forKey: "codexAppPrimaryReturn")
        store.rediscover(force: true)
        try expect(try currentUsageColumn(store, id: id).fromCache && history(id, window.key) == [85],
                   "Complete replay did not restore the unchanged recovery's usage")
        try Foundation.FileManager.default.removeItem(at: stage.appendingPathComponent("auth.json"))
        Fixture.denyCodexRead = false
        store.rediscover(force: true)
        try expect(!store.columns.contains { $0.id == id } && UsageCache().load(id: id) == nil
                   && history(id, window.key).isEmpty,
                   "Complete discovery did not retire the stage after its login was removed")
    }

    @MainActor
    private static func checkUsageMetadataOutage(_ store: UsageStore, id: String, window: String,
                                                 home: URL, codex: Bool, logout: Bool, fallback: Bool) throws {
        let previous = try currentUsageColumn(store, id: id)
        let defaults = UserDefaults.standard
        let thresholds = defaults.dictionary(forKey: "notifiedThresholds") as? [String: String]
        let epochs = defaults.dictionary(forKey: "usageLoginEpochs") as? [String: String]
        try expect(epochs?[id] != nil && thresholds?.isEmpty == false,
                   "The initial poll did not establish usage ownership and notification state")
        var fallbackIdentity: String?
        if fallback {
            let source = Fixture.root.appendingPathComponent("independent-fallback")
            try Fixture.writeAuth(source, account: "independent-fallback", refresh: "different-fixture-grant", expired: false)
            let data = try Data(contentsOf: source.appendingPathComponent("auth.json"))
            try data.write(to: home.appendingPathComponent("auth.json"))
            fallbackIdentity = AuthSwap$Codex.authIdentity(data)
            try expect(fallbackIdentity != nil, "The fixture did not create an independently readable auto fallback")
        }
        Fixture.denyCodexMetadata = codex
        Fixture.denyClaudeMetadata = !codex
        if let fallbackIdentity {
            let listed = Discovery$Real().discover().first { $0.id == id }
            try expect(listed?.codexLogin == .file(fallbackIdentity),
                       "Discovery hid the readable native auto fallback while metadata was unavailable")
        }
        store.refreshStale()
        try expect(UsageCache().load(id: id)?.updatedAt == previous.updatedAt && history(id, window) == [7, 12]
                   && defaults.dictionary(forKey: "notifiedThresholds") as? [String: String] == thresholds
                   && defaults.dictionary(forKey: "usageLoginEpochs") as? [String: String] == epochs,
                   "Temporary metadata failure retired the last verified account's usage state")
        let hidden = try currentUsageColumn(store, id: id)
        try expect(!hidden.hasData && hidden.updatedAt == nil && Fixture.usageCalls == 1,
                   "A metadata outage exposed cached usage or started an early poll")
        if logout {
            if codex { Fixture.codexKeychain[Fixture.codexKey(home)] = nil }
            else { Fixture.keychainExists = false }
        }
        Fixture.denyCodexMetadata = false
        Fixture.denyClaudeMetadata = false
        store.rediscover(force: true)
        if logout {
            let persistedEpochs = defaults.dictionary(forKey: "usageLoginEpochs") as? [String: String]
            let persistedThresholds = defaults.dictionary(forKey: "notifiedThresholds") as? [String: String]
            try expect(store.account(for: id) == nil && !store.columns.contains { $0.id == id }
                       && UsageCache().load(id: id) == nil && history(id, window).isEmpty
                       && persistedEpochs?[id] == nil
                       && persistedThresholds?.keys.contains { $0.hasPrefix(id + "|") } != true,
                       "A later confirmed logout did not retire the account's usage state")
        } else {
            let restored = try currentUsageColumn(store, id: id)
            try expect(restored.fromCache && restored.windows == previous.windows && restored.updatedAt == previous.updatedAt
                       && history(id, window) == [7, 12] && Fixture.notifications.isEmpty && Fixture.usageCalls == 1,
                       "The unchanged account did not regain its cache after metadata access returned")
        }
    }

    @MainActor
    private static func checkWarmUsage(_ store: UsageStore, id: String, window: String, home: URL,
                                       mode: String, codex: Bool, phase: String) async throws {
        let replaced = ["replace", "replace-denied", "poll-denied"].contains(phase)
        let denied = phase.hasSuffix("-denied")
        let openingPanel = phase.hasPrefix("panel-busy")
        let busy = phase == "busy" || openingPanel
        let cacheMissing = phase == "panel-busy-no-cache"
        let owner = DirectoryIdentity.capture(home)
        guard let profile = store.account(for: id) else {
            throw Failure(description: "Warm test did not start from a discovered profile")
        }
        let previous = try currentUsageColumn(store, id: id)
        let expectedRequests = Fixture.usageCalls
        if cacheMissing { UsageCache().remove(id: id) }
        let fallback: Data?
        if !denied { fallback = nil }
        else if codex { fallback = Fixture.codexKeychain[Fixture.codexKey(home)] }
        else { fallback = try JSONSerialization.data(withJSONObject: Fixture.keychain) }
        if replaced {
            if codex { try login(home, account: "new-warm-usage", mode: mode) }
            else {
                let credentials = Fixture.claudeLogin("new-warm-usage", expired: false)
                if mode == "keyring" { Fixture.keychain = credentials }
                else {
                    try JSONSerialization.data(withJSONObject: credentials)
                        .write(to: home.appendingPathComponent(".credentials.json"), options: .atomic)
                }
            }
        }
        if denied {
            guard let fallback else { throw Failure(description: "Missing older fallback for the denied owner") }
            try fallback.write(to: home.appendingPathComponent(codex ? "auth.json" : ".credentials.json"))
        }
        try expect(owner == DirectoryIdentity.capture(home),
                   "The same-path test changed the profile's physical owner")

        Fixture.denyCodexRead = denied && codex
        Fixture.denyClaudeRead = denied && !codex
        if busy {
            try await rescanWithBusyKeychain(store, openingPanel: openingPanel)
            if openingPanel {
                try await Task.sleep(nanoseconds: 50_000_000)
                try expect(Fixture.usageCalls == expectedRequests && Fixture.refreshCalls == 0,
                           "Opening the panel scheduled a poll although hidden usage was still fresh")
            }
        } else if phase == "poll-denied" {
            store.refreshAll()
            var finished = false
            for _ in 0..<400 {
                switch try currentUsageColumn(store, id: id).status {
                case .failed, .reauth: finished = true
                default: break
                }
                if finished { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try expect(finished, "The polling path did not observe its denied credential proof")
        } else {
            store.rediscover(force: true)
        }
        try expect(store.account(for: id)?.source == profile.source,
                   "Warm discovery no longer points at the same profile route")
        let hidden = try currentUsageColumn(store, id: id)
        try expect(!hidden.hasData && hidden.subtitle == nil && hidden.updatedAt == nil && !hidden.fromCache,
                   "Warm usage exposed the previous owner without a current proof")
        if busy || (denied && phase != "poll-denied") {
            try expect(hidden.status == .unavailable, "A temporarily unverified column showed an outdated usage status")
        }
        if phase != "poll-denied" {
            try expect(Fixture.usageCalls == expectedRequests && Fixture.refreshCalls == 0,
                       "Rediscovery hid stale data only after calling a provider endpoint")
        }
        if cacheMissing {
            try expect(UsageCache().load(id: id) == nil && history(id, window) == [7, 12],
                       "A missing cache altered history or prompted an early usage update")
            return
        }
        if denied || busy {
            try expect(UsageCache().load(id: id)?.windows == previous.windows && history(id, window) == [7, 12],
                       "Temporary proof failure erased the last verified login's cache or history")
            Fixture.denyCodexRead = false
            Fixture.denyClaudeRead = false
            let requestsBeforeProof = Fixture.usageCalls
            store.rediscover(force: true)
            try expect(Fixture.usageCalls == requestsBeforeProof && Fixture.refreshCalls == 0,
                       "Restoring proof called a usage or refresh endpoint")
        }
        if replaced {
            let admitted = try currentUsageColumn(store, id: id)
            try expect(!admitted.hasData && UsageCache().load(id: id) == nil && history(id, window).isEmpty,
                       "Confirmed replacement inherited the old owner's cache or history")
            Fixture.usageErrorBody = Data(#"{"five_hour":{"utilization":85},"rate_limit":{"primary_window":{"used_percent":85,"limit_window_seconds":18000}}}"#.utf8)
            store.refreshAll()
            try await waitForUsage(store, id: id, value: 85)
            try expect(history(id, window) == [85] && Fixture.notifications.count == 1,
                       "Replacement usage reused history or notification thresholds")
        } else {
            let restored = try currentUsageColumn(store, id: id)
            try expect(restored.fromCache && restored.updatedAt == previous.updatedAt
                       && restored.windows == previous.windows && restored.stats == previous.stats
                       && restored.subtitle == previous.subtitle && history(id, window) == [7, 12]
                       && Fixture.notifications.isEmpty,
                       "The unchanged login did not recover its prior usage and notification state")
        }
        try expect(store.customNames[id] == "Preserved name" && store.hidden.contains(id),
                   "Warm ownership verification changed unrelated column preferences")
    }

    @MainActor
    private static func currentUsageColumn(_ store: UsageStore, id: String) throws -> AccountColumn {
        guard let column = store.columns.first(where: { $0.id == id }) else {
            throw Failure(description: "Warm discovery lost the profile")
        }
        return column
    }

    @MainActor
    private static func rescanWithBusyKeychain(_ store: UsageStore, openingPanel: Bool) async throws {
        let ready = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let holder = Task.detached {
            AuthStorage$Claude.access {
                ready.signal()
                return release.wait(timeout: .now() + 2) == .success ? errSecSuccess : errSecInteractionNotAllowed
            }
        }
        let entered = ready.wait(timeout: .now() + 2) == .success
        if entered {
            if openingPanel { store.refreshStale() }
            else { store.rediscover(force: true) }
        }
        release.signal()
        let status = await holder.value
        try expect(entered, "The synthetic operation did not hold the real Keychain interaction lock")
        try expect(status == errSecSuccess, "Warm rediscovery waited behind an unrelated Keychain operation")
    }

    @MainActor
    private static func usageChild() async throws {
        let args = CommandLine.arguments
        let codex = args[3] == "codex"
        let mode = args[4]
        let change = args[5]
        let data = try Data(contentsOf: Fixture.root.appendingPathComponent("usage-restart.plist"))
        let snapshot = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
        for (key, value) in snapshot["defaults"] as! [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        Fixture.keychain = snapshot["claude"] as! [String: Any]
        Fixture.codexKeychain = snapshot["codex"] as! [String: Data]
        Fixture.keychainExists = !codex && mode == "keyring"
        Fixture.discoveredClaudeService = Fixture.keychainExists ? Fixture.service : nil
        Fixture.manualPollingTimer = true
        Fixture.usageErrorBody = Data(#"{"five_hour":{"utilization":85},"rate_limit":{"primary_window":{"used_percent":85,"limit_window_seconds":18000}}}"#.utf8)
        let id = codex ? "codex:usage-login" : "claude:" + Fixture.service
        let window = codex ? "main.primary_window" : "five_hour"
        let kind: Provider = codex ? .codex : .claude
        let provider: any UsageProvider = codex ? Provider$Codex() : Provider$Claude()
        let store = UsageStore(providers: [kind: provider], discovery: RoutedUsageDiscovery(accountID: id))
        let denied = change == "denied"
        let replaced = change == "replace" || change == "unowned"
        Fixture.denyCodexRead = codex && denied
        Fixture.denyClaudeRead = !codex && denied
        store.rediscover(force: true)
        guard let initial = store.columns.first(where: { $0.id == id }) else {
            throw Failure(description: "The restarted store did not discover the existing profile")
        }
        try expect(Fixture.usageCalls == 0 && Fixture.refreshCalls == 0,
                   "Startup verification issued a usage request or renewed credentials")
        print("COLD mode=\(mode) change=\(change) cached=\(initial.fromCache) usage=\(initial.windows.first?.utilization as Any)")
        if replaced || denied {
            try expect(initial.windows.isEmpty && initial.subtitle == nil && initial.stats.isEmpty
                       && initial.updatedAt == nil && !initial.fromCache && initial.status == .loading,
                       "Cold startup exposed usage before proving ownership of the cached login")
        } else {
            try expect(initial.fromCache && initial.windows.first?.utilization == 12 && initial.status == .ok,
                       "Cold startup hid the current owner's verified usage before polling")
        }
        if denied {
            try expect(UsageCache().load(id: id)?.windows.first?.utilization == 12 && history(id, window) == [7, 12],
                       "Temporary Keychain denial retired the continuing owner's persisted usage")
            Fixture.denyCodexRead = false
            Fixture.denyClaudeRead = false
            Fixture.usageStatus = 503
            store.start()
            for _ in 0..<400 {
                if case .failed = store.columns.first?.status { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            guard let restored = store.columns.first(where: { $0.id == id }), case .failed = restored.status else {
                throw Failure(description: "The continuing login did not reach the unavailable usage endpoint")
            }
            try expect(restored.fromCache && restored.windows.first?.utilization == 12 && Fixture.usageCalls == 1
                       && Fixture.refreshCalls == 0 && history(id, window) == [7, 12] && Fixture.notifications.isEmpty,
                       "A verified continuing login did not recover its cache after Keychain access returned")
            return
        }
        store.start()
        try await waitForUsage(store, id: id, value: 85)
        try expect(history(id, window) == (replaced ? [85] : [7, 12, 85]),
                   "A restarted process inherited another login's history or retired a continuing session")
        try expect(Fixture.notifications.count == (replaced ? 1 : 0),
                   "Restart mixed notification thresholds between login epochs")
        try expect(Fixture.refreshCalls == (!codex && change == "renew" ? 1 : 0),
                   "Restart replayed a refresh or failed to renew the continuing session")
        try expect(store.customNames[id] == "Preserved name" && store.hidden.contains(id),
                   "Restart lost unrelated usage preferences")
        for key in ["claudeUsageLogins", "codexUsageLogins"] {
            let epochs = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
            try expect(epochs.keys.allSatisfy { $0.count == 64 && $0.allSatisfy { $0.isHexDigit } }
                       && epochs.values.allSatisfy { UUID(uuidString: $0) != nil },
                       "Persistent usage metadata contains raw credentials")
        }
    }

    private static func history(_ id: String, _ window: String) -> [Double] {
        guard let data = UserDefaults.standard.data(forKey: "usageHistory"),
              let values = try? JSONDecoder().decode([String: [UsageHistory.Sample]].self, from: data) else { return [] }
        return values[id + "|" + window]?.map(\.u) ?? []
    }

    @MainActor
    private static func waitForUsage(_ store: UsageStore, id: String, value: Double) async throws {
        for _ in 0..<400 {
            if store.columns.first(where: { $0.id == id })?.windows.first?.utilization == value { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw Failure(description: "The production usage scheduler did not publish \(value)")
    }
}
