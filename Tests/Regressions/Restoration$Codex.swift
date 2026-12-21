private enum RestorationSignals {
    static var armed = false
    static var published = false
    static var refused = false
    static var io: ((String) -> Void)?
    static var remove: ((URL) throws -> Void)?
    static var attributes: ((String) -> Void)?
    static var unavailableKey: String?
    static var denyRead: ((String) -> Bool)?
    static var beforeDelete: ((String) -> Void)?
    static var afterDelete: ((String) -> Void)?
    static var beforeWrite: ((String) -> Void)?
    static var afterWrite: ((String) -> Void)?
    static var afterFileRemoval: ((URL) -> Void)?
    static var beforeMove: ((String, String) -> Void)?
    static var afterMove: ((String, String) -> Void)?
    static var keychainDenied = false
    static var keychainSearchUnavailable = false
    static var followsDeleteDenial = false
    static var afterNativeFileWrite: (() -> Void)?

    static func didWrite(_ key: String) {
        afterWrite?(key)
        if armed && key == Fixture.codexKey(AuthSwap$Codex.baseHome) { published = true }
    }
}

func rename(_ from: UnsafePointer<CChar>, _ to: UnsafePointer<CChar>) -> Int32 {
    let result = Darwin.rename(from, to)
    if result == 0 && RestorationSignals.armed
        && String(cString: to) == AuthSwap$Codex.baseHome.appendingPathComponent("auth.json").path {
        RestorationSignals.published = true
        RestorationSignals.afterNativeFileWrite?()
    }
    return result
}

@main
enum Restoration$Codex {
    private static let manager = Foundation.FileManager.default

    static func main() async {
        do {
            CodexFileMutation.beforeTransfer = { try RestorationSignals.remove?($0) }
            CodexFileMutation.afterTransfer = { source, _ in RestorationSignals.afterFileRemoval?(source) }
            let parts = CommandLine.arguments[1].split(separator: ":").map(String.init)
            switch parts[0] {
            case "compensate": try compensation(mode: parts[1], phase: parts[2], change: parts[3])
            case "compensation-logins":
                try compensationLogins(both: parts[1] == "both", fileBackup: parts.count > 2 && parts[2] == "file", denied: parts.count > 2 && parts[2] == "denied",
                                       unavailable: parts.count > 2 && parts[2] == "locked")
            case "unreadable-original": try unreadableOriginal(outcome: parts[1])
            case "restart-child": try restartChild(conditions: Set(parts.dropFirst()))
            case "restart-after-cycle": try verifyCycleAfterRestart()
            case "backup-cycle": try switchThroughMixedBackup(mode: parts[1])
            case "audit-backup": try switchThroughMixedBackup(mode: parts[1], fault: parts[2])
            case "audit-rollback": try auditRollbackAfterEmptyNative(fault: parts[1])
            case "audit-backup-restart": try inspectInterruptedBackup(conditions: Set(parts.dropFirst()))
            case "audit-combined": try await auditCombined(conditions: Set(parts.dropFirst()))
            case "extra-audit-copyback": try extraAuditCopyback(mode: parts[1], change: parts[2])
            case "extra-audit-copy-seed": try extraAuditCopySeed(mode: parts[1], change: parts[2])
            case "extra-audit-copy-restart": try extraAuditCopyRestart()
            case "extra-audit-legacy-login": try extraAuditLegacyLogin(mode: parts[1])
            case "retained-audit-legacy-copies": try retainedAuditLegacyCopies(mode: parts[1], single: parts[2] == "single")
            case "retained-audit-return": try retainedAuditReturn(operation: parts[1])
            case "retained-audit-stage-restart": try retainedAuditStageRestart()
            case "audit-live-cleanup": try auditLiveCleanup(mode: parts[1], operation: parts[2], phase: parts[3])
            case "audit-live-restart-after-takeover": try auditLiveRestartAfterTakeover()
            case "audit-mixed-import": try auditMixedImport(operation: parts[1])
            case "audit-mixed-import-restart": try auditMixedImportRestart(operation: parts.count > 1 ? parts[1] : nil)
            case "audit-file-transfer-restart": try auditFileTransferRestart(occupied: parts[1] == "occupied")
            case "audit-file-return": try auditFileReturn(mode: parts[1], removing: parts[2] == "remove")
            case "audit-file-publication": try auditFilePublication(mode: parts[1], cut: parts.last == "cut")
            case "audit-file-publication-restart": try auditFilePublicationRestart(change: parts.dropFirst().first)
            case "audit-paired-return": try auditPairedReturn(mode: parts[1], phase: parts.count > 2 ? parts[2] : "ready")
            case "audit-paired-return-restart": try auditPairedReturnRestart(phase: parts[1])
            case "audit-independent-staged-removal": try auditIndependentStagedRemoval()
            case "extra-audit-restart": try await extraAuditRestart(denyDelete: parts[1] == "denied", operation: parts[2])
            case "audit-stale-keychain": try await staleKeychainAction(action: parts[1], condition: parts[2])
            case "migration": try backupMigration(operation: parts[1], mode: parts[2], phase: parts[3])
            case "routing": try routing(returning: parts[1] == "return", foreign: parts[2] == "foreign")
            case "inactive-stash": try inactiveStash(action: parts[1], mode: parts[2], reloginMode: parts[3], unavailable: parts.last == "unavailable")
            case "unexposed-stash": try unexposedStash(mode: parts[1])
            case "incoming-selection": try incomingSelection(mode: parts[1], replaced: parts[2] == "replaced")
            case "incoming-rotation": try incomingRotation(mode: parts[1])
            default: try restoration(kind: parts[0], mode: parts[1], phase: parts[2], change: parts[3])
            }
        } catch { print("FAIL: \(error)"); exit(1) }
    }

    private static func login(_ home: URL, name: String, mode: String) throws {
        try Fixture.codexLogin(home, account: name, mode: mode == "auto-file" ? "auto" : mode)
        if mode == "auto-file" {
            guard let data = Fixture.codexKeychain.removeValue(forKey: Fixture.codexKey(home)) else {
                throw Failure(description: "Missing auto file fallback")
            }
            try data.write(to: home.appendingPathComponent("auth.json"))
        }
    }

    // Keychain callbacks already hold the production interaction lock.
    // Inspect the synthetic store directly, without re-entering that API.
    private static func bytes(_ home: URL) -> Data? {
        Fixture.codexKeychain[Fixture.codexKey(home)]
            ?? (try? Data(contentsOf: home.appendingPathComponent("auth.json")))
    }

    private static func mutate(_ home: URL, mode: String, change: String, original: Data) throws {
        switch change {
        case "login": try login(home, name: "replacement", mode: mode)
        case "owner", "identical":
            try manager.moveItem(at: home, to: home.appendingPathExtension("retired"))
            try login(home, name: "replacement", mode: mode)
            if change == "identical" {
                if mode == "file" || mode == "auto-file" { try original.write(to: home.appendingPathComponent("auth.json")) }
                else { Fixture.codexKeychain[Fixture.codexKey(home)] = original }
            }
        case "retarget":
            try manager.moveItem(at: home, to: home.appendingPathExtension("retired"))
            let replacement = Fixture.root.appendingPathComponent("replacement")
            try login(replacement, name: "replacement", mode: mode)
            try manager.createSymbolicLink(at: home, withDestinationURL: replacement)
        case "mode": try Fixture.codexMode(home, "ephemeral")
        case "rotation":
            let root = try JSONSerialization.jsonObject(with: original) as! [String: Any]
            let grant = (root["tokens"] as! [String: Any])["refresh_token"] as! String
            let rotated = AuthSwap$Codex.renewedAuth(original, usedRefreshToken: grant,
                tokens: OAuth$Codex.Tokens(idToken: nil,
                    accessToken: Fixture.accessToken(expiresAt: Date().addingTimeInterval(86400).timeIntervalSince1970),
                    refreshToken: "synthetic-native-rotation"), now: Date())!
            if mode == "file" || mode == "auto-file" {
                Fixture.codexKeychain[Fixture.codexKey(home)] = nil
                try rotated.write(to: home.appendingPathComponent("auth.json"))
            } else { Fixture.codexKeychain[Fixture.codexKey(home)] = rotated }
        case "metadata": try Data("keep-settings".utf8).write(to: home.appendingPathComponent("settings-marker"))
        case "stable": break
        default: throw Failure(description: "Unknown restoration mutation")
        }
    }

    private static func restoration(kind: String, mode: String, phase: String, change: String) throws {
        Fixture.keychainExists = false
        let native = AuthSwap$Codex.baseHome
        let selected = ProfileDirectories.codexRoot.appendingPathComponent("selected")
        try login(native, name: "primary", mode: mode)
        try login(selected, name: "selected", mode: "file")
        let primary = try AuthSwap$Codex.authData(home: native)
        try AuthSwap$Codex.activate(columnID: "codex:selected", home: selected)
        let previous = try AuthSwap$Codex.authData(home: native)
        let backup = AuthSwap$Codex.stashHome
        var reached = false
        var replacement: Data?
        RestorationSignals.armed = true
        let mutation = {
            guard !reached else { return }
            reached = true
            RestorationSignals.io = nil
            RestorationSignals.attributes = nil
            RestorationSignals.remove = nil
            Fixture.beforeCredentialDelete = nil
            let home = kind == "cleanup" ? backup : native
            let original = bytes(home)!
            try! mutate(home, mode: mode, change: change, original: original)
            replacement = bytes(home)
        }
        if kind == "cleanup" {
            RestorationSignals.io = { path in
                guard RestorationSignals.published else { return }
                let configuration = phase == "config" && path == native.appendingPathComponent("config.toml").path
                let deletion = path == backup.appendingPathComponent("auth.json").path
                // The old implementation has no post-publication native check;
                // its deletion read remains the equivalent observable boundary.
                if configuration || deletion { mutation() }
            }
        } else {
            let refuse = {
                RestorationSignals.refused = true
                if phase == "operation" { mutation() }
            }
            RestorationSignals.remove = { url in
                guard RestorationSignals.published && url.path == backup.appendingPathComponent("auth.json").path else { return }
                refuse()
                throw CocoaError(.fileWriteNoPermission)
            }
            Fixture.beforeCredentialDelete = {
                guard RestorationSignals.published else { return }
                refuse()
                Fixture.denyCodexDelete = true
            }
            if phase == "prepare" {
                RestorationSignals.attributes = { path in
                    let file = URL(fileURLWithPath: path)
                    guard RestorationSignals.refused, file.deletingLastPathComponent().path == native.path,
                          file.lastPathComponent.hasPrefix(".auth-") else { return }
                    mutation()
                }
            }
        }
        var success = false
        do { try AuthSwap$Codex.restoreDefault(); success = true } catch {}
        RestorationSignals.io = nil
        RestorationSignals.remove = nil
        RestorationSignals.attributes = nil
        Fixture.beforeCredentialDelete = nil
        Fixture.denyCodexDelete = false
        let current = bytes(native)
        let retained = bytes(backup)
        // Internal backups retain their captured backend across local config
        // edits. Native mode changes still invalidate publication ownership.
        let stable = change == "stable" || change == "metadata" || kind == "cleanup" && change == "mode"
        print("RESTORE kind=\(kind) mode=\(mode) phase=\(phase) change=\(change) published=\(RestorationSignals.published) reached=\(reached) success=\(success)")
        try expect(RestorationSignals.published && reached, "The post-publication boundary was not reached")
        if kind == "cleanup" {
            if stable {
                try expect(success && retained == nil && current == primary
                           && AuthSwap$Codex.activeColumnID == AuthSwap$Codex.defaultColumnID,
                           "Stable default restoration failed or retained an obsolete backup")
            } else {
                try expect(!success && retained == replacement, "Cleanup consumed or abandoned a replacement backup login")
                try expect(current == previous && AuthSwap$Codex.activeColumnID == "codex:selected",
                           "Refused cleanup did not retain its original native selection")
                if change == "mode" { try Fixture.codexMode(backup, mode == "auto-file" ? "auto" : mode) }
                try AuthSwap$Codex.restoreDefault()
                try expect(try AuthSwap$Codex.authData(home: native) == replacement,
                           "A refused cleanup prevented a safe retry or published its previous source")
            }
        } else {
            try expect(!success && retained != nil, "Refused cleanup completed or discarded its backup")
            if stable {
                try expect(current == previous && AuthSwap$Codex.activeColumnID == "codex:selected",
                           "Stable cleanup refusal failed to restore its previous selection")
            } else {
                try expect(current == replacement, "Cleanup rollback overwrote an independent native login or rotation")
            }
        }
        try expect(Fixture.refreshCalls == 0 && manager.fileExists(atPath: selected.appendingPathComponent("auth.json").path),
                   "Default restoration issued a POST or removed its selected profile")
    }

    private static func compensation(mode: String, phase: String, change: String) throws {
        Fixture.keychainExists = false
        let native = AuthSwap$Codex.baseHome
        let selected = ProfileDirectories.codexRoot.appendingPathComponent("selected")
        try login(native, name: "primary", mode: mode)
        try login(selected, name: "selected", mode: "keyring")
        let primary = try AuthSwap$Codex.authData(home: native)!
        try AuthSwap$Codex.activate(columnID: "codex:selected", home: selected)
        let previous = try AuthSwap$Codex.authData(home: native)
        let backup = AuthSwap$Codex.stashHome
        let account = DiscoveredAccount(id: "codex:selected", provider: .codex,
            profileName: "selected", source: .codexHome(selected))
        var reached = false, refused = false
        var replacement: Data?
        let mutation = {
            guard !reached else { return }
            reached = true
            RestorationSignals.attributes = nil
            RestorationSignals.beforeDelete = nil
            try! mutate(backup, mode: mode, change: change, original: primary)
            replacement = bytes(backup)
        }
        let backupKey = Fixture.codexKey(backup)
        var isolatedBackupKey: String?
        RestorationSignals.beforeMove = { from, to in
            if from == backupKey { isolatedBackupKey = to }
        }
        RestorationSignals.beforeDelete = { key in
            guard key != backupKey && key != isolatedBackupKey else { return }
            refused = true
            Fixture.denyCodexDelete = true
            if phase == "before" { mutation() }
        }
        if phase == "prepare" {
            RestorationSignals.attributes = { path in
                let file = URL(fileURLWithPath: path)
                guard refused, file.deletingLastPathComponent().path == backup.path,
                      file.lastPathComponent.hasPrefix(".auth-") else { return }
                mutation()
            }
        }
        var failed = false
        do { try AccountRemoval.remove(account) } catch { failed = true }
        RestorationSignals.beforeDelete = nil
        RestorationSignals.beforeMove = nil
        RestorationSignals.attributes = nil
        Fixture.denyCodexDelete = false
        let current = try AuthSwap$Codex.authData(home: AuthSwap$Codex.stashHome)
        print("COMPENSATE mode=\(mode) phase=\(phase) change=\(change) reached=\(reached) refused=\(failed)")
        try expect(reached && refused && failed, "Removal did not reach the compensation boundary")
        if change == "login" {
            try expect(current == replacement && AuthSwap$Codex.stashHome.path == backup.path,
                       "Compensation overwrote or redirected the new primary login")
            let recovered = Discovery$Real().discover().compactMap { account -> URL? in
                guard case .codexHome(let home) = account.source,
                      home.lastPathComponent.hasPrefix("recovered-") else { return nil }
                return home
            }
            try expect(try recovered.contains { try AuthSwap$Codex.authData(home: $0) == primary },
                       "Compensation did not preserve the former primary in a discoverable recovery")
        } else {
            try expect(current == primary, "Stable compensation failed to restore the primary backup")
        }
        try expect(try AuthSwap$Codex.authData(home: native) == previous
                   && AuthSwap$Codex.activeColumnID == "codex:selected" && Fixture.refreshCalls == 0,
                   "Compensation lost the selected native login, its route, or issued a POST")
    }

    private static func unreadableOriginal(outcome: String) throws {
        Fixture.keychainExists = false
        let native = AuthSwap$Codex.baseHome
        let selected = ProfileDirectories.codexRoot.appendingPathComponent("selected")
        let other = Fixture.root.appendingPathComponent("foreign")
        let replacesManaged = outcome.hasPrefix("replaced-managed-")
        let reusesKeychainLogin = outcome == "replaced-managed-same"
        let refusesCleanup = outcome == "cleanup-refused" || outcome == "aliased-root" || reusesKeychainLogin
        if outcome == "aliased-root" || replacesManaged {
            let support = DesktopApp.supportDirectory.appendingPathComponent("codex-app", isDirectory: true)
            try manager.createDirectory(at: support, withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: ProfileDirectories.codexRoot, withDestinationURL: support)
        }
        try Fixture.codexLogin(native, account: "primary", mode: "keyring")
        try Fixture.codexLogin(selected, account: "selected", mode: "keyring")
        try Fixture.codexLogin(other, account: "foreign", mode: "keyring")
        let nativeKey = Fixture.codexKey(native)
        let original = Fixture.codexKeychain[nativeKey]!
        let foreign = Fixture.codexKeychain[Fixture.codexKey(other)]!
        try AuthSwap$Codex.activate(columnID: "codex:selected", home: selected)
        let backup = AuthSwap$Codex.stashHome
        let backupKey = Fixture.codexKey(backup)
        var reached = false
        Fixture.beforeCodexSecretRead = { key in
            guard key == backupKey, Fixture.codexKeychain[nativeKey] == original else { return }
            Fixture.beforeCodexSecretRead = nil
            reached = true
            Fixture.codexKeychain[nativeKey] = foreign
            RestorationSignals.unavailableKey = backupKey
        }
        var refused = false
        do { try AuthSwap$Codex.restoreDefault() } catch { refused = true }
        Fixture.beforeCodexSecretRead = nil
        RestorationSignals.unavailableKey = nil
        try expect(reached && refused && Fixture.codexKeychain[backupKey] == original
                   && Fixture.codexKeychain[nativeKey] == foreign,
                   "The fixture did not retain the unchanged original backup")
        let removedPrimaryAlias = outcome.hasPrefix("relocated-primary-removed-alias")
        let relocatedIntoPrimary = outcome == "relocated-primary" || removedPrimaryAlias
        let relocatedIntoManaged = outcome == "relocated-managed"
        if outcome == "relocated-owner" || relocatedIntoManaged || relocatedIntoPrimary || outcome == "non-directory" {
            guard let pending = AuthSwap$Codex.recoveredBackupHomes().first(where: { $0.home != backup }) else {
                throw Failure(description: "The private recovery copy was never registered")
            }
            let pendingKey = Fixture.codexKey(pending.home)
            try expect(Fixture.codexKeychain[pendingKey] == original, "The private copy was never saved")
            let managedRetained = outcome.contains("-managedowner-")
            let parent = (relocatedIntoManaged || managedRetained) ? ProfileDirectories.codexRoot : Fixture.root
            let relocated = parent.appendingPathComponent("relocated-original")
            try manager.moveItem(at: backup, to: relocated)
            if outcome == "non-directory" {
                try Data("restored config file".utf8).write(to: backup)
            } else {
                try manager.createSymbolicLink(at: backup, withDestinationURL: relocated)
                try expect(Fixture.codexKey(backup) != backupKey, "The alias did not change the effective Keychain namespace")
            }
            if relocatedIntoManaged {
                try Fixture.codexMode(relocated, "file")
                try original.write(to: relocated.appendingPathComponent("auth.json"))
            }
            let primaryAlias = Fixture.root.appendingPathComponent("native-route")
            let retargetDuringRead = outcome == "relocated-primary-removed-alias-during-read"
            let retargetDuringDelete = outcome.hasPrefix("relocated-primary-removed-alias-during-delete")
            let reoccupied = outcome.hasSuffix("-reoccupied")
            let reoccupiedSame = outcome.contains("-reoccupied-same")
            let deniedUntilRetry = outcome.hasSuffix("-denied-until-retry")
            let replacesAtDelete = outcome.hasSuffix("-replacement-at-delete")
            let retargetPrimary = retargetDuringRead || retargetDuringDelete
            if relocatedIntoPrimary {
                if retargetPrimary {
                    try manager.createSymbolicLink(at: primaryAlias, withDestinationURL: relocated)
                }
                Fixture.codexHome = retargetPrimary ? primaryAlias.path : relocated.path
                if outcome.contains("-fileowner-") {
                    try Fixture.codexMode(relocated, "file")
                    try original.write(to: relocated.appendingPathComponent("auth.json"))
                } else {
                    Fixture.codexKeychain[Fixture.codexKey(relocated)] = original
                }
            }
            if removedPrimaryAlias {
                Fixture.denyCodexDeleteAccount = pendingKey
                let before = try visibleLogins().filter { $0 == original }.count
                try expect(before == 1 && Fixture.codexKeychain[pendingKey] == original,
                           "The first scan did not leave exactly one column after denied cleanup")
                try manager.removeItem(at: backup)
                if retargetPrimary {
                    var retargeted = false
                    let retainedKey = Fixture.codexKey(relocated)
                    let retarget = {
                        retargeted = true
                        try! manager.removeItem(at: primaryAlias)
                        try! manager.createSymbolicLink(at: primaryAlias, withDestinationURL: native)
                    }
                    Fixture.denyCodexDeleteAccount = nil
                    if outcome.contains("-restart-") {
                        var stageKey = ""
                        let replacementHome = Fixture.root.appendingPathComponent("replacement-for-restart")
                        try Fixture.codexLogin(replacementHome, account: "replacement-after-move", mode: "keyring")
                        let replacement = Fixture.codexKeychain[Fixture.codexKey(replacementHome)]!
                        Fixture.codexKeychain[Fixture.codexKey(replacementHome)] = nil
                        let cut = {
                            let stage = AuthSwap$Codex.recoveredBackupHomes().first {
                                Fixture.codexKey($0.home) == stageKey
                            }!.home
                            let stable = outcome.hasSuffix("-stable")
                            let targetSource = outcome.hasSuffix("-source")
                            let targetStage = outcome.hasSuffix("-stage")
                            if targetSource || targetStage {
                                let target = targetSource ? pending.home : stage
                                try! manager.removeItem(at: primaryAlias)
                                try! manager.createSymbolicLink(at: primaryAlias, withDestinationURL: target)
                            } else if !stable {
                                retarget()
                            }
                            if outcome.contains("-rewrite") {
                                Fixture.codexKeychain[pendingKey] = original
                            }
                            if outcome.contains("-replace") {
                                Fixture.codexKeychain[pendingKey] = replacement
                            }
                            let values: [String: Any] = [
                                "defaults": UserDefaults.standard.dictionaryRepresentation(),
                                "keychain": Fixture.codexKeychain, "home": primaryAlias.path,
                                "original": original,
                                "primary": targetSource && outcome.contains("-replace") ? replacement
                                    : stable || targetSource || targetStage ? original : foreign,
                                "replacement": replacement,
                                "expectsReplacement": outcome.contains("-replace"),
                                "sourcePath": pending.home.path, "stagePath": stage.path, "retainedPath": relocated.path
                            ]
                            let data = try! PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
                            try! data.write(to: Fixture.root.appendingPathComponent("cleanup-restart.plist"), options: .atomic)
                            _exit(86)
                        }
                        RestorationSignals.beforeMove = { source, destination in
                            if source == pendingKey {
                                stageKey = destination
                                if outcome.contains("-restart-admission") { cut() }
                            }
                        }
                        RestorationSignals.afterMove = { source, _ in
                            if source == pendingKey && outcome.contains("-restart-move") { cut() }
                        }
                        RestorationSignals.afterDelete = { key in
                            if key == stageKey && outcome.contains("-restart-delete") { cut() }
                        }
                        _ = Discovery$Real().discover()
                        throw Failure(description: "Fixture missed the requested process cut")
                    }
                    if replacesAtDelete {
                        var replaced = false
                        let replace: (String) -> Void = { key in
                            guard key == pendingKey else { return }
                            RestorationSignals.beforeDelete = nil
                            RestorationSignals.beforeMove = nil
                            replaced = true
                            Fixture.codexKeychain[pendingKey] = foreign
                            try! Data("new-keychain-revision".utf8).write(to: Fixture.classicKeychainDatabase(), options: .atomic)
                        }
                        RestorationSignals.beforeDelete = replace
                        RestorationSignals.beforeMove = { key, _ in replace(key) }
                        _ = Discovery$Real().discover()
                        try expect(replaced && Fixture.codexKeychain[retainedKey] == original,
                                   "Fixture did not replace the recovery item at the deletion boundary")
                        let after = try visibleLogins().filter { $0 == foreign }.count
                        print("Replacement visible after cleanup: \(after), Keychain still contains replacement: \(Fixture.codexKeychain[pendingKey] == foreign)")
                        try expect(after == 1 && Fixture.codexKeychain[pendingKey] == foreign,
                                   "Duplicate cleanup deleted the independent replacement login")
                        return
                    }
                    if retargetDuringDelete {
                        var deletionKey = pendingKey
                        RestorationSignals.beforeMove = { key, destination in
                            if key == pendingKey { deletionKey = destination }
                        }
                        RestorationSignals.afterDelete = { key in
                            guard key == deletionKey else { return }
                            RestorationSignals.beforeMove = nil
                            RestorationSignals.afterDelete = nil
                            if outcome.hasSuffix("-final-read") {
                                Fixture.beforeCodexSecretRead = { key in
                                    guard key == pendingKey else { return }
                                    Fixture.beforeCodexSecretRead = nil
                                    retarget()
                                }
                            } else {
                                retarget()
                            }
                            if reoccupied { Fixture.codexKeychain[pendingKey] = foreign }
                            if reoccupiedSame { Fixture.codexKeychain[pendingKey] = original }
                            if deniedUntilRetry {
                                Fixture.denyCodexWrite = true
                                Fixture.denyCodexRead = true
                            }
                        }
                    } else {
                        Fixture.beforeCodexSecretRead = { key in
                            guard key == retainedKey else { return }
                            Fixture.beforeCodexSecretRead = nil
                            retarget()
                        }
                    }
                    _ = Discovery$Real().discover()
                    try expect(retargeted && Fixture.codexKey(primaryAlias) == nativeKey
                               && Fixture.codexKeychain[nativeKey] == foreign
                               && Fixture.codexKeychain[retainedKey] == original,
                               "Fixture did not retarget the route during the duplicate cleanup")
                    if deniedUntilRetry {
                        try expect(Fixture.codexKeychain[pendingKey] == (reoccupiedSame ? original : nil),
                                   "Fixture did not deny reserve writes")
                        Fixture.denyCodexWrite = false
                        Fixture.denyCodexRead = false
                        let counts = try (0..<3).map { _ in try visibleLogins().filter { $0 == original }.count }
                        print("Former login visible after restoring Keychain access: \(counts)")
                        try expect(counts == [1, 1, 1], "Retry lost the detached recovery state after a temporary Keychain outage")
                        return
                    }
                    let after = try visibleLogins().filter { $0 == original }.count
                    print("Former login visible after retarget: \(after), recovery present: \(Fixture.codexKeychain[pendingKey] != nil)")
                    try expect(after == 1 && Fixture.codexKeychain[pendingKey] == (reoccupied ? foreign : original),
                               "Deduplication deleted recovery after the retained credentials left the primary route")
                    return
                }
                if outcome == "relocated-primary-removed-alias-unrelated-removal" {
                    try manager.createSymbolicLink(at: backup, withDestinationURL: selected)
                    let selectedKey = Fixture.codexKey(selected)
                    let accounts = Discovery$Real().discover()
                    guard let selectedLogin = Fixture.codexKeychain[selectedKey],
                          let account = accounts.first(where: { $0.id == AuthSwap$Codex.profileColumnID(selected.lastPathComponent) }),
                          let primary = accounts.first(where: { $0.id == AuthSwap$Codex.defaultColumnID }) else {
                        throw Failure(description: "Discovery missed an independent login")
                    }
                    let primaryRemoval = Result { try AccountRemoval.remove(primary) }
                    try expect(selectedLogin != original && Fixture.codexKeychain[pendingKey] == original
                               && (try AuthSwap$Codex.authData(columnID: primary.id, home: relocated)) == original,
                               "Removing the primary changed an active or pending login despite denied cleanup")
                    if case .success = primaryRemoval {
                        throw Failure(description: "Primary removal ignored its pending copy")
                    }
                    try AccountRemoval.remove(account)
                    try expect(Fixture.codexKeychain[selectedKey] == nil && Fixture.codexKeychain[pendingKey] == original
                               && (try AuthSwap$Codex.authData(columnID: primary.id, home: relocated)) == original,
                               "Removing the independent profile affected primary recovery")
                    return
                }
                if outcome == "relocated-primary-removed-alias-self" {
                    try expect(AuthSwap$Codex.activeColumnID == AuthSwap$Codex.defaultColumnID,
                               "Fixture must route the primary home directly")
                    try manager.moveItem(at: relocated, to: Fixture.root.appendingPathComponent("previous-native"))
                    try manager.createSymbolicLink(at: relocated, withDestinationURL: pending.home)
                    try expect(Fixture.codexKey(relocated) == pendingKey
                               && (try AuthSwap$Codex.authData(columnID: AuthSwap$Codex.defaultColumnID, home: relocated)) == original,
                               "Fixture did not route the native login to the private copy")
                    Fixture.denyCodexDeleteAccount = nil
                    let scans = try (0..<2).map { _ in try visibleLogins().filter { $0 == original }.count }
                    try expect(scans == [1, 1] && Fixture.codexKeychain[pendingKey] == original,
                               "Discovery deleted the current primary credentials while comparing the namespace with itself")
                    Fixture.codexHome = native.path
                    try expect(try visibleLogins().filter { $0 == original }.count == 1,
                               "Moving the primary again hid the retained login")
                    return
                }
                if outcome == "relocated-primary-removed-alias-switch" {
                    try AuthSwap$Codex.activate(columnID: "codex:selected", home: selected)
                    try expect(AuthSwap$Codex.activeColumnID == "codex:selected"
                               && (try AuthSwap$Codex.authData(columnID: AuthSwap$Codex.defaultColumnID, home: relocated)) == original,
                               "Switching did not move the primary credentials into the backup")
                }
                Fixture.denyCodexDeleteAccount = nil
                let after = try visibleLogins().filter { $0 == original }.count
                print("Login columns before and after unlinking the alias: \(before), \(after)")
                try expect(after == 1 && Fixture.codexKeychain[pendingKey] == nil
                           && (try AuthSwap$Codex.authData(columnID: AuthSwap$Codex.defaultColumnID, home: relocated)) == original,
                           "Removing an obsolete alias published a duplicate of the still-live primary login")
                return
            }
            let scans = try (0..<3).map { _ in try visibleLogins().filter { $0 == original }.count }
            print("Saved login visible columns for \(outcome): \(scans)")
            try expect(scans == [1, 1, 1] && Fixture.codexKeychain[nativeKey] == foreign,
                       "A proven path change hid the saved login or duplicated the managed login")
            let retained = Fixture.codexKeychain[pendingKey]
            try expect(relocatedIntoManaged || relocatedIntoPrimary ? retained == nil : retained == original,
                       "Recovery did not reconcile the private copy against the effective namespace")
            return
        }
        if outcome == "replaced" || outcome == "replaced-alias" || replacesManaged {
            let moved = Fixture.root.appendingPathComponent("original-backup")
            try manager.moveItem(at: backup, to: moved)
            if reusesKeychainLogin {
                try manager.createDirectory(at: backup, withIntermediateDirectories: true)
                try Fixture.codexMode(backup, "keyring")
            } else {
                let replacement = outcome == "replaced-alias" ? Fixture.root.appendingPathComponent("replacement") : backup
                try Fixture.codexLogin(replacement, account: "replacement", mode: "file")
                if replacement != backup {
                    try manager.createSymbolicLink(at: backup, withDestinationURL: replacement)
                }
                let newFile = replacement.appendingPathComponent("auth.json")
                let newLogin = try Data(contentsOf: newFile)
                Fixture.codexKeychain[backupKey] = nil
                let scans = try (0..<3).map { _ in try visibleLogins() }
                let counts = scans.map { $0.filter { $0 == original }.count }
                print("Saved login visible columns: \(counts)")
                try expect(counts == [1, 1, 1] && (try Data(contentsOf: newFile)) == newLogin
                           && Fixture.codexKeychain[nativeKey] == foreign,
                           "A replacement hid the saved login or recovery modified another owner's credentials")
                if replacesManaged {
                    try expect(scans.allSatisfy { $0.filter { $0 == newLogin }.count == 1 },
                               "Recovery hid or duplicated the independent managed login")
                }
                return
            }
        }
        if outcome == "logged-out" { Fixture.codexKeychain[backupKey] = nil }
        Fixture.denyCodexDelete = refusesCleanup
        let copies = try visibleLogins().filter { $0 == original }.count
        print("Original backup visible columns: \(copies)")
        try expect(copies == 1, "The same unchanged grant became visible in more than one column after unlock")
        let recovered = try Discovery$Real().discover().first { account in
            guard case .codexHome(let home) = account.source else { return false }
            return try AuthSwap$Codex.authData(columnID: account.id, home: home) == original
        }
        guard let recovered, case .codexHome(let recoveredHome) = recovered.source else {
            throw Failure(description: "The saved login could not be discovered")
        }
        try expect((Fixture.codexKey(recoveredHome) == backupKey) == (outcome != "logged-out"),
                   "Recovery did not prefer the surviving original CLI namespace")
        if refusesCleanup {
            var removalRefused = false
            do { try AccountRemoval.remove(recovered) } catch { removalRefused = true }
            try expect(removalRefused && Fixture.codexKeychain[backupKey] == original,
                       "Removal lost the original namespace while its private copy could not be cleared")
            Fixture.denyCodexDelete = false
        }
        try AccountRemoval.remove(recovered)
        let resurrected = try visibleLogins().contains(original)
        print("Removed backup login reappeared: \(resurrected)")
        try expect(!resurrected && Fixture.codexKeychain[nativeKey] == foreign,
                   "Removing the recovered profile resurrected its staged copy or touched the native login")
    }

    private static func routing(returning: Bool, foreign: Bool) throws {
        Fixture.keychainExists = false
        let native = AuthSwap$Codex.baseHome
        let selected = ProfileDirectories.codexRoot.appendingPathComponent("selected")
        let other = Fixture.root.appendingPathComponent("other-login")
        try Fixture.codexLogin(native, account: "primary", mode: returning ? "keyring" : "auto")
        try Fixture.codexLogin(selected, account: "selected", mode: "keyring")
        try Fixture.codexLogin(other, account: "foreign", mode: "keyring")
        let nativeKey = Fixture.codexKey(native)
        let primary = Fixture.codexKeychain[nativeKey]!
        let selectedBytes = Fixture.codexKeychain[Fixture.codexKey(selected)]!
        let otherBytes = Fixture.codexKeychain[Fixture.codexKey(other)]!
        if returning { try AuthSwap$Codex.activate(columnID: "codex:selected", home: selected) }
        else { try primary.write(to: native.appendingPathComponent("auth.json")) }
        let observationKey = returning ? Fixture.codexKey(AuthSwap$Codex.stashHome) : nativeKey
        let published = returning ? primary : selectedBytes
        var reached = false
        Fixture.beforeCodexSecretRead = { key in
            guard key == observationKey, Fixture.codexKeychain[nativeKey] == published else { return }
            Fixture.beforeCodexSecretRead = nil
            reached = true
            if foreign { Fixture.codexKeychain[nativeKey] = otherBytes }
        }
        var success = false
        do {
            if returning { try AuthSwap$Codex.restoreDefault() }
            else { try AuthSwap$Codex.activate(columnID: "codex:selected", home: selected) }
            success = true
        } catch { print("Codex switch returned \(error)") }
        Fixture.beforeCodexSecretRead = nil
        let routed = try AuthSwap$Codex.authData(columnID: "codex:selected", home: selected)
        print("Codex returning=\(returning) reached=\(reached) foreign=\(foreign) success=\(success) active=\(AuthSwap$Codex.activeColumnID) foreign served as selected=\(routed == otherBytes)")
        try expect(reached, "Fixture missed the Keychain read after native publication")
        try expect(Fixture.codexKeychain[nativeKey] == (foreign ? otherBytes : published), "Native login was lost")
        try expect(success == !foreign && routed == selectedBytes, "Selected Codex column was routed to an independent native login")
        if foreign {
            try expect(AuthSwap$Codex.activeColumnID == AuthSwap$Codex.defaultColumnID
                       && (try visibleLogins()).contains(primary),
                       "Refused switch hid the former primary or kept a false active route")
        }
    }

    private static func inactiveStash(action: String, mode: String, reloginMode: String, unavailable: Bool) throws {
        let native = AuthSwap$Codex.baseHome
        let selected = ProfileDirectories.codexRoot.appendingPathComponent("selected-before-relogin")
        let selectedID = AuthSwap$Codex.profileColumnID(selected.lastPathComponent)
        try login(native, name: "original-primary", mode: mode)
        try login(selected, name: "selected-profile", mode: "file")
        guard let original = try AuthSwap$Codex.authData(home: native),
              let selection = try AuthSwap$Codex.authData(home: selected) else { throw Failure(description: "Missing fixture login") }
        try AuthSwap$Codex.activate(columnID: selectedID, home: selected)
        if action == "retry" {
            Fixture.failDefaultsSynchronization = true
            for _ in 0..<2 {
                try expect((try? AuthSwap$Codex.loginHome(columnID: AuthSwap$Codex.defaultColumnID, home: native)) == nil,
                           "Terminal received the backup route before its handoff was durable")
            }
            Fixture.failDefaultsSynchronization = false
        }
        let formerStash = try AuthSwap$Codex.loginHome(columnID: AuthSwap$Codex.defaultColumnID, home: native)
        try expect(formerStash.path == AuthSwap$Codex.stashHome.path, "Terminal did not receive the parked primary's path")
        try AuthSwap$Codex.restoreDefault()
        try expect(try AuthSwap$Codex.authData(home: native) == original, "Fixture did not return the primary")

        if action == "recreated" {
            try manager.removeItem(at: formerStash)
            _ = Discovery$Real().discover()
            try expect(AuthSwap$Codex.stashHome.path != formerStash.path, "An absent, issued backup was not retired")
            let unrelated = Fixture.root.appendingPathComponent("unrelated-former-stash-target")
            try login(unrelated, name: "unrelated-symlink-owner", mode: reloginMode)
            let unrelatedLogin = try AuthSwap$Codex.authData(home: unrelated)
            try manager.createSymbolicLink(at: formerStash, withDestinationURL: unrelated)
            try expect(try !visibleLogins().contains(where: { $0 == unrelatedLogin }), "Discovery followed a symlink at the former backup path")
            try manager.removeItem(at: formerStash)
        }

        var primaryAfterSwitch = original
        if action == "late-switch" || action == "retry" {
            try login(native, name: "new-primary", mode: mode)
            guard let replacement = try AuthSwap$Codex.authData(home: native) else { throw Failure(description: "Missing new primary") }
            primaryAfterSwitch = replacement
            if action == "retry" {
                Fixture.beforeDefaultsSynchronization = {
                    let state = UserDefaults.standard.dictionary(forKey: "codexAppRecoveredBackups")
                    Fixture.failDefaultsSynchronization = state?["formerStashHome"] == nil
                }
                for _ in 0..<2 {
                    try expect((try? AuthSwap$Codex.activate(columnID: selectedID, home: selected)) == nil
                               && AuthSwap$Codex.stashHome.path == formerStash.path,
                               "Switch retried without durably retiring the former backup")
                }
                Fixture.beforeDefaultsSynchronization = nil
                Fixture.failDefaultsSynchronization = false
            }
            try AuthSwap$Codex.activate(columnID: selectedID, home: selected)
        }

        // A Terminal login already started against the parked primary can
        // finish after the primary has returned to its original CODEX_HOME.
        try login(formerStash, name: "late-independent-login", mode: reloginMode)
        guard let relogin = try AuthSwap$Codex.authData(home: formerStash) else { throw Failure(description: "Missing independent login") }
        let config = formerStash.appendingPathComponent("config.toml")
        let originalConfig = try Data(contentsOf: config)
        RestorationSignals.keychainSearchUnavailable = unavailable
        defer { RestorationSignals.keychainSearchUnavailable = false }
        if action == "remove" {
            guard let primary = Discovery$Real().discover().first(where: { $0.id == AuthSwap$Codex.defaultColumnID }) else {
                throw Failure(description: "Fixture lost the primary before removal")
            }
            try AccountRemoval.remove(primary)
            try expect(try AuthSwap$Codex.authData(home: native) == nil, "Primary removal did not sign out the primary")
        } else if action == "switch" || action == "late-switch" || action == "retry" {
            if action == "switch" { try AuthSwap$Codex.activate(columnID: selectedID, home: selected) }
            try expect(AuthSwap$Codex.activeColumnID == selectedID && (try AuthSwap$Codex.authData(home: native)) == selection,
                       "The selected profile did not become active")
            try expect(try AuthSwap$Codex.authData(columnID: AuthSwap$Codex.defaultColumnID, home: native) == primaryAfterSwitch,
                       "The new stash did not keep the primary login")
        } else {
            try expect(try AuthSwap$Codex.authData(home: native) == original, "Background discovery changed the primary login")
        }
        RestorationSignals.keychainSearchUnavailable = false

        try expect(try visibleLogins().filter { $0 == relogin }.count == 1 && AuthSwap$Codex.authData(home: formerStash) == relogin,
                   "The independent login in the former stash was lost or hidden")
        try expect(AuthSwap$Codex.stashHome.path != formerStash.path && (try Data(contentsOf: config)) == originalConfig,
                   "The former stash was reused or its storage mode changed")
        if action == "recreated" {
            let pinned = formerStash.appendingPathExtension("pinned-owner")
            try manager.moveItem(at: formerStash, to: pinned)
            try login(formerStash, name: "replacement-after-pin", mode: reloginMode)
            let replacement = try AuthSwap$Codex.authData(home: formerStash)
            try expect(try !visibleLogins().contains(where: { $0 == replacement }) && AuthSwap$Codex.authData(home: pinned) == relogin,
                       "Discovery rebound a pinned former backup to a replacement owner")
        }
    }

    private static func unexposedStash(mode: String) throws {
        let native = AuthSwap$Codex.baseHome
        let selected = ProfileDirectories.codexRoot.appendingPathComponent("selected-reusable-stash")
        let selectedID = AuthSwap$Codex.profileColumnID(selected.lastPathComponent)
        try login(native, name: "primary-reusable-stash", mode: mode)
        try login(selected, name: "selected-profile", mode: "file")
        let stash = AuthSwap$Codex.stashHome
        for _ in 0..<3 {
            try AuthSwap$Codex.activate(columnID: selectedID, home: selected)
            try AuthSwap$Codex.restoreDefault()
            _ = Discovery$Real().discover()
            try expect(AuthSwap$Codex.stashHome.path == stash.path && AuthSwap$Codex.recoveredBackupHomes().isEmpty,
                       "Ordinary switching registered an unexposed backup as a recovery")
        }
    }

    private static func incomingSelection(mode: String, replaced: Bool) throws {
        let native = AuthSwap$Codex.baseHome
        let selected = ProfileDirectories.codexRoot.appendingPathComponent("incoming-selection")
        let other = Fixture.root.appendingPathComponent("incoming-replacement")
        try login(native, name: "primary-before-selection", mode: mode)
        try login(selected, name: "expected-selection", mode: mode)
        try login(other, name: "different-selection", mode: mode)
        let primary = try AuthSwap$Codex.authData(home: native)
        let expected = try AuthSwap$Codex.authData(home: selected)
        let selectedID = AuthSwap$Codex.profileColumnID(selected.lastPathComponent)
        guard let replacement = try AuthSwap$Codex.authData(home: other),
              let account = Discovery$Real().discover().first(where: { $0.id == selectedID }) else {
            throw Failure(description: "Missing replacement login or selected profile")
        }
        let expectedLogin = AuthSwap$Codex.actionLogin(for: account)
        let stash = AuthSwap$Codex.stashHome
        var reached = false
        let replaceDuringBackup = {
            reached = true
            if replaced {
                if mode == "file" { try! replacement.write(to: selected.appendingPathComponent("auth.json"), options: .atomic) }
                else { Fixture.codexKeychain[Fixture.codexKey(selected)] = replacement }
            }
        }
        RestorationSignals.attributes = { path in
            let prepared = URL(fileURLWithPath: path)
            guard prepared.lastPathComponent.hasPrefix(".auth-"), prepared.deletingLastPathComponent().path == stash.path else { return }
            RestorationSignals.attributes = nil
            replaceDuringBackup()
        }
        RestorationSignals.beforeWrite = { key in
            guard key == Fixture.codexKey(stash) else { return }
            RestorationSignals.beforeWrite = nil
            replaceDuringBackup()
        }
        let result = Result {
            try AuthSwap$Codex.activate(columnID: account.id, home: selected, expectedAccount: account, expectedLogin: expectedLogin)
        }
        try expect(reached && ((try? result.get()) == nil) == replaced, "Incoming login was not checked across backup preparation")
        try expect(try AuthSwap$Codex.authData(home: native) == (replaced ? primary : expected), "The switch published an unselected login")
        try expect(try AuthSwap$Codex.authData(home: selected) == (replaced ? replacement : expected), "The incoming owner’s credentials changed")
    }

    private static func incomingRotation(mode: String) throws {
        let native = AuthSwap$Codex.baseHome
        let selected = ProfileDirectories.codexRoot.appendingPathComponent("active-rotating-profile")
        let incoming = ProfileDirectories.codexRoot.appendingPathComponent("incoming-copied-profile")
        try login(native, name: "primary-before-rotation", mode: mode)
        try login(selected, name: "selected-rotating-login", mode: mode)
        try Fixture.codexMode(incoming, mode)
        guard let original = try AuthSwap$Codex.authData(home: selected) else { throw Failure(description: "Missing selected login") }
        if mode == "file" { try original.write(to: incoming.appendingPathComponent("auth.json")) }
        else { Fixture.codexKeychain[Fixture.codexKey(incoming)] = original }
        try AuthSwap$Codex.activate(columnID: AuthSwap$Codex.profileColumnID(selected.lastPathComponent), home: selected)
        try mutate(native, mode: mode, change: "rotation", original: original)
        let rotated = try AuthSwap$Codex.authData(home: native)
        let incomingID = AuthSwap$Codex.profileColumnID(incoming.lastPathComponent)
        guard let account = Discovery$Real().discover().first(where: { $0.id == incomingID }) else {
            throw Failure(description: "Missing profile with the shared login")
        }
        try AuthSwap$Codex.activate(columnID: account.id, home: incoming, expectedAccount: account,
                                   expectedLogin: AuthSwap$Codex.actionLogin(for: account))
        try expect(AuthSwap$Codex.activeColumnID == account.id &&
                   (try AuthStorage$Codex.sameCredentials(AuthSwap$Codex.authData(home: native), rotated)) &&
                   (try AuthStorage$Codex.sameCredentials(AuthSwap$Codex.authData(home: incoming), rotated)),
                   "Switching refused the known token rotation of a shared login")
    }

    private static func compensationLogins(both: Bool, fileBackup: Bool, denied: Bool, unavailable: Bool) throws {
        Fixture.keychainExists = false
        let native = AuthSwap$Codex.baseHome
        let selected = ProfileDirectories.codexRoot.appendingPathComponent("selected")
        let nativeLogin = Fixture.root.appendingPathComponent("native-login")
        let backupLogin = Fixture.root.appendingPathComponent("backup-login")
        try Fixture.codexLogin(native, account: "primary", mode: "keyring")
        try Fixture.codexLogin(selected, account: "selected", mode: "keyring")
        try Fixture.codexLogin(nativeLogin, account: "new-native", mode: "keyring")
        try Fixture.codexLogin(backupLogin, account: "new-primary", mode: "keyring")
        let nativeKey = Fixture.codexKey(native)
        let primary = Fixture.codexKeychain[nativeKey]!
        let newNative = Fixture.codexKeychain[Fixture.codexKey(nativeLogin)]!
        let newPrimary = Fixture.codexKeychain[Fixture.codexKey(backupLogin)]!
        try AuthSwap$Codex.activate(columnID: "codex:selected", home: selected)
        let selectedNative = Fixture.codexKeychain[nativeKey]!
        let backup = AuthSwap$Codex.stashHome
        let backupKey = Fixture.codexKey(backup)
        let account = Discovery$Real().discover().first { $0.id == "codex:selected" }!
        var reached = false
        var isolatedBackupKey: String?
        RestorationSignals.beforeMove = { from, to in
            if from == backupKey { isolatedBackupKey = to }
        }
        RestorationSignals.beforeDelete = { key in
            guard key != backupKey && key != isolatedBackupKey && key != nativeKey,
                  Fixture.codexKeychain[backupKey] == nil else { return }
            RestorationSignals.beforeDelete = nil
            reached = true
            if fileBackup {
                try! Fixture.codexMode(backup, "file")
                try! newPrimary.write(to: backup.appendingPathComponent("auth.json"), options: .atomic)
            } else {
                Fixture.codexKeychain[backupKey] = newPrimary
            }
            if both { Fixture.codexKeychain[nativeKey] = newNative }
            Fixture.denyCodexDelete = true
            if unavailable { RestorationSignals.unavailableKey = backupKey }
            if denied {
                Fixture.beforeCodexSecretRead = { key in
                    Fixture.denyCodexRead = key == backupKey
                }
            }
        }
        var refused = false
        do { try AccountRemoval.remove(account) } catch { refused = true }
        Fixture.denyCodexDelete = false
        RestorationSignals.beforeDelete = nil
        RestorationSignals.beforeMove = nil
        Fixture.beforeCodexSecretRead = nil
        Fixture.denyCodexRead = false
        RestorationSignals.unavailableKey = nil
        let visible = try visibleLogins()
        let retained = fileBackup ? try? Data(contentsOf: backup.appendingPathComponent("auth.json")) : Fixture.codexKeychain[backupKey]
        print("Codex removal both=\(both) file=\(fileBackup) reached=\(reached) refused=\(refused) active=\(AuthSwap$Codex.activeColumnID) old primary copies=\(visible.filter { $0 == primary }.count) new backup visible=\(visible.contains(newPrimary)) backup still written=\(retained == newPrimary)")
        try expect(reached && refused && Fixture.codexKeychain[nativeKey] == (both ? newNative : selectedNative),
                   "Fixture did not exercise a refused managed-profile deletion with native credentials intact")
        try expect(visible.filter { $0 == primary }.count == 1 && visible.contains(newPrimary),
                   "Compensation duplicated the former primary and hid the new login in the backup")
        try expect(retained == newPrimary, "Compensation modified the independent backup login")
    }

    private static func backupMigration(operation: String, mode: String, phase: String) throws {
        Fixture.keychainExists = false
        let native = AuthSwap$Codex.baseHome
        let selected = ProfileDirectories.codexRoot.appendingPathComponent("selected")
        let incoming = Fixture.root.appendingPathComponent("new-primary")
        let initialMode = mode == "file" ? "keyring" : "file"
        try Fixture.codexLogin(native, account: "primary", mode: initialMode)
        try Fixture.codexLogin(selected, account: "selected", mode: "file")
        try Fixture.codexLogin(incoming, account: "new-primary", mode: mode)
        let primary = try AuthSwap$Codex.authData(home: native)!
        let fresh = try AuthSwap$Codex.authData(home: incoming)!
        try AuthSwap$Codex.activate(columnID: "codex:selected", home: selected)
        let selectedLogin = try AuthSwap$Codex.authData(home: native)
        let backup = AuthSwap$Codex.stashHome
        let file = backup.appendingPathComponent("auth.json")
        let key = Fixture.codexKey(backup)
        let account = Discovery$Real().discover().first { $0.id == "codex:selected" }!

        func attempt() -> Bool {
            do {
                if operation == "remove" { try AccountRemoval.remove(account) }
                else { try AuthSwap$Codex.restoreDefault() }
                return true
            } catch { return false }
        }
        func publishCLIReplacement() throws {
            try Fixture.codexMode(backup, mode)
            if phase == "empty" { try manager.removeItem(at: file) }
            if mode == "file" { try fresh.write(to: file, options: .atomic) }
            else if phase != "config-only" { Fixture.codexKeychain[key] = fresh }
        }

        var reached = false
        let lateRead = phase == "foreign" || phase == "foreign-denied"
        if phase == "unlink" {
            RestorationSignals.remove = { url in
                guard url.path == file.path else { return }
                RestorationSignals.remove = nil
                reached = true
                try publishCLIReplacement()
            }
        } else {
            try publishCLIReplacement()
            reached = !lateRead
        }
        let foreign = Fixture.root.appendingPathComponent("foreign")
        try Fixture.codexLogin(foreign, account: "foreign-native", mode: "file")
        let foreignLogin = try AuthSwap$Codex.authData(home: foreign)!
        if lateRead {
            let nativeFile = native.appendingPathComponent("auth.json")
            RestorationSignals.armed = true
            RestorationSignals.afterNativeFileWrite = {
                guard !reached, (try? Data(contentsOf: nativeFile)) == primary else { return }
                RestorationSignals.afterNativeFileWrite = nil
                reached = true
                try! foreignLogin.write(to: nativeFile, options: .atomic)
                Fixture.denyCodexRead = phase == "foreign-denied"
            }
        }
        Fixture.denyCodexRead = phase == "denied"
        let first = attempt()
        Fixture.denyCodexRead = false
        RestorationSignals.afterNativeFileWrite = nil
        RestorationSignals.remove = nil
        let current = try AuthSwap$Codex.authData(home: native)
        let visible = try visibleLogins()
        print("Codex backup migration operation=\(operation) mode=\(mode) phase=\(phase) reached=\(reached) succeeded=\(first) old=\(visible.contains(primary)) replacement=\(visible.contains(fresh))")
        try expect(reached, "Backup migration boundary was not reached")
        if phase == "config-only" {
            try expect(first && current == primary && visible.contains(primary),
                       "A mode edit without a replacement login blocked restoration")
            return
        }
        if lateRead {
            try expect(!first && current == foreignLogin && visible.filter { $0 == fresh }.count == 1
                       && visible.filter { $0 == primary }.count == 1,
                       "Concurrent native login hid the backup or kept stale routing")
            try expect(AuthSwap$Codex.activeColumnID == AuthSwap$Codex.defaultColumnID,
                       "The selected profile kept routing to the independent native login")
            try expect(Fixture.codexKeychain[key] == fresh && (try? Data(contentsOf: file)) != fresh,
                       "Recovery moved the original CLI login or wrote it to plaintext")
            let recovered = Discovery$Real().discover().first { account in
                guard case .codexHome(let home) = account.source else { return false }
                return (try? AuthSwap$Codex.authData(columnID: account.id, home: home)) == fresh
            }!
            let recoveredAgain = Discovery$Real().discover().contains { $0.id == recovered.id }
            try expect(recoveredAgain && manager.fileExists(atPath: selected.path),
                       "Rediscovery lost the retained profile or removed the selected one")
            try AuthSwap$Codex.activate(columnID: account.id, home: selected)
            try expect((phase == "foreign" || AuthSwap$Codex.stashHome.path != backup.path)
                       && (try AuthSwap$Codex.authData(home: AuthSwap$Codex.stashHome)) == foreignLogin
                       && Fixture.codexKeychain[key] == fresh,
                       "The next switch reused the recovered CLI namespace")
            try AuthSwap$Codex.restoreDefault()
            try AccountRemoval.remove(recovered)
            let afterRemoval = Discovery$Real().discover()
            try expect(!afterRemoval.contains { $0.id == recovered.id }
                       && (try AuthSwap$Codex.authData(home: native)) == foreignLogin,
                       "Removing the recovered profile affected the native primary")
            return
        }
        try expect(!first && current == selectedLogin && AuthSwap$Codex.activeColumnID == "codex:selected",
                   "Backup migration completed using the old login or left a stale native route")
        try expect(manager.fileExists(atPath: selected.path), "Refused transaction removed the selected profile")
        if mode != "file" {
            try expect(Fixture.codexKeychain[key] == fresh && (try? Data(contentsOf: file)) != fresh,
                       "Compensation changed the Keychain login or wrote it to plaintext")
        }
        if phase == "denied" {
            try expect(visible.contains(primary), "A denied replacement read abandoned the pinned backup")
            try expect(!attempt(), "Retry failed to recognize the now-readable independent login")
        }
        let recovered = try visibleLogins()
        try expect(recovered.contains(fresh), "The configured replacement login is hidden")
        if phase != "empty" {
            try expect(recovered.filter { $0 == primary }.count == 1,
                       "The original login was lost or duplicated during migration compensation")
        }
        try expect(attempt() && (try AuthSwap$Codex.authData(home: native)) == fresh,
                   "A retry did not restore the configured replacement login")
    }

    private static func restartChild(conditions: Set<String>) throws {
        let data = try Data(contentsOf: Fixture.root.appendingPathComponent("cleanup-restart.plist"))
        let state = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
        for (key, value) in state["defaults"] as! [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        Fixture.codexKeychain = state["keychain"] as! [String: Data]
        Fixture.codexHome = state["home"] as? String
        let original = state["original"] as! Data
        let primary = state["primary"] as! Data
        let replacement = state["replacement"] as! Data
        let source = URL(fileURLWithPath: state["sourcePath"] as! String, isDirectory: true)
        let stage = URL(fileURLWithPath: state["stagePath"] as! String, isDirectory: true)
        let config = stage.appendingPathComponent("config.toml")
        let marker = stage.appendingPathComponent("settings-marker")
        let parent = source.deletingLastPathComponent()
        let replacementParent = Data("replacement parent file".utf8)
        if conditions.contains("empty-config-removed") { try manager.removeItem(at: config) }
        if conditions.contains("keep-stage") { try Data("owned by another process".utf8).write(to: marker) }
        if conditions.contains("symlink-config") {
            let target = Fixture.root.appendingPathComponent("external-settings")
            try manager.copyItem(at: config, to: target)
            try manager.removeItem(at: config)
            try manager.createSymbolicLink(at: config, withDestinationURL: target)
        }
        let mode = ["ephemeral", "file"].first(where: conditions.contains)
        if let mode {
            Fixture.managedCodex["config_toml_base64"] =
                Data("cli_auth_credentials_store = '\(mode)'\n".utf8).base64EncodedString()
        }
        if conditions.contains("parent-replaced") {
            try manager.moveItem(at: parent, to: parent.appendingPathExtension("moved"))
            try replacementParent.write(to: parent, options: .withoutOverwriting)
            var info = stat()
            try expect(Darwin.lstat(source.path, &info) != 0 && errno == ENOTDIR,
                       "Expected ENOTDIR after replacing the recovery parent")
        }
        if conditions.contains("directory-denied") {
            try expect(Darwin.chmod(parent.path, 0) == 0, "Could not protect the recovery parent")
            defer { _ = Darwin.chmod(parent.path, 0o700) }
            var info = stat()
            try expect(Darwin.lstat(source.path, &info) != 0 && errno == EACCES,
                       "Expected EACCES checking the recovery source")
            RestorationSignals.keychainDenied = conditions.contains("denied")
            _ = Discovery$Real().discover()
            RestorationSignals.keychainDenied = false
            _ = Discovery$Real().discover()
        }
        if mode != nil || conditions.contains("denied") {
            RestorationSignals.keychainDenied = conditions.contains("denied")
            _ = Discovery$Real().discover()
            RestorationSignals.keychainDenied = false
            _ = Discovery$Real().discover()
        }
        Fixture.managedCodex = [:]
        func alternateLogin() throws -> Data {
            let home = Fixture.root.appendingPathComponent("alternate-restart-login")
            try Fixture.codexLogin(home, account: "alternate-restart", mode: "keyring")
            return Fixture.codexKeychain.removeValue(forKey: Fixture.codexKey(home))!
        }
        if conditions.contains("audit-renew") || conditions.contains("audit-renew-auto")
            || conditions.contains("audit-renew-same") || conditions.contains("audit-managed-remove")
            || conditions.contains("audit-private-remove") || conditions.contains("audit-switch")
            || conditions.contains("audit-managed-remove-denied") || conditions.contains("audit-managed-remove-relogin") {
            let retained = URL(fileURLWithPath: state["retainedPath"] as! String, isDirectory: true)
            let file = retained.appendingPathComponent("auth.json")
            let key = Fixture.codexKey(retained)
            let other = try alternateLogin()
            if conditions.contains("audit-renew") || conditions.contains("audit-renew-auto") || conditions.contains("audit-renew-same") {
                let same = conditions.contains("audit-renew-same")
                Fixture.codexKeychain[key] = same ? original : other
                try Fixture.codexMode(retained, conditions.contains("audit-renew-auto") ? "auto" : "keyring")
                guard let account = Discovery$Real().discover().first(where: { $0.source == .codexHome(retained) }),
                      let renewal = try AuthSwap$Codex.beginRenewal(columnID: account.id, home: retained) else {
                    throw Failure(description: "Fixture did not admit a sleeping Keychain renewal")
                }
                defer { AuthSwap$Codex.finishRenewal(renewal) }
                let payload = try JSONSerialization.jsonObject(with: renewal.record.data) as! [String: Any]
                let refresh = (payload["tokens"] as! [String: Any])["refresh_token"] as! String
                let response = OAuth$Codex.Tokens(idToken: nil,
                    accessToken: Fixture.accessToken(expiresAt: Date().addingTimeInterval(86400).timeIntervalSince1970),
                    refreshToken: "synthetic-audit-keychain-rotated")
                let updated = try AuthSwap$Codex.storeRenewed(renewal, usedRefreshToken: refresh, tokens: response)
                try expect(updated?.data == Fixture.codexKeychain[key] && updated?.data != renewal.record.data,
                           "Fixture did not complete the Keychain token update")
                let onDisk = try? Data(contentsOf: file)
                print("Completed Keychain renewal; file exists: \(manager.fileExists(atPath: file.path)); file preserved: \(onDisk == original)")
                try expect(same ? onDisk == nil : onDisk == original, "Keychain renewal removed a distinct inactive file login")
                if conditions.contains("cycle") {
                    AuthSwap$Codex.finishRenewal(renewal)
                    try finishMixedStoreCycle(retained: retained, file: file, original: original, updated: updated!.data)
                }
                return
            }
            if conditions.contains("audit-switch") {
                Fixture.codexKeychain[key] = original
                try other.write(to: file)
                try Fixture.codexMode(retained, "keyring")
                _ = Discovery$Real().discover()
                let chosen = ProfileDirectories.codexRoot.appendingPathComponent("audit-switch-target")
                try Fixture.codexLogin(chosen, account: "audit-switch-target", mode: "file")
                guard let account = Discovery$Real().discover().first(where: {
                    if case .codexHome(let url) = $0.source { return url.path == chosen.path }
                    return false
                }) else {
                    throw Failure(description: "Fixture did not discover the switch target")
                }
                let switched = Result { try AppSwitcher$Codex().prepare(account) }
                let onDisk = try? Data(contentsOf: file)
                print("Switched native route: \(AuthSwap$Codex.activeColumnID == account.id); file preserved: \(onDisk == other)")
                try expect(onDisk == other, "Switching the native Keychain account deleted the distinct inactive file login")
                if case .success = switched {
                    try expect(AuthSwap$Codex.activeColumnID == account.id, "Fixture did not complete the native switch")
                }
                return
            }
            let reloginDuringRemoval = conditions.contains("audit-managed-remove-relogin")
            if !reloginDuringRemoval { Fixture.codexKeychain[key] = other }
            try Fixture.codexMode(retained, "file")
            guard let account = Discovery$Real().discover().first(where: { $0.source == .codexHome(retained) }) else {
                throw Failure(description: "Fixture did not discover the active file login")
            }
            if conditions.contains("audit-managed-remove-denied") { RestorationSignals.unavailableKey = key }
            var reached = false
            if reloginDuringRemoval {
                Fixture.beforeDirectoryMove = { from, to in
                    guard from.path == retained.path, to.lastPathComponent.hasPrefix(".removed-") else { return }
                    reached = true
                    Fixture.codexKeychain[key] = other
                }
            }
            let removed = Result { try AccountRemoval.remove(account) }
            Fixture.beforeDirectoryMove = nil
            RestorationSignals.unavailableKey = nil
            try expect(!reloginDuringRemoval || reached, "Fixture missed the managed removal boundary")
            let remainingProfiles = try visibleLogins().filter { $0 == other }.count
            let directoryExists = manager.fileExists(atPath: retained.path)
            let keychainExists = Fixture.codexKeychain[key] == other
            let succeeded = (try? removed.get()) != nil
            print("File profile removal success: \(succeeded); directory preserved: \(directoryExists); Keychain preserved: \(keychainExists); remaining views: \(remainingProfiles)")
            try expect(directoryExists && keychainExists, "Removing the active file login made the separate Keychain login unreachable")
            if succeeded {
                try expect(!manager.fileExists(atPath: file.path), "Completed removal did not remove the file login")
            } else {
                try expect(try Data(contentsOf: file) == original, "Refused removal changed the file login")
            }
            try Fixture.codexMode(retained, "keyring")
            try expect(try visibleLogins().filter { $0 == other }.count == 1, "The inactive Keychain login could not be restored")
            return
        }
        if conditions.contains("file-owner-mixed") || conditions.contains("file-owner-auto")
            || conditions.contains("file-owner-distinct") || conditions.contains("file-owner-empty") {
            let retained = Fixture.root.appendingPathComponent("relocated-original", isDirectory: true)
            let retainedFile = retained.appendingPathComponent("auth.json")
            let retainedKey = Fixture.codexKey(retained)
            try expect(try Data(contentsOf: retainedFile) == original, "Fixture did not retain the old file login")
            if conditions.contains("remove-keyring-login") {
                Fixture.codexKeychain[retainedKey] = try alternateLogin()
            } else if !conditions.contains("file-owner-empty") {
                Fixture.codexKeychain[retainedKey] = conditions.contains("file-owner-distinct") ? primary : replacement
            }
            try Fixture.codexMode(retained, conditions.contains("file-owner-auto") ? "auto" : "keyring")
            if conditions.contains("deny-first") {
                RestorationSignals.keychainDenied = true
                _ = Discovery$Real().discover()
                RestorationSignals.keychainDenied = false
            }
            let scanned = try (0..<3).map { _ in try visibleLogins() }
            try expect(scanned.allSatisfy { !$0.contains(original) }, "Fixture exposed the old file login in the alternate mode")
            let activeCounts = scanned.map { $0.filter { $0 == replacement }.count }
            try expect(activeCounts == [1, 1, 1], "Expected one active replacement login, got \(activeCounts)")
            if conditions.contains("remove-keyring-login") {
                let before = Fixture.codexKeychain[retainedKey]
                guard let account = Discovery$Real().discover().first(where: { $0.source == .codexHome(retained) }) else {
                    throw Failure(description: "The distinct active Keychain login was missing")
                }
                try expect((try? AccountRemoval.remove(account)) == nil,
                           "Removing the active Keychain login also consumed the inactive file login")
                try expect(Fixture.codexKeychain[retainedKey] == before, "Refused removal changed the active Keychain login")
            }
            try expect(try Data(contentsOf: retainedFile) == original, "The alternate mode modified the file login")
            try Fixture.codexMode(retained, "file")
        }
        if conditions.contains("audit-stale-switch") || conditions.contains("audit-stale-remove")
            || conditions.contains("audit-stable-switch") {
            let key = Fixture.codexKey(source)
            let other = try alternateLogin()
            Fixture.codexKeychain[key] = other
            try Fixture.codexMode(source, "file")
            let file = source.appendingPathComponent("auth.json")
            try replacement.write(to: file, options: .withoutOverwriting)
            guard let profile = Discovery$Real().discover().first(where: { $0.source == .codexHome(source) }) else {
                throw Failure(description: "Fixture did not discover the active file login before selection")
            }
            try expect(try AuthSwap$Codex.authData(columnID: profile.id, home: source) == replacement,
                       "Fixture selected an unexpected profile")
            let switcher = AppSwitcher$Codex()
            try switcher.beginSwitch(profile)
            if !conditions.contains("audit-stable-switch") { try Fixture.codexMode(source, "keyring") }
            if conditions.contains("file-cycle") {
                try other.write(to: file, options: .atomic)
                try Fixture.codexMode(source, "file")
            }
            if conditions.contains("audit-stale-remove") {
                try manager.moveItem(at: file, to: Fixture.root.appendingPathComponent("retired-file-login"))
                let removed = Result { try AccountRemoval.remove(profile) }
                print("Stale removal success: \((try? removed.get()) != nil); replacement survives: \(Fixture.codexKeychain[key] == other)")
                try expect(Fixture.codexKeychain[key] == other, "Removal of the stale file selection deleted another Keychain login")
            } else {
                let switched = Result { try switcher.prepare(profile) }
                let current = try AuthSwap$Codex.authData(home: AuthSwap$Codex.baseHome)
                print("Switch success: \((try? switched.get()) != nil); published other login: \(current == other)")
                if conditions.contains("audit-stable-switch") {
                    try expect((try? switched.get()) != nil && current == replacement, "Stable file selection did not switch")
                } else {
                    try expect(current != other, "Switching a stale file selection published the unrelated Keychain login")
                }
            }
            return
        }
        if conditions.contains("active-file-readd") || conditions.contains("active-file-readd-empty-keychain") {
            let key = Fixture.codexKey(source)
            try expect(Fixture.codexKeychain[key] == original, "Fixture did not leave the prior Keychain login")
            try Fixture.codexMode(source, "file")
            let file = source.appendingPathComponent("auth.json")
            try replacement.write(to: file, options: .withoutOverwriting)
            if conditions.contains("active-file-readd-empty-keychain") { Fixture.codexKeychain[key] = nil }
            let inactive = conditions.contains("remove-file-login") ? try alternateLogin() : nil
            if let inactive { Fixture.codexKeychain[key] = inactive }
            if conditions.contains("deny-first") {
                RestorationSignals.keychainDenied = true
                _ = Discovery$Real().discover()
                RestorationSignals.keychainDenied = false
            }
            if conditions.contains("inactive-denied") { RestorationSignals.unavailableKey = key }
            let counts = try (0..<3).map { _ in try visibleLogins().filter { $0 == replacement }.count }
            RestorationSignals.unavailableKey = nil
            print("Actively configured file login counts: \(counts)")
            try expect(try Data(contentsOf: file) == replacement, "Stored file login was changed")
            try expect(counts == [1, 1, 1], "The re-added profile in the configured file store stayed hidden")
            if let inactive {
                guard let account = Discovery$Real().discover().first(where: { $0.source == .codexHome(source) }) else {
                    throw Failure(description: "The re-added file profile was missing")
                }
                try AccountRemoval.remove(account)
                try expect(!manager.fileExists(atPath: file.path) && Fixture.codexKeychain[key] == inactive,
                           "Removing the file login altered the separate Keychain login")
                try Fixture.codexMode(source, "keyring")
                try expect(try visibleLogins().filter { $0 == inactive }.count == 1,
                           "Removing the active file login forgot the separate Keychain login")
            }
        }
        let actualPrimary = try AuthSwap$Codex.authData(home: AuthSwap$Codex.baseHome)
        try expect(actualPrimary == primary, "Restart changed the newly selected primary login")
        let scans = try (0..<3).map { _ in try visibleLogins() }
        let originalCounts = scans.map { $0.filter { $0 == original }.count }
        let replacementCounts = scans.map { $0.filter { $0 == replacement }.count }
        print("Restart old columns: \(originalCounts); replacement columns: \(replacementCounts)")
        try expect(originalCounts == [1, 1, 1], "Restart lost or duplicated the former login")
        if (state["expectsReplacement"] as? Bool) == true {
            try expect(replacementCounts == [1, 1, 1], "Restart lost or duplicated the independently re-added login")
        }
        if conditions.contains("empty-stage") || conditions.contains("empty-config-removed") {
            try expect(Fixture.codexKeychain[Fixture.codexKey(stage)] == nil,
                       "The empty stage unexpectedly acquired a Keychain login")
            try expect(!manager.fileExists(atPath: stage.path), "Restart left the empty stage on disk")
        }
        if conditions.contains("keep-stage") {
            try expect(try Data(contentsOf: marker) == Data("owned by another process".utf8),
                       "Cleanup affected files from another owner")
        }
        if conditions.contains("symlink-config") {
            try expect(try manager.destinationOfSymbolicLink(atPath: config.path)
                           == Fixture.root.appendingPathComponent("external-settings").path,
                       "Cleanup removed an independent configuration link")
        }
        if conditions.contains("parent-replaced") {
            try expect(try Data(contentsOf: parent) == replacementParent,
                       "Cleanup modified the file that replaced the recovery parent")
        }
    }

    private static func finishMixedStoreCycle(retained: URL, file: URL, original: Data, updated: Data) throws {
        func profile() throws -> DiscoveredAccount {
            guard let account = Discovery$Real().discover().first(where: { $0.source == .codexHome(retained) }) else {
                throw Failure(description: "The cycle lost the retained profile")
            }
            return account
        }
        let primary = try AuthSwap$Codex.authData(home: AuthSwap$Codex.baseHome)
        try Fixture.codexMode(retained, "file")
        let chosen = try profile()
        let switcher = AppSwitcher$Codex()
        try switcher.beginSwitch(chosen)
        _ = try switcher.prepare(chosen)
        try expect(try AuthSwap$Codex.authData(home: AuthSwap$Codex.baseHome) == original,
                   "The cycle published a different login")
        try AuthSwap$Codex.restoreDefault()
        try expect(try AuthSwap$Codex.authData(home: AuthSwap$Codex.baseHome) == primary,
                   "The cycle did not restore the primary login")
        try AccountRemoval.remove(profile())
        try expect(!manager.fileExists(atPath: file.path) && Fixture.codexKeychain[Fixture.codexKey(retained)] == updated,
                   "File removal changed the rotated Keychain login")
        try Fixture.codexMode(retained, "keyring")
        try checkpointCycle(updated: updated, primary: primary!)
    }

    private static func switchThroughMixedBackup(mode: String, fault: String? = nil) throws {
        let native = AuthSwap$Codex.baseHome
        try Fixture.codexLogin(native, account: "primary", mode: mode)
        if mode != "file" {
            let key = Fixture.codexKey(native)
            Fixture.codexKeychain[key] = try withAccountSubject(Fixture.codexKeychain[key]!, subject: "primary-person")
        }
        let chosen = try Fixture.codexAccount("cycle-selection")
        guard case .codexHome(let selection) = chosen.source,
              let primary = try AuthSwap$Codex.authData(home: native) else {
            throw Failure(description: "Fixture could not set up the switch")
        }
        let selectedFile = selection.appendingPathComponent("auth.json")
        try withAccountSubject(Data(contentsOf: selectedFile), subject: "selected-person").write(to: selectedFile)
        try AuthSwap$Codex.activate(columnID: chosen.id, home: selection)
        let stash = AuthSwap$Codex.stashHome
        let other = Fixture.root.appendingPathComponent("cycle-alternate")
        let alternateMode = mode == "file" ? "keyring" : "file"
        try Fixture.codexLogin(other, account: "inactive", mode: alternateMode)
        let key = Fixture.codexKey(stash)
        let file = stash.appendingPathComponent("auth.json")
        let inactive: Data
        if alternateMode == "file" {
            inactive = try Data(contentsOf: other.appendingPathComponent("auth.json"))
            try inactive.write(to: file, options: .withoutOverwriting)
        } else {
            inactive = Fixture.codexKeychain.removeValue(forKey: Fixture.codexKey(other))!
            Fixture.codexKeychain[key] = inactive
        }
        if fault == "signed-out-primary" {
            Fixture.codexKeychain[key] = nil
            let selected = Discovery$Real().discover().first { $0.id == chosen.id }
            guard let selected else { throw Failure(description: "The actively selected profile was missing") }
            let removed = Result { try AccountRemoval.remove(selected) }
            let retained = (try? Data(contentsOf: file)) == inactive
            print("Selected removal success: \((try? removed.get()) != nil); separate auth.json preserved: \(retained)")
            try expect(retained, "Removing the selected profile deleted the independent auth.json of the signed-out primary backup")
            return
        }
        if let fault, fault.hasPrefix("cut-") {
            let previous = try AuthSwap$Codex.authData(home: native)
            let cut: (String) -> Void = { deletedKey in
                guard deletedKey == key else { return }
                try! checkpointCycle(updated: inactive, primary: primary, backup: stash.path, selectedID: chosen.id,
                                     backupMode: mode, previous: previous)
                _exit(86)
            }
            if fault == "cut-rollback-native" || fault == "cut-rollback-removal" {
                if fault == "cut-rollback-native" { Fixture.denyCodexDeleteAccount = key }
                else {
                    Fixture.denyProfileRemoval = selection.path
                    Fixture.denyProfileMove = true
                }
                let nativeKey = Fixture.codexKey(native)
                RestorationSignals.afterWrite = { written in
                    if written == nativeKey && Fixture.codexKeychain[written] == previous { cut(key) }
                }
                if fault == "cut-rollback-removal" {
                    guard let selected = Discovery$Real().discover().first(where: { $0.id == chosen.id }) else {
                        throw Failure(description: "Missing selected profile before removal")
                    }
                    try AccountRemoval.remove(selected)
                    throw Failure(description: "Fixture missed rollback of native after removal refusal")
                }
            } else if fault.hasSuffix("publication") {
                let nativeKey = Fixture.codexKey(native)
                let publication: (String) -> Void = { written in if written == nativeKey { cut(key) } }
                if fault == "cut-before-publication" { RestorationSignals.beforeWrite = publication }
                else { RestorationSignals.afterWrite = publication }
            } else if mode == "file" {
                RestorationSignals.afterFileRemoval = { removed in if removed.path == file.path { cut(key) } }
            } else {
                var deletionKey = key
                RestorationSignals.beforeMove = { from, to in
                    guard from == key else { return }
                    deletionKey = to
                    if fault == "cut-before-delete" { cut(key) }
                }
                if fault == "cut-before-delete" { RestorationSignals.beforeDelete = cut }
                else { RestorationSignals.afterDelete = { if $0 == deletionKey { cut(key) } } }
            }
            if fault == "cut-during-removal" {
                guard let selected = Discovery$Real().discover().first(where: { $0.id == chosen.id }) else {
                    throw Failure(description: "The selected profile was missing before removal")
                }
                try AccountRemoval.remove(selected)
                throw Failure(description: "Fixture missed the backup deletion during removal")
            }
        }
        try AuthSwap$Codex.restoreDefault()
        if fault?.hasPrefix("cut-") == true { throw Failure(description: "Fixture missed Keychain deletion of the primary backup") }
        try expect(try AuthSwap$Codex.authData(home: native) == primary, "The primary did not restore from the mixed backup")
        let remaining = alternateMode == "file" ? (try? Data(contentsOf: file)) : Fixture.codexKeychain[key]
        try expect(remaining == inactive, "Cleaning the primary backup removed a separate login")
        try Fixture.codexMode(stash, alternateMode)
        try checkpointCycle(updated: inactive, primary: primary)
    }

    private static func checkpointCycle(updated: Data, primary: Data, backup: String? = nil, selectedID: String? = nil,
                                        backupMode: String? = nil, previous: Data? = nil) throws {
        var state: [String: Any] = ["defaults": UserDefaults.standard.dictionaryRepresentation(),
                                    "keychain": Fixture.codexKeychain, "home": AuthSwap$Codex.baseHome.path,
                                    "updated": updated, "primary": primary]
        if let backup { state["backup"] = backup }
        if let selectedID { state["selectedID"] = selectedID }
        if let backupMode { state["backupMode"] = backupMode }
        if let previous { state["previous"] = previous }
        let data = try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
        try data.write(to: Fixture.root.appendingPathComponent("cycle-restart.plist"), options: .atomic)
    }

    private static func verifyCycleAfterRestart() throws {
        let data = try Data(contentsOf: Fixture.root.appendingPathComponent("cycle-restart.plist"))
        let state = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
        for (key, value) in state["defaults"] as! [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        Fixture.codexKeychain = state["keychain"] as! [String: Data]
        Fixture.codexHome = state["home"] as? String
        let updated = state["updated"] as! Data
        let primary = state["primary"] as! Data
        let counts = try (0..<3).map { _ in try visibleLogins().filter { $0 == updated }.count }
        try expect(counts == [1, 1, 1], "Restart after the full cycle lost or duplicated the rotated Keychain login")
        try expect(try AuthSwap$Codex.authData(home: AuthSwap$Codex.baseHome) == primary,
                   "Restart after the cycle changed the primary login")
    }

    private static func auditRollbackAfterEmptyNative(fault: String) throws {
        let native = AuthSwap$Codex.baseHome
        try Fixture.codexLogin(native, account: "primary-rollback", mode: "keyring")
        let chosen = try Fixture.codexAccount("rollback-selection")
        guard case .codexHome(let selection) = chosen.source else { throw Failure(description: "Missing rollback fixture") }
        try AuthSwap$Codex.activate(columnID: chosen.id, home: selection)
        let stash = AuthSwap$Codex.stashHome
        let key = Fixture.codexKey(native)
        if fault == "absent" { Fixture.codexKeychain[key] = nil }
        let previous = Fixture.codexKeychain[key]
        let other = Fixture.root.appendingPathComponent("rollback-other", isDirectory: true)
        try Fixture.codexLogin(other, account: "independent-rollback", mode: "file")
        let inactive = try Data(contentsOf: other.appendingPathComponent("auth.json"))
        let file = native.appendingPathComponent("auth.json")
        try inactive.write(to: file)
        Fixture.denyCodexDeleteAccount = Fixture.codexKey(stash)
        let outcome = Result { try AuthSwap$Codex.restoreDefault() }
        let retained = (try? Data(contentsOf: file)) == inactive
        let priorRestored = Fixture.codexKeychain[key] == previous
        print("Rollback returned failure: \((try? outcome.get()) == nil); native active restored: \(priorRestored); independent file preserved: \(retained)")
        try expect((try? outcome.get()) == nil && priorRestored, "Fixture did not enter rollback of the native publication")
        try expect(retained, "Rollback deleted a separate native file login")
    }

    private static func inspectInterruptedBackup(conditions: Set<String>) throws {
        let snapshot = try Data(contentsOf: Fixture.root.appendingPathComponent("cycle-restart.plist"))
        let state = try PropertyListSerialization.propertyList(from: snapshot, format: nil) as! [String: Any]
        for (key, value) in state["defaults"] as! [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        Fixture.codexKeychain = state["keychain"] as! [String: Data]
        Fixture.codexHome = state["home"] as? String
        let stash = URL(fileURLWithPath: state["backup"] as! String, isDirectory: true)
        let inactive = state["updated"] as! Data
        let primary = state["primary"] as! Data
        let file = stash.appendingPathComponent("auth.json")
        let beforePublication = conditions.contains("before-publication")
        let beforeDelete = conditions.contains("before-delete") || beforePublication
        let fileMode = state["backupMode"] as? String == "file"
        let key = Fixture.codexKey(stash)
        let currentInactive = { fileMode ? Fixture.codexKeychain[key] : try? Data(contentsOf: file) }
        let stored = fileMode ? (try? Data(contentsOf: file)) : Fixture.codexKeychain[key]
        try expect(stored == (beforeDelete ? primary : nil) && currentInactive() == inactive,
                   "Cut did not leave the expected backup records")
        let initialNative = beforePublication ? state["previous"] as? Data : primary
        try expect(try AuthSwap$Codex.authData(home: AuthSwap$Codex.baseHome) == initialNative,
                   "Cut did not leave the expected active native login")
        if beforePublication {
            _ = Discovery$Real().discover()
            try expect(AuthSwap$Codex.activeColumnID == state["selectedID"] as? String,
                       "Recovery changed routing before publication")
        }
        if conditions.contains("denied") {
            RestorationSignals.unavailableKey = beforeDelete || fileMode ? key : Fixture.codexKey(AuthSwap$Codex.baseHome)
            _ = Discovery$Real().discover()
            RestorationSignals.unavailableKey = nil
            try expect(currentInactive() == inactive, "Recovery during Keychain denial changed a different login")
        }
        var expectedPrimary = primary
        if conditions.contains("native-relogin") {
            let native = AuthSwap$Codex.baseHome
            try Fixture.codexLogin(native, account: "after-cut", mode: "keyring")
            expectedPrimary = Fixture.codexKeychain[Fixture.codexKey(native)]!
        }
        if conditions.contains("parent-replaced") {
            let parent = stash.deletingLastPathComponent()
            let moved = parent.appendingPathExtension("moved")
            try manager.moveItem(at: parent, to: moved)
            let replacement = Data("new parent file".utf8)
            try replacement.write(to: parent, options: .withoutOverwriting)
            var info = stat()
            try expect(Darwin.lstat(stash.path, &info) != 0 && errno == ENOTDIR, "Fixture did not replace the backup parent")
            let columns = Discovery$Real().discover()
            let activeID = AuthSwap$Codex.activeColumnID
            try expect(activeID == AuthSwap$Codex.defaultColumnID && columns.contains { $0.id == activeID },
                       "The retired backup path blocked discovery of the restored primary")
            let relocated = moved.appendingPathComponent(stash.lastPathComponent).appendingPathComponent("auth.json")
            try expect(try Data(contentsOf: relocated) == inactive && Data(contentsOf: parent) == replacement,
                       "Recovery changed the moved credentials or their replacement path")
            return
        }
        if conditions.contains("retry") || beforePublication {
            let restored = Result { try AuthSwap$Codex.restoreDefault() }
            let retained = currentInactive() == inactive
            let native = try AuthSwap$Codex.authData(home: AuthSwap$Codex.baseHome)
            print("Recovery retry success: \((try? restored.get()) != nil); file preserved: \(retained); expected active login: \(native == expectedPrimary)")
            try expect((try? restored.get()) != nil && retained && native == expectedPrimary,
                       "Retry of the interrupted switch lost or rolled back a different login")
            return
        }
        if beforeDelete { _ = Discovery$Real().discover() }
        try Fixture.codexMode(stash, fileMode ? "keyring" : "file")
        let columns = Discovery$Real().discover().filter { $0.provider == .codex }
        let active = AuthSwap$Codex.activeColumnID == AuthSwap$Codex.defaultColumnID
        let defaultLogin = try columns.first { $0.id == AuthSwap$Codex.defaultColumnID }.flatMap { account -> Data? in
            guard case .codexHome(let home) = account.source else { return nil }
            return try AuthSwap$Codex.authData(columnID: account.id, home: home)
        }
        let counts = try (0..<3).map { _ in try visibleLogins().filter { $0 == inactive }.count }
        print("Restart default route finalized: \(active); default represents primary: \(defaultLogin == expectedPrimary); independent login counts: \(counts)")
        try expect(active && defaultLogin == expectedPrimary && counts == [1, 1, 1],
                   "Restart retained the old route or hid the second login")
        if conditions.contains("removal") {
            try expect(columns.contains { $0.id == state["selectedID"] as? String },
                       "Recovery replayed the interrupted user's profile removal")
        }
    }

    private static func extraAuditCopySeed(mode: String, change: String) throws {
        let native = AuthSwap$Codex.baseHome
        try Fixture.codexLogin(native, account: "shared-workspace", mode: mode)
        let primary = try withAccountSubject(AuthSwap$Codex.authData(home: native)!, subject: "original-primary")
        if mode == "file" { try primary.write(to: native.appendingPathComponent("auth.json")) }
        else { Fixture.codexKeychain[Fixture.codexKey(native)] = primary }
        let copy = try Fixture.codexAccount("primary-owner-copy")
        guard case .codexHome(let copyHome) = copy.source else { throw Failure(description: "Missing managed copy") }
        try primary.write(to: copyHome.appendingPathComponent("auth.json"))
        let other = try Fixture.codexAccount("temporary-selection")
        guard case .codexHome(let home) = other.source else { throw Failure(description: "Missing temporary choice") }
        try AuthSwap$Codex.activate(columnID: other.id, home: home)
        try AuthSwap$Codex.restoreDefault()
        try expect(try AuthSwap$Codex.authData(home: native) == primary, "The fixture did not restore the original primary")
        try mutate(native, mode: mode, change: "rotation", original: primary)
        let subject = change == "rotation" ? "original-primary" : "independent-user"
        let latest = try withAccountSubject(AuthSwap$Codex.authData(home: native)!, subject: subject)
        if mode == "file" { try latest.write(to: native.appendingPathComponent("auth.json")) }
        else { Fixture.codexKeychain[Fixture.codexKey(native)] = latest }
        try checkpointCycle(updated: latest, primary: primary, selectedID: change)
    }

    private static func extraAuditCopyRestart() throws {
        let snapshot = try Data(contentsOf: Fixture.root.appendingPathComponent("cycle-restart.plist"))
        let state = try PropertyListSerialization.propertyList(from: snapshot, format: nil) as! [String: Any]
        for (key, value) in state["defaults"] as! [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        Fixture.codexKeychain = state["keychain"] as! [String: Data]
        Fixture.codexHome = state["home"] as? String
        let old = state["primary"] as! Data
        let replacement = state["updated"] as! Data
        let copyID = AuthSwap$Codex.profileColumnID("primary-owner-copy")
        let discovery = Discovery$Real()
        guard let found = discovery.discover().first(where: { $0.id == copyID }),
              case .codexHome(let home) = found.source else { throw Failure(description: "Missing primary copy") }
        _ = try AuthSwap$Codex.beginRenewal(columnID: found.id, home: home)
        let current = try AuthSwap$Codex.authData(home: home)
        let preserved = AuthStorage$Codex.sameCredentials(current, old)
        let overwritten = AuthStorage$Codex.sameCredentials(current, replacement)
        print("Restored copy unchanged: \(preserved); copy uses the current native credentials: \(overwritten)")
        if state["selectedID"] as? String == "rotation" {
            try expect(overwritten, "An actual rotation was not propagated")
        } else {
            let retired = UserDefaults.standard.stringArray(forKey: "codexRetiredNativeGrants") ?? []
            try expect(preserved && retired.isEmpty,
                       "A native sign-in by another workspace user overwrote or retired a sleeping login")
        }
    }

    private static func extraAuditCopyback(mode: String, change: String) throws {
        let native = AuthSwap$Codex.baseHome
        try Fixture.codexLogin(native, account: "original-primary", mode: mode)
        let primary = try AuthSwap$Codex.authData(home: native)!
        let chosen = try Fixture.codexAccount("audit-selected")
        guard case .codexHome(let selected) = chosen.source else { throw Failure(description: "Missing selected home") }
        let originalHome = Fixture.root.appendingPathComponent("original-sign-in")
        try Fixture.writeAuth(originalHome, account: "shared-workspace", refresh: "synthetic-selected-grant", expired: false)
        let chosenFile = selected.appendingPathComponent("auth.json")
        let selectedData = try withAccountSubject(Data(contentsOf: originalHome.appendingPathComponent("auth.json")),
                                                  subject: "selected-user")
        try selectedData.write(to: chosenFile)
        try AuthSwap$Codex.activate(columnID: chosen.id, home: selected)
        let refreshHome = Fixture.root.appendingPathComponent("native-sign-in")
        let workspace = change == "different-workspace" ? "other-workspace" : "shared-workspace"
        try Fixture.writeAuth(refreshHome, account: workspace, refresh: "synthetic-different-grant", expired: false)
        let subject = change == "rotation" ? "selected-user" : "independent-user"
        let latest = try withAccountSubject(Data(contentsOf: refreshHome.appendingPathComponent("auth.json")), subject: subject)
        if mode == "file" { try latest.write(to: native.appendingPathComponent("auth.json")) }
        else { Fixture.codexKeychain[Fixture.codexKey(native)] = latest }
        if change == "failed-switch" {
            Fixture.denyCodexWriteAccount = Fixture.codexKey(native)
            for _ in 0..<2 {
                let failed = Result { try AuthSwap$Codex.restoreDefault() }
                try expect((try? failed.get()) == nil, "The native publication was not refused")
                let count = try visibleLogins().filter { AuthStorage$Codex.sameCredentials($0, latest) }.count
                try expect(count == 1, "A failed switch exposed another copy of the active login")
            }
            Fixture.denyCodexWriteAccount = nil
        }
        try AuthSwap$Codex.restoreDefault()
        let selectedAfter = try Data(contentsOf: chosenFile)
        let latestCount = try visibleLogins().filter { AuthStorage$Codex.sameCredentials($0, latest) }.count
        let selectedPreserved = AuthStorage$Codex.sameCredentials(selectedData, selectedAfter)
        let originalRestored = try AuthSwap$Codex.authData(home: native) == primary
        let physicalRecovery = try manager.contentsOfDirectory(at: AuthSwap$Codex.stashHome.deletingLastPathComponent(),
                                                               includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("orphaned-") }
            .filter { AuthStorage$Codex.sameCredentials(try? AuthSwap$Codex.authData(home: $0), latest) }.count
        print("Original primary restored: \(originalRestored); selected login preserved: \(selectedPreserved); new visible logins: \(latestCount); new logins saved in orphan directories: \(physicalRecovery)")
        try expect(originalRestored && latestCount == 1, "The independent native login is not discoverable after switch")
        try expect(selectedPreserved == (change != "rotation"), "Copyback overwrote a different selected login")
        if change == "failed-switch" {
            try expect(physicalRecovery == 1, "Retry created another private copy of the same native login")
            try checkpointCycle(updated: latest, primary: primary)
        }
    }

    private static func auditLiveCleanup(mode: String, operation: String, phase: String) throws {
        let native = AuthSwap$Codex.baseHome
        try Fixture.codexLogin(native, account: "primary", mode: mode)
        let original = try AuthSwap$Codex.authData(home: native)!
        let chosen = try Fixture.codexAccount("live-cleanup-selected")
        guard case .codexHome(let selected) = chosen.source else { throw Failure(description: "Missing selected profile") }
        try AuthSwap$Codex.activate(columnID: chosen.id, home: selected)
        let backup = AuthSwap$Codex.stashHome
        let backupKey = Fixture.codexKey(backup)
        let newHome = Fixture.root.appendingPathComponent("other-owner")
        try Fixture.codexLogin(newHome, account: "new-backup-owner", mode: "keyring")
        let latest = Fixture.codexKeychain.removeValue(forKey: Fixture.codexKey(newHome))!
        let nativeReplacement = phase.hasPrefix("after-move-denied-native")
        let deniesStage = phase.hasPrefix("after-move-denied")
        var newNative: Data?
        if nativeReplacement {
            let source = Fixture.root.appendingPathComponent("new-native-owner")
            try Fixture.codexLogin(source, account: "new-native-owner", mode: "keyring")
            newNative = Fixture.codexKeychain.removeValue(forKey: Fixture.codexKey(source))
        }
        var reached = false
        if phase != "earlier" {
            let write: (String) -> Void = { key in
                guard key == backupKey else { return }
                RestorationSignals.beforeDelete = nil
                RestorationSignals.beforeMove = nil
                reached = true
                Fixture.codexKeychain[backupKey] = latest
            }
            RestorationSignals.beforeDelete = write
            if phase.hasPrefix("after-move") {
                RestorationSignals.afterMove = { from, stage in
                    guard from == backupKey else { return }
                    write(from)
                    if deniesStage { RestorationSignals.unavailableKey = stage }
                    if nativeReplacement { Fixture.codexKeychain[Fixture.codexKey(native)] = newNative }
                }
            } else {
                RestorationSignals.beforeMove = { from, _ in write(from) }
            }
        } else {
            Fixture.codexKeychain[backupKey] = latest
            reached = true
        }
        let result = Result {
            if operation == "remove" {
                guard let account = Discovery$Real().discover().first(where: { $0.id == chosen.id }) else {
                    throw Failure(description: "Selected profile was not found")
                }
                try AccountRemoval.remove(account)
            } else { try AuthSwap$Codex.restoreDefault() }
        }
        if deniesStage, let stage = RestorationSignals.unavailableKey {
            try expect(Fixture.codexKeychain[stage] == original, "Read denial destroyed the isolated login")
            _ = Discovery$Real().discover()
            if phase.hasSuffix("restart") {
                try checkpointCycle(updated: latest, primary: original, selectedID: chosen.id, previous: newNative)
                _exit(86)
            }
            RestorationSignals.unavailableKey = nil
        }
        let logins = try visibleLogins()
        let visible = logins.filter { $0 == latest }.count
        let preserved = Fixture.codexKeychain[backupKey] == latest || visible == 1
        print("Replacement arrived: \(reached); survived: \(preserved); requested operation succeeded: \((try? result.get()) != nil)")
        try expect(reached && preserved, "The first cleanup attempt deleted a replacement login")
        if phase.hasPrefix("after-move") {
            try expect(logins.filter { $0 == original }.count == 1 && visible == 1,
                       "Rollback lost or duplicated a login after the source was reoccupied")
            let selectedLogin = try AuthSwap$Codex.authData(columnID: chosen.id, home: selected)
            try expect(selectedLogin != nil, "Refused cleanup removed the selected login")
            if nativeReplacement {
                try expect(Fixture.codexKeychain[Fixture.codexKey(native)] == newNative,
                           "Rollback overwrote the new native login")
            }
        }
    }

    private static func auditLiveRestartAfterTakeover() throws {
        let saved = try Data(contentsOf: Fixture.root.appendingPathComponent("cycle-restart.plist"))
        let state = try PropertyListSerialization.propertyList(from: saved, format: nil) as! [String: Any]
        for (key, value) in state["defaults"] as! [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        Fixture.codexKeychain = state["keychain"] as! [String: Data]
        Fixture.codexHome = state["home"] as? String
        let active = state["previous"] as! Data
        let expected = [state["updated"] as! Data, state["primary"] as! Data, active]
        let selected = state["selectedID"] as! String
        for _ in 0..<3 {
            let accounts = Discovery$Real().discover()
            let logins = try visibleLogins()
            try expect(accounts.contains { $0.id == selected }
                       && AuthSwap$Codex.activeColumnID == AuthSwap$Codex.defaultColumnID
                       && expected.allSatisfy { login in logins.filter { $0 == login }.count == 1 },
                       "Restart lost the selected profile, active route or a unique login")
            try expect(try AuthSwap$Codex.authData(home: AuthSwap$Codex.baseHome) == active,
                       "Restart overwrote the new native login")
        }
    }

    private static func auditMixedImport(operation: String) throws {
        let native = AuthSwap$Codex.baseHome
        try Fixture.codexLogin(native, account: "native", mode: "file")
        let root = AuthSwap$Codex.stashHome.deletingLastPathComponent()
        let first = root.appendingPathComponent("orphaned-00000000-0000-0000-0000-000000000001")
        let second = root.appendingPathComponent("orphaned-00000000-0000-0000-0000-000000000002")
        try Fixture.codexLogin(first, account: "same-file-copy", mode: "file")
        let shared = try AuthSwap$Codex.authData(home: first)!
        try Fixture.codexMode(second, "file")
        try shared.write(to: second.appendingPathComponent("auth.json"))
        var dormant: Data?
        if operation != "single-backend" {
            let source = Fixture.root.appendingPathComponent("dormant-keychain")
            try Fixture.codexLogin(source, account: "independent", mode: "keyring")
            dormant = Fixture.codexKeychain.removeValue(forKey: Fixture.codexKey(source))
            Fixture.codexKeychain[Fixture.codexKey(second)] = dormant
        }
        if operation == "denied" || operation == "cut" { RestorationSignals.unavailableKey = Fixture.codexKey(second) }
        if operation == "cut" {
            RestorationSignals.afterFileRemoval = { file in
                guard file.path == second.appendingPathComponent("auth.json").path else { return }
                try! checkpointCycle(updated: dormant!, primary: shared, backup: second.path)
                _exit(86)
            }
        }
        if operation.hasPrefix("replace-source") {
            let incoming = Fixture.root.appendingPathComponent("replaced-source-file")
            try Fixture.codexLogin(incoming, account: "replacement-at-transfer", mode: "file")
            let replacement = try AuthSwap$Codex.authData(home: incoming)!
            let file = second.appendingPathComponent("auth.json")
            var reached = false
            RestorationSignals.remove = { source in
                guard source.path == file.path else { return }
                RestorationSignals.remove = nil
                reached = true
                try replacement.write(to: source, options: .atomic)
            }
            if operation.hasPrefix("replace-source-cut") {
                let occupiedHome = Fixture.root.appendingPathComponent("occupied-source-file")
                try Fixture.codexLogin(occupiedHome, account: "replacement-after-transfer", mode: "file")
                let occupied = try AuthSwap$Codex.authData(home: occupiedHome)!
                RestorationSignals.afterFileRemoval = { source in
                    guard reached && source.path == file.path else { return }
                    if operation.hasSuffix("occupied") { try! occupied.write(to: source, options: .atomic) }
                    try! checkpointCycle(updated: replacement, primary: shared, backup: second.path, previous: dormant)
                    _exit(86)
                }
            }
            let visible = try visibleLogins()
            try expect(reached && visible.filter { $0 == replacement }.count == 1,
                       "The auth.json published at the source mutation boundary was lost")
            try expect(visible.filter { $0 == shared }.count == 1 && Fixture.codexKeychain[Fixture.codexKey(second)] == dormant,
                       "Protecting the replacement damaged the retained profile or its independent Keychain login")
            return
        }
        if operation.hasPrefix("replace-retained") {
            let denied = operation == "replace-retained-denied"
            let cut = operation.hasPrefix("replace-retained-cut")
            let reoccupiesSource = denied || cut
            if denied {
                try Fixture.codexMode(first, "keyring")
                Fixture.codexKeychain[Fixture.codexKey(first)] = shared
                try manager.removeItem(at: first.appendingPathComponent("auth.json"))
            }
            let source = Fixture.root.appendingPathComponent("replacement-file-login")
            try Fixture.codexLogin(source, account: "replacement", mode: "file")
            let latest = try AuthSwap$Codex.authData(home: source)!
            let occupiedHome = Fixture.root.appendingPathComponent("reoccupied-file-login")
            try Fixture.codexLogin(occupiedHome, account: "reoccupied-file-login", mode: "file")
            let occupied = try AuthSwap$Codex.authData(home: occupiedHome)!
            var replaced = false
            RestorationSignals.afterFileRemoval = { file in
                guard file.path == second.appendingPathComponent("auth.json").path else { return }
                RestorationSignals.afterFileRemoval = nil
                replaced = true
                if denied {
                    Fixture.codexKeychain[Fixture.codexKey(first)] = latest
                    RestorationSignals.unavailableKey = Fixture.codexKey(first)
                } else { try! latest.write(to: first.appendingPathComponent("auth.json"), options: .atomic) }
                if reoccupiesSource {
                    try! occupied.write(to: file)
                    if operation == "replace-retained-cut-ephemeral" { try! Fixture.codexMode(second, "ephemeral") }
                    else if operation != "replace-retained-cut-file" { try! Fixture.codexMode(second, "keyring") }
                }
                if cut {
                    try! checkpointCycle(updated: dormant!, primary: shared, backup: second.path)
                    _exit(86)
                }
            }
            _ = Discovery$Real().discover()
            RestorationSignals.unavailableKey = nil
            let logins = try visibleLogins()
            try expect(replaced && logins.filter { $0 == latest }.count == 1
                       && logins.filter { $0 == shared }.count == 1,
                       "Replacing the retained file login during unlink lost or duplicated a login")
            try expect(Fixture.codexKeychain[Fixture.codexKey(second)] == dormant,
                       "Rollback overwrote the independent Keychain login")
            if reoccupiesSource {
                try expect(Data(contentsOf: second.appendingPathComponent("auth.json")) == occupied,
                           "Rollback overwrote the new independent file login")
            }
            return
        }
        func matches() throws -> [DiscoveredAccount] {
            try Discovery$Real().discover().filter {
                guard case .codexHome(let home) = $0.source else { return false }
                return try AuthSwap$Codex.authData(columnID: $0.id, home: home) == shared
            }
        }
        let visible = try matches()
        if let one = visible.first { try AccountRemoval.remove(one) }
        let remaining = try matches().count
        let preserved = Fixture.codexKeychain[Fixture.codexKey(second)] == dormant
        print("Visible duplicates: \(visible.count); after removal: \(remaining); independent Keychain item preserved: \(preserved)")
        try expect(visible.count == 1 && remaining == 0 && preserved,
                   "An inactive Keychain login prevented deduplication of identical active file logins")
        if dormant != nil {
            RestorationSignals.unavailableKey = nil
            try Fixture.codexMode(second, "keyring")
            try expect(try visibleLogins().filter { $0 == dormant }.count == 1,
                       "Removing the file duplicate hid the independent Keychain login")
        }
    }

    private static func auditMixedImportRestart(operation: String?) throws {
        let snapshot = try Data(contentsOf: Fixture.root.appendingPathComponent("cycle-restart.plist"))
        let state = try PropertyListSerialization.propertyList(from: snapshot, format: nil) as! [String: Any]
        for (key, value) in state["defaults"] as! [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        Fixture.codexKeychain = state["keychain"] as! [String: Data]
        Fixture.codexHome = state["home"] as? String
        let home = URL(fileURLWithPath: state["backup"] as! String)
        let dormant = state["updated"] as! Data
        let file = state["primary"] as! Data
        if let operation {
            let foreign = try AuthSwap$Codex.authData(home: Fixture.root.appendingPathComponent("replacement-file-login"))!
            let replacement = try AuthSwap$Codex.authData(home: Fixture.root.appendingPathComponent("reoccupied-file-login"))!
            RestorationSignals.keychainDenied = operation.hasSuffix("denied")
            let visible = try visibleLogins()
            let activeInSource = operation == "file-denied" ? replacement : operation == "occupied" ? dormant : nil
            try expect([foreign, activeInSource, file].compactMap { $0 }.allSatisfy { login in
                visible.filter { $0 == login }.count == 1
            },
                       "Restart lost or duplicated a login after both imported paths were reoccupied")
            try expect(Data(contentsOf: home.appendingPathComponent("auth.json")) == replacement,
                       "Restart overwrote the new independent file login")
            try expect(Fixture.codexKeychain[Fixture.codexKey(home)] == dormant,
                       "Restart overwrote the dormant Keychain login")
            RestorationSignals.keychainDenied = false
            try Fixture.codexMode(home, "keyring")
            let recovered = try visibleLogins()
            try expect([foreign, dormant, file].allSatisfy { login in recovered.filter { $0 == login }.count == 1 },
                       "Restoring Keychain access lost or duplicated a login")
            return
        }
        RestorationSignals.unavailableKey = Fixture.codexKey(home)
        let profiles = try Discovery$Real().discover().filter {
            guard case .codexHome(let profile) = $0.source else { return false }
            return try AuthSwap$Codex.authData(columnID: $0.id, home: profile) == file
        }
        try expect(profiles.count == 1, "Restart lost or duplicated the retained file profile")
        try AccountRemoval.remove(profiles[0])
        try expect(try !visibleLogins().contains(file), "Removing the retained file profile resurrected the duplicate")
        RestorationSignals.unavailableKey = nil
        try Fixture.codexMode(home, "keyring")
        try expect(try visibleLogins().filter { $0 == dormant }.count == 1,
                   "Restart lost the independent Keychain login")
    }

    private static func auditIndependentStagedRemoval() throws {
        let snapshot = try Data(contentsOf: Fixture.root.appendingPathComponent("cycle-restart.plist"))
        let state = try PropertyListSerialization.propertyList(from: snapshot, format: nil) as! [String: Any]
        for (key, value) in state["defaults"] as! [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        Fixture.codexKeychain = state["keychain"] as! [String: Data]
        Fixture.codexHome = state["home"] as? String
        let staged = state["updated"] as! Data
        guard let stageKey = Fixture.codexKeychain.first(where: { $0.value == staged })?.key else {
            throw Failure(description: "The previously staged entry was missing")
        }
        RestorationSignals.unavailableKey = stageKey
        _ = Discovery$Real().discover()
        let independent = try Fixture.codexAccount("independent-of-stage")
        guard case .codexHome(let home) = independent.source else { throw Failure(description: "Missing independent profile") }
        try AuthSwap$Codex.activate(columnID: independent.id, home: home)
        guard let selected = Discovery$Real().discover().first(where: { $0.id == independent.id }) else {
            throw Failure(description: "Independent selected profile was missing")
        }
        try AccountRemoval.remove(selected)
        try expect(!Discovery$Real().discover().contains { $0.id == independent.id }
                   && Fixture.codexKeychain[stageKey] == staged, "Independent removal modified the unreadable staged entry")
        RestorationSignals.unavailableKey = nil
        try expect(try visibleLogins().filter { $0 == staged }.count == 1, "The old staged login did not recover")
    }

    private static func auditFileTransferRestart(occupied: Bool) throws {
        let data = try Data(contentsOf: Fixture.root.appendingPathComponent("cycle-restart.plist"))
        let state = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
        for (key, value) in state["defaults"] as! [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        Fixture.codexKeychain = state["keychain"] as! [String: Data]
        Fixture.codexHome = state["home"] as? String
        let source = URL(fileURLWithPath: state["backup"] as! String, isDirectory: true)
        let replacement = state["updated"] as! Data
        let original = state["primary"] as! Data
        let expected = occupied
            ? try AuthSwap$Codex.authData(home: Fixture.root.appendingPathComponent("occupied-source-file"))
            : replacement
        let discovered = try visibleLogins()
        try expect(discovered.filter { $0 == replacement }.count == 1 && discovered.filter { $0 == original }.count == 1,
                   "Restart lost or duplicated an auth.json written at the transfer boundary")
        try expect(try AuthSwap$Codex.authData(home: source) == expected,
                   "Restart failed to preserve the current login at the original CODEX_HOME")
        try expect(Fixture.codexKeychain[Fixture.codexKey(source)] == state["previous"] as? Data,
                   "Restart changed the dormant Keychain login")
    }

    private static func auditFileReturn(mode: String, removing: Bool) throws {
        let native = AuthSwap$Codex.baseHome
        try Fixture.codexLogin(native, account: "primary-with-file", mode: mode)
        let original = try AuthSwap$Codex.authData(home: native)!
        let chosen = try Fixture.codexAccount("selected-before-file-return")
        guard case .codexHome(let selected) = chosen.source else { throw Failure(description: "Missing selected profile") }
        try AuthSwap$Codex.activate(columnID: chosen.id, home: selected)
        let backup = AuthSwap$Codex.stashHome
        let backupFile = backup.appendingPathComponent("auth.json")
        try original.write(to: backupFile, options: .atomic)
        let incoming = Fixture.root.appendingPathComponent("returned-file-replacement")
        try Fixture.codexLogin(incoming, account: "replacement-at-return", mode: "file")
        let replacement = try AuthSwap$Codex.authData(home: incoming)!
        var reached = false
        RestorationSignals.remove = { source in
            guard source.path == backupFile.path else { return }
            RestorationSignals.remove = nil
            reached = true
            try replacement.write(to: source, options: .atomic)
        }
        let outcome = Result {
            if removing {
                guard let account = Discovery$Real().discover().first(where: { $0.id == chosen.id }) else {
                    throw Failure(description: "Missing selected profile before removal")
                }
                try AccountRemoval.remove(account)
            } else { try AuthSwap$Codex.restoreDefault() }
        }
        let preserved = (try? Data(contentsOf: backupFile)) == replacement
        print("Late backup file write reached=\(reached) preserved=\(preserved) returned=\((try? outcome.get()) != nil)")
        try expect(reached && preserved, "Returning the primary deleted a newly written fallback auth.json")
    }

    private static func auditPairedReturn(mode: String, phase: String) throws {
        let cut = phase != "live"
        let native = AuthSwap$Codex.baseHome
        try Fixture.codexLogin(native, account: "paired-primary", mode: mode)
        let original = try AuthSwap$Codex.authData(home: native)!
        let chosen = try Fixture.codexAccount("selected-before-paired-return")
        guard case .codexHome(let selected) = chosen.source else { throw Failure(description: "Missing selected profile") }
        try AuthSwap$Codex.activate(columnID: chosen.id, home: selected)
        let backup = AuthSwap$Codex.stashHome
        let backupFile = backup.appendingPathComponent("auth.json")
        try original.write(to: backupFile, options: .atomic)
        let incoming = Fixture.root.appendingPathComponent("returned-pair-replacement")
        try Fixture.codexLogin(incoming, account: "new-backup-owner", mode: "file")
        let replacement = try AuthSwap$Codex.authData(home: incoming)!
        let nativeIncoming = Fixture.root.appendingPathComponent("returned-pair-native-replacement")
        try Fixture.codexLogin(nativeIncoming, account: "new-native-owner", mode: "file")
        let nativeReplacement = try AuthSwap$Codex.authData(home: nativeIncoming)!
        RestorationSignals.afterMove = { key, _ in
            guard key == Fixture.codexKey(backup) else { return }
            RestorationSignals.afterMove = nil
            if phase != "keyring-only" { try! replacement.write(to: backupFile, options: .atomic) }
            if phase != "file-only" { Fixture.codexKeychain[key] = replacement }
            Fixture.codexKeychain[Fixture.codexKey(native)] = nativeReplacement
            if cut {
                try! checkpointCycle(updated: replacement, primary: original, backup: backup.path, previous: nativeReplacement)
                _exit(86)
            }
        }
        let outcome = Result { try AuthSwap$Codex.restoreDefault() }
        try expect(!cut && RestorationSignals.afterMove == nil && (try? outcome.get()) == nil,
                   "The paired rollback fixture missed the Keychain transfer")
        try assertPairedReturn(original: original, replacement: replacement, native: nativeReplacement, source: backup)
    }

    private static func auditFilePublication(mode: String, cut: Bool) throws {
        let home = cut ? ProfileDirectories.codexRoot.appendingPathComponent("sleeping-file-publication") : AuthSwap$Codex.baseHome
        if cut { try Fixture.codexLogin(AuthSwap$Codex.baseHome, account: "independent-native", mode: "file") }
        try Fixture.codexLogin(home, account: "published-original", mode: mode)
        let storage = try AuthStorage$Codex(home: home)
        let original = try storage.load(backend: .keyring)!
        let file = home.appendingPathComponent("auth.json")
        try original.data.write(to: file)
        let newKeyring = Fixture.root.appendingPathComponent("new-keyring-publication")
        try Fixture.codexLogin(newKeyring, account: "published-in-keychain", mode: "file")
        let published = try AuthSwap$Codex.authData(home: newKeyring)!
        let newFile = Fixture.root.appendingPathComponent("new-file-during-publication")
        try Fixture.codexLogin(newFile, account: "published-in-file", mode: "file")
        let replacement = try AuthSwap$Codex.authData(home: newFile)!
        var reached = false
        if cut {
            RestorationSignals.afterFileRemoval = { source in
                guard source.path == file.path else { return }
                try! replacement.write(to: source, options: .atomic)
                try! checkpointCycle(updated: replacement, primary: original.data, backup: home.path, previous: published)
                _exit(86)
            }
        } else {
            RestorationSignals.remove = { source in
                guard source.path == file.path else { return }
                RestorationSignals.remove = nil
                reached = true
                try replacement.write(to: source, options: .atomic)
            }
        }
        try storage.save(published, backend: .keyring, replacing: original)
        try expect(!cut, "The publication fixture missed the file transfer")
        try expect(try storage.load(backend: .keyring)?.data == published, "The Keychain publication did not complete")
        let preserved = (try? Data(contentsOf: file)) == replacement
        print("Late post-publication file write reached=\(reached) preserved=\(preserved)")
        try expect(reached && preserved, "Keychain publication removed a newer independent file login")
    }

    private static func auditFilePublicationRestart(change: String?) throws {
        let data = try Data(contentsOf: Fixture.root.appendingPathComponent("cycle-restart.plist"))
        let state = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
        for (key, value) in state["defaults"] as! [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        Fixture.codexKeychain = state["keychain"] as! [String: Data]
        Fixture.codexHome = state["home"] as? String
        let source = URL(fileURLWithPath: state["backup"] as! String, isDirectory: true)
        if change == "remove-file" {
            try Fixture.codexMode(source, "file")
            let key = Fixture.codexKey(source)
            RestorationSignals.unavailableKey = key
            guard let account = Discovery$Real().discover().first(where: { $0.source == .codexHome(source) }) else {
                throw Failure(description: "The independent file-mode login was not discovered")
            }
            try expect(try AuthSwap$Codex.authData(home: source) == state["updated"] as? Data,
                       "File mode did not select the new login")
            try AccountRemoval.remove(account)
            try expect(!Foundation.FileManager.default.fileExists(atPath: source.appendingPathComponent("auth.json").path)
                       && Fixture.codexKeychain[key] == state["previous"] as? Data,
                       "Removing the file login damaged the dormant Keychain login")
            RestorationSignals.unavailableKey = nil
            try expect(try !visibleLogins().contains(state["primary"] as! Data),
                       "The old fallback reappeared after removing the independent file login")
            return
        }

        let stageKey = "codexAppReturnedStage"
        let prior = UserDefaults.standard.dictionary(forKey: stageKey) as? [String: [String: [String: String]]] ?? [:]
        guard let (stagedPath, _) = prior.first(where: { $0.value["stage"]?["publishedLogin"] != nil }),
              var published = state["previous"] as? Data else { throw Failure(description: "Missing staged file or published Keychain login") }
        if change == "legacy-refresh" || change == "legacy-exact" {
            var oldJournal = prior
            oldJournal[stagedPath]?["stage"]?["publishedGrant"] = nil
            UserDefaults.standard.set(oldJournal, forKey: stageKey)
        }
        if change == "access-refresh" || change == "legacy-refresh" {
            let root = try JSONSerialization.jsonObject(with: published) as! [String: Any]
            let grant = (root["tokens"] as! [String: Any])["refresh_token"] as! String
            let renewed = OAuth$Codex.Tokens(idToken: nil, accessToken: Fixture.accessToken(expiresAt: 123_456), refreshToken: nil)
            guard let refreshed = AuthSwap$Codex.renewedAuth(published, usedRefreshToken: grant, tokens: renewed, now: Date()) else {
                throw Failure(description: "Could not refresh the published access token")
            }
            published = refreshed
        }
        if change == "independent" {
            let replacement = Fixture.root.appendingPathComponent("new-independent-keychain-owner")
            try Fixture.codexLogin(replacement, account: "different-keychain-owner", mode: "file")
            published = try Data(contentsOf: replacement.appendingPathComponent("auth.json"))
        }
        Fixture.codexKeychain[Fixture.codexKey(source)] = published
        let logins = try visibleLogins()
        let stagedFile = URL(fileURLWithPath: stagedPath).appendingPathComponent("auth.json")
        let old = state["primary"] as! Data
        try expect(logins.filter { $0 == old }.count == (change == "independent" ? 1 : 0),
                   "Replay exposed a retired fallback or hid an independent login")
        if change == "legacy-refresh" {
            try expect(try Data(contentsOf: stagedFile) == old, "An ambiguous legacy fallback was discarded")
        } else if change != "independent" {
            try expect(!manager.fileExists(atPath: stagedFile.path), "The verified old fallback was not retired")
        }
        try expect(try AuthSwap$Codex.authData(home: source) == published,
                   "Recovery changed the verified Keychain publication in the sleeping profile")
        try expect(try Data(contentsOf: source.appendingPathComponent("auth.json")) == state["updated"] as? Data,
                   "Recovery changed the independent file login in the sleeping profile")
    }

    private static func auditPairedReturnRestart(phase: String) throws {
        let data = try Data(contentsOf: Fixture.root.appendingPathComponent("cycle-restart.plist"))
        let state = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
        for (key, value) in state["defaults"] as! [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        Fixture.codexKeychain = state["keychain"] as! [String: Data]
        Fixture.codexHome = state["home"] as? String
        let source = URL(fileURLWithPath: state["backup"] as! String, isDirectory: true)
        let replacement = state["updated"] as! Data
        let original = state["primary"] as! Data
        if phase == "denied" || phase == "late-denied" {
            guard let staged = Fixture.codexKeychain.first(where: { $0.value == original })?.key else {
                throw Failure(description: "Fixture missed the private Keychain copy")
            }
            var denied = false
            RestorationSignals.denyRead = { key in
                guard key == staged else { return false }
                if phase == "late-denied" {
                    let state = UserDefaults.standard.dictionary(forKey: "codexAppRecoveredBackups")
                    let entries = state?["profiles"] as? [String: [String: String]] ?? [:]
                    guard entries.values.contains(where: { entry in
                        guard let home = entry["home"] else { return false }
                        return Fixture.codexKey(URL(fileURLWithPath: home)) == key
                    }) else { return false }
                }
                denied = true
                return true
            }
            let early = Discovery$Real().discover().contains { account in
                guard case .codexHome(let home) = account.source else { return false }
                return Fixture.codexKey(home) == staged
                    || (try? AuthSwap$Codex.authData(columnID: account.id, home: home)) == original
            }
            try expect(denied && !early, "One copy can be removed while the recovered pair is still unverified")
            RestorationSignals.denyRead = nil
        }
        try assertPairedReturn(original: original, replacement: replacement, native: state["previous"] as! Data,
                               source: source, hasReplacementFile: phase != "keyring-only",
                               hasReplacementKeyring: phase != "file-only")
    }

    private static func assertPairedReturn(original: Data, replacement: Data, native: Data, source: URL,
                                          hasReplacementFile: Bool = true, hasReplacementKeyring: Bool = true) throws {
        let matched = try Discovery$Real().discover().filter { account in
            guard case .codexHome(let home) = account.source else { return false }
            return try AuthSwap$Codex.authData(columnID: account.id, home: home) == original
        }
        try expect(matched.count == 1, "The two storage backends exposed multiple recovered profiles for the same login")
        try AccountRemoval.remove(matched[0])
        try expect(try !visibleLogins().contains(original), "Removing the recovered profile resurrected its duplicate")
        try expect(Fixture.codexKeychain[Fixture.codexKey(source)] == (hasReplacementKeyring ? replacement : nil)
                   && (try? Data(contentsOf: source.appendingPathComponent("auth.json"))) == (hasReplacementFile ? replacement : nil),
                   "Recovery damaged either backend of the new backup login")
        try expect(try AuthSwap$Codex.authData(home: AuthSwap$Codex.baseHome) == native,
                   "Recovery of the older logins overwrote the native login")
    }

    private static func retainedAuditLegacyCopies(mode: String, single: Bool) throws {
        let native = AuthSwap$Codex.baseHome
        try Fixture.codexLogin(native, account: "native", mode: mode)
        let parent = AuthSwap$Codex.stashHome.deletingLastPathComponent()
        let first = parent.appendingPathComponent("orphaned-" + UUID().uuidString)
        try Fixture.codexLogin(first, account: "old-preserved", mode: mode)
        let login = try AuthSwap$Codex.authData(home: first)!
        if !single {
            let second = parent.appendingPathComponent("orphaned-" + UUID().uuidString)
            try Fixture.codexMode(second, mode)
            if mode == "file" { try login.write(to: second.appendingPathComponent("auth.json")) }
            else { Fixture.codexKeychain[Fixture.codexKey(second)] = login }
        }
        func matches() throws -> [DiscoveredAccount] {
            try Discovery$Real().discover().filter {
                guard case .codexHome(let home) = $0.source else { return false }
                return try AuthSwap$Codex.authData(columnID: $0.id, home: home) == login
            }
        }
        let profiles = try matches()
        guard let account = profiles.first else { throw Failure(description: "No legacy login was discovered") }
        try AccountRemoval.remove(account)
        let remaining = try matches().count
        print("Visible copies before removal: \(profiles.count); after removal: \(remaining)")
        try expect(profiles.count == 1 && remaining == 0, "Repeatedly archived copies of the same login survived removal")
    }

    private static func retainedAuditReturn(operation: String) throws {
        RestorationSignals.followsDeleteDenial = true
        let snapshot = try Data(contentsOf: Fixture.root.appendingPathComponent("cycle-restart.plist"))
        let state = try PropertyListSerialization.propertyList(from: snapshot, format: nil) as! [String: Any]
        for (key, value) in state["defaults"] as! [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        Fixture.codexKeychain = state["keychain"] as! [String: Data]
        Fixture.codexHome = state["home"] as? String
        let native = AuthSwap$Codex.baseHome
        let nativeKey = Fixture.codexKey(native)
        let parked = URL(fileURLWithPath: state["backup"] as! String, isDirectory: true)
        let parkedKey = Fixture.codexKey(parked)
        let primary = state["primary"] as! Data
        let fallback = state["updated"] as! Data
        let discovery = Discovery$Real()
        try expect(Fixture.codexKeychain[nativeKey] == primary && Fixture.codexKeychain[parkedKey] == primary,
                   "The fixture did not cut between publication and cleanup")

        let stageCrash = operation.hasPrefix("stage-crash")
        if stageCrash || operation == "delete-race" || operation == "retry-delete-race" || operation == "read-before-delete" {
            if operation == "retry-delete-race" {
                Fixture.denyCodexDeleteAccount = parkedKey
                _ = discovery.discover()
                Fixture.denyCodexDeleteAccount = nil
            }
            let incoming = Fixture.root.appendingPathComponent("new-parked-owner")
            try Fixture.codexLogin(incoming, account: "replacement", mode: "keyring")
            let replacement = Fixture.codexKeychain.removeValue(forKey: Fixture.codexKey(incoming))!
            var reached = false
            if operation == "read-before-delete" {
                Fixture.codexKeychain[parkedKey] = replacement
                reached = true
            } else {
                let replace: (String) -> Void = { key in
                    guard key == parkedKey else { return }
                    RestorationSignals.beforeDelete = nil
                    RestorationSignals.beforeMove = nil
                    reached = true
                    Fixture.codexKeychain[parkedKey] = replacement
                }
                RestorationSignals.beforeDelete = replace
                RestorationSignals.beforeMove = { key, _ in replace(key) }
            }
            if stageCrash {
                var other: Data?
                if operation == "stage-crash-occupied" {
                    let another = Fixture.root.appendingPathComponent("other-new-owner")
                    try Fixture.codexLogin(another, account: "other", mode: "keyring")
                    other = Fixture.codexKeychain.removeValue(forKey: Fixture.codexKey(another))
                }
                RestorationSignals.afterMove = { key, destination in
                    guard key == parkedKey, reached, Fixture.codexKeychain[destination] == replacement else { return }
                    Fixture.codexKeychain[parkedKey] = other
                    try! checkpointCycle(updated: replacement, primary: primary, backup: parked.path, previous: other)
                    _exit(86)
                }
            }
            _ = discovery.discover()
            if stageCrash { throw Failure(description: "Fixture missed isolation of the Keychain entry") }
            let count = try visibleLogins().filter { $0 == replacement }.count
            let survived = Fixture.codexKeychain[parkedKey] == replacement || count == 1
            print("Replacement arrived: \(reached); still stored or independently visible: \(survived); visible replacements: \(count)")
            try expect(reached && survived && Fixture.codexKeychain[nativeKey] == primary,
                       "A new login written at the Keychain deletion boundary was deleted")
            return
        }

        if operation == "auto-fallback" || operation == "file-fallback" {
            let mode = operation == "auto-fallback" ? "auto" : "file"
            try Fixture.codexMode(parked, mode)
            RestorationSignals.unavailableKey = parkedKey
            defer { RestorationSignals.unavailableKey = nil }
            let columns = discovery.discover()
            let shown = columns.contains {
                guard case .codexHome(let home) = $0.source else { return false }
                return home.path == parked.path
            }
            let read = try AuthStorage$Codex(home: parked).load()?.data == fallback
            let selectedFile = try AuthStorage$Codex(home: parked).loginSelection() == .file(AuthSwap$Codex.authIdentity(fallback))
            print("Fallback readable: \(read); mode selected the file: \(selectedFile); profile shown: \(shown)")
            try expect(read && selectedFile && shown && Fixture.codexKeychain[parkedKey] == primary,
                       "Discovery hid an independent, readable fallback while the original Keychain item was unavailable")
            return
        }

        Fixture.denyCodexDeleteAccount = parkedKey
        _ = discovery.discover()
        if operation == "restore-directory" || operation == "stable-directory" {
            if operation == "restore-directory" {
                let moved = parked.appendingPathExtension("temporarily-moved")
                try manager.moveItem(at: parked, to: moved)
                try manager.createDirectory(at: parked, withIntermediateDirectories: false)
                _ = discovery.discover()
                try manager.removeItem(at: parked)
                try manager.moveItem(at: moved, to: parked)
            }
            let countsDenied = try (0..<2).map { _ in try visibleLogins().filter { $0 == primary }.count }
            Fixture.denyCodexDeleteAccount = nil
            _ = discovery.discover()
            let countsAvailable = try (0..<2).map { _ in try visibleLogins().filter { $0 == primary }.count }
            print("Primary grant copies visible while denied: \(countsDenied); after permission returned: \(countsAvailable)")
            try expect(countsDenied == [1, 1] && countsAvailable == [1, 1] && Fixture.codexKeychain[parkedKey] == nil,
                       "A temporary path replacement discarded the cleanup ownership")
            return
        }
        if operation != "relogin-without-rotation" {
            try mutate(native, mode: "keyring", change: "rotation", original: primary)
            _ = discovery.discover()
            let retired = UserDefaults.standard.stringArray(forKey: "codexRetiredNativeGrants") ?? []
            try expect(retired.count == 1 && Fixture.codexKeychain[parkedKey] == primary,
                       "The original grant was not durably retired while deletion was denied")
        }
        let newHome = Fixture.root.appendingPathComponent("independent-relogin")
        try Fixture.codexLogin(newHome, account: "independent-current-user", mode: "keyring")
        let relogin = Fixture.codexKeychain.removeValue(forKey: Fixture.codexKey(newHome))!
        Fixture.codexKeychain[nativeKey] = relogin
        if operation != "rotate-then-relogin-denied" && operation != "remove-new-primary-denied" {
            Fixture.denyCodexDeleteAccount = nil
        }
        if operation.hasPrefix("remove-new-primary") {
            let result = Result {
                guard let current = discovery.discover().first(where: { $0.id == AuthSwap$Codex.defaultColumnID }) else {
                    throw Failure(description: "New primary was not discovered")
                }
                try AccountRemoval.remove(current)
            }
            let removed = Fixture.codexKeychain[nativeKey] == nil
            print("New primary removed: \(removed); removal operation succeeded: \((try? result.get()) != nil)")
            try expect((try? result.get()) != nil && removed, "A retired copy of a different login blocked removing the new primary")
            return
        }
        let counts = try (0..<3).map { _ in try visibleLogins().filter { $0 == primary }.count }
        let expectedCount = operation == "relogin-without-rotation" ? 1 : 0
        print("Old login visible across discovery: \(counts); new native login preserved: \(Fixture.codexKeychain[nativeKey] == relogin)")
        try expect(counts == Array(repeating: expectedCount, count: 3) && Fixture.codexKeychain[nativeKey] == relogin,
                   "A spent primary grant reappeared after native sign-in")
    }

    private static func retainedAuditStageRestart() throws {
        let snapshot = try Data(contentsOf: Fixture.root.appendingPathComponent("cycle-restart.plist"))
        let state = try PropertyListSerialization.propertyList(from: snapshot, format: nil) as! [String: Any]
        for (key, value) in state["defaults"] as! [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        Fixture.codexKeychain = state["keychain"] as! [String: Data]
        Fixture.codexHome = state["home"] as? String
        let parked = URL(fileURLWithPath: state["backup"] as! String, isDirectory: true)
        let replacement = state["updated"] as! Data
        let original = state["primary"] as! Data
        let occupied = state["previous"] as? Data
        var expected = [original, replacement]
        if let occupied { expected.append(occupied) }
        for _ in 0..<3 {
            let logins = try visibleLogins()
            try expect(expected.allSatisfy { record in logins.filter { $0 == record }.count == 1 },
                       "Restart lost or duplicated a staged or replacement login")
        }
        try expect(Fixture.codexKeychain[Fixture.codexKey(parked)] == (occupied ?? replacement),
                   "Restart overwrote the login in the original Keychain namespace")
    }

    private static func extraAuditLegacyLogin(mode: String) throws {
        let native = AuthSwap$Codex.baseHome
        try Fixture.codexLogin(native, account: "current", mode: mode)
        let home = AuthSwap$Codex.stashHome.deletingLastPathComponent()
            .appendingPathComponent("orphaned-" + UUID().uuidString, isDirectory: true)
        try Fixture.codexLogin(home, account: "previously-saved", mode: mode)
        let data = try AuthSwap$Codex.authData(home: home)!
        let counts = try (0..<3).map { _ in try visibleLogins().filter { $0 == data }.count }
        try expect(counts == [1, 1, 1], "A login saved by an older switch is still missing from discovery")
    }

    private static func extraAuditRestart(denyDelete: Bool, operation: String) async throws {
        RestorationSignals.followsDeleteDenial = true
        let snapshot = try Data(contentsOf: Fixture.root.appendingPathComponent("cycle-restart.plist"))
        let state = try PropertyListSerialization.propertyList(from: snapshot, format: nil) as! [String: Any]
        for (key, value) in state["defaults"] as! [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        Fixture.codexKeychain = state["keychain"] as! [String: Data]
        Fixture.codexHome = state["home"] as? String
        let native = AuthSwap$Codex.baseHome
        let stash = URL(fileURLWithPath: state["backup"] as! String, isDirectory: true)
        let primary = state["primary"] as! Data
        let stashKey = Fixture.codexKey(stash)
        let name = "audit-standalone-file"
        let independent = try Fixture.codexAccount(name)
        guard case .codexHome(let home) = independent.source else { throw Failure(description: "Missing independent file home") }
        try Fixture.codexLogin(home, account: name, mode: "file")
        try expect(Fixture.codexKeychain[Fixture.codexKey(native)] == primary && Fixture.codexKeychain[stashKey] == primary,
                   "Fixture did not stop after native publication and before backup cleanup")
        if denyDelete { Fixture.denyCodexDeleteAccount = stashKey }
        let discovery = Discovery$Real()
        guard let found = discovery.discover().first(where: { $0.id == independent.id }) else {
            throw Failure(description: "Independent profile was not discovered")
        }
        if denyDelete {
            let routes = try? visibleLogins().filter { $0 == primary }.count
            if let routes { try expect(routes == 1, "An undeletable duplicate appeared as a second profile") }
            try expect(Fixture.codexKeychain[stashKey] == primary, "The denied backup deletion was not retried safely")
        }
        if ["rotate-primary", "relogin-primary", "access-only-primary"].contains(operation) {
            let nativeKey = Fixture.codexKey(native)
            if operation == "access-only-primary" {
                let document = try JSONSerialization.jsonObject(with: primary) as! [String: Any]
                let tokens = document["tokens"] as! [String: Any]
                let response = OAuth$Codex.Tokens(idToken: nil, accessToken: Fixture.accessToken(expiresAt: 10), refreshToken: nil)
                Fixture.codexKeychain[nativeKey] = AuthSwap$Codex.renewedAuth(
                    primary, usedRefreshToken: tokens["refresh_token"] as! String, tokens: response, now: Date())
            } else { try mutate(native, mode: "keyring", change: "rotation", original: primary) }
            if operation == "relogin-primary" {
                Fixture.codexKeychain[nativeKey] = try withAccountSubject(Fixture.codexKeychain[nativeKey]!, subject: "replacement-user")
            } else {
                _ = discovery.discover()
            }
            let latest = Fixture.codexKeychain[nativeKey]
            Fixture.denyCodexDeleteAccount = nil
            _ = discovery.discover()
            let old = Fixture.codexKeychain[stashKey]
            let expected = operation == "relogin-primary" ? primary : nil
            try expect(old == expected && Fixture.codexKeychain[nativeKey] == latest,
                       "Retry lost the original ownership decision after the primary credentials changed")
            let counts = try (0..<3).map { _ in try visibleLogins().filter { $0 == primary }.count }
            let expectedCount = expected == nil ? 0 : 1
            try expect(counts == Array(repeating: expectedCount, count: 3), "Retry exposed the spent duplicate or lost the independent original login")
            let retired = UserDefaults.standard.stringArray(forKey: "codexRetiredNativeGrants") ?? []
            if operation != "relogin-primary" {
                try expect(retired.count == (operation == "rotate-primary" ? 1 : 0),
                           "Cleanup confused access-only renewal with spending the original refresh grant")
            }
            return
        }
        let requests = Fixture.usageCalls
        if operation == "usage" {
            let results = await [Provider$Codex().fetch(found), Provider$Codex().fetch(found), Provider$Codex().fetch(found)]
            let successes = results.filter { outcome in if case .success = outcome { return true }; return false }.count
            print("Independent profile visible: true; successes: \(successes); usage requests: \(Fixture.usageCalls - requests)")
            try expect(successes == 3 && Fixture.usageCalls - requests == 3, "A refusal to delete another profile prevented usage polling")
        } else if operation == "remove" {
            let result = Result { try AccountRemoval.remove(found) }
            try expect((try? result.get()) != nil && !discovery.discover().contains { $0.id == found.id },
                       "A refusal to delete another profile prevented removing an independent profile")
        } else {
            let result = Result { try AuthSwap$Codex.activate(columnID: independent.id, home: home) }
            let success = (try? result.get()) != nil
            let active = AuthSwap$Codex.activeColumnID == independent.id
            print("Independent switch success: \(success); active: \(active)")
            try expect(success && active, "A refusal to delete another profile prevented switching to an independent profile")
            if ["retry", "relogin", "remove-alternate"].contains(operation) {
                try expect(Fixture.codexKeychain[stashKey] == primary, "Switching overwrote the parked owner")
                let oldFile = stash.appendingPathComponent("auth.json")
                let fallback = try Data(contentsOf: oldFile)
                if operation == "relogin" { try Fixture.codexLogin(stash, account: "new-parked-login", mode: "keyring") }
                if operation == "remove-alternate" {
                    try Fixture.codexMode(stash, "file")
                    guard let alternate = discovery.discover().first(where: { account in
                        guard case .codexHome(let home) = account.source else { return false }
                        return home.path == stash.path
                    }) else { throw Failure(description: "The independent alternate backend was not discovered") }
                    try AccountRemoval.remove(alternate)
                    try expect(!manager.fileExists(atPath: oldFile.path) && Fixture.codexKeychain[stashKey] == primary,
                               "Removing the alternate tried to remove the denied duplicate")
                }
                let expected = operation == "relogin" ? Fixture.codexKeychain[stashKey] : nil
                Fixture.denyCodexDeleteAccount = nil
                _ = discovery.discover()
                try expect(Fixture.codexKeychain[stashKey] == expected,
                           "Retry did not delete only the old duplicate across the switch")
                if operation == "remove-alternate" { return }
                if operation != "relogin" {
                    try expect(try Data(contentsOf: oldFile) == fallback, "Retry destroyed the alternate storage login")
                    try Fixture.codexMode(stash, "file")
                }
                let visible = operation == "relogin" ? expected : fallback
                let counts = try (0..<3).map { _ in try visibleLogins().filter { $0 == visible }.count }
                try expect(counts == [1, 1, 1], "The surviving login is missing or listed twice after retry")
            }
        }
    }

    private static func withAccountSubject(_ data: Data, subject: String) throws -> Data {
        var document = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var tokens = document["tokens"] as! [String: Any]
        let claims = try JSONSerialization.data(withJSONObject: ["iss": "https://auth.example.invalid", "sub": subject])
        tokens["id_token"] = "synthetic.\(claims.base64EncodedString()).signature"
        document["tokens"] = tokens
        return try JSONSerialization.data(withJSONObject: document)
    }

    private final class DiscoveryDuringRestart: AccountDiscovery {
        var first: [DiscoveredAccount]?

        init(first: [DiscoveredAccount]) { self.first = first }

        func discover() -> [DiscoveredAccount] {
            if let first {
                self.first = nil
                return first
            }
            return Discovery$Real().discover()
        }
    }

    @MainActor
    private static func auditCombined(conditions: Set<String>) throws {
        let snapshot = try Data(contentsOf: Fixture.root.appendingPathComponent("cycle-restart.plist"))
        let state = try PropertyListSerialization.propertyList(from: snapshot, format: nil) as! [String: Any]
        for (key, value) in state["defaults"] as! [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        Fixture.codexKeychain = state["keychain"] as! [String: Data]
        Fixture.codexHome = state["home"] as? String
        let native = AuthSwap$Codex.baseHome
        let stash = URL(fileURLWithPath: state["backup"] as! String, isDirectory: true)
        let selectedID = state["selectedID"] as! String
        let primary = state["primary"] as! Data
        let previous = state["previous"] as! Data
        let inactive = state["updated"] as! Data
        let nativeKey = Fixture.codexKey(native)
        let stashKey = Fixture.codexKey(stash)
        let discovery = Discovery$Real()
        if conditions.contains("denied") {
            RestorationSignals.unavailableKey = nativeKey
            _ = discovery.discover()
            RestorationSignals.unavailableKey = nil
        }
        if conditions.contains("usage") {
            // Simulate the profile list already present before the temporary denial.
            let name = "unchanged-file-profile"
            _ = try Fixture.codexAccount(name)
            guard let home = ProfileDirectories.codexProfiles().first(where: { $0.lastPathComponent == name }),
                  let login = try AuthStorage$Codex(home: home).loginSelection() else {
                throw Failure(description: "Missing the independent file login")
            }
            let independent = DiscoveredAccount(id: AuthSwap$Codex.profileColumnID(name), provider: .codex,
                                                 profileName: name, source: .codexHome(home), codexLogin: login)
            var column = AccountColumn(id: independent.id, provider: .codex, profileName: independent.profileName)
            column.updatedAt = Date()
            UsageCache().save(column)
            _ = UsageHistory().record(columnID: independent.id,
                                      window: LimitWindow(key: "fixture", title: "Fixture", utilization: 42, resetsAt: nil),
                                      now: Date())
            let history = UserDefaults.standard.data(forKey: "usageHistory")
            let store = UsageStore(providers: [:], discovery: DiscoveryDuringRestart(first: [independent]))
            store.rediscover(force: true)
            try expect(store.columns.contains { $0.id == independent.id } && UsageCache().load(id: independent.id) != nil,
                       "Fixture did not load the independent profile with usage")
            RestorationSignals.unavailableKey = nativeKey
            store.rediscover(force: true)
            let visibleDenied = store.columns.contains { $0.id == independent.id }
            RestorationSignals.unavailableKey = nil
            try Fixture.codexLogin(native, account: "new-native-login", mode: "keyring")
            store.rediscover(force: true)
            let cached = UsageCache().load(id: independent.id) != nil
            print("Independent profile visible during denial: \(visibleDenied); cached usage preserved after recovery: \(cached)")
            try expect(visibleDenied && cached && history != nil && UserDefaults.standard.data(forKey: "usageHistory") == history,
                       "Native Keychain denial retired usage of an unrelated file-backed profile")
            return
        }
        if conditions.contains("ephemeral") || conditions.contains("file-mode") {
            try expect(Fixture.codexKeychain[nativeKey] == previous && Fixture.codexKeychain[stashKey] == primary,
                       "Fixture did not stop before publication")
            try Fixture.codexMode(native, conditions.contains("file-mode") ? "file" : "ephemeral")
            _ = discovery.discover()
            try Fixture.codexMode(native, "keyring")
        }
        if conditions.contains("same-workspace") {
            try mutate(native, mode: "keyring", change: "rotation", original: primary)
            let replacement = try withAccountSubject(Fixture.codexKeychain[nativeKey]!, subject: "another-person")
            Fixture.codexKeychain[nativeKey] = replacement
            let oldCounts = try (0..<3).map { _ in try visibleLogins().filter { $0 == primary }.count }
            try expect(oldCounts == [1, 1, 1] && Fixture.codexKeychain[nativeKey] == replacement,
                       "Recovery confused two users in the same workspace")
            return
        }
        if conditions.contains("relogin") {
            try Fixture.codexLogin(native, account: "replacement-native-login", mode: "keyring")
        }
        if conditions.contains("stash-relogin") {
            try expect(Fixture.codexKeychain[nativeKey] == primary && Fixture.codexKeychain[stashKey] == primary,
                       "Fixture did not stop after publication and before cleanup")
            try Fixture.codexLogin(stash, account: "replacement-backup-login", mode: "file")
            let replacement = try Data(contentsOf: stash.appendingPathComponent("auth.json"))
            RestorationSignals.unavailableKey = stashKey
            _ = discovery.discover()
            RestorationSignals.unavailableKey = nil
            let columns = (0..<3).map { _ in discovery.discover().filter { $0.provider == .codex }.count }
            try expect(Fixture.codexKeychain[nativeKey] == primary && (try Data(contentsOf: stash.appendingPathComponent("auth.json"))) == replacement,
                       "Recovery overwrote the new login")
            print("Discovered Codex profiles after the mode switch and Keychain recovery: \(columns)")
            try expect(columns == [3, 3, 3], "Backup relogin in a new backend permanently blocked Codex discovery")
            try expect(Fixture.codexKeychain[stashKey] == nil && AuthSwap$Codex.activeColumnID == AuthSwap$Codex.defaultColumnID,
                       "Recovery did not retire only the duplicate Keychain login")
            return
        }
        if conditions.contains("duplicate-file") {
            let file = stash.appendingPathComponent("auth.json")
            try primary.write(to: file)
            _ = discovery.discover()
            try expect(Fixture.codexKeychain[stashKey] == nil && !manager.fileExists(atPath: file.path)
                       && AuthSwap$Codex.activeColumnID == AuthSwap$Codex.defaultColumnID,
                       "Recovery left a second backend with the duplicate primary credentials")
            return
        }
        if conditions.contains("rotation") || conditions.contains("access-only") {
            try expect(Fixture.codexKeychain[nativeKey] == primary && Fixture.codexKeychain[stashKey] == primary,
                       "Fixture did not stop after publication and before cleanup")
            let sharedHome: URL?
            if conditions.contains("shared-copy") {
                let copy = try Fixture.codexAccount("copied-primary")
                guard case .codexHome(let home) = copy.source else { throw Failure(description: "Missing managed copy") }
                try primary.write(to: home.appendingPathComponent("auth.json"))
                sharedHome = home
            } else { sharedHome = nil }
            if conditions.contains("access-only") {
                let grant = try JSONSerialization.jsonObject(with: primary) as! [String: Any]
                let tokens = grant["tokens"] as! [String: Any]
                Fixture.codexKeychain[nativeKey] = AuthSwap$Codex.renewedAuth(
                    primary, usedRefreshToken: tokens["refresh_token"] as! String,
                    tokens: OAuth$Codex.Tokens(idToken: nil, accessToken: Fixture.accessToken(expiresAt: 10), refreshToken: nil),
                    now: Date())
            } else { try mutate(native, mode: "keyring", change: "rotation", original: primary) }
            let refreshed = bytes(native)!
            try expect(AuthSwap$Codex.authIdentity(primary) != AuthSwap$Codex.authIdentity(refreshed),
                       "Fixture did not rotate the native credentials")
            if let sharedHome {
                _ = discovery.discover()
                let renewal = try AuthSwap$Codex.beginRenewal(columnID: "codex:copied-primary", home: sharedHome)
                let current = try Data(contentsOf: sharedHome.appendingPathComponent("auth.json"))
                try expect(renewal == nil && AuthStorage$Codex.sameCredentials(current, refreshed),
                           "The managed copy kept a spent grant after restart")
            }
            let staleCounts = try (0..<3).map { _ in try visibleLogins().filter { $0 == primary }.count }
            let expired = try AuthSwap$Codex.authData(home: native) != refreshed
            let retired = UserDefaults.standard.stringArray(forKey: "codexRetiredNativeGrants") ?? []
            try expect((try? Data(contentsOf: stash.appendingPathComponent("auth.json"))) == inactive,
                       "Recovery changed an independent dormant credential")
            print("Old primary login copies discovered: \(staleCounts); native refresh lost: \(expired)")
            let expectedRetiredCount = conditions.contains("access-only") ? 0 : 1
            try expect(staleCounts == [0, 0, 0] && !expired && retired.count == expectedRetiredCount,
                       "Native refresh became a second profile with the retired primary token")
            return
        }
        if conditions.contains("selected-rotation") {
            try expect(Fixture.codexKeychain[nativeKey] == previous && Fixture.codexKeychain[stashKey] == primary,
                       "Fixture did not stop with the prior selected login installed")
            try mutate(native, mode: "keyring", change: "rotation", original: previous)
        }
        let expectedSelected = !conditions.contains("relogin")
        let expectedNative = Fixture.codexKeychain[nativeKey]
        if expectedSelected {
            try expect((conditions.contains("selected-rotation") ? expectedNative != previous : expectedNative == previous)
                       && Fixture.codexKeychain[stashKey] == primary,
                       "Fixture did not leave the prior login and its backup")
        }
        let accounts = discovery.discover().filter { $0.provider == .codex }
        let expectedID = expectedSelected ? selectedID : AuthSwap$Codex.defaultColumnID
        let defaultRecord = try AuthSwap$Codex.authData(columnID: AuthSwap$Codex.defaultColumnID, home: native)
        let correctPrimary = defaultRecord == (expectedSelected ? primary : expectedNative)
        let activeID = accounts.first(where: { $0.isActive })?.id
        print("Expected route: \(expectedID); actual route: \(activeID ?? "none"); primary assignment correct: \(correctPrimary)")
        try expect(activeID == expectedID && correctPrimary && Fixture.codexKeychain[nativeKey] == expectedNative,
                   "Restart reassigned the prior selected login to the primary route")
        if conditions.contains("selected-rotation") {
            let retired = UserDefaults.standard.stringArray(forKey: "codexRetiredNativeGrants") ?? []
            try expect(retired.count == 1, "Recovery did not reserve the spent selected grant")
        }
    }

    @MainActor
    private static func staleKeychainAction(action: String, condition: String) throws {
        let base = AuthSwap$Codex.baseHome
        try Fixture.codexLogin(base, account: "native", mode: "file")
        let oldNative = try AuthSwap$Codex.authData(home: base)
        let profile = ProfileDirectories.codexRoot.appendingPathComponent("action-target", isDirectory: true)
        try Fixture.codexLogin(profile, account: "confirmed-login", mode: "keyring")
        guard let account = Discovery$Real().discover().first(where: { $0.source == .codexHome(profile) }) else {
            throw Failure(description: "Fixture did not discover the initial Keychain login")
        }
        let switcher = AppSwitcher$Codex()
        let key = Fixture.codexKey(profile)
        let opaque = condition.hasPrefix("opaque")
        if opaque { Fixture.codexModified[key] = Date(timeIntervalSince1970: 100) }
        Fixture.denyCodexRead = condition != "available"
        if action == "switch" { switcher.captureSelection(account) }
        let expected = action == "remove" ? AuthSwap$Codex.actionLogin(for: account) : nil
        Fixture.denyCodexRead = false
        let unchanged = condition == "opaque-unchanged"
        if !unchanged {
            try Fixture.codexLogin(profile, account: "replacement-after-confirmation", mode: "keyring")
            if opaque {
                // The same item and timestamp may survive the credential update.
                try Data("changed database".utf8).write(to: Fixture.classicKeychainDatabase(), options: .atomic)
            }
        }
        let replacement = Fixture.codexKeychain[key]!
        if action == "remove" {
            var result: Result<Void, Error>?
            AccountRemoval.remove(account, expectedLogin: expected) { result = $0 }
            guard let result else { throw Failure(description: "Fixture did not reach actual coordinated removal") }
            print("Stale removal success: \((try? result.get()) != nil); replacement preserved: \(Fixture.codexKeychain[key] == replacement)")
            if unchanged {
                try expect((try? result.get()) != nil && Fixture.codexKeychain[key] == nil,
                           "A verified unchanged Keychain login could not be removed")
            } else {
                try expect(Fixture.codexKeychain[key] == replacement, "A temporary denial at confirmation allowed removal to erase a different login")
            }
        } else {
            let result = Result {
                try switcher.beginSwitch(account)
                return try switcher.prepare(account)
            }
            let current = try AuthSwap$Codex.authData(home: base)
            print("Stale switch success: \((try? result.get()) != nil); replacement published: \(current == replacement)")
            try expect(current == (unchanged ? replacement : oldNative),
                       "A temporary denial at confirmation allowed the switch to select a different login")
        }
    }

    private static func visibleLogins() throws -> [Data] {
        try Discovery$Real().discover().compactMap { account in
            guard case .codexHome(let home) = account.source else { return nil }
            return try AuthSwap$Codex.authData(columnID: account.id, home: home)
        }
    }
}
