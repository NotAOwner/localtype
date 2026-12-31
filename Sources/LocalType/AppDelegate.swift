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
    private let perRecording = NSMenuItem(title: "", action: #selector(toggleFrontmostRecording), keyEquivalent: "")
    private let perLengthItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let perLengthSubmenu = NSMenu()
    private let perInstructions = NSMenuItem(title: "", action: #selector(editFrontmostInstructions), keyEquivalent: "")
    private let fieldNotice = NSMenuItem(title: "", action: #selector(resolveFieldNotice), keyEquivalent: "")
    private var lastFieldDiagnostic: AX.FieldDiagnostic?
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
        fieldNotice.target = self
        fieldNotice.isHidden = true
        m.addItem(fieldNotice)
        today.isEnabled = false
        m.addItem(today)
        m.addItem(.separator())
        pauseSubmenu.removeAllItems()
        let p15 = NSMenuItem(title: "For 15 Minutes", action: #selector(pause15Minutes), keyEquivalent: "")
        let p60 = NSMenuItem(title: "For 1 Hour", action: #selector(pause1Hour), keyEquivalent: "")
        for p in [p15, p60] { p.target = self; pauseSubmenu.addItem(p) }
        pauseItem.submenu = pauseSubmenu
        perLengthItem.submenu = perLengthSubmenu
        for i in [toggle, pauseItem, perApp, perSite, perLengthItem, perScreenContext, perRecording, perInstructions, models, settings, setup] { i.target = self; m.addItem(i) }
        let symbols: [(NSMenuItem, String)] = [(toggle, "power"), (pauseItem, "pause.circle"), (perApp, "app.dashed"),
                                               (perSite, "globe"), (perLengthItem, "text.alignleft"),
                                               (perScreenContext, "text.viewfinder"), (perRecording, "record.circle"),
                                               (perInstructions, "text.quote"),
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
            CoreAIEngine.shared.clearContextCache()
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

    func applicationWillTerminate(_ n: Notification) {
        Stats.shared.flush()
        CoreAIEngine.shared.shutdown()
    }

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

    /// Fails closed to `.unknown` when an external app is active but its focused element cannot be read.
    static func resolveMenuWebContext(hasExternalApp: Bool, focused: AXUIElement?,
                                      lookup: (AXUIElement) -> AX.WebContext = AX.webInfo(of:)) -> AX.WebContext {
        guard hasExternalApp else { return .native }
        guard let focused else { return .unknown }
        return lookup(focused)
    }

    // The website lookup also reads the focused field. Apply the same restrictions before either read.
    func menuFocusedElement(pid: pid_t?, lookup: (pid_t) -> AXUIElement? = AX.focusedElement(ofApp:)) -> AXUIElement? {
        guard let pid, Settings.enabled, !controller.isTemporarilyPaused, secureInputOwner() == nil else { return nil }
        return lookup(pid)
    }

    // Frontmost app is unchanged while our menu is open (we're an accessory app).
    func menuNeedsUpdate(_ menu: NSMenu) {
        let app = NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == getpid() ? nil : $0 }
        let focused = menuFocusedElement(pid: app?.processIdentifier)
        let web = Self.resolveMenuWebContext(hasExternalApp: app != nil, focused: focused)
        let diagnostic: AX.FieldDiagnostic?
        if let focused, secureInputOwner() == nil {
            diagnostic = AX.diagnoseField(element: focused, webContext: web,
                                          allowing: { self.controller.isAllowed($0, domain: $1, isWebField: $2) })
        } else {
            diagnostic = nil
        }
        updateMenu(words: Stats.shared.today.words, bundleID: app?.bundleIdentifier, name: app?.localizedName,
                   domain: web.domain, webContext: web, diagnostic: diagnostic)
    }

    private static let menuLengths: [(label: String, short: String, tokens: Int)] = [
        ("Current word only", "Word only", 0),
        ("Short (~1 – 2 words)", "Short", 6),
        ("Medium (~2 – 4 words)", "Medium", 12),
        ("Long (a phrase)", "Long", 32),
        ("Extra long (a sentence)", "Extra long", 64),
    ]

    private static func matchingDomainKey<T>(for host: String, in rules: [String: T]) -> String? {
        var h = Settings.canonicalHost(host)
        while true {
            if rules[h] != nil { return h }
            guard let dot = h.firstIndex(of: "."), h[h.index(after: dot)...].contains(".") else { return nil }
            h = String(h[h.index(after: dot)...])
        }
    }

    private func rebuildLengthSubmenu(targetLabel: String, overrideValue: Int?, fallbackTokens: Int = Settings.maxTokens) {
        perLengthSubmenu.removeAllItems()
        let safeFallback = (0...64).contains(fallbackTokens) ? fallbackTokens : Settings.maxTokens
        let safeOverride = overrideValue.flatMap { (0...64).contains($0) ? $0 : nil }
        let defaultName = Self.menuLengths.min { abs($0.tokens - safeFallback) < abs($1.tokens - safeFallback) }?.short ?? "Medium"
        let defItem = NSMenuItem(title: "Use Default (\(defaultName))", action: #selector(selectFrontmostLength(_:)), keyEquivalent: "")
        defItem.target = self
        defItem.tag = -1
        defItem.state = safeOverride == nil ? .on : .off
        perLengthSubmenu.addItem(defItem)
        perLengthSubmenu.addItem(.separator())
        for option in Self.menuLengths {
            let mi = NSMenuItem(title: option.label, action: #selector(selectFrontmostLength(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = option.tokens
            mi.state = safeOverride == option.tokens ? .on : .off
            perLengthSubmenu.addItem(mi)
        }
        let activeName = safeOverride.flatMap { v in Self.menuLengths.min { abs($0.tokens - v) < abs($1.tokens - v) }?.short }
        perLengthItem.title = activeName.map { "Completion Length for \(targetLabel) (\($0))" }
            ?? "Completion Length for \(targetLabel)"
    }

    func updateMenu(words: Int, bundleID: String?, name: String?, domain: String?,
                    webContext: AX.WebContext? = nil, diagnostic: AX.FieldDiagnostic? = nil) {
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
        lastFieldDiagnostic = diagnostic
        if Settings.enabled, !controller.isTemporarilyPaused, let diagnostic, let summary = diagnostic.menuSummary {
            fieldNotice.isHidden = false
            let actionable: String?
            switch diagnostic {
            case .midLineBlocked: actionable = "Enable"
            case .notTrusted: actionable = "Setup…"
            case .blockedApp(_, true): actionable = "Settings…"
            default: actionable = nil
            }
            let notice = NSMutableAttributedString(string: summary,
                                                   attributes: [.foregroundColor: LT.Palette.inkMuted, .font: NSFont.menuFont(ofSize: 0)])
            if let actionable {
                notice.append(NSAttributedString(string: " — \(actionable)",
                                                 attributes: [.foregroundColor: LT.Palette.accentText, .font: NSFont.menuFont(ofSize: 0)]))
                fieldNotice.isEnabled = true
                fieldNotice.action = #selector(resolveFieldNotice)
            } else {
                fieldNotice.isEnabled = false
                fieldNotice.action = nil
            }
            fieldNotice.attributedTitle = notice
        } else {
            fieldNotice.isHidden = true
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
        let resolvedWeb: AX.WebContext
        switch webContext {
        case .web(let d):
            resolvedWeb = .web(domain: Settings.canonicalHost(d))
        case .native:
            resolvedWeb = .native
        case .unknown:
            resolvedWeb = .unknown
        case nil:
            resolvedWeb = domain.map { .web(domain: Settings.canonicalHost($0)) } ?? .native
        }
        let blocked = Settings.isSensitive(bundleID) && !Settings.allowed(bundleID: bundleID)
        perScreenContext.isEnabled = true
        perScreenContext.action = #selector(toggleFrontmostScreenContext)
        perRecording.isEnabled = true
        perRecording.action = #selector(toggleFrontmostRecording)

        if blocked {
            frontmostDomain = nil
            perSite.isHidden = true
            perLengthItem.isHidden = true
            perScreenContext.isHidden = true
            perRecording.isHidden = true
            perInstructions.isHidden = true
            return
        }

        switch resolvedWeb {
        case .web(let domain):
            frontmostDomain = domain
            let site = Settings.domainRule(for: domain)?.domain ?? domain
            perSite.isHidden = false
            perSite.title = Settings.allowed(bundleID: frontmostID, domain: domain) ? "Disable on \(site)" : "Enable on \(site)"
            let lengthRule = Settings.domainLengthRule(for: domain)
            let lengthSite = lengthRule?.domain ?? site
            let fallbackTokens = Settings.fallbackMaxTokens(bundleID: frontmostID, removingDomain: lengthSite)
            perLengthItem.isHidden = false
            rebuildLengthSubmenu(targetLabel: lengthSite, overrideValue: lengthRule?.maxTokens, fallbackTokens: fallbackTokens)
            if Settings.useScreen {
                let screenSite = Settings.domainScreenRule(for: domain)?.domain ?? site
                let allowed = Settings.screenRuleAllows(bundleID: frontmostID, domain: domain)
                perScreenContext.isHidden = false
                perScreenContext.title = allowed ? "Disable Screen Context on \(screenSite)" : "Enable Screen Context on \(screenSite)"
            } else {
                perScreenContext.isHidden = true
            }
            if Settings.recordWriting {
                let recSite = Settings.domainRecordRule(for: domain)?.domain ?? site
                let allowed = Settings.recordingRuleAllows(bundleID: frontmostID, domain: domain)
                perRecording.isHidden = false
                perRecording.title = allowed ? "Disable Recording on \(recSite)" : "Enable Recording on \(recSite)"
            } else {
                perRecording.isHidden = true
            }
            let instrSite = Self.matchingDomainKey(for: domain, in: Settings.domainInstructions) ?? site
            let hasInstr = Settings.domainInstructions[instrSite]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            perInstructions.isHidden = false
            perInstructions.title = hasInstr ? "Edit Instructions for \(instrSite)…" : "Instructions for \(instrSite)…"

        case .unknown:
            frontmostDomain = nil
            perSite.isHidden = true
            perLengthItem.isHidden = true
            perInstructions.isHidden = true
            if let id = frontmostID, let name {
                if Settings.useScreen {
                    perScreenContext.isHidden = false
                    if Settings.hasDomainScreenExclusion {
                        perScreenContext.title = "Screen Context Paused (website URL unavailable)"
                        perScreenContext.isEnabled = false
                        perScreenContext.action = nil
                    } else {
                        let allowed = Settings.screenRuleAllows(bundleID: id, domain: nil, isWebField: true)
                        perScreenContext.title = allowed ? "Disable Screen Context in \(name)" : "Enable Screen Context in \(name)"
                    }
                } else {
                    perScreenContext.isHidden = true
                }
                if Settings.recordWriting {
                    perRecording.isHidden = false
                    if Settings.hasDomainRecordingExclusion {
                        perRecording.title = "Recording Paused (website URL unavailable)"
                        perRecording.isEnabled = false
                        perRecording.action = nil
                    } else {
                        let allowed = Settings.recordingRuleAllows(bundleID: id, domain: nil, isWebField: true)
                        perRecording.title = allowed ? "Disable Recording in \(name)" : "Enable Recording in \(name)"
                    }
                } else {
                    perRecording.isHidden = true
                }
            } else {
                perScreenContext.isHidden = true
                perRecording.isHidden = true
            }

        case .native:
            frontmostDomain = nil
            perSite.isHidden = true
            if let id = frontmostID, let name {
                perLengthItem.isHidden = false
                rebuildLengthSubmenu(targetLabel: name, overrideValue: Settings.appLengths[id], fallbackTokens: Settings.maxTokens)
                if Settings.useScreen {
                    let allowed = Settings.screenRuleAllows(bundleID: id, domain: nil)
                    perScreenContext.isHidden = false
                    perScreenContext.title = allowed ? "Disable Screen Context in \(name)" : "Enable Screen Context in \(name)"
                } else {
                    perScreenContext.isHidden = true
                }
                if Settings.recordWriting {
                    let allowed = Settings.recordingRuleAllows(bundleID: id, domain: nil)
                    perRecording.isHidden = false
                    perRecording.title = allowed ? "Disable Recording in \(name)" : "Enable Recording in \(name)"
                } else {
                    perRecording.isHidden = true
                }
                let hasInstr = Settings.appInstructions[id]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                perInstructions.isHidden = false
                perInstructions.title = hasInstr ? "Edit Instructions for \(name)…" : "Instructions for \(name)…"
            } else {
                perLengthItem.isHidden = true
                perScreenContext.isHidden = true
                perRecording.isHidden = true
                perInstructions.isHidden = true
            }
        }
    }

    @objc private func resolveFieldNotice() {
        switch lastFieldDiagnostic {
        case .midLineBlocked:
            Settings.completeInside = true
            StatusHUD.shared.show("Mid-Line Completions Enabled", symbol: "text.insert", accent: true)
        case .notTrusted:
            openSetup()
        case .blockedApp(_, true):
            SettingsWindow.shared.show(page: "App Settings")
        default:
            break
        }
    }

    @objc private func selectFrontmostLength(_ sender: NSMenuItem) {
        let value: Int? = sender.tag < 0 ? nil : sender.tag
        let label = value.flatMap { v in Self.menuLengths.first { $0.tokens == v }?.short } ?? "Default"
        if let domain = frontmostDomain {
            let site = Settings.domainLengthRule(for: domain)?.domain ?? Settings.domainRule(for: domain)?.domain ?? domain
            var dict = Settings.domainLengths
            dict[site] = value
            Settings.domainLengths = dict
            StatusHUD.shared.show("Length on \(site): \(label)", symbol: "text.alignleft", accent: true)
        } else if let id = frontmostID, let name = frontmostName {
            var dict = Settings.appLengths
            dict[id] = value
            Settings.appLengths = dict
            StatusHUD.shared.show("Length in \(name): \(label)", symbol: "text.alignleft", accent: true)
        }
    }

    @objc private func toggleFrontmostRecording() {
        if let domain = frontmostDomain {
            let site = Settings.domainRecordRule(for: domain)?.domain ?? Settings.domainRule(for: domain)?.domain ?? domain
            let next = !Settings.recordingRuleAllows(bundleID: frontmostID, domain: domain)
            var rules = Settings.domainRecordRules
            rules[site] = next
            Settings.domainRecordRules = rules
            StatusHUD.shared.show(next ? "Recording On for \(site)" : "Recording Off for \(site)",
                                  symbol: "record.circle", accent: next)
        } else if let id = frontmostID, let name = frontmostName {
            let next = !Settings.recordingRuleAllows(bundleID: id, domain: nil)
            var rules = Settings.appRecordRules
            rules[id] = next
            Settings.appRecordRules = rules
            StatusHUD.shared.show(next ? "Recording On in \(name)" : "Recording Off in \(name)",
                                  symbol: "record.circle", accent: next)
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
            let site = Self.matchingDomainKey(for: domain, in: Settings.domainInstructions)
                ?? Settings.domainRule(for: domain)?.domain ?? domain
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
