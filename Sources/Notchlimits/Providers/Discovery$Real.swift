import Foundation
import Darwin

/// Поиск живых аккаунтов: записи Claude Code в Keychain + папки CODEX_HOME.
/// Вызывается на каждом цикле обновления, поэтому новый профиль появляется
/// в панели сам, без перезапуска.
struct Discovery$Real: AccountDiscovery {

    func discover() -> [DiscoveredAccount] {
        discover(knownAccounts: []).accounts
    }

    func discover(knownAccounts: [DiscoveredAccount]) -> AccountDiscoveryResult {
        AccountRemoval.recoverInterruptedClaudeRemovals()
        let claudeItems = AuthStorage$Claude.discoveredItems()
        let claude = claudeAccounts(claudeItems.items)
        var unavailable = Set(claude.filter { $0.claudePrimaryOwner == .unavailable }.map(\.id))
        for account in knownAccounts {
            guard case .claudeKeychain(let service, let directory) = account.source else { continue }
            if directory != nil && !claudeItems.profilesAvailable {
                unavailable.insert(account.id)
                continue
            }
            if let current = claude.first(where: { $0.id == account.id }) {
                if case .claudeKeychain(_, let currentDirectory) = current.source,
                   currentDirectory == nil || (account.claudeConfigOwner != nil && current.claudeConfigOwner == nil),
                   let directory, DirectoryIdentity.missingPath(directory) == nil {
                    unavailable.insert(account.id)
                }
            } else {
                let fallbackDirectory = service == AuthStorage$Claude.baseService
                    ? ProfileDirectories.home.appendingPathComponent(".claude") : directory
                if !claudeItems.keychainAvailable
                    || fallbackDirectory.map({ claudeItems.unavailableFallbacks.contains($0.path) }) == true {
                    unavailable.insert(account.id)
                }
            }
        }
        let knownCodex = knownAccounts.filter { $0.provider == .codex }
        let codex = AuthSwap$Codex.withAvailableDiscoveryLock {
            discoverCodex(knownAccounts: knownCodex, unavailable: &unavailable)
        }
        if codex == nil { unavailable.formUnion(knownCodex.map(\.id)) }
        let kimi = kimiAccounts(knownAccounts: knownAccounts, unavailable: &unavailable)
        let grok = grokAccounts(knownAccounts: knownAccounts, unavailable: &unavailable)
        return AccountDiscoveryResult(accounts: claude + (codex ?? []) + kimi + grok,
                                      unavailable: unavailable)
    }

    private func discoverCodex(knownAccounts: [DiscoveredAccount], unavailable: inout Set<String>) -> [DiscoveredAccount] {
        let managedDirectories = ProfileDirectories.codexProfileInventory()
        let knownKeyringColumns = Set(knownAccounts.filter { $0.codexLogin == .keyring }.map(\.id))
        let recovered = AuthSwap$Codex.recoverForDiscovery(managedDirectories: managedDirectories)
        let codex = codexAccounts(managedDirectories: managedDirectories ?? [], recovered: recovered,
                                  knownKeyringColumns: knownKeyringColumns, unavailable: &unavailable)
        let codexIDs = Set(codex.map(\.id))
        for account in knownAccounts where !codexIDs.contains(account.id) && !unavailable.contains(account.id) {
            guard case .codexHome(let home) = account.source else { continue }
            if (!recovered.complete && AuthSwap$Codex.isRecoveredBackupColumn(account.id))
                || (managedDirectories == nil && account.id != AuthSwap$Codex.defaultColumnID) {
                // Deferred replay can omit a readable stage or a retained copy.
                unavailable.insert(account.id)
            } else {
                switch AuthSwap$Codex.discoveredLogin(columnID: account.id, home: home) {
                case .unavailable: unavailable.insert(account.id)
                case .fallbackWhileKeyringUnavailable where knownKeyringColumns.contains(account.id):
                    unavailable.insert(account.id)
                default: break
                }
            }
        }
        return codex
    }

    private func kimiAccounts(knownAccounts: [DiscoveredAccount], unavailable: inout Set<String>) -> [DiscoveredAccount] {
        let home = ProfileDirectories.home
        let primary = environmentPath("KIMI_CODE_HOME") ?? home.appendingPathComponent(".kimi-code")
        func credentials(for home: URL) -> URL { home.appendingPathComponent("credentials") }
        return cliAccounts(provider: .kimi, primary: primary, root: home.appendingPathComponent(".kimi-code-profiles"),
                           knownAccounts: knownAccounts, unavailable: &unavailable,
                           profilePath: { $0 }, credentialPath: credentials, source: AccountSource.kimiHome) { directory in
            let credentials = credentials(for: directory)
            return presence(of: credentials) {
                try AccountRemoval.recoverCLIRemoval(in: credentials)
                return try FileManager.default.contentsOfDirectory(atPath: credentials.path).contains(where: AccountRemoval.isKimiCredential)
            }
        }
    }

    private func grokAccounts(knownAccounts: [DiscoveredAccount], unavailable: inout Set<String>) -> [DiscoveredAccount] {
        let home = ProfileDirectories.home
        let grokHome = environmentPath("GROK_HOME") ?? home.appendingPathComponent(".grok")
        let primary = environmentPath("GROK_AUTH_PATH") ?? grokHome.appendingPathComponent("auth.json")
        return cliAccounts(provider: .grok, primary: primary, root: home.appendingPathComponent(".grok-profiles"),
                           knownAccounts: knownAccounts, unavailable: &unavailable,
                           profilePath: { $0.appendingPathComponent("auth.json") }, credentialPath: { $0 },
                           source: AccountSource.grokAuth) { auth in
            do { try AccountRemoval.recoverCLIRemoval(in: auth.deletingLastPathComponent(), authName: auth.lastPathComponent) }
            catch { return nil }
            return presence(of: auth) { try auth.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile }
        }
    }

    private func cliAccounts(provider: Provider, primary: URL, root: URL,
                             knownAccounts: [DiscoveredAccount], unavailable: inout Set<String>,
                             profilePath: (URL) -> URL, credentialPath: (URL) -> URL, source: (URL) -> AccountSource,
                             exists: (URL) -> Bool?) -> [DiscoveredAccount] {
        var accounts: [DiscoveredAccount] = []
        var seen: Set<URL> = []
        var unresolved: Set<String> = []
        let knownPaths: [(account: DiscoveredAccount, path: URL)] = knownAccounts.compactMap { account in
            guard account.provider == provider else { return nil }
            switch account.source {
            case .kimiHome(let path), .grokAuth(let path): return (account, path)
            default: return nil
            }
        }

        func id(for path: URL) -> String { "\(provider.rawValue):\(path.standardizedFileURL.path)" }

        func deferDiscovery(name: String, path: URL) {
            let comparable = comparisonPath(path)
            for entry in knownPaths where entry.account.profileName == name && comparisonPath(entry.path) == comparable {
                unresolved.insert(entry.account.id)
            }
        }

        func add(name: String, url: URL) {
            let path = url.standardizedFileURL
            let account = DiscoveredAccount(id: id(for: path), provider: provider, profileName: name, source: source(path))
            guard let present = exists(path) else {
                deferDiscovery(name: name, path: path)
                return
            }
            guard present else { return }
            let resolved = credentialPath(path).resolvingSymlinksInPath()
            guard let directory = account.source.cliCredentialDirectory,
                  account.cliCredentialOwner?.matches(directory) == true else {
                deferDiscovery(name: name, path: path)
                return
            }
            guard seen.insert(resolved).inserted else { return }
            accounts.append(account)
        }

        add(name: ProfileDirectories.primaryName, url: primary)
        if let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                                        options: .skipsHiddenFiles) {
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let path = profilePath(entry)
                guard let directory = presence(of: entry, { try entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory }) else {
                    if comparisonPath(path) != comparisonPath(primary) { deferDiscovery(name: entry.lastPathComponent, path: path) }
                    continue
                }
                if directory { add(name: entry.lastPathComponent, url: path) }
            }
        } else if DirectoryIdentity.missingPath(root) == nil {
            // An unreadable root cannot establish which managed profiles disappeared.
            let primaryPath = comparisonPath(primary)
            for entry in knownPaths {
                let path = comparisonPath(entry.path)
                if path != primaryPath && path == comparisonPath(profilePath(root.appendingPathComponent(entry.account.profileName))) {
                    unresolved.insert(entry.account.id)
                }
            }
        }
        unavailable.formUnion(unresolved.subtracting(accounts.map(\.id)))
        return accounts
    }

    /// nil means the filesystem could not confirm either presence or absence.
    private func presence(of path: URL, _ check: () throws -> Bool?) -> Bool? {
        if let present = try? check() { return present }
        return DirectoryIdentity.missingPath(path) != nil ? false : nil
    }

    /// Resolve accessible ancestors when an unreadable child changes Foundation's path spelling.
    private func comparisonPath(_ url: URL) -> String {
        var ancestor = url
        var suffix: [String] = []
        while !ancestor.path.isEmpty {
            if let resolved = ancestor.path.withCString({ realpath($0, nil) }) {
                defer { free(resolved) }
                return suffix.reversed().reduce(URL(fileURLWithPath: String(cString: resolved))) {
                    $0.appendingPathComponent($1)
                }.path
            }
            let parent = ancestor.deletingLastPathComponent()
            guard parent.path != ancestor.path else { break }
            suffix.append(ancestor.lastPathComponent)
            ancestor = parent
        }
        return url.path
    }

    private func environmentPath(_ key: String) -> URL? {
        guard let path = ProcessInfo.processInfo.environment[key], path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path)
    }

    private func claudeAccounts(_ items: [(service: String, modified: Date?)]) -> [DiscoveredAccount] {
        items
            // Записи без входа (их пишет голый `claude`) — не аккаунты.
            .filter { !AuthStorage$Claude.isKnownNoLogin(service: $0.service, modified: $0.modified) }
            .map(\.service)
            .map { service in
                let name = AuthStorage$Claude.profileName(for: service)
                return DiscoveredAccount(
                    id: "claude:\(service)",
                    provider: .claude,
                    profileName: name,
                    source: .claudeKeychain(service: service,
                                            configDir: AuthStorage$Claude.configDirectory(for: service)),
                    // Активен аккаунт, открытый в приложении Claude. Пока через нас
                    // не переключались — тот, что берёт голая `claude` (базовая
                    // запись Keychain без суффикса-хэша).
                    isActive: AppSwitcher$Claude().isOpenInApp(columnID: "claude:\(service)")
                        ?? (service == AuthStorage$Claude.baseService),
                    claudePrimaryOwner: service == AuthStorage$Claude.baseService
                        ? AuthStorage$Claude.primaryOwner() : nil
                )
            }
    }

    private func codexAccounts(managedDirectories: [URL],
                               recovered: (profiles: [(id: String, home: URL)], reservedPaths: Set<String>, complete: Bool),
                               knownKeyringColumns: Set<String>,
                               unavailable: inout Set<String>) -> [DiscoveredAccount] {
        // id — стабильный идентификатор колонки, name — подпись в заголовке.
        // Переименование основного профиля не должно ронять кэш и уведомления.
        var homes: [(id: String, name: String, url: URL, login: AuthStorage$Codex.LoginSelection)] = []

        func add(id: String, name: String, home: URL) {
            let login: AuthStorage$Codex.LoginSelection
            switch AuthSwap$Codex.discoveredLogin(columnID: id, home: home) {
            case .present(let selected):
                login = selected
            case .fallbackWhileKeyringUnavailable(let fallback):
                if knownKeyringColumns.contains(id) { unavailable.insert(id) }
                login = fallback
            case .absent: return
            case .unavailable:
                unavailable.insert(id)
                return
            }
            homes.append((id: id, name: name, url: home, login: login))
        }
        let defaultHome = AuthSwap$Codex.baseHome
        add(id: AuthSwap$Codex.defaultColumnID, name: ProfileDirectories.primaryName, home: defaultHome)

        let managed = managedDirectories.filter {
            !recovered.reservedPaths.contains(AuthStorage$Codex.canonicalPath($0))
        }.map { directory in
            (id: AuthSwap$Codex.profileColumnID(directory.lastPathComponent), home: directory)
        }
        for (id, directory) in recovered.profiles + managed {
            // A native base home inside the managed root is still the primary
            // account, with projects and threads that profile removal must preserve.
            guard !AuthSwap$Codex.isBaseHome(directory),
                  !AuthSwap$Codex.isPrimaryBackup(directory) else { continue }
            add(id: id, name: directory.lastPathComponent, home: directory)
        }

        return homes.map { home in
            DiscoveredAccount(id: home.id,
                              provider: .codex,
                              profileName: home.name,
                              source: .codexHome(home.url),
                              // Активен тот, чей вход сейчас в ~/.codex: под ним
                              // и приложение Codex, и голая `codex`.
                              isActive: home.id == AuthSwap$Codex.activeColumnID,
                              codexLogin: home.login)
        }
    }
}
