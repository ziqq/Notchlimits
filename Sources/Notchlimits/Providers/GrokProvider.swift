import Darwin
import Foundation

struct GrokProvider: UsageProvider {
    private struct Reply: Decodable {
        struct Billing: Decodable {
            struct Config: Decodable {
                struct Period: Decodable {
                    let type: String?
                    let end: String?
                }
                let creditUsagePercent: Double?
                let currentPeriod: Period?
                let billingPeriodEnd: String?
            }
            let config: Config?
            let subscription_tier: String?
        }

        struct RPCError: Decodable {
            let code: Int?
            let message: String
        }
        let result: Billing?
        let error: RPCError?
    }

    private struct AuthInfo: Decodable {
        struct Account: Decodable {
            let email: String?
        }
        let result: Account?
    }

    private struct PlanUsage: Decodable {
        let status: String
        let plan: String?
        let period: String?
        let usedPercent: Double?
        let resetsAt: String?
    }

    func fetch(_ account: DiscoveredAccount) async -> FetchOutcome {
        guard case .grokAuth(let auth) = account.source else {
            return .failure(L.t("error.unknownSource"))
        }
        guard let binary = BinaryLocator.grok() else {
            return .failure(L.t("setup.missing.title", "grok"))
        }
        return await Task.detached(priority: .utility) {
            var environment = UsageProcess.environment(for: .grok)
            environment["GROK_AUTH_PATH"] = auth.path
            environment["GROK_AUTH"] = nil
            let deadline = DispatchTime.now() + 25
            do {
                if let outcome = try Self.fetchLegacyBilling(binary: binary, environment: environment, deadline: deadline) {
                    return outcome
                }
                return try Self.fetchPlanUsage(binary: binary, environment: environment, deadline: deadline)
            } catch UsageProcess.Failure.timeout {
                return .failure(L.t("error.timeout"))
            } catch {
                return .failure(L.t("error.network"))
            }
        }.value
    }

    private static func fetchLegacyBilling(binary: URL, environment: [String: String],
                                           deadline: DispatchTime) throws -> FetchOutcome? {
        let process = try UsageProcess(binary: binary, arguments: ["agent", "--no-leader", "stdio"],
                                       environment: environment)
        func request(_ id: Int, _ method: String, params: [String: Any] = [:]) throws -> Data {
            try process.send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            while true {
                let data = try process.line(until: deadline)
                if let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any], reply["id"] as? Int == id {
                    if id == 1, reply["result"] == nil { throw UsageProcess.Failure.invalidOutput }
                    return data
                }
            }
        }
        _ = try request(1, "initialize", params: [
            "protocolVersion": 1, "clientCapabilities": [:], "clientInfo": ["name": "Notchlimits", "version": "1"]
        ])
        let data = try request(2, "_x.ai/billing")
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            return .failure(L.t("error.parse"))
        }
        // The unified CLI removed the billing RPC. Older versions still use it.
        if reply.error?.code == -32601 { return nil }
        if reply.error?.message == "Authentication required" {
            return .reauth(L.t("column.reauth"))
        }
        guard let billing = reply.result, let config = billing.config else {
            return .failure(L.t("error.parse"))
        }
        let reset = config.currentPeriod?.end.flatMap(Format.iso8601) ?? config.billingPeriodEnd.flatMap(Format.iso8601)
        let outcome = snapshot(plan: billing.subscription_tier, period: config.currentPeriod?.type,
                               percent: config.creditUsagePercent, reset: reset)
        guard case .success(var snapshot) = outcome else { return outcome }
        if let data = try? request(3, "_x.ai/auth/info"),
           let info = try? JSONDecoder().decode(AuthInfo.self, from: data),
           let email = info.result?.email, !email.isEmpty {
            snapshot.subtitle = [snapshot.subtitle, email].compactMap { $0 }.joined(separator: " · ")
        }
        return .success(snapshot)
    }

    private static func fetchPlanUsage(binary: URL, environment: [String: String],
                                       deadline: DispatchTime) throws -> FetchOutcome {
        guard DispatchTime.now() < deadline else { throw UsageProcess.Failure.timeout }
        // Unix socket paths are short on macOS. Use a private short-lived path
        // so usage cannot attach to a daemon for another login.
        var template = Array("/tmp/notchlimits-grok.XXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let directory = URL(fileURLWithPath: String(cString: template), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("leader.sock").path
        var environment = environment
        environment["GROK_AGENT_HOST_SOCKET"] = socket + ".daemon"
        environment["GROK_SHARED_DAEMON"] = "0"
        environment["GROK_SHARED_DAEMON_KEEP_ALIVE"] = "0"
        let process = try UsageProcess(binary: binary, arguments: ["usage", "--json", "--leader-socket", socket],
                                       environment: environment, captureStandardError: true)
        let output = try process.completedOutput(until: deadline)
        guard output.status == 0 else {
            if String(decoding: output.stderr, as: UTF8.self).lowercased().contains("not signed in") {
                return .reauth(L.t("column.reauth"))
            }
            return .failure(L.t("column.usageUnavailable"))
        }
        guard let usage = try? JSONDecoder().decode(PlanUsage.self, from: output.stdout) else {
            return .failure(L.t("error.parse"))
        }
        guard usage.status == "ok" else { return .failure(L.t("column.usageUnavailable")) }
        return snapshot(plan: usage.plan, period: usage.period, percent: usage.usedPercent,
                        reset: usage.resetsAt.flatMap(Format.iso8601))
    }

    private static func snapshot(plan: String?, period: String?, percent: Double?, reset: Date?) -> FetchOutcome {
        let title: String
        switch period {
        case "USAGE_PERIOD_TYPE_WEEKLY", "weekly": title = L.t("window.week")
        case "USAGE_PERIOD_TYPE_MONTHLY", "monthly": title = L.t("window.monthTotal")
        default: title = L.t("window.generic")
        }
        if let percent, (0...100).contains(percent) {
            let window = LimitWindow(key: period ?? "credits", title: title, utilization: percent, resetsAt: reset)
            return .success(UsageSnapshot(subtitle: plan, windows: [window]))
        }
        guard let reset else {
            guard percent == nil else { return .failure(L.t("error.parse")) }
            return .success(UsageSnapshot(subtitle: plan, windows: []))
        }
        return .success(UsageSnapshot(subtitle: plan, windows: [],
                                     stats: [UsageStat(key: "period", label: title, value: reset.formatted(date: .abbreviated, time: .shortened))]))
    }
}
