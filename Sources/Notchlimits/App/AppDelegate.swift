import AppKit
import Carbon.HIToolbox

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var store: UsageStore!
    private var panel: PanelController!
    private var claudeProvider: Provider$Claude?
    private var terminationPending = false
    private var accountConfirmationPending = false
    private var hotKeys: HotKeyManager!
    private lazy var updater = UpdaterController { [weak self] in
        self?.panel.setModalSuppression($0)
    }

    private enum Setting: Int {
        case telemetry, keepAwake, keepDisplayOn, loginItem, switchCLI, claudePolling, codexPolling, cliTelemetry
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        if DebugRender.runIfRequested() { return }
        if DebugProbe.runIfRequested() { return }

        let useMock = ProcessInfo.processInfo.environment["NOTCHLIMITS_MOCK"] == "1"
        let discovery: AccountDiscovery = useMock ? Discovery$Mock() : Discovery$Real()
        let claude = Provider$Claude()
        claudeProvider = useMock ? nil : claude
        let providers: [Provider: UsageProvider] = useMock
            ? [.claude: Provider$Mock(), .codex: Provider$Mock()]
            : [.claude: claude, .codex: Provider$Codex(),
               .kimi: KimiProvider(), .grok: GrokProvider()]

        store = UsageStore(providers: providers, discovery: discovery)
        panel = PanelController(store: store, keepAwake: .shared, power: .shared)

        store.onColumnsChanged = { [weak self] in self?.panel.recomputeExpandedSize() }
        panel.onWillOpen = { [weak self] in self?.store.refreshStale() }
        panel.state.onRelogin = { [weak self] id in
            guard let self, let account = self.store.account(for: id) else { return }
            AccountSetup.relogin(account) { [weak self] in
                self?.store.rediscover(force: true)
                self?.store.refreshAll(force: true)
            }
        }
        panel.onContextMenu = { [weak self] event, view in
            self?.showContextMenu(event: event, view: view)
        }
        // Диалоги добавления аккаунта тоже должны быть над панелью.
        AccountSetup.suppressPanel = { [weak self] suppressed in
            self?.panel.setModalSuppression(suppressed)
        }

        panel.install()
        store.start()
        ThresholdNotifier.requestAuthorization()

        if let path = ProcessInfo.processInfo.environment["NOTCHLIMITS_SNAPSHOT"] {
            panel.holdOpen(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                if let data = self?.panel.snapshotPNG() {
                    try? data.write(to: URL(fileURLWithPath: path))
                    print("snapshot -> \(path)")
                }
                exit(0)
            }
        }

        // Открытие панели с клавиатуры. Carbon-хоткей не требует Accessibility.
        hotKeys = HotKeyManager { [weak self] in self?.panel.toggle() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationPending else { return .terminateLater }
        terminationPending = true
        Task {
            async let claudeReady = claudeProvider?.prepareForTermination() ?? true
            async let codexReady = Renewal$Codex.shared.prepareForTermination()
            let results = await (claudeReady, codexReady)
            let ready = results.0 && results.1
            if !ready {
                await claudeProvider?.cancelTermination()
                await Renewal$Codex.shared.cancelTermination()
                let alert = NSAlert()
                alert.messageText = L.t("error.pendingCredentials")
                alert.informativeText = L.t("error.keychainWrite")
                alert.addButton(withTitle: L.t("common.ok"))
                runModalAbovePanel(alert)
            }
            terminationPending = false
            sender.reply(toApplicationShouldTerminate: ready)
        }
        return .terminateLater
    }

    // MARK: - Контекстное меню

    private func showContextMenu(event: NSEvent, view: NSView) {
        // Пока меню на экране, панель не должна схлопываться под ним.
        panel.holdOpen(true)
        defer { panel.holdOpen(false) }

        let menu = NSMenu()
        menu.autoenablesItems = false

        menu.addItem(item(L.t("menu.about"), #selector(showAbout)))
        menu.addItem(.separator())
        menu.addItem(item(L.t("menu.refresh"), #selector(refresh)))
        menu.addItem(settingsSubmenu())
        menu.addItem(item(L.t("menu.checkUpdates"), #selector(checkForUpdates)))
        menu.addItem(.separator())

        let hideItem = NSMenuItem(title: L.t("menu.hideColumn"), action: nil, keyEquivalent: "")
        let hideSubmenu = NSMenu()
        let visible = store.visibleColumns
        if visible.isEmpty {
            let empty = NSMenuItem(title: L.t("menu.noColumns"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            hideSubmenu.addItem(empty)
        } else {
            for column in visible {
                let entry = item(column.header, #selector(hideColumn(_:)))
                entry.representedObject = column.id
                hideSubmenu.addItem(entry)
            }
        }
        hideItem.submenu = hideSubmenu
        hideItem.isEnabled = !visible.isEmpty

        let renameItem = NSMenuItem(title: L.t("menu.renameColumn"), action: nil, keyEquivalent: "")
        let renameSubmenu = NSMenu()
        if visible.isEmpty {
            let empty = NSMenuItem(title: L.t("menu.noColumns"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            renameSubmenu.addItem(empty)
        } else {
            for column in visible {
                let entry = item(column.header, #selector(renameColumn(_:)))
                entry.representedObject = column.id
                renameSubmenu.addItem(entry)
            }
        }
        renameItem.submenu = renameSubmenu
        renameItem.isEnabled = !visible.isEmpty

        let showAll = item(L.t("menu.showHidden"), #selector(showAllColumns))
        showAll.isEnabled = store.hasHiddenColumns

        // Удаление доступно и для скрытых колонок, поэтому список — по всем.
        // Плюс незавершённые профили (папка есть, входа нет) — их колонки нет,
        // но удалить надо уметь.
        let removeItem = NSMenuItem(title: L.t("menu.removeColumn"), action: nil, keyEquivalent: "")
        let removeSubmenu = NSMenu()
        removeSubmenu.autoenablesItems = false
        let allColumns = store.columns
        let orphans = orphanProfiles()
        if allColumns.isEmpty && orphans.isEmpty {
            let empty = NSMenuItem(title: L.t("menu.noColumns"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            removeSubmenu.addItem(empty)
        } else {
            for column in allColumns {
                let entry = item(column.header, #selector(removeColumn(_:)))
                entry.representedObject = column.id
                entry.isEnabled = store.account(for: column.id) != nil
                removeSubmenu.addItem(entry)
            }
            if !orphans.isEmpty {
                if !allColumns.isEmpty { removeSubmenu.addItem(.separator()) }
                for orphan in orphans {
                    let entry = item(L.t("remove.incomplete", orphan.label), #selector(removeOrphanProfile(_:)))
                    entry.representedObject = orphan.url.path
                    removeSubmenu.addItem(entry)
                }
            }
        }
        removeItem.submenu = removeSubmenu
        removeItem.isEnabled = !allColumns.isEmpty || !orphans.isEmpty

        // Аккаунты по провайдерам: список — это колонки, плюс «Добавить…» внизу
        // того же подменю. Переключение закрывает и открывает приложение.
        menu.addItem(appAccountSubmenu(provider: .claude,
                                       title: L.t("appswitch.title"),
                                       addTitle: L.t("menu.addClaude"),
                                       addSelector: #selector(addClaude)))
        menu.addItem(appAccountSubmenu(provider: .codex,
                                       title: L.t("appswitch.title.codex"),
                                       addTitle: L.t("menu.addCodex"),
                                       addSelector: #selector(addCodex)))
        menu.addItem(removeItem)
        menu.addItem(.separator())
        menu.addItem(hideItem)
        menu.addItem(renameItem)
        menu.addItem(showAll)
        menu.addItem(.separator())
        menu.addItem(item(L.t("menu.quit"), #selector(quit)))

        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    private func settingsSubmenu() -> NSMenuItem {
        let root = NSMenuItem(title: L.t("menu.settings"), action: nil, keyEquivalent: "")
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(settingItem(L.t("menu.telemetry"), .telemetry,
                          state: PowerMonitor.shared.isEnabled ? .on : .off))
        addKeepAwakeItems(to: menu)
        menu.addItem(settingItem(L.t("menu.loginItem"), .loginItem,
                          state: LoginItem.isEnabled ? .on : .off))
        let switchCLI = settingItem(L.t("menu.switchCLI"), .switchCLI,
                                    state: CLISelection$Claude.isEnabled ? .on : .off)
        switchCLI.toolTip = L.t("menu.switchCLI.help")
        switchCLI.view?.toolTip = switchCLI.toolTip
        menu.addItem(switchCLI)
        menu.addItem(settingItem(L.t("menu.claudePolling"), .claudePolling,
                                 state: Provider$Claude.isPollingEnabled ? .on : .off))
        menu.addItem(settingItem(L.t("menu.codexPolling"), .codexPolling,
                                 state: Provider$Codex.isPollingEnabled ? .on : .off))
        menu.addItem(settingItem(L.t("menu.cliTelemetry"), .cliTelemetry,
                                 state: UsageProcess.allowsOptionalTelemetry ? .on : .off))
        menu.addItem(.separator())

        let hotKeyItem = NSMenuItem(title: L.t("menu.hotKey", hotKeys.displayName),
                                    action: nil, keyEquivalent: "")
        let hotKeySubmenu = NSMenu()
        hotKeySubmenu.addItem(item(L.t("menu.hotKey.change"), #selector(changeHotKey)))
        let standard = item(L.t("menu.hotKey.standard"), #selector(resetHotKey),
                            state: hotKeys.isStandard ? .on : .off)
        hotKeySubmenu.addItem(standard)
        hotKeySubmenu.addItem(.separator())
        hotKeySubmenu.addItem(item(L.t("menu.hotKey.disable"), #selector(disableHotKey),
                                   state: hotKeys.config == nil ? .on : .off))
        hotKeyItem.submenu = hotKeySubmenu
        menu.addItem(hotKeyItem)
        root.submenu = menu
        return root
    }

    private func addKeepAwakeItems(to menu: NSMenu) {
        menu.addItem(settingItem(L.t("keepAwake.sleep"), .keepAwake,
                          state: KeepAwake.shared.isActive ? .on : .off))
        menu.addItem(settingItem(L.t("keepAwake.display"), .keepDisplayOn,
                          state: KeepAwake.shared.keepDisplayOn ? .on : .off))
    }

    private func settingItem(_ title: String, _ setting: Setting,
                             state: NSControl.StateValue) -> NSMenuItem {
        let entry = item(title, #selector(toggleSetting(_:)), state: state)
        entry.tag = setting.rawValue
        entry.view = MenuToggleView(item: entry)
        return entry
    }

    private func item(_ title: String,
                      _ action: Selector,
                      state: NSControl.StateValue = .off) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
        menuItem.target = self
        menuItem.state = state
        menuItem.isEnabled = true
        return menuItem
    }

    /// Подменю аккаунтов приложения: колонки провайдера и «Добавить аккаунт…»
    /// внизу. Выбор закрывает приложение и открывает его под этим аккаунтом.
    /// Галочка — на активной колонке (она же подсвечена в панели).
    private func appAccountSubmenu(provider: Provider,
                                   title: String,
                                   addTitle: String,
                                   addSelector: Selector) -> NSMenuItem {
        let root = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let columns = store.columns.filter { $0.provider == provider }
        for column in columns {
            let entry = item(column.displayName, #selector(switchAppAccount(_:)),
                             state: column.isActive ? .on : .off)
            entry.representedObject = column.id
            entry.isEnabled = store.account(for: column.id) != nil
            submenu.addItem(entry)
        }
        if !columns.isEmpty { submenu.addItem(.separator()) }
        submenu.addItem(item(addTitle, addSelector))
        root.submenu = submenu
        return root
    }

    // MARK: - Действия

    @objc private func toggleSetting(_ sender: NSMenuItem) {
        let enabled: Bool
        switch Setting(rawValue: sender.tag) {
        case .telemetry:
            toggleTelemetry()
            enabled = PowerMonitor.shared.isEnabled
        case .keepAwake:
            toggleKeepAwake()
            enabled = KeepAwake.shared.isActive
        case .keepDisplayOn:
            toggleKeepDisplayOn()
            enabled = KeepAwake.shared.keepDisplayOn
        case .loginItem:
            toggleLoginItem()
            enabled = LoginItem.isEnabled
        case .switchCLI:
            CLISelection$Claude.isEnabled.toggle()
            enabled = CLISelection$Claude.isEnabled
        case .claudePolling:
            enabled = !Provider$Claude.isPollingEnabled
            store.setPollingEnabled(enabled, for: .claude)
        case .codexPolling:
            enabled = !Provider$Codex.isPollingEnabled
            store.setPollingEnabled(enabled, for: .codex)
        case .cliTelemetry:
            UsageProcess.allowsOptionalTelemetry.toggle()
            enabled = UsageProcess.allowsOptionalTelemetry
        case nil:
            return
        }
        sender.state = enabled ? .on : .off
        (sender.view as? MenuToggleView)?.state = sender.state
    }

    @objc private func refresh() {
        store.rediscover(force: true)
        store.refreshAll(force: true)
    }

    @objc private func addClaude() {
        AccountSetup.addClaude { [weak self] in self?.store.rediscover(force: true) }
    }

    @objc private func addCodex() {
        AccountSetup.addCodex { [weak self] in self?.store.rediscover(force: true) }
    }

    @objc private func hideColumn(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        store.setHidden(id, hidden: true)
    }

    @objc private func renameColumn(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let column = store.columns.first(where: { $0.id == id }) else { return }

        let alert = NSAlert()
        alert.messageText = L.t("rename.title")
        alert.informativeText = L.t("rename.hint", column.profileName)
        alert.addButton(withTitle: L.t("common.save"))
        alert.addButton(withTitle: L.t("common.cancel"))

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = column.customName ?? ""
        field.placeholderString = column.profileName
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard runModalAbovePanel(alert) == .alertFirstButtonReturn else { return }
        store.setCustomName(field.stringValue, for: id)
    }

    @objc private func showAllColumns() {
        store.showAllColumns()
    }

    /// Незавершённые профили: папки ~/.codex-profiles / ~/.claude-profiles,
    /// для которых нет колонки (вход не выполнен, поэтому не обнаружены).
    private func orphanProfiles() -> [(label: String, url: URL)] {
        let codexIds = Set(store.columns.filter { $0.provider == .codex }.map(\.id))
        let claudeDirs = Set(store.discoveredAccounts.compactMap { account -> String? in
            if case .claudeKeychain(_, let dir) = account.source { return dir?.path }
            return nil
        })
        var result: [(label: String, url: URL)] = []
        for dir in ProfileDirectories.codexProfiles()
            where !ProfileDirectories.containsNativeHome(dir)
                && !AuthSwap$Codex.containsPrimaryBackup(dir)
                && !codexIds.contains(AuthSwap$Codex.profileColumnID(dir.lastPathComponent)) {
            result.append(("CODEX · \(dir.lastPathComponent)", dir))
        }
        for dir in ProfileDirectories.claudeProfiles()
            where !ProfileDirectories.containsNativeHome(dir) && !claudeDirs.contains(dir.path) {
            result.append(("CLAUDE · \(dir.lastPathComponent)", dir))
        }
        return result
    }

    @objc private func removeOrphanProfile(_ sender: NSMenuItem) {
        guard !accountConfirmationPending, let path = sender.representedObject as? String else { return }
        accountConfirmationPending = true
        defer { accountConfirmationPending = false }
        let url = URL(fileURLWithPath: path)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L.t("remove.title", url.lastPathComponent)
        alert.informativeText = L.t("remove.body")
        let deleteButton = alert.addButton(withTitle: L.t("remove.delete"))
        let cancelButton = alert.addButton(withTitle: L.t("common.cancel"))
        deleteButton.hasDestructiveAction = true
        deleteButton.keyEquivalent = ""
        cancelButton.keyEquivalent = "\r"
        guard runModalAbovePanel(alert) == .alertFirstButtonReturn else { return }

        if url.path.hasPrefix(ProfileDirectories.codexRoot.path + "/") {
            AccountRemoval.remove(DiscoveredAccount(
                id: AuthSwap$Codex.profileColumnID(url.lastPathComponent), provider: .codex,
                profileName: url.lastPathComponent, source: .codexHome(url)), requireIncomplete: true) { result in
                switch result {
                case .success: self.store.rediscover(force: true)
                case .failure(let error): self.errorAlert(L.t("remove.failed.title"), error)
                }
            }
        } else {
            AccountRemoval.removeIncompleteClaudeProfile(at: url) { result in
                if case .failure(let error) = result { self.errorAlert(L.t("remove.failed.title"), error) }
                self.store.rediscover(force: true)
            }
        }
    }

    @objc private func removeColumn(_ sender: NSMenuItem) {
        guard !accountConfirmationPending, let id = sender.representedObject as? String,
              let account = store.account(for: id),
              let column = store.columns.first(where: { $0.id == id }) else { return }
        accountConfirmationPending = true
        let store: UsageStore = self.store
        store.prepareRemoval(for: account) { [weak self] in
            DesktopApp.performAccountOperation({
                let selectedLogin = AuthSwap$Codex.actionLogin(for: account)
                if case .unavailable? = selectedLogin { throw AccountRemoval.Failure.busy }
                return (selectedLogin, AccountRemoval.claudeActionLogin(for: account), try AccountRemoval.cliActionLogin(for: account))
            }) { [weak self] result in
                defer {
                    store.finishRemovalPreparation(for: account)
                    self?.accountConfirmationPending = false
                }
                guard let self else { return }
                let selected: (codex: AuthSwap$Codex.ActionLogin?, claude: AccountRemoval.ClaudeActionLogin?, cli: AccountRemoval.CLIActionLogin?)
                do { selected = try result.get() } catch {
                    self.errorAlert(L.t("remove.failed.title"), error)
                    return
                }
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = L.t("remove.title", column.header)
                alert.informativeText = L.t("remove.body")
                let deleteButton = alert.addButton(withTitle: L.t("remove.delete"))
                let cancelButton = alert.addButton(withTitle: L.t("common.cancel"))
                deleteButton.hasDestructiveAction = true
                // Отмена — действие по умолчанию (Enter), чтобы не удалить случайно.
                deleteButton.keyEquivalent = ""
                cancelButton.keyEquivalent = "\r"
                guard self.runModalAbovePanel(alert) == .alertFirstButtonReturn else { return }

                store.removeAccount(account, expectedLogin: selected.codex, expectedClaudeLogin: selected.claude,
                                    expectedCLILogin: selected.cli) { result in
                    if case .failure(let error) = result { self.errorAlert(L.t("remove.failed.title"), error) }
                }
            }
        }
    }

    @objc private func changeHotKey() {
        guard let config = HotKeyRecorder.record(current: hotKeys.config) else { return }
        guard hotKeys.apply(config) else {
            let alert = NSAlert()
            alert.messageText = L.t("hotkey.taken.title", config.display)
            alert.informativeText = L.t("hotkey.taken.body")
            alert.addButton(withTitle: L.t("common.ok"))
            runModalAbovePanel(alert)
            return
        }
    }

    @objc private func resetHotKey() {
        hotKeys.apply(.standard)
    }

    @objc private func disableHotKey() {
        hotKeys.apply(nil)
    }

    @objc private func toggleKeepAwake() {
        KeepAwake.shared.toggle()
    }

    @objc private func toggleKeepDisplayOn() {
        KeepAwake.shared.toggleDisplay()
    }

    @objc private func toggleTelemetry() {
        panel.state.chipHint = nil
        PowerMonitor.shared.setEnabled(!PowerMonitor.shared.isEnabled)
    }

    @objc private func toggleLoginItem() {
        LoginItem.toggle()
    }

    @objc private func checkForUpdates() {
        updater.checkForUpdates()
    }

    // MARK: - Аккаунт десктоп-приложения (Claude / Codex)

    @objc private func switchAppAccount(_ sender: NSMenuItem) {
        guard !accountConfirmationPending, let id = sender.representedObject as? String,
              let account = store.account(for: id),
              let column = store.columns.first(where: { $0.id == id }),
              let switcher = appAccountSwitcher(for: account.provider) else { return }
        accountConfirmationPending = true
        DesktopApp.performAccountOperation({ switcher.captureSelection(account) }) { [weak self] _ in
            guard let self else { return }
            defer { self.accountConfirmationPending = false }
            let confirm = NSAlert()
            confirm.messageText = L.t("appswitch.confirm.title")
            confirm.informativeText = L.t("appswitch.confirm.body", switcher.appName, column.displayName)
            confirm.alertStyle = .warning
            let doButton = confirm.addButton(withTitle: L.t("appswitch.confirm.do"))
            let cancel = confirm.addButton(withTitle: L.t("common.cancel"))
            doButton.keyEquivalent = ""
            cancel.keyEquivalent = "\r"
            guard self.runModalAbovePanel(confirm) == .alertFirstButtonReturn else { return }
            // Подсветку двигаем, только когда приложение реально открылось под
            // новым аккаунтом, а не в момент клика.
            switcher.switchTo(account) { [weak self] result in
                guard let self else { return }
                if case .failure(let error) = result {
                    self.errorAlert(L.t("appswitch.error.title"), error)
                }
                self.store.rediscover(force: true)
            }
        }
    }

    private func errorAlert(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: L.t("common.ok"))
        runModalAbovePanel(alert)
    }

    /// Модальный диалог поверх панели. Панель у чёлки на уровне `.popUpMenu`, и
    /// окно алерта вылезает ПОД ней (NSAlert не даёт поднять своё окно выше),
    /// поэтому на время диалога опускаем саму панель.
    @discardableResult
    private func runModalAbovePanel(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        panel.setModalSuppression(true)
        defer { panel.setModalSuppression(false) }
        return alert.runModal()
    }

    @objc private func showAbout() {
        // Нативная панель About: сама берёт иконку, имя и версию из бандла.
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            NSApplication.AboutPanelOptionKey.applicationName: "Notchlimits"
        ])
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
