import Foundation

// Compile the production provider without the rest of the app or any real accounts.
enum AuthStorage$Codex {
    enum LoginSelection: Equatable {}
}

enum BinaryLocator {
    static func grok() -> URL? { URL(fileURLWithPath: CommandLine.arguments[3]) }
}

@main
enum GrokUsage {
    static func main() async {
        let scenario = CommandLine.arguments[1]
        let fixture = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let auth = fixture.appendingPathComponent("selected-auth.json")
        setenv("NOTCHLIMITS_GROK_FIXTURE", scenario, 1)
        setenv("NOTCHLIMITS_GROK_FIXTURE_AUTH", auth.path, 1)
        setenv("GROK_AUTH", "unrelated-environment-login", 1)
        let account = DiscoveredAccount(id: "grok:fixture", provider: .grok, profileName: "fixture", source: .grokAuth(auth))
        let outcome = await GrokProvider().fetch(account)
        let expectedReset = Format.iso8601("2026-12-20T10:30:00Z")
        let passed: Bool
        switch (scenario, outcome) {
        case ("unified", .success(let usage)):
            passed = usage.subtitle == "Free" && usage.windows.count == 1
                && usage.windows.first?.utilization == 34.5 && usage.windows.first?.resetsAt == expectedReset
        case ("legacy", .success(let usage)):
            passed = usage.subtitle == "SuperGrok · fixture@example.invalid" && usage.windows.count == 1
                && usage.windows.first?.utilization == 41 && usage.windows.first?.resetsAt == expectedReset
        case ("without-percent", .success(let usage)):
            passed = usage.subtitle == "Free" && usage.windows.isEmpty && usage.stats.map(\.key) == ["period"]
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
}
