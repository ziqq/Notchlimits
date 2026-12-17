import Foundation
import SwiftUI

/// Оркестратор опроса: держит колонки, расписание и бэкофф.
/// Каждый аккаунт живёт сам по себе — падение одного не трогает остальные.
@MainActor
final class UsageStore: ObservableObject {

    @Published private(set) var columns: [AccountColumn] = []
    @Published private(set) var hidden: Set<String> = []
    @Published private(set) var customNames: [String: String] = [:]

    var visibleColumns: [AccountColumn] { columns.filter { !hidden.contains($0.id) } }
    var hasHiddenColumns: Bool { !hidden.isEmpty }

    var lastUpdatedAt: Date? {
        visibleColumns.compactMap(\.updatedAt).max()
    }

    /// Вызывается, когда меняется набор колонок — панели нужно пересчитать ширину.
    var onColumnsChanged: (() -> Void)?

    private var runtime: [String: Runtime] = [:]
    private var accounts: [DiscoveredAccount] = []
    private var unavailableAccounts: Set<String> = []
    private var removalsInFlight: Set<String> = []
    private var cliPolls: [String: Task<Void, Never>] = [:]
    private var cliRemovalPreparations: Set<String> = []
    private var tick: Timer?
    private var lastDiscovery: Date?
    private let cache = UsageCache()
    private let history = UsageHistory()
    private let notifier = ThresholdNotifier()
    private let providers: [Provider: UsageProvider]
    private let discovery: AccountDiscovery

    /// Опрос раз в 3 минуты, аккаунты разнесены на 4 секунды.
    private enum Schedule {
        static let interval: TimeInterval = 180
        static let stagger: TimeInterval = 4
        static let staleOnOpen: TimeInterval = 120
        static let backoff: [TimeInterval] = [120, 240, 480, 900]
    }

    private struct Runtime {
        var generation = UUID()
        var codexUsageOwner: AuthSwap$Codex.UsageOwner?
        var nextDue: Date
        var backoffStep: Int = 0
        var inFlight: Bool = false
        var loginID: UUID?
        var lastSuccessfulPoll: Date?
        var recheckAfterUnavailable = false
    }

    init(providers: [Provider: UsageProvider], discovery: AccountDiscovery) {
        self.providers = providers
        self.discovery = discovery
        DefaultsMigration.migrateCodexProfileSettingsIfNeeded()
        hidden = Set(UserDefaults.standard.stringArray(forKey: "hiddenColumns") ?? [])
        customNames = UserDefaults.standard.dictionary(forKey: "columnNames") as? [String: String] ?? [:]
    }

    // MARK: - Запуск

    func start() {
        rediscover(force: true)
        tick = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pump() }
        }
        pump()
    }

    /// Rescan profiles and verify the owners of displayed usage.
    /// Retry an incomplete scan on the polling tick, otherwise wait 30 seconds.
    func rediscover(force: Bool = false) {
        let now = Date()
        let needsRetry = !unavailableAccounts.isEmpty || columns.contains { $0.status == .unavailable }
        let interval: TimeInterval = needsRetry ? 5 : 30
        if !force, let last = lastDiscovery, now.timeIntervalSince(last) < interval { return }
        lastDiscovery = now

        let snapshot = discovery.discover(knownAccounts: accounts)
        let retiredCLIAccounts = AccountRemoval.pendingCLIRetirements()
        if !retiredCLIAccounts.isEmpty {
            for id in retiredCLIAccounts.keys { clearRemovedAccountState(id) }
            columns.removeAll { retiredCLIAccounts[$0.id] != nil }
            AccountRemoval.acknowledgeCLIRetirements(retiredCLIAccounts)
        }
        var unresolved = snapshot.unavailable.union(removalsInFlight)
        var usageOwners: [String: AuthSwap$Codex.UsageOwner] = [:]
        for account in snapshot.accounts where !unresolved.contains(account.id) {
            guard case .codexHome(let home) = account.source else { continue }
            guard let route = AuthSwap$Codex.usageOwnerIfAvailable(columnID: account.id, home: home),
                  route.directory != nil || DirectoryIdentity.missingPath(URL(fileURLWithPath: route.path)) != nil,
                  account.codexHomeOwner != nil || account.codexHomeMissingPath != nil else {
                unresolved.insert(account.id)
                continue
            }
            usageOwners[account.id] = route
        }
        let unavailable = unresolved.intersection(accounts.map(\.id))
        var found = snapshot.accounts.filter { !unresolved.contains($0.id) }
        // Keep the last known identity until a complete scan can prove absence.
        for (index, account) in accounts.enumerated() where unavailable.contains(account.id) {
            found.insert(account, at: min(index, found.count))
        }
        let accountsChanged = found != accounts || unavailable != unavailableAccounts || found.contains(where: {
            !unavailable.contains($0.id) && (runtime[$0.id] == nil || runtime[$0.id]?.codexUsageOwner != usageOwners[$0.id])
        })
        let previousAccounts = accounts
        let foundIDs = Set(found.map(\.id))
        for account in previousAccounts where !foundIDs.contains(account.id) {
            // A later same-name login must not hydrate the retired owner's state.
            retireUsage(account.id)
        }
        accounts = found
        unavailableAccounts = unavailable

        let loginEpochs = UserDefaults.standard.dictionary(forKey: "usageLoginEpochs") as? [String: String] ?? [:]
        var next: [AccountColumn] = []
        for (index, account) in found.enumerated() {
            if unavailable.contains(account.id), var column = columns.first(where: { $0.id == account.id }) {
                markUnavailable(&column)
                column.isActive = false
                next.append(column)
                continue
            }
            let previous = previousAccounts.first { $0.id == account.id }
            let route = usageOwners[account.id]
            let routeChanged = runtime[account.id]?.codexUsageOwner != route
            let replaced = previous.map {
                runtime[account.id] == nil || $0.source != account.source
                    || $0.claudeConfigOwner != account.claudeConfigOwner
                    || $0.claudePrimaryOwner != account.claudePrimaryOwner
                    || $0.codexHomeOwner != account.codexHomeOwner
                    || $0.codexHomeMissingPath != account.codexHomeMissingPath
                    || $0.cliCredentialOwner != account.cliCredentialOwner
                    // A normal switch changes the active column. A recovery
                    // relocation without that change replaces its usage source.
                    || (routeChanged && $0.isActive == account.isActive)
            } ?? false
            if replaced {
                // A queued result must not populate a newly discovered owner.
                // Keep user preferences, but retire usage and its generation.
                retireUsage(account.id)
            }
            if !replaced, var existing = columns.first(where: { $0.id == account.id }) {
                if routeChanged, var state = runtime[account.id] {
                    // A switch can move the same login to another directory.
                    // Invalidate queued replies while keeping its saved epoch.
                    state.generation = UUID()
                    state.codexUsageOwner = route
                    state.inFlight = false
                    runtime[account.id] = state
                }
                let wasUnavailable = existing.status == .unavailable
                if wasUnavailable {
                    if let state = runtime[account.id], state.backoffStep > 0, state.nextDue > now {
                        existing.status = .waiting(until: state.nextDue)
                    } else {
                        existing.status = .loading
                    }
                }
                let cached = existing.updatedAt == nil ? cache.load(id: account.id) : nil
                let loginID = runtime[account.id]?.loginID
                if existing.updatedAt != nil || cached != nil || ((routeChanged || wasUnavailable) && loginID != nil) {
                    switch usageMatches(account, loginID: loginID, route: route) {
                    case .some(true):
                        if let cached { Self.restoreUsage(cached, to: &existing) }
                    case .some(false):
                        retireUsage(account.id)
                        Self.clearUsage(&existing)
                        existing.status = .loading
                        runtime[account.id] = Runtime(codexUsageOwner: route,
                                                      nextDue: now.addingTimeInterval(Double(index) * Schedule.stagger),
                                                      loginID: nil)
                    case nil:
                        markUnavailable(&existing)
                    }
                }
                if wasUnavailable, existing.status != .unavailable,
                   runtime[account.id]?.recheckAfterUnavailable == true {
                    runtime[account.id]?.recheckAfterUnavailable = false
                    if runtime[account.id]?.backoffStep == 0 { runtime[account.id]?.nextDue = now }
                }
                if existing.status == .paused {
                    existing.status = existing.updatedAt == nil ? .loading : .ok
                }
                existing.isActive = account.isActive
                next.append(existing)
            } else {
                var column = AccountColumn(id: account.id,
                                           provider: account.provider,
                                           profileName: account.profileName)
                column.customName = customNames[account.id]
                column.isActive = account.isActive
                var loginID = replaced ? nil : loginEpochs[account.id].flatMap { UUID(uuidString: $0) }
                if let cached = cache.load(id: account.id) {
                    switch usageMatches(account, loginID: loginID, route: route) {
                    case .some(true): Self.restoreUsage(cached, to: &column)
                    case .some(false):
                        retireUsage(account.id)
                        loginID = nil
                    case nil: break // Keep unverified data private until a verified poll.
                    }
                }
                next.append(column)
                runtime[account.id] = Runtime(codexUsageOwner: route,
                                              nextDue: now.addingTimeInterval(Double(index) * Schedule.stagger),
                                              loginID: loginID)
            }
        }
        for index in next.indices where !pollingIsEnabled(for: next[index].provider) {
            next[index].status = .paused
        }
        // Забываем расписание исчезнувших профилей.
        let ids = Set(found.map(\.id))
        runtime = runtime.filter { ids.contains($0.key) }

        if accountsChanged || columns != next {
            columns = next
            onColumnsChanged?()
        }
    }

    func setPollingEnabled(_ enabled: Bool, for provider: Provider) {
        switch provider {
        case .claude: Provider$Claude.isPollingEnabled = enabled
        case .codex: Provider$Codex.isPollingEnabled = enabled
        default: return
        }
        rediscover(force: true)
        if enabled {
            let now = Date()
            for account in accounts where account.provider == provider {
                guard let state = runtime[account.id], state.backoffStep == 0 else { continue }
                runtime[account.id]?.nextDue = now
            }
            pump()
        }
    }

    private func pollingIsEnabled(for provider: Provider) -> Bool {
        switch provider {
        case .claude: return Provider$Claude.isPollingEnabled
        case .codex: return Provider$Codex.isPollingEnabled
        default: return true
        }
    }

    // MARK: - Планировщик

    private func pump() {
        rediscover()
        let now = Date()
        for account in accounts where accountIsAvailable(account.id) {
            guard pollingIsEnabled(for: account.provider),
                  !cliRemovalPreparations.contains(account.id), cliPolls[account.id] == nil,
                  var state = runtime[account.id], !state.inFlight, state.nextDue <= now else { continue }
            state.inFlight = true
            runtime[account.id] = state
            let usesCLI = account.provider == .kimi || account.provider == .grok
            let poll = Task {
                await self.fetch(account, generation: state.generation)
                if usesCLI { self.cliPolls[account.id] = nil }
            }
            // Discovery may replace Runtime while the subprocess is still running.
            if usesCLI { cliPolls[account.id] = poll }
        }
    }

    /// Принудительное обновление (кнопка / пункт меню).
    func refreshAll(force: Bool = true) {
        let now = Date()
        for account in accounts where pollingIsEnabled(for: account.provider) {
            guard var state = runtime[account.id] else { continue }
            if force { state.backoffStep = 0 }
            state.nextDue = now
            runtime[account.id] = state
        }
        pump()
    }

    /// При раскрытии панели обновляем только то, что старше двух минут.
    func refreshStale() {
        rediscover(force: true)   // свежий состав и подсветка активного на открытии
        let now = Date()
        for account in accounts where accountIsAvailable(account.id) && pollingIsEnabled(for: account.provider) {
            guard var state = runtime[account.id], !state.inFlight else { continue }
            let column = columns.first(where: { $0.id == account.id })
            let lastSuccess = state.lastSuccessfulPoll ?? column?.updatedAt ?? cache.load(id: account.id)?.updatedAt
            let age = lastSuccess.map { now.timeIntervalSince($0) } ?? .greatestFiniteMagnitude
            guard age > Schedule.staleOnOpen else { continue }
            // Бэкофф 429 не сбрасываем: панель открыли — эндпоинт от этого не подобрел.
            if state.backoffStep > 0, state.nextDue > now { continue }
            state.nextDue = now
            runtime[account.id] = state
        }
        pump()
    }

    func setHidden(_ id: String, hidden isHidden: Bool) {
        if isHidden { hidden.insert(id) } else { hidden.remove(id) }
        UserDefaults.standard.set(Array(hidden), forKey: "hiddenColumns")
        onColumnsChanged?()
    }

    /// Своё имя для колонки. Пустая строка возвращает имя профиля.
    func setCustomName(_ name: String, for id: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { customNames[id] = nil } else { customNames[id] = trimmed }
        UserDefaults.standard.set(customNames, forKey: "columnNames")
        if let index = columns.firstIndex(where: { $0.id == id }) {
            columns[index].customName = customNames[id]
        }
    }

    func showAllColumns() {
        hidden.removeAll()
        UserDefaults.standard.set([String](), forKey: "hiddenColumns")
        onColumnsChanged?()
    }

    /// Обнаруженный аккаунт по id колонки — для меню удаления и подтверждения.
    func account(for id: String) -> DiscoveredAccount? {
        accountIsAvailable(id) ? accounts.first { $0.id == id } : nil
    }

    private func accountIsAvailable(_ id: String) -> Bool {
        !unavailableAccounts.contains(id) && !removalsInFlight.contains(id)
    }

    /// Все обнаруженные аккаунты — чтобы отличить незавершённые профили
    /// (папка есть, входа нет) от уже подключённых.
    var discoveredAccounts: [DiscoveredAccount] { accounts }

    /// A CLI poll may refresh the files that will be captured for confirmation.
    func prepareRemoval(for account: DiscoveredAccount, completion: @escaping () -> Void) {
        guard account.provider == .kimi || account.provider == .grok else {
            completion()
            return
        }
        cliRemovalPreparations.insert(account.id)
        if let poll = cliPolls[account.id] {
            Task {
                await poll.value
                completion()
            }
        } else {
            completion()
        }
    }

    func finishRemovalPreparation(for account: DiscoveredAccount) {
        cliRemovalPreparations.remove(account.id)
    }

    /// Удалить аккаунт целиком: учётные данные (Keychain-запись / папку профиля)
    /// и весь локальный след — кэш, своё имя, скрытие, историю, состояние
    /// уведомлений. После удаления колонка исчезает и сама не возвращается.
    func removeAccount(id: String) throws {
        guard accountIsAvailable(id) else { throw AccountRemoval.Failure.busy }
        guard let account = account(for: id) else { return }
        guard cliPolls[id] == nil else { throw AccountRemoval.Failure.busy }
        var removal: AccountRemoval.ClaudeRemoval?
        try AccountRemoval.remove(account, claudeRemoval: { removal = $0 })
        finishRemoval(account, claudeRemoval: removal)
    }

    func removeAccount(id: String, completion: @escaping (Result<Void, Error>) -> Void) {
        guard accountIsAvailable(id) else { completion(.failure(AccountRemoval.Failure.busy)); return }
        guard let account = account(for: id) else { completion(.success(())); return }
        removeAccount(account, completion: completion)
    }

    func removeAccount(_ account: DiscoveredAccount, expectedLogin: AuthSwap$Codex.ActionLogin? = nil,
                       expectedClaudeLogin: AccountRemoval.ClaudeActionLogin? = nil,
                       expectedCLILogin: AccountRemoval.CLIActionLogin? = nil,
                       completion: @escaping (Result<Void, Error>) -> Void) {
        guard accountIsAvailable(account.id), cliPolls[account.id] == nil else {
            completion(.failure(AccountRemoval.Failure.busy))
            return
        }
        removalsInFlight.insert(account.id)
        var removal: AccountRemoval.ClaudeRemoval?
        AccountRemoval.remove(account, claudeRemoval: { removal = $0 }, expectedLogin: expectedLogin,
                              expectedClaudeLogin: expectedClaudeLogin, expectedCLILogin: expectedCLILogin) { result in
            self.removalsInFlight.remove(account.id)
            if case .success = result {
                self.finishRemoval(account, claudeRemoval: removal)
            } else {
                self.rediscover(force: true)
            }
            completion(result)
        }
    }

    private func finishRemoval(_ account: DiscoveredAccount,
                               claudeRemoval: AccountRemoval.ClaudeRemoval?) {
        let id = account.id
        if let claude = providers[.claude] as? Provider$Claude,
           case .claudeKeychain = account.source {
            Task { await claude.accountRemoved(account, removal: claudeRemoval) }
        }

        clearRemovedAccountState(id)
        // Retire the old column before discovery can observe a same-name login
        // created while its previous directory was staged for deletion.
        accounts.removeAll { $0.id == id }
        columns.removeAll { $0.id == id }
        onColumnsChanged?()
        rediscover(force: true)
    }

    private func clearRemovedAccountState(_ id: String) {
        retireUsage(id)
        runtime[id] = nil
        if customNames[id] != nil {
            customNames[id] = nil
            UserDefaults.standard.set(customNames, forKey: "columnNames")
        }
        if hidden.remove(id) != nil {
            UserDefaults.standard.set(Array(hidden), forKey: "hiddenColumns")
        }
    }

    // MARK: - Опрос

    private func usageMatches(_ account: DiscoveredAccount, loginID: UUID?, route: AuthSwap$Codex.UsageOwner?) -> Bool? {
        switch account.source {
        case .codexHome:
            guard let loginID else { return nil }
            return Provider$Codex.cachedUsageMatches(loginID, account: account, route: route)
        case .claudeKeychain:
            guard let loginID else { return nil }
            return Provider$Claude.cachedUsageMatches(loginID, account: account)
        case .kimiHome, .grokAuth, .mock:
            return true
        }
    }

    private static func restoreUsage(_ cached: CachedColumn, to column: inout AccountColumn) {
        column.windows = cached.windows
        column.subtitle = cached.subtitle
        column.stats = cached.stats ?? []
        column.updatedAt = cached.updatedAt
        column.fromCache = true
        if column.status == .loading { column.status = .ok }
    }

    private static func clearUsage(_ column: inout AccountColumn) {
        column.windows = []
        column.subtitle = nil
        column.stats = []
        column.updatedAt = nil
        column.fromCache = false
    }

    private func markUnavailable(_ column: inout AccountColumn) {
        // Recheck the error promptly when the owner becomes readable again.
        switch column.status {
        case .reauth, .failed:
            runtime[column.id]?.recheckAfterUnavailable = true
        default:
            break
        }
        Self.clearUsage(&column)
        column.status = .unavailable
    }

    private func hideUsage(_ id: String) {
        guard let index = columns.firstIndex(where: { $0.id == id }), columns[index].updatedAt != nil else { return }
        Self.clearUsage(&columns[index])
    }

    /// Usage, history and notification state belong to one verified login epoch.
    private func retireUsage(_ id: String) {
        runtime[id]?.lastSuccessfulPoll = nil
        cache.remove(id: id)
        history.purge(columnID: id)
        notifier.purge(columnID: id)
        var epochs = UserDefaults.standard.dictionary(forKey: "usageLoginEpochs") as? [String: String] ?? [:]
        epochs[id] = nil
        UserDefaults.standard.set(epochs, forKey: "usageLoginEpochs")
    }

    private func fetch(_ account: DiscoveredAccount, generation: UUID) async {
        guard canPublishPoll(account, generation: generation) else { return }
        guard let provider = providers[account.provider] else {
            finish(account.id, generation: generation, outcome: .failure(L.t("error.noProvider")))
            return
        }
        let result = await provider.fetchValidated(account)
        guard canPublishPoll(account, generation: generation) else { return }
        if let isCurrent = result.isCurrent {
            do {
                let verified: Bool?
                if case .claudeKeychain = account.source {
                    verified = try AuthStorage$Claude.withAvailableKeychainLock { try isCurrent() }
                } else {
                    verified = try isCurrent()
                }
                guard verified == true else {
                    finish(account.id, generation: generation, outcome: .superseded)
                    return
                }
            } catch AuthSwap$Codex.Failure.busy {
                finish(account.id, generation: generation, outcome: .superseded)
                return
            } catch {
                hideUsage(account.id)
                finish(account.id, generation: generation, outcome: .failure(error.localizedDescription))
                return
            }
        }
        if result.loginID == nil || result.isCurrent == nil {
            switch account.source {
            case .claudeKeychain, .codexHome: hideUsage(account.id)
            case .kimiHome, .grokAuth, .mock: break
            }
        }
        if let loginID = result.loginID {
            if runtime[account.id]?.loginID != loginID {
                retireUsage(account.id)
                hideUsage(account.id)
                runtime[account.id]?.backoffStep = 0
            } else if result.isCurrent != nil,
                      let index = columns.firstIndex(where: { $0.id == account.id }), columns[index].updatedAt == nil,
                      let cached = cache.load(id: account.id) {
                switch result.outcome {
                case .failure, .rateLimited, .reauth:
                    // A verified login can recover its cache even when usage is unavailable.
                    Self.restoreUsage(cached, to: &columns[index])
                case .success, .superseded, .notAnAccount:
                    break
                }
            }
            runtime[account.id]?.loginID = loginID
            var epochs = UserDefaults.standard.dictionary(forKey: "usageLoginEpochs") as? [String: String] ?? [:]
            epochs[account.id] = loginID.uuidString
            UserDefaults.standard.set(epochs, forKey: "usageLoginEpochs")
        }
        finish(account.id, generation: generation, outcome: result.outcome)
    }

    private func canPublishPoll(_ account: DiscoveredAccount, generation: UUID) -> Bool {
        let id = account.id
        guard runtime[id]?.generation == generation else { return false }
        guard accountIsAvailable(id), pollingIsEnabled(for: account.provider) else {
            runtime[id]?.inFlight = false
            return false
        }
        return true
    }

    private func finish(_ id: String, generation: UUID, outcome: FetchOutcome) {
        guard var state = runtime[id], state.generation == generation else { return }
        state.inFlight = false
        guard let index = columns.firstIndex(where: { $0.id == id }) else {
            runtime[id] = state
            return
        }

        switch outcome {
        case .superseded:
            // Hide the old result until discovery proves which login owns the cache.
            hideUsage(id)
            state.nextDue = Date()
            runtime[id] = state
            rediscover(force: true)
            return

        case .success(let snapshot):
            state.backoffStep = 0
            let now = Date()
            state.nextDue = now.addingTimeInterval(Schedule.interval)
            state.lastSuccessfulPoll = now
            // Дописываем историю и считаем прогноз исчерпания для каждого окна.
            columns[index].windows = snapshot.windows.map { window in
                let samples = history.record(columnID: id, window: window, now: now)
                var enriched = window
                enriched.exhaustsAt = UsageHistory.projection(samples: samples,
                                                              current: window.utilization,
                                                              resetsAt: window.resetsAt, now: now)
                return enriched
            }
            columns[index].subtitle = snapshot.subtitle
            columns[index].stats = snapshot.stats
            columns[index].updatedAt = now
            columns[index].status = .ok
            columns[index].fromCache = false
            cache.save(columns[index])
            notifier.evaluate(column: columns[index])

        case .rateLimited(let retryAfter):
            let delay = retryAfter ?? Schedule.backoff[min(state.backoffStep, Schedule.backoff.count - 1)]
            state.backoffStep = min(state.backoffStep + 1, Schedule.backoff.count - 1)
            let until = Date().addingTimeInterval(delay)
            state.nextDue = until
            columns[index].status = .waiting(until: until)

        case .reauth(let message):
            state.backoffStep = 0
            state.nextDue = Date().addingTimeInterval(Schedule.interval)
            columns[index].status = .reauth(message)

        case .failure(let message):
            state.backoffStep = 0
            state.nextDue = Date().addingTimeInterval(Schedule.interval)
            columns[index].status = .failed(message)

        case .notAnAccount:
            // Запись без входа: запоминаем и убираем колонку при пересборке.
            if case .claudeKeychain(let service, _)? = account(for: id)?.source {
                AuthStorage$Claude.markNoLogin(service: service)
            }
            runtime[id] = state
            rediscover(force: true)
            return
        }

        state.recheckAfterUnavailable = false
        runtime[id] = state
    }
}

extension UsageStore {
    /// Только для офф-скрин рендера макета (NOTCHLIMITS_RENDER).
    func setColumnsForRendering(_ value: [AccountColumn]) {
        columns = value
    }
}
