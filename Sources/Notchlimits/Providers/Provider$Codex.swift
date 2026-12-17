import Foundation

/// Лимиты Codex: GET https://chatgpt.com/backend-api/wham/usage
///
/// Запрос собран ровно как в codex-rs/backend-client (rate_limit_resets.rs):
/// Bearer-токен из auth.json, идентификатор аккаунта отдельным заголовком
/// и User-Agent вида codex_cli_rs/<версия>.
struct Provider$Codex: UsageProvider {
    static var isPollingEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "codexUsagePolling") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "codexUsagePolling") }
    }

    private let endpoint = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

    struct Auth {
        let accessToken: String
        let accountID: String
        let email: String?
        let expiresAt: Date?
    }

    func fetch(_ account: DiscoveredAccount) async -> FetchOutcome {
        let result = await fetchValidated(account)
        return result.outcome
    }

    func fetchValidated(_ account: DiscoveredAccount) async -> UsageFetchResult {
        guard Self.isPollingEnabled else { return UsageFetchResult(outcome: .superseded) }
        return await fetchResult(account)
    }

    /// nil means the routed login has no readable and current proof.
    static func cachedUsageMatches(_ loginID: UUID, account: DiscoveredAccount,
                                   route: AuthSwap$Codex.UsageOwner?) -> Bool? {
        guard case .codexHome(let home) = account.source else { return nil }
        return AuthSwap$Codex.cachedUsageMatches(loginID, columnID: account.id, home: home, route: route)
    }

    private func fetchResult(_ account: DiscoveredAccount) async -> UsageFetchResult {
        guard case .codexHome(let home) = account.source else {
            return UsageFetchResult(outcome: .failure(L.t("error.unknownSource")))
        }

        let owner = AuthSwap$Codex.loginOwner(columnID: account.id, home: home)
        // Спящий вход продлеваем заранее, пока приложение на другом аккаунте.
        let renewal = await Renewal$Codex.shared.renew(columnID: account.id, home: home, force: false)
        if renewal == .rejected || renewal == .uncertain {
            return result(.reauth(L.t("column.reauth")), owner: owner, columnID: account.id, home: home)
        }

        let snapshot: AuthSwap$Codex.AuthSnapshot?
        do { snapshot = try AuthSwap$Codex.authSnapshot(columnID: account.id, home: home) }
        catch { return result(.failure(error.localizedDescription), owner: owner, columnID: account.id, home: home) }
        let response = await request(snapshot, owner: owner, columnID: account.id, home: home)
        guard case .reauth = response.outcome else { return response }
        if renewal == .unavailable {
            return UsageFetchResult(outcome: .failure(L.t("error.network")), isCurrent: response.isCurrent,
                                    loginID: response.loginID)
        }
        // Не продлеваем второй раз в одном опросе после успешной ротации.
        guard renewal == .skipped, let snapshot else { return response }
        // Сервер отверг ещё живой по сроку токен — пробуем продлить и повторить.
        guard await Renewal$Codex.shared.renew(columnID: account.id, home: home, force: true,
                                             expected: snapshot) == .renewed else {
            // A forced refresh yields while CLI can replace the usage session.
            do {
                guard try AuthSwap$Codex.isCurrent(snapshot, columnID: account.id, home: home) else {
                    return result(.superseded, snapshot: snapshot, columnID: account.id, home: home)
                }
            } catch { return result(.failure(error.localizedDescription), snapshot: snapshot, columnID: account.id, home: home) }
            return response
        }
        let renewedOwner = AuthSwap$Codex.loginOwner(columnID: account.id, home: home)
        do {
            return await request(try AuthSwap$Codex.authSnapshot(columnID: account.id, home: home),
                                 owner: renewedOwner, columnID: account.id, home: home)
        } catch { return result(.failure(error.localizedDescription), owner: renewedOwner, columnID: account.id, home: home) }
    }

    private func result(_ outcome: FetchOutcome, snapshot: AuthSwap$Codex.AuthSnapshot,
                        columnID: String, home: URL) -> UsageFetchResult {
        UsageFetchResult(outcome: outcome, isCurrent: {
            try AuthSwap$Codex.isCurrent(snapshot, columnID: columnID, home: home)
        }, loginID: AuthSwap$Codex.usageLogin(snapshot.data))
    }

    private func result(_ outcome: FetchOutcome, owner: AuthSwap$Codex.LoginOwner,
                        columnID: String, home: URL) -> UsageFetchResult {
        UsageFetchResult(outcome: outcome, isCurrent: {
            try AuthSwap$Codex.isCurrent(owner, columnID: columnID, home: home)
        }, loginID: AuthSwap$Codex.usageLogin(owner))
    }

    private func request(_ snapshot: AuthSwap$Codex.AuthSnapshot?, owner: AuthSwap$Codex.LoginOwner,
                         columnID: String, home: URL) async -> UsageFetchResult {
        guard let snapshot else {
            return result(.reauth(L.t("column.reauth")), owner: owner, columnID: columnID, home: home)
        }
        func checked(_ outcome: FetchOutcome) -> UsageFetchResult {
            result(outcome, snapshot: snapshot, columnID: columnID, home: home)
        }
        guard let auth = Self.parseAuth(snapshot.data) else { return checked(.reauth(L.t("column.reauth"))) }
        if let expiresAt = auth.expiresAt, expiresAt.timeIntervalSinceNow < 60 {
            return checked(.reauth(L.t("column.reauth")))
        }

        let headers = [
            "Authorization": "Bearer \(auth.accessToken)",
            "ChatGPT-Account-ID": auth.accountID,
            "User-Agent": Self.userAgent,
            "Accept": "application/json",
            "Accept-Language": "*"
        ]

        let response = await HTTPClient.shared.get(endpoint, headers: headers, shouldSend: { Self.isPollingEnabled })
        do {
            guard try AuthSwap$Codex.isCurrent(snapshot, columnID: columnID, home: home) else { return checked(.superseded) }
        } catch { return checked(.failure(error.localizedDescription)) }
        switch response {
        case .failure(let error):
            if case .transport(let message) = error { return checked(.failure(message)) }
            return checked(.failure(L.t("error.network")))

        case .success(let response):
            switch response.status {
            case 200:
                guard let windows = Self.parse(response.data) else {
                    return checked(.failure(L.t("error.parse")))
                }
                let email = Self.email(from: response.data) ?? auth.email
                return checked(.success(UsageSnapshot(subtitle: Self.subtitle(from: response.data, email: email),
                                              windows: windows,
                                              stats: Self.stats(from: response.data))))
            case 401:
                return checked(.reauth(L.t("column.reauth")))
            case 403:
                return checked(.failure(L.t("error.http", response.status)))
            case 429:
                return checked(.rateLimited(retryAfter: response.retryAfter))
            default:
                return checked(.failure(L.t("error.http", response.status)))
            }
        }
    }

    // MARK: - auth.json

    static func readAuth(codexHome: URL) -> Auth? {
        guard let data = try? AuthSwap$Codex.authData(home: codexHome) else { return nil }
        return parseAuth(data)
    }

    static func parseAuth(_ data: Data) -> Auth? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        // Режим apikey до usage-эндпоинта не дотягивается — нужен вход через ChatGPT.
        if let mode = root["auth_mode"] as? String, mode != "chatgpt" { return nil }

        guard let tokens = root["tokens"] as? [String: Any],
              let accessToken = tokens["access_token"] as? String, !accessToken.isEmpty,
              let accountID = tokens["account_id"] as? String, !accountID.isEmpty
        else { return nil }

        let email = (tokens["id_token"] as? String).flatMap(JWT.email)
        return Auth(accessToken: accessToken,
                    accountID: accountID,
                    email: email,
                    expiresAt: JWT.expiry(accessToken))
    }

    private static let userAgent: String = {
        let version = BinaryLocator.codex().map {
            BinaryLocator.version(of: $0, fallback: "0.0.0")
        } ?? "0.0.0"
        return "codex_cli_rs/\(version)"
    }()

    // MARK: - Разбор ответа

    static func email(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return root["email"] as? String
    }

    /// «Pro · user@example.com» — план из ответа, почта из ответа или id_token.
    static func subtitle(from data: Data, email: String?) -> String? {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let plan = (root?["plan_type"] as? String)
            .flatMap { $0.isEmpty ? nil : Provider$Claude.humanized($0) }
        let parts = [plan, email].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Всё, что эндпоинт отдаёт помимо процентов и что стоит показать.
    static func stats(from data: Data) -> [UsageStat] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        var result: [UsageStat] = []

        if let credits = root["credits"] as? [String: Any] {
            if credits["unlimited"] as? Bool == true {
                result.append(UsageStat(key: "credits",
                                        label: L.t("stat.credits"),
                                        value: L.t("stat.unlimited")))
            } else if let balance = number(credits["balance"]), balance > 0 {
                result.append(UsageStat(key: "credits",
                                        label: L.t("stat.credits"),
                                        value: Format.compact(balance)))
            }
        }

        // Досрочные сбросы: сколько «полных сбросов» доступно (их можно применить
        // к упершемуся окну). Признак доступности — `available_count` (совпадает
        // со `status: "available"` в детальном эндпоинте и с тем, что показывает
        // само приложение ChatGPT). `applicable_available_count` тут не подходит:
        // он равен 0, даже когда все кредиты доступны, — на нём мы ошибочно
        // рисовали «0 / 3».
        if let resets = root["rate_limit_reset_credits"] as? [String: Any],
           let available = number(resets["available_count"]), available > 0 {
            result.append(UsageStat(key: "resetCredits",
                                    label: L.t("stat.resetCredits"),
                                    value: Format.compact(available)))
        }

        return result
    }

    /// Числа в ответе приходят и как number, и как строка («balance»: «0»).
    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }

    static func parse(_ data: Data) -> [LimitWindow]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        var windows: [LimitWindow] = []
        if let rateLimit = root["rate_limit"] as? [String: Any] {
            windows += self.windows(from: rateLimit, prefix: nil, keyPrefix: "main")
        }

        if let additional = root["additional_rate_limits"] as? [[String: Any]] {
            for (index, entry) in additional.enumerated() {
                let name = (entry["limit_name"] as? String)
                    ?? (entry["metered_feature"] as? String)
                guard let nested = entry["rate_limit"] as? [String: Any] else { continue }
                windows += self.windows(from: nested,
                                        prefix: name,
                                        keyPrefix: name ?? "extra\(index)")
            }
        }

        return windows
    }

    private static func windows(from rateLimit: [String: Any],
                                prefix: String?,
                                keyPrefix: String) -> [LimitWindow] {
        var result: [LimitWindow] = []
        for slot in ["primary_window", "secondary_window"] {
            guard let window = rateLimit[slot] as? [String: Any],
                  let used = (window["used_percent"] as? NSNumber)?.doubleValue
            else { continue }

            let seconds = (window["limit_window_seconds"] as? NSNumber)?.doubleValue
            var resetsAt: Date?
            if let reset = (window["reset_at"] as? NSNumber)?.doubleValue {
                resetsAt = Date(timeIntervalSince1970: reset)
            } else if let after = (window["reset_after_seconds"] as? NSNumber)?.doubleValue {
                resetsAt = Date().addingTimeInterval(after)
            }

            var title = self.title(forWindowSeconds: seconds)
            if let prefix, !prefix.isEmpty { title = "\(prefix) · \(title)" }

            result.append(LimitWindow(key: "\(keyPrefix).\(slot)",
                                      title: title,
                                      utilization: max(0, min(used, 100)),
                                      resetsAt: resetsAt))
        }
        return result
    }

    /// Имя окна выводим из его длительности — набор окон в ответе не фиксирован.
    static func title(forWindowSeconds seconds: Double?) -> String {
        guard let seconds, seconds > 0 else { return L.t("window.generic") }
        let hours = Int((seconds / 3_600).rounded())
        if hours == 5 { return L.t("window.fiveHour") }
        if hours == 168 { return L.t("window.week") }
        if hours % 24 == 0 { return L.t("window.days", hours / 24) }
        return L.t("window.hours", hours)
    }
}
