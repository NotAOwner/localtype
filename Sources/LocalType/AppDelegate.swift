import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private let statusLine = NSMenuItem(title: "Starting…", action: nil, keyEquivalent: "")
    private let toggle = NSMenuItem(title: "Enabled", action: #selector(toggleEnabled), keyEquivalent: "")
    private let pauseItem = NSMenuItem(title: "Pause Temporarily", action: nil, keyEquivalent: "")
    private let pauseSubmenu = NSMenu()
    private let perApp = NSMenuItem(title: "", action: #selector(toggleFrontmostApp), keyEquivalent: "")
    private let perSite = NSMenuItem(title: "", action: #selector(toggleFrontmostSite), keyEquivalent: "")
    private let perScreenContext = NSMenuItem(title: "", action: #selector(toggleFrontmostScreenContext), keyEquivalent: "")
    private let perInstructions = NSMenuItem(title: "", action: #selector(editFrontmostInstructions), keyEquivalent: "")
    private var frontmostDomain: String?
    private var frontmostName: String?
    private let models = NSMenuItem(title: "Models…", action: #selector(openModels), keyEquivalent: "m")
    private let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
    private let setup = NSMenuItem(title: "Setup…", action: #selector(openSetup), keyEquivalent: "")
    private let update = NSMenuItem(title: "", action: #selector(openUpdate), keyEquivalent: "")
    private let today = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var accessibilityReady = false
    private var wasEnabled = Settings.enabled
    private var permissionTimer: Timer?
    private var frontmostID: String?
    private var baseStatus: (text: String, ok: Bool?, fix: (title: String, action: Selector)?)?
    private let preload: (URL, @escaping (Error?) -> Void) -> Void
    private let secureInputOwner: () -> String?
    private let controller: Controller
    private var preparation = 0

    init(preload: @escaping (URL, @escaping (Error?) -> Void) -> Void = CoreAIEngine.shared.preload,
         secureInputOwner: @escaping () -> String? = SecureInput.activeOwner,
         controller: Controller = .shared) {
        self.preload = preload
        self.secureInputOwner = secureInputOwner
        self.controller = controller
        super.init()
    }

    deinit { permissionTimer?.invalidate() }

    func makeMenu() -> NSMenu {
        let m = NSMenu()
        m.delegate = self
        m.addItem(statusLine)
        today.isEnabled = false
        m.addItem(today)
        m.addItem(.separator())
        pauseSubmenu.removeAllItems()
        let p15 = NSMenuItem(title: "For 15 Minutes", action: #selector(pause15Minutes), keyEquivalent: "")
        let p60 = NSMenuItem(title: "For 1 Hour", action: #selector(pause1Hour), keyEquivalent: "")
        for p in [p15, p60] { p.target = self; pauseSubmenu.addItem(p) }
        pauseItem.submenu = pauseSubmenu
        for i in [toggle, pauseItem, perApp, perSite, perScreenContext, perInstructions, models, settings, setup] { i.target = self; m.addItem(i) }
        let symbols: [(NSMenuItem, String)] = [(toggle, "power"), (pauseItem, "pause.circle"), (perApp, "app.dashed"),
                                               (perSite, "globe"), (perScreenContext, "text.viewfinder"), (perInstructions, "text.quote"),
                                               (models, "cpu"), (settings, "gearshape"), (setup, "checkmark.seal"),
                                               (update, "arrow.down.circle")]
        for (i, sym) in symbols { i.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil) }
        update.target = self
        update.isHidden = true
        m.addItem(update)
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return m
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "text.cursor", accessibilityDescription: "LocalType")
        item.menu = makeMenu()
        refresh()

        NotificationCenter.default.addObserver(forName: .settingsChanged, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Controller.shared.resetWritingContext()
            ScreenContext.shared.screenMayHaveChanged()
            Backdrop.invalidate()
            AX.invalidateDomainCache()
            self.refresh()
            AccessoryButton.shared.update()
            if self.wasEnabled != Settings.enabled {
                self.wasEnabled = Settings.enabled
                self.checkModel()
            }
        }
        AccessoryButton.shared.openMenu = { [weak self] point in
            guard let menu = self?.item.menu else { return }
            menu.popUp(positioning: nil, at: point, in: nil)
        }
        AccessoryButton.shared.update()
        ModelsWindow.shared.onChange = { [weak self] in self?.checkModel() }
        NotificationCenter.default.addObserver(forName: .localModelChanged, object: nil, queue: .main) { [weak self] _ in
            self?.checkModel()
        }
        let firstRun = !Settings.onboardingDone || CommandLine.arguments.contains("--setup")
        Sync.update()
        // After sleep the model may have been unloaded: warm it up before the first suggestion.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.checkModel()
        }
        startWhenTrusted(prompt: !firstRun)
        checkModel()
        ScreenContext.shared.prewarm()
        Updates.checkInBackgroundIfDue { [weak self] in self?.refreshUpdateItem() }
        if firstRun { OnboardingWindow.shared.show() }
        // Development: --open-menu <seconds> opens the menu-bar menu after a delay, for screenshots.
        if let i = CommandLine.arguments.firstIndex(of: "--open-menu"), i + 1 < CommandLine.arguments.count,
           let delay = Double(CommandLine.arguments[i + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.item.button?.performClick(nil) }
        }
        if let i = CommandLine.arguments.firstIndex(of: "--settings") {
            let args = CommandLine.arguments
            SettingsWindow.shared.show(page: i + 1 < args.count ? args[i + 1] : "General")
        }
    }

    func applicationWillTerminate(_ n: Notification) { CoreAIEngine.shared.shutdown() }

    func startWhenTrusted(prompt: Bool, start: @escaping (Bool) -> Bool = { AX.trusted(prompt: $0) && Controller.shared.start() }) {
        permissionTimer?.invalidate()
        permissionTimer = nil
        accessibilityReady = start(prompt)
        if accessibilityReady { return }
        setStatus("Needs Accessibility access", ok: false, fix: ("Open Setup…", #selector(openSetup)))
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self, start(false) else { return }
            t.invalidate()
            self.permissionTimer = nil
            self.accessibilityReady = true
            self.checkModel()
        }
    }

    private func refresh() {
        toggle.state = Settings.enabled ? .on : .off
        item?.button?.appearsDisabled = !Settings.enabled || controller.isTemporarilyPaused
        item?.isVisible = Settings.showMenuBarIcon
    }

    // Frontmost app is unchanged while our menu is open (we're an accessory app).
    func menuNeedsUpdate(_ menu: NSMenu) {
        let app = NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == getpid() ? nil : $0 }
        let domain = app.flatMap { AX.focusedElement(ofApp: $0.processIdentifier) }.flatMap(AX.webDomain(of:))
        updateMenu(words: Stats.shared.today.words, bundleID: app?.bundleIdentifier, name: app?.localizedName, domain: domain)
    }

    func updateMenu(words: Int, bundleID: String?, name: String?, domain: String?) {
        toggle.state = Settings.enabled ? .on : .off
        if Settings.enabled, let owner = secureInputOwner() {
            let label = owner.isEmpty ? "Paused · Secure Input active" : "Paused · Secure Input in \(owner)"
            renderStatus(label, ok: false, fix: ("Details…", #selector(openSetupSettings)))
        } else if Settings.enabled && controller.isTemporarilyPaused {
            let until = DateFormatter.localizedString(from: controller.globalPauseUntil, dateStyle: .none, timeStyle: .short)
            renderStatus("Paused until \(until)", ok: nil, fix: ("Resume", #selector(resumePause)))
        } else if let baseStatus {
            renderStatus(baseStatus.text, ok: baseStatus.ok, fix: baseStatus.fix)
        }
        if !Settings.enabled {
            pauseItem.isHidden = true
        } else if controller.isTemporarilyPaused {
            pauseItem.isHidden = false
            pauseItem.title = "Resume Suggestions"
            pauseItem.submenu = nil
            pauseItem.action = #selector(resumePause)
        } else {
            pauseItem.isHidden = false
            pauseItem.title = "Pause Temporarily"
            pauseItem.submenu = pauseSubmenu
            pauseItem.action = nil
        }
        today.isHidden = words == 0
        today.attributedTitle = NSAttributedString(string: "Today: \(words) word\(words == 1 ? "" : "s") typed for you",
            attributes: [.foregroundColor: LT.Palette.inkMuted, .font: NSFont.menuFont(ofSize: 0)])
        frontmostID = bundleID
        frontmostName = name
        if let id = frontmostID, let name {
            perApp.isHidden = false
            if let temp = controller.temporaryOverride(for: id) {
                perApp.title = temp ? "Disable in \(name) (enabled temporarily)" : "Enable in \(name) (paused for 5 min)"
            } else {
                perApp.title = Settings.allowed(bundleID: id) ? "Disable in \(name)" : "Enable in \(name)"
            }
        } else {
            perApp.isHidden = true
        }
        // Website of the page being typed in, if the frontmost app shows one.
        let blocked = Settings.isSensitive(bundleID) && !Settings.allowed(bundleID: bundleID)
        frontmostDomain = blocked ? nil : domain.map(Settings.canonicalHost)
        if let domain = frontmostDomain {
            let site = Settings.domainRule(for: domain)?.domain ?? domain
            perSite.isHidden = false
            perSite.title = Settings.allowed(bundleID: frontmostID, domain: domain) ? "Disable on \(site)" : "Enable on \(site)"
            if Settings.useScreen {
                let screenSite = Settings.domainScreenRule(for: domain)?.domain ?? site
                let allowed = Settings.screenRuleAllows(bundleID: frontmostID, domain: domain)
                perScreenContext.isHidden = false
                perScreenContext.title = allowed ? "Disable Screen Context on \(screenSite)" : "Enable Screen Context on \(screenSite)"
            } else {
                perScreenContext.isHidden = true
            }
            let hasInstr = Settings.domainInstructions[site]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            perInstructions.isHidden = false
            perInstructions.title = hasInstr ? "Edit Instructions for \(site)…" : "Instructions for \(site)…"
        } else {
            perSite.isHidden = true
            if let id = frontmostID, let name, !blocked {
                if Settings.useScreen {
                    let allowed = Settings.screenRuleAllows(bundleID: id, domain: nil)
                    perScreenContext.isHidden = false
                    perScreenContext.title = allowed ? "Disable Screen Context in \(name)" : "Enable Screen Context in \(name)"
                } else {
                    perScreenContext.isHidden = true
                }
                let hasInstr = Settings.appInstructions[id]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                perInstructions.isHidden = false
                perInstructions.title = hasInstr ? "Edit Instructions for \(name)…" : "Instructions for \(name)…"
            } else {
                perScreenContext.isHidden = true
                perInstructions.isHidden = true
            }
        }
    }

    @objc private func pause15Minutes() {
        controller.pauseGlobally(for: 15 * 60)
        StatusHUD.shared.show("LocalType Paused (15 min)", symbol: "pause.circle", accent: false)
    }

    @objc private func pause1Hour() {
        controller.pauseGlobally(for: 60 * 60)
        StatusHUD.shared.show("LocalType Paused (1 hr)", symbol: "pause.circle", accent: false)
    }

    @objc private func resumePause() {
        controller.resumeGlobalPause()
        StatusHUD.shared.show("LocalType Resumed", symbol: "text.cursor", accent: true)
    }

    @objc private func openSetupSettings() { SettingsWindow.shared.show(page: "Setup") }

    @objc private func editFrontmostInstructions() {
        if let domain = frontmostDomain {
            let site = Settings.domainRule(for: domain)?.domain ?? domain
            let current = Settings.domainInstructions[site] ?? ""
            SettingsWindow.editCustomInstructions(for: site, current: current) { text in
                var dict = Settings.domainInstructions
                dict[site] = text.isEmpty ? nil : text
                Settings.domainInstructions = dict
            }
        } else if let id = frontmostID, let name = frontmostName {
            let current = Settings.appInstructions[id] ?? ""
            SettingsWindow.editCustomInstructions(for: name, current: current) { text in
                var dict = Settings.appInstructions
                dict[id] = text.isEmpty ? nil : text
                Settings.appInstructions = dict
            }
        }
    }

    @objc private func toggleFrontmostScreenContext() {
        if let domain = frontmostDomain {
            let site = Settings.domainScreenRule(for: domain)?.domain ?? Settings.domainRule(for: domain)?.domain ?? domain
            let next = !Settings.screenRuleAllows(bundleID: frontmostID, domain: domain)
            var rules = Settings.domainScreenRules
            rules[site] = next
            Settings.domainScreenRules = rules
            ScreenContext.shared.screenMayHaveChanged()
            StatusHUD.shared.show(next ? "Screen Context On for \(site)" : "Screen Context Off for \(site)",
                                  symbol: "text.viewfinder", accent: next)
        } else if let id = frontmostID, let name = frontmostName {
            let next = !Settings.screenRuleAllows(bundleID: id, domain: nil)
            var rules = Settings.appScreenRules
            rules[id] = next
            Settings.appScreenRules = rules
            ScreenContext.shared.screenMayHaveChanged()
            StatusHUD.shared.show(next ? "Screen Context On in \(name)" : "Screen Context Off in \(name)",
                                  symbol: "text.viewfinder", accent: next)
        }
    }

    @objc private func toggleFrontmostSite() {
        guard let domain = frontmostDomain else { return }
        let site = Settings.domainRule(for: domain)?.domain ?? domain
        var rules = Settings.domainRules
        rules[site] = !Settings.allowed(bundleID: frontmostID, domain: domain)
        Settings.domainRules = rules
    }

    @objc private func toggleEnabled() {
        if controller.isTemporarilyPaused {
            controller.resumeGlobalPause()
            return
        }
        Settings.enabled.toggle()
    }

    @objc private func toggleFrontmostApp() {
        guard let id = frontmostID else { return }
        let next = !controller.isAllowed(id)
        controller.clearOverride(for: id)
        var rules = Settings.appRules
        rules[id] = next
        Settings.appRules = rules
    }

    /// localtype://settings/<page>, localtype://setup, localtype://models, localtype://history,
    /// localtype://toggle, localtype://pause[/minutes], localtype://resume
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "localtype" {
            let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            switch url.host?.lowercased() {
            case "setup": OnboardingWindow.shared.show()
            case "models": ModelsWindow.shared.show()
            case "history": HistoryWindow.shared.show()
            case "toggle":
                if controller.isTemporarilyPaused { controller.resumeGlobalPause() }
                else { Settings.enabled.toggle() }
            case "pause":
                let minutes = min(max(Int(path) ?? 15, 1), 24 * 60)
                controller.pauseGlobally(for: TimeInterval(minutes * 60))
            case "resume":
                controller.resumeGlobalPause()
            default: SettingsWindow.shared.show(page: path.isEmpty ? "General" : path.removingPercentEncoding ?? path)
            }
        }
    }

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindow.shared.show(page: SettingsWindow.lastPage)
        return true
    }

    @objc private func openModels() { ModelsWindow.shared.show() }

    func checkModel() {
        // A retry or replacement can use the same path. Only the most recent request owns the menu status.
        preparation += 1
        let request = preparation
        if !Settings.enabled {
            CoreAIEngine.shared.unload()
            if accessibilityReady { setStatus("Paused · Model unloaded", ok: nil) }
            return
        }
        let store = ModelStore.shared
        if ModelStore.installedURL(for: store.activeName) == nil, let model = store.list().first {
            store.activeName = model.name
            return
        }
        guard let url = ModelStore.inferenceURL else {
            if accessibilityReady {
                setStatus("Choose a Core AI model", ok: false, fix: ("Models…", #selector(openModels)))
            }
            return
        }
        if accessibilityReady {
            setStatus("Preparing \(url.deletingPathExtension().lastPathComponent) on the Neural Engine…", ok: nil)
        }
        preload(url) { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.preparation == request, self.accessibilityReady,
                      Settings.enabled, ModelStore.inferenceURL == url else { return }
                if let error {
                    NSLog("LocalType Core AI load failed: %@", error.localizedDescription)
                    self.setStatus("Neural Engine model failed to load", ok: false, fix: ("Try Again", #selector(self.reconnect)))
                } else {
                    self.setStatus("Ready · Apple Neural Engine", ok: true)
                }
            }
        }
    }

    @objc private func openSettings() { SettingsWindow.shared.show(page: SettingsWindow.lastPage) }
    @objc private func openSetup() { OnboardingWindow.shared.show() }

    /// Status line at the top of the menu: a colored dot (green ready, orange needs attention, gray working) and text.
    /// When something needs fixing, `fix` is what clicking the line does, named after the text in the accent color.
    private func setStatus(_ text: String, ok: Bool?, fix: (title: String, action: Selector)? = nil) {
        baseStatus = (text, ok, fix)
        renderStatus(text, ok: ok, fix: fix)
    }

    private func renderStatus(_ text: String, ok: Bool?, fix: (title: String, action: Selector)? = nil) {
        let color: NSColor = ok == true ? LT.Palette.success : ok == false ? LT.Palette.warning : LT.Palette.inkMuted
        let s = NSMutableAttributedString(string: "● ", attributes: [.foregroundColor: color, .font: NSFont.menuFont(ofSize: 11)])
        s.append(NSAttributedString(string: text, attributes: [.foregroundColor: LT.Palette.inkMuted,
                                                               .font: NSFont.menuFont(ofSize: 0)]))
        if let fix {
            s.append(NSAttributedString(string: " — \(fix.title)", attributes: [.foregroundColor: LT.Palette.accentText,
                                                                                .font: NSFont.menuFont(ofSize: 0)]))
        }
        statusLine.attributedTitle = s
        statusLine.target = fix == nil ? nil : self
        statusLine.action = fix?.action
    }

    /// Retries model preparation on the Neural Engine.
    @objc private func reconnect() { checkModel() }

    private func refreshUpdateItem() {
        update.isHidden = Updates.available == nil
        if let r = Updates.available { update.title = "LocalType \(r.version) Available…" }
    }

    @objc private func openUpdate() { if let r = Updates.available { UpdateWindow.shared.show(r) } }
}
