private enum DesktopFixture {
    static var running = true
    static var stops = 0
    static var opens = 0
    static var installed = true
    static var duringStop: (() -> Void)?
    static var openArguments: [String] = []
}

final class NSRunningApplication {
    static func runningApplications(withBundleIdentifier _: String) -> [NSRunningApplication] {
        DesktopFixture.running ? [NSRunningApplication()] : []
    }

    func terminate() {
        DesktopFixture.stops += 1
        DesktopFixture.duringStop?()
        DesktopFixture.running = false
    }
}

final class NSWorkspace {
    static let shared = NSWorkspace()

    final class OpenConfiguration {
        var activates = false
        var arguments: [String] = []
    }

    func urlForApplication(withBundleIdentifier _: String) -> URL? {
        DesktopFixture.installed ? Fixture.root.appendingPathComponent("Desktop.app") : nil
    }

    func openApplication(at _: URL, configuration: OpenConfiguration,
                         completionHandler: (NSRunningApplication?, Error?) -> Void) {
        DesktopFixture.opens += 1
        DesktopFixture.openArguments = configuration.arguments
        DesktopFixture.running = true
        completionHandler(NSRunningApplication(), nil)
    }
}

@main
@MainActor
enum Switching$Authentication {
    private static let manager = Foundation.FileManager.default

    static func main() async {
        do {
            let scenario = CommandLine.arguments[1]
            if scenario.hasPrefix("codex-preflight-") { try await codexRejectsBeforeStop(scenario) }
            else if scenario.hasPrefix("codex-") { try await codex(scenario) }
            else if scenario == "claude-removal-worker" { try await claudeRemovalUsesWorker() }
            else if scenario.hasPrefix("claude-readded-") { try await claudeReadded(scenario) }
            else { try await claude(scenario) }
        } catch {
            print("FAIL: \(error)")
            exit(1)
        }
    }

    private static func switchAccount(_ switcher: any AppAccountSwitcher,
                                      to account: DiscoveredAccount) async -> Bool {
        await withCheckedContinuation { continuation in
            switcher.switchTo(account) { result in
                switch result {
                case .success: continuation.resume(returning: true)
                case .failure: continuation.resume(returning: false)
                }
            }
        }
    }

    private static func removeAccount(_ account: DiscoveredAccount,
                                      login: AuthSwap$Codex.ActionLogin? = nil) async throws {
        let result = await withCheckedContinuation { continuation in
            AccountRemoval.remove(account, expectedLogin: login) { result in
                continuation.resume(returning: (result, Thread.isMainThread))
            }
        }
        try expect(result.1, "Manual removal did not report completion on the main thread")
        try result.0.get()
    }

    private static func claude(_ scenario: String) async throws {
        let account = Fixture.claudeAccount
        Fixture.keychain = Fixture.claudeLogin("selected", expired: false)
        let support = DesktopApp.supportDirectory.appendingPathComponent("claude-cli")
        let pointer = support.appendingPathComponent("selected-profile")
        let startup = Fixture.root.appendingPathComponent(".zshrc")
        let previous = "/previous-cli-profile\n"
        try manager.createDirectory(at: support, withIntermediateDirectories: true)
        try Data(previous.utf8).write(to: pointer)

        switch scenario {
        case "claude-shell": Fixture.shell = "/opt/homebrew/bin/fish"
        case "claude-startup": try manager.createDirectory(at: startup, withIntermediateDirectories: true)
        case "claude-toggle-off": DesktopFixture.duringStop = { CLISelection$Claude.isEnabled = false }
        case "claude-toggle-on":
            CLISelection$Claude.isEnabled = false
            DesktopFixture.duringStop = { CLISelection$Claude.isEnabled = true }
        case "claude-missing-desktop": DesktopFixture.installed = false
        case "claude-stage-worker": break
        default: throw Failure(description: "Unknown Claude scenario")
        }
        if ["claude-stage-worker", "claude-toggle-on"].contains(scenario) {
            Fixture.beforeDirectoryCreate = { url in
                if url.lastPathComponent.hasPrefix("notchlimits-zsh-") {
                    try expect(!Thread.isMainThread, "Claude zsh startup probe ran on the main thread")
                }
            }
        }

        let switcher = AppSwitcher$Claude()
        let success = await switchAccount(switcher, to: account)
        let staged = try manager.contentsOfDirectory(atPath: support.path)
        try expect(!staged.contains { $0.hasPrefix(".selected-profile-") }
                   && AppSwitchState.inProgress.isEmpty, "Switch left pending CLI state")
        let selected = try String(contentsOf: pointer)
        switch scenario {
        case "claude-shell", "claude-startup":
            try expect(!success && DesktopFixture.running && DesktopFixture.stops == 0
                       && DesktopFixture.opens == 0 && selected == previous,
                       "CLI preparation failure stopped the outgoing Desktop")
            if scenario == "claude-startup" { try manager.removeItem(at: startup) }
            Fixture.shell = "/bin/zsh"
            let retry = await switchAccount(switcher, to: account)
            try expect(retry && DesktopFixture.stops == 1 && DesktopFixture.opens == 1
                       && (try String(contentsOf: pointer)) == "\n", "Corrected settings could not retry the switch")
        case "claude-missing-desktop":
            try expect(!success && DesktopFixture.stops == 0 && DesktopFixture.opens == 0
                       && !manager.fileExists(atPath: startup.path) && selected == previous,
                       "Missing Desktop modified shell configuration")
        default:
            let publishes = ["claude-toggle-on", "claude-stage-worker"].contains(scenario)
            try expect(success && DesktopFixture.stops == 1 && DesktopFixture.opens == 1
                       && selected == (publishes ? "\n" : previous),
                       "The final CLI setting did not control publication")
        }
        try expect(Fixture.refreshCalls == 0 && Fixture.keychainWrites == 0,
                   "Desktop switch performed a renewal or wrote Claude credentials")
    }

    private static func claudeRemovalUsesWorker() async throws {
        let directory = ProfileDirectories.claudeRoot.appendingPathComponent("remove", isDirectory: true)
        let service = AuthStorage$Claude.profileService(forConfigPath: directory.path)
        Fixture.claudeEntries = [service: Fixture.claudeLogin("selected", expired: false)]
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let account = Discovery$Real().discover().first(where: { $0.id == "claude:" + service }) else {
            throw Failure(description: "Could not discover the Claude profile to remove")
        }
        let desktop = DesktopApp.supportDirectory.appendingPathComponent("claude-app/" + AppSwitcher$Claude.key(for: account.id))
        let cache = desktop.appendingPathComponent("Cache/data")
        try manager.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: cache)
        Fixture.beforeDirectoryRemoval = { url in
            if url.path == desktop.path {
                try expect(!Thread.isMainThread, "Recursive Desktop profile cleanup ran on the main thread")
            }
        }
        try await removeAccount(account)
        try expect(!manager.fileExists(atPath: desktop.path) && AppSwitchState.inProgress.isEmpty,
                   "Claude removal did not finish its Desktop profile cleanup")
    }

    private static func codexRejectsBeforeStop(_ scenario: String) async throws {
        let home = AuthSwap$Codex.baseHome
        let unavailable = scenario.hasSuffix("unavailable")
        let mode = unavailable ? "keyring" : "file"
        try Fixture.codexLogin(home, account: "selected", mode: mode)
        guard let account = Discovery$Real().discover().first(where: { $0.id == AuthSwap$Codex.defaultColumnID }) else {
            throw Failure(description: "Could not discover the primary Codex login")
        }
        let switcher = AppSwitcher$Codex()
        Fixture.denyCodexRead = unavailable
        Fixture.denyCodexMetadata = unavailable
        let proof = AuthSwap$Codex.actionLogin(for: account)
        switcher.captureSelection(account)
        Fixture.denyCodexRead = false
        Fixture.denyCodexMetadata = false
        if unavailable {
            guard case .unavailable? = proof else { throw Failure(description: "Fixture did not capture an unavailable login") }
        } else {
            guard case .readable? = proof else { throw Failure(description: "Fixture did not pin the original login") }
            try Fixture.codexLogin(home, account: "replacement", mode: mode)
        }
        let preserved = try AuthSwap$Codex.authData(home: home)
        let switched = await switchAccount(switcher, to: account)
        do {
            try await removeAccount(account, login: proof)
            throw Failure(description: "Manual removal accepted the unavailable or stale login")
        } catch AuthSwap$Codex.Failure.busy {}
        try expect(!switched && DesktopFixture.running && DesktopFixture.stops == 0 && DesktopFixture.opens == 0
                   && AppSwitchState.inProgress.isEmpty && (try AuthSwap$Codex.authData(home: home)) == preserved,
                   "Preflight stopped the outgoing Desktop or changed its verified login")
    }

    private static func claudeReadded(_ scenario: String) async throws {
        let directory = ProfileDirectories.claudeRoot.appendingPathComponent("work", isDirectory: true)
        let service = AuthStorage$Claude.profileService(forConfigPath: directory.path)
        let columnID = "claude:" + service
        Fixture.claudeEntries = [:]
        func addProfile(_ name: String) throws -> DiscoveredAccount {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: Fixture.claudeLogin(name, expired: false))
            try data.write(to: directory.appendingPathComponent(".credentials.json"), options: .atomic)
            guard let account = Discovery$Real().discover().first(where: { $0.id == columnID }) else {
                throw Failure(description: "Real discovery missed the Claude profile")
            }
            return account
        }

        let selected = try addProfile("selected")
        let originalKey = AppSwitcher$Claude.key(for: columnID)
        let cliEnabled = scenario.hasSuffix("-cli-on")
        let beforeStop = scenario.hasPrefix("claude-readded-confirmation-")
        CLISelection$Claude.isEnabled = cliEnabled
        let pointer = DesktopApp.supportDirectory.appendingPathComponent("claude-cli/selected-profile")
        try manager.createDirectory(at: pointer.deletingLastPathComponent(), withIntermediateDirectories: true)
        let originalSelection = Fixture.root.appendingPathComponent("previous-cli").path + "\n"
        try Data(originalSelection.utf8).write(to: pointer)
        let originalMarker = "previous-desktop"
        UserDefaults.standard.set(originalMarker, forKey: "currentClaudeAppAccount")

        let switcher: any AppAccountSwitcher = AppSwitcher$Claude()
        var replacement: Result<DiscoveredAccount, Error>?
        func readdProfile() throws -> DiscoveredAccount {
            try AccountRemoval.remove(selected)
            return try addProfile("replacement")
        }
        if beforeStop {
            switcher.captureSelection(selected)
            replacement = Result { try readdProfile() }
        } else {
            DesktopFixture.duringStop = { replacement = Result { try readdProfile() } }
        }

        let acceptedStaleSelection = await switchAccount(switcher, to: selected)
        DesktopFixture.duringStop = nil
        guard let replacement else { throw Failure(description: "Desktop did not reach the removal boundary") }
        let rediscovered = try replacement.get()
        let replacementKey = AppSwitcher$Claude.key(for: columnID)
        try expect(rediscovered.id == selected.id && replacementKey != originalKey,
                   "Removal and re-addition must produce a new Desktop generation at the same column ID")
        try expect(!acceptedStaleSelection && DesktopFixture.opens == 0 && DesktopFixture.stops == (beforeStop ? 0 : 1)
                   && UserDefaults.standard.string(forKey: "currentClaudeAppAccount") == originalMarker
                   && (try String(contentsOf: pointer)) == originalSelection,
                   "Stale selection launched the replacement profile or changed the prior Desktop or CLI selection")

        let acceptedFreshSelection = await switchAccount(switcher, to: rediscovered)
        let replacementDesktop = DesktopApp.supportDirectory.appendingPathComponent("claude-app/\(replacementKey)")
        try expect(acceptedFreshSelection && DesktopFixture.opens == 1
                   && DesktopFixture.openArguments == ["--user-data-dir=\(replacementDesktop.path)"]
                   && switcher.isOpenInApp(columnID: columnID) == true
                   && (try String(contentsOf: pointer)) == (cliEnabled ? directory.path + "\n" : originalSelection)
                   && AppSwitchState.inProgress.isEmpty,
                   "A fresh selection could not open the replacement or ignored the CLI option")
    }

    private static func codex(_ scenario: String) async throws {
        let native = AuthSwap$Codex.baseHome
        let selected = ProfileDirectories.codexRoot.appendingPathComponent("work")
        try Fixture.codexLogin(native, account: "primary", mode: "file")
        try Fixture.codexLogin(selected, account: "selected", mode: "file")
        let primary = try AuthSwap$Codex.authData(home: native)
        let selectedLogin = try AuthSwap$Codex.authData(home: selected)
        let selectedID = AuthSwap$Codex.profileColumnID("work")
        let defaultID = AuthSwap$Codex.defaultColumnID
        let replacesBackup = scenario == "codex-replaced-backup"
        let logsOutBackup = scenario == "codex-logged-out-backup"
        let missingPrimary = scenario == "codex-missing-primary"
        let restoresPrimary = missingPrimary || replacesBackup || logsOutBackup
        if restoresPrimary {
            try AuthSwap$Codex.activate(columnID: selectedID, home: selected)
            if missingPrimary { try manager.removeItem(at: native) }
        }
        let targetID = restoresPrimary ? defaultID : selectedID
        guard let account = Discovery$Real().discover().first(where: { $0.id == targetID }) else {
            throw Failure(description: "Real discovery did not find the switch target")
        }

        let replacesProfile = scenario == "codex-replaced-owner"
        if replacesProfile || replacesBackup {
            let target = replacesBackup ? AuthSwap$Codex.stashHome : selected
            DesktopFixture.duringStop = {
                try! manager.moveItem(at: target, to: target.appendingPathExtension("retired"))
                try! Fixture.codexLogin(target, account: "replacement", mode: "file")
            }
        } else if logsOutBackup {
            let credentials = AuthSwap$Codex.stashHome.appendingPathComponent("auth.json")
            DesktopFixture.duringStop = { try! manager.removeItem(at: credentials) }
        }
        let success = await switchAccount(AppSwitcher$Codex(), to: account)
        let current = try AuthSwap$Codex.authData(home: native)
        let refusesSwitch = replacesProfile || replacesBackup || logsOutBackup
        let expected = replacesProfile || missingPrimary ? primary : selectedLogin
        let expectedActive = replacesProfile || missingPrimary ? defaultID : selectedID
        try expect(DesktopFixture.stops == 1 && DesktopFixture.opens == (refusesSwitch ? 0 : 1)
                   && success == !refusesSwitch && current == expected
                   && AuthSwap$Codex.activeColumnID == expectedActive,
                   "Codex switch accepted a replaced or logged-out owner, or refused a valid owner")
        try expect(Fixture.refreshCalls == 0 && AppSwitchState.inProgress.isEmpty,
                   "Codex switch renewed credentials or left the switch gate held")
    }
}
