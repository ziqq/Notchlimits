import Foundation

// Compile the production provider without the rest of the app or any real accounts.
enum AuthStorage$Codex {
    enum LoginSelection: Equatable {}
}

enum BinaryLocator {
    static func kimi() -> URL? { URL(fileURLWithPath: CommandLine.arguments[3]) }
    static func grok() -> URL? { URL(fileURLWithPath: CommandLine.arguments[3]) }
}

@main
enum GrokUsage {
    static func main() async {
        let scenario = CommandLine.arguments[1]
        let fixture = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        if scenario == "kimi" {
            checkKimiQuota()
            return
        }
        let telemetryAllowed = scenario.hasSuffix("-allowed")
        if telemetryAllowed {
            UserDefaults.standard.setVolatileDomain(["allowUsageCLITelemetry": true], forName: UserDefaults.argumentDomain)
        }
        setenv("NOTCHLIMITS_FIXTURE_TELEMETRY_ALLOWED", telemetryAllowed ? "1" : "0", 1)
        if scenario.hasPrefix("kimi-") {
            guard UsageProcess.allowsOptionalTelemetry == telemetryAllowed else {
                print("Unexpected telemetry preference for \(scenario)")
                exit(1)
            }
            setenv("NOTCHLIMITS_KIMI_FIXTURE_HOME", fixture.path, 1)
            unsetenv("KIMI_DISABLE_TELEMETRY")
            do {
                try Data("synthetic-server-token".utf8).write(to: fixture.appendingPathComponent("server.token"))
                let account = DiscoveredAccount(id: "kimi:fixture", provider: .kimi, profileName: "fixture",
                                                source: .kimiHome(fixture))
                let outcome = await KimiProvider().fetch(account)
                guard case .success(let snapshot) = outcome, snapshot.windows.first?.utilization == 25 else {
                    print("Unexpected Kimi usage outcome for \(scenario): \(outcome)")
                    exit(1)
                }
                return
            } catch {
                print("Could not prepare Kimi fixture: \(error)")
                exit(1)
            }
        }
        for key in ["GROK_TELEMETRY_ENABLED", "GROK_TELEMETRY_TRACE_UPLOAD",
                    "GROK_TELEMETRY_MIXPANEL_ENABLED", "GROK_EXTERNAL_OTEL", "GROK_FEEDBACK_ENABLED"] {
            setenv(key, key == "GROK_TELEMETRY_MIXPANEL_ENABLED" ? "0" : "1", 1)
        }

        let auth = fixture.appendingPathComponent("selected-auth.json")
        setenv("NOTCHLIMITS_GROK_FIXTURE", scenario, 1)
        setenv("NOTCHLIMITS_GROK_FIXTURE_AUTH", auth.path, 1)
        setenv("GROK_AUTH", "unrelated-environment-login", 1)
        let account = DiscoveredAccount(id: "grok:fixture", provider: .grok, profileName: "fixture", source: .grokAuth(auth))
        let outcome = await GrokProvider().fetch(account)
        let expectedReset = Format.iso8601("2026-12-20T10:30:00Z")
        let passed: Bool
        switch (scenario, outcome) {
        case ("unified", .success(let usage)), ("unified-allowed", .success(let usage)):
            passed = usage.subtitle == "Free" && usage.windows.count == 1
                && usage.windows.first?.utilization == 34.5 && usage.windows.first?.resetsAt == expectedReset
        case ("legacy", .success(let usage)):
            passed = usage.subtitle == "SuperGrok · fixture@example.invalid" && usage.windows.count == 1
                && usage.windows.first?.utilization == 41 && usage.windows.first?.resetsAt == expectedReset
        case ("without-percent", .success(let usage)):
            passed = usage.subtitle == "Free" && usage.windows.isEmpty && usage.stats.map(\.key) == ["period"]
        case ("empty", .success(let usage)):
            passed = usage.subtitle == "Free" && usage.windows.isEmpty && usage.stats.isEmpty
        case ("signed-out", .reauth(let message)):
            passed = message == L.t("column.reauth")
        case ("malformed", .failure(let message)):
            passed = message == L.t("error.parse")
        case ("no-billing-data", .failure(let message)):
            passed = message == L.t("column.usageUnavailable")
        case ("legacy-error", .failure(let message)):
            passed = message == L.t("error.parse")
        default:
            passed = false
        }
        if !passed {
            print("Unexpected Grok usage outcome for \(scenario): \(outcome)")
            exit(1)
        }
    }

    private static func checkKimiQuota() {
        func parse(_ fields: String) -> FetchOutcome {
            KimiProvider.parse(Data(fields.utf8))
        }
        guard case .success(let empty) = parse(#"{"code":0,"data":{"kind":"ok","quota":{"usages":{},"extraUsage":null}}}"#),
              empty.windows.isEmpty,
              case .success(let active) = parse(#"{"code":0,"data":{"kind":"ok","quota":{"usages":{"limit5h":{"usedRatio":0.8}}}}}"#),
              active.windows.first?.utilization == 80,
              case .reauth = parse(#"{"code":0,"data":{"kind":"error","status":401}}"#),
              case .failure(let malformed) = parse(#"{"code":0,"data":{"kind":"ok","quota":{"usages":[]}}}"#),
              malformed == L.t("error.parse") else {
            print("Kimi failed to distinguish an empty quota from active, signed-out or malformed responses")
            exit(1)
        }
    }
}
