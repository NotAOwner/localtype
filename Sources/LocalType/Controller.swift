import AppKit
import ApplicationServices
import IOKit.ps

private let syntheticMarker: Int64 = 0x4C635470 // "LcTp": tags events we post ourselves

final class Controller {
    static let shared = Controller()

    private let llm: SuggestionSource
    private let contextReader: (() -> FieldContext?)?
    private let selectionReader: (() -> AX.Selection?)?
    private let isSecureInput: () -> Bool
    private let thermalState: () -> ProcessInfo.ThermalState
    private let sameWindow: (AXUIElement, AXUIElement) -> Bool
    private let postEvent: (CGEvent) -> Void
    private let commitDelayMs: Int
    private let selectionDelayMs: Int
    private let typeAheadVerifyDelayMs: Int
    private let history: History

    private static func defaultSameWindow(_ a: AXUIElement, _ b: AXUIElement) -> Bool {
        guard let wa = AX.window(of: a), let wb = AX.window(of: b) else { return true }
        return CFEqual(wa, wb)
    }

    init(llm: SuggestionSource = LLM(), readContext: (() -> FieldContext?)? = nil,
         readSelection: (() -> AX.Selection?)? = nil,
         isSecureInput: @escaping () -> Bool = { SecureInput.isEnabled },
         thermalState: @escaping () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
         sameWindow: @escaping (AXUIElement, AXUIElement) -> Bool = Controller.defaultSameWindow,
         commitDelayMs: Int = 120,
         selectionDelayMs: Int = 700,
         typeAheadVerifyDelayMs: Int = 45,
         history: History = .shared,
         postEvent: @escaping (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) }) {
        self.llm = llm
        self.contextReader = readContext
        self.selectionReader = readSelection
        self.isSecureInput = isSecureInput
        self.thermalState = thermalState
        self.sameWindow = sameWindow
        self.commitDelayMs = commitDelayMs
        self.selectionDelayMs = selectionDelayMs
        self.typeAheadVerifyDelayMs = typeAheadVerifyDelayMs
        self.history = history
        self.postEvent = postEvent
        choices.onSelect = { [weak self] index in
            guard let self, self.choices.items.indices.contains(index) else { return }
            _ = self.applyChoice(self.choices.items[index])
        }
    }

    deinit {
        commitWork?.cancel()
        inputMonitor?.invalidate()
        if let observer = windowObserver, Thread.isMainThread {
            observer.stop()
        }
    }

    private func readContext() -> FieldContext? {
        if let contextReader { return contextReader() }
        return AX.readContext(allowing: { self.isAllowed($0, domain: $1, isWebField: $2) })
    }

    private func readSelection() -> AX.Selection? {
        if let selectionReader { return selectionReader() }
        return AX.readSelection(allowing: { self.isAllowed($0, domain: $1, isWebField: $2) })
    }
    private let overlay = Overlay()
    private var tap: CFMachPort?
    private var windowObserver: AX.WindowObserver?
    private var debounce: DispatchWorkItem?
    private var generation = 0
    private var inputMonitor: Timer?
    private(set) var suggestion: String? {
        didSet {
            if (oldValue == nil) != (suggestion == nil) { updateInputMonitor() }
        }
    }
    var finalSuggestion: String? { overlay.isVisible && !overlay.isPreview ? suggestion : nil }
    /// Set when the suggestion is a typo fix: delete `typo` characters, then type `suggestion`.
    private var fixDelete: Int?
    /// Word currently being offered a typo fix; pressing Esc remembers it for this session.
    private var fixWord: String?
    /// Words whose typo fix the user dismissed with Esc in this session.
    private var ignoredSessionTypos: Set<String> = []
    /// True when the typo fix was triggered after a trailing space (re-insert the space after fixing).
    private var fixTrailingSpace = false
    /// Set while an emoji suggestion is showing: matches, the selected one, and how many characters ":query" spans.
    private var emoji: (items: [Emoji.Item], index: Int, delete: Int, caret: NSRect)?
    /// Last displayed caret anchor, shifted optimistically during chained word accepts and type-ahead.
    private var anchorRect: NSRect = .zero
    private var verifyWork: DispatchWorkItem?
    private var countedAcceptance = false
    // Characters the user already typed ahead while a streaming preview is still running.
    private var streamingTypedPrefix = ""
    // The target may still report a previous state during rapid Tab presses.
    private var pendingInsertions: [FieldContext] = []
    private enum CommitKind {
        case completion(firstOfCompletion: Bool)
        case fix
        case emoji(char: String)
    }
    private struct PendingCommit {
        let acceptanceID: UUID
        let origin: FieldContext
        let expected: FieldContext
        let text: String
        let kind: CommitKind
    }
    private var pendingCommits: [PendingCommit] = []
    private var commitWork: DispatchWorkItem?
    private var commitRetries = 0
    private static let maxCommitRetries = 3
    private var lastTrackedCaret = 0
    private var canAccessFields: Bool { Settings.enabled && !isTemporarilyPaused && !isSecureInput() }
    private struct AcceptanceRecord {
        let id: UUID
        let contextAfter: FieldContext
        let inserted: String
        let replaced: String
    }
    private var lastAcceptance: AcceptanceRecord?

    // MARK: Event tap

    func start() -> Bool {
        guard tap == nil else { return true }
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.scrollWheel.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                        options: .defaultTap, eventsOfInterest: mask,
                                        callback: { _, type, event, _ in
            Controller.shared.handle(type: type, event: event)
        }, userInfo: nil) else { return false }
        tap = t
        let observer = AX.WindowObserver { [weak self] event in
            self?.handleWindowEvent(event)
        }
        windowObserver = observer
        // Ask each app that comes to the front for its accessibility tree (needed by Chromium/Electron apps).
        if let front = NSWorkspace.shared.frontmostApplication {
            AX.enableAccessibility(for: front)
            observer.observe(pid: front.processIdentifier)
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                AX.enableAccessibility(for: app)
                Controller.shared.windowObserver?.observe(pid: app.processIdentifier)
            }
            Controller.shared.resetWritingContext()
            ScreenContext.shared.screenMayHaveChanged()
            AX.invalidateDomainCache()
            Backdrop.invalidate()
            AccessoryButton.shared.repositionIfNeeded()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                          object: nil, queue: .main) { n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                AX.forgetAccessibility(pid: app.processIdentifier)
                Controller.shared.windowObserver?.stopIfObserving(pid: app.processIdentifier)
            }
        }
        for name in [NSWorkspace.didHideApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { _ in
                Controller.shared.resetWritingContext()
                ScreenContext.shared.screenMayHaveChanged()
                AccessoryButton.shared.repositionIfNeeded()
            }
        }
        let src = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    private func isUnrelatedWindowEvent(_ element: AXUIElement?) -> Bool {
        guard let current = lastContext, !current.isPractice, let element else { return false }
        return !sameWindow(current.element, element)
    }

    /// Responds to Accessibility window/focus changes so inline overlays never float detached from a moved field.
    func handleWindowEvent(_ event: AX.WindowEvent) {
        guard canAccessFields else { return interruptInput() }
        switch event {
        case .windowMoved(let element), .windowMiniaturized(let element):
            if isUnrelatedWindowEvent(element) { return }
            // Before the first field read after focus change, there is no stale overlay or caret yet:
            // preserve the pending first-keystroke debounce rather than cancelling it on an unrelated window move.
            let pendingFirstReadOnly = lastContext == nil && debounce != nil && !overlay.isVisible && !choices.isVisible && suggestion == nil
            if !pendingFirstReadOnly {
                dismiss()
            }
            ScreenContext.shared.screenMayHaveChanged()
            Backdrop.invalidate()
            AccessoryButton.shared.repositionIfNeeded()
        case .windowResized(let element):
            if isUnrelatedWindowEvent(element) { return }
            let activeDebounceOnly = debounce != nil && !overlay.isVisible && !choices.isVisible
            let preserveTyping = !pendingInsertions.isEmpty || verifyWork != nil || activeDebounceOnly
            if !preserveTyping {
                dismiss()
            }
            ScreenContext.shared.screenMayHaveChanged()
            Backdrop.invalidate()
            AccessoryButton.shared.repositionIfNeeded()
        case .focusedWindowChanged:
            resetWritingContext()
            ScreenContext.shared.screenMayHaveChanged()
            AX.invalidateDomainCache()
            Backdrop.invalidate()
            AccessoryButton.shared.repositionIfNeeded()
        case .focusedElementChanged(let element):
            AX.invalidateDomainCache()
            if let current = lastContext, let element, !current.isPractice, CFEqual(current.element, element) {
                AccessoryButton.shared.repositionIfNeeded()
                return
            }
            resetWritingContext()
            ScreenContext.shared.screenMayHaveChanged()
            Backdrop.invalidate()
            AccessoryButton.shared.repositionIfNeeded()
        }
    }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // We cannot verify which keys macOS withheld while the tap was disabled.
            interruptInput()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == syntheticMarker {
            return Unmanaged.passUnretained(event)
        }
        if type == .scrollWheel {
            dismiss()
            ScreenContext.shared.screenMayHaveChanged()
            return Unmanaged.passUnretained(event)
        }
        if type == .leftMouseUp {   // a click or drag may have just selected a word (synonyms)
            if choices.isVisible, choices.contains(cgPoint: event.location) {
                return Unmanaged.passUnretained(event)
            }
            if !isTemporarilyPaused && !isSecureInput() {
                DispatchQueue.main.async { self.scheduleSelectionCheck() }
            }
            return Unmanaged.passUnretained(event)
        }
        if type != .keyDown {
            if type == .leftMouseDown, choices.isVisible, choices.contains(cgPoint: event.location) {
                return Unmanaged.passUnretained(event)
            }
            ScreenContext.shared.screenMayHaveChanged()   // a click may open another chat, tab or message
            AX.invalidateDomainCache()
            Backdrop.invalidate()
            resetWritingContext()   // caret may have moved to another place or field
            return Unmanaged.passUnretained(event)
        }

        if isSecureInput() {
            if lastContext != nil || choiceKind != nil || debounce != nil || choiceTimer != nil || !pendingCommits.isEmpty {
                interruptInput()
            }
            return Unmanaged.passUnretained(event)
        }
        if ShortcutRecorder.isRecording { return Unmanaged.passUnretained(event) }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let cg = event.flags
        let flags = cg.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])

        if let k = Settings.keyToggleGlobal, k.matches(code: code, cgFlags: cg) {
            DispatchQueue.main.async {
                if self.isTemporarilyPaused {
                    self.resumeGlobalPause()
                    StatusHUD.shared.show("LocalType Resumed", symbol: "text.cursor", accent: true)
                    return
                }
                Settings.enabled.toggle()
                StatusHUD.shared.show(Settings.enabled ? "LocalType Enabled" : "LocalType Paused",
                                      symbol: Settings.enabled ? "text.cursor" : "pause.circle",
                                      accent: Settings.enabled)
            }
            return nil
        }
        guard Settings.enabled, !isTemporarilyPaused else {
            if lastContext != nil || choiceKind != nil || debounce != nil || choiceTimer != nil || !pendingCommits.isEmpty {
                resetWritingContext()
            }
            return Unmanaged.passUnretained(event)
        }

        if let k = Settings.keyToggleApp, k.matches(code: code, cgFlags: cg) {
            DispatchQueue.main.async { self.toggleCurrentAppTemporarily() }
            return nil
        }
        if let k = Settings.keyForce, k.matches(code: code, cgFlags: cg) {
            DispatchQueue.main.async { self.dismiss(); self.trigger(force: true) }
            return nil
        }
        if let k = Settings.keyUndo, k.matches(code: code, cgFlags: cg) {
            if undoLastAcceptance() { return nil }
        }
        // A numbered list (alternatives or synonyms) is open: 1–n or ↓/↑ + Return/Tab picks, Esc closes just the list.
        if choices.isVisible {
            if flags.isEmpty, code == 125 || code == 126 || code == 53 {
                guard currentChoice() != nil else {
                    dismiss()
                    return Unmanaged.passUnretained(event)
                }
                if code == 53 { closeChoices() }
                else { choices.moveSelection(delta: code == 125 ? 1 : -1) }
                return nil
            }
            let digits: [Int64: Int] = [18: 1, 19: 2, 20: 3, 21: 4, 23: 5]
            if flags.isEmpty, let n = digits[code], n <= choices.items.count {
                // A stale menu must not swallow a digit meant for the new field.
                if applyChoice(choices.items[n - 1]) { return nil }
            }
            if let idx = choices.selectedIndex, choices.items.indices.contains(idx) {
                let confirm = (flags.isEmpty && (code == 36 || code == 76))
                    || Settings.keyAcceptWord?.matches(code: code, cgFlags: cg) == true
                    || Settings.keyAcceptAll?.matches(code: code, cgFlags: cg) == true
                if confirm, applyChoice(choices.items[idx]) { return nil }
            }
        }
        if Settings.alternativesMode != 0, let k = Settings.keyAlternatives, k.matches(code: code, cgFlags: cg),
           suggestion != nil, overlay.isVisible, emoji == nil, fixDelete == nil {
            DispatchQueue.main.async { self.showAlternatives() }
            return nil
        }
        if Settings.synonymsMode != 0, let k = Settings.keySynonyms, k.matches(code: code, cgFlags: cg) {
            DispatchQueue.main.async { self.showSynonyms() }
            return nil
        }
        let isPassTab = overlay.isVisible && Settings.keyPassTab?.matches(code: code, cgFlags: cg) == true
        let isAcceptWord = Settings.keyAcceptWord?.matches(code: code, cgFlags: cg) == true
        let isAcceptAll = Settings.keyAcceptAll?.matches(code: code, cgFlags: cg) == true
        let isEmojiNav = emoji != nil && (emoji?.items.count ?? 0) > 1 && flags.isEmpty && [123, 124, 125, 126].contains(code)
        let isEscape = code == 53 && flags.isEmpty
        // A field may have changed without a click or keystroke. Recheck before deleting user text or swallowing keys.
        if suggestion != nil, isAcceptWord || isAcceptAll || isEmojiNav || isPassTab || isEscape {
            guard overlay.isVisible, let origin = lastContext, let now = readContext(),
                  isAllowed(now.bundleID, domain: now.domain, isWebField: now.isWebField),
                  origin.matches(now) || pendingInsertions.contains(where: { $0.matches(now) }) else {
                dismiss()
                return Unmanaged.passUnretained(event)
            }
        }
        if suggestion != nil, isPassTab {
            dismiss()
            postTab()
            return nil
        }
        if let e = emoji {
            if isAcceptWord || isAcceptAll {
                acceptEmoji(e.items[e.index], delete: e.delete)
                return nil
            }
            // ↓/→ and ↑/← step through the other matches; arrows reach the app again once the emoji is gone.
            if e.items.count > 1, flags.isEmpty, [123, 124, 125, 126].contains(code) {
                let forward = code == 125 || code == 124
                let next = (e.index + (forward ? 1 : e.items.count - 1)) % e.items.count
                emoji?.index = next
                suggestion = e.items[next].char
                overlay.showEmoji(e.items, selected: next, at: e.caret)
                return nil
            }
        }
        if let s = suggestion {
            if let n = fixDelete, isAcceptWord || isAcceptAll {
                applyFix(delete: n, with: s)
                return nil
            }
            // Word first: one press of the word key inserts one word, even if both keys are set the same.
            if isAcceptWord {
                acceptWord(s)
                return nil
            }
            if isAcceptAll {
                accept(s)
                return nil
            }
            if isEscape {
                if let dismissedTypo = fixWord { ignoredSessionTypos.insert(dismissedTypo.lowercased()) }
                let pausedField = lastContext
                dismiss()
                if Settings.escapePauses, let pausedField {
                    escapePause = (Date().addingTimeInterval(5), pausedField.element, pausedField.bundleID, pausedField.domain)
                }
                return nil
            }
            // Instant type-ahead: if the user types the exact next character(s) of the current suggestion,
            // trim the matching prefix and keep the remainder anchored without running the model again.
            if fixDelete == nil, emoji == nil,
               !flags.contains(.maskCommand), !flags.contains(.maskControl), !flags.contains(.maskAlternate),
               code != 36 && code != 76 && code != 51 && code != 117,
               let typed = Controller.typedString(from: event),
               let remainder = Controller.advanceSuggestion(s, typed: typed) {
                if remainder.trimmingCharacters(in: .whitespaces).isEmpty {
                    dismiss()
                    refill()
                } else {
                    advanceTypeAhead(typed: typed, remainder: remainder)
                }
                return Unmanaged.passUnretained(event)
            }
        }

        dismiss()
        lastAcceptance = nil
        // Return sends a message in chat apps; shortcuts and page keys switch tabs, chats or scroll.
        if code == 36 || code == 76 || code == 116 || code == 121 || flags.contains(.maskCommand) || flags.contains(.maskControl) {
            ScreenContext.shared.screenMayHaveChanged()
            AX.invalidateDomainCache()
            Backdrop.invalidate()
        }
        // Ignore shortcuts and pure navigation keys; retrigger only on typing.
        let navKeys: Set<Int64> = [123, 124, 125, 126, 115, 119, 116, 121, 53, 48]
        if flags.contains(.maskShift), [123, 124, 125, 126].contains(code) {   // ⇧-arrows extend a selection
            DispatchQueue.main.async { self.scheduleSelectionCheck() }
        }
        if flags.contains(.maskCommand) || flags.contains(.maskControl) || navKeys.contains(code) {
            // A shortcut or navigation key can move the caret or change the text without typing: new baseline.
            if !(code == 53 && flags.isEmpty) { tracker.reset() }
            return Unmanaged.passUnretained(event)
        }
        // Deleting characters uses a calmer delay so rapid backspacing does not spam the Neural Engine.
        let delay = (code == 51 || code == 117) ? max(Settings.debounceMs, 400) : Settings.debounceMs
        schedule(afterMs: delay)
        return Unmanaged.passUnretained(event)
    }

    // MARK: Per-app temporary override

    private var escapePause: (until: Date, element: AXUIElement?, bundleID: String?, domain: String?)?
    private(set) var globalPauseUntil = Date.distantPast
    private var globalResumeWork: DispatchWorkItem?
    private var overrides: [String: (enabled: Bool, until: Date)] = [:]

    private func isEscapePaused(for ctx: FieldContext) -> Bool {
        guard let p = escapePause else { return false }
        guard Date() < p.until else { escapePause = nil; return false }
        let sameElement = p.element.map { CFEqual($0, ctx.element) } ?? false
        if sameElement && p.bundleID == ctx.bundleID && p.domain == ctx.domain { return true }
        escapePause = nil
        return false
    }

    var isTemporarilyPaused: Bool { globalPauseUntil > Date() }

    func pauseGlobally(for seconds: TimeInterval) {
        globalResumeWork?.cancel()
        guard seconds > 0 else { resumeGlobalPause(); return }
        globalPauseUntil = Date().addingTimeInterval(seconds)
        interruptInput()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.globalPauseUntil = .distantPast
            self.globalResumeWork = nil
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
        globalResumeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        NotificationCenter.default.post(name: .settingsChanged, object: nil)
    }

    func resumeGlobalPause() {
        globalResumeWork?.cancel()
        globalResumeWork = nil
        globalPauseUntil = .distantPast
        NotificationCenter.default.post(name: .settingsChanged, object: nil)
    }

    func isAllowed(_ bundleID: String?, domain: String? = nil, isWebField: Bool = false) -> Bool {
        if let id = bundleID, Settings.isSensitive(id), Settings.appRules[id] != true { return false }
        if isWebField && domain == nil && Settings.hasDomainCompletionExclusion { return false }
        if let id = bundleID, let o = overrides[id] {
            if o.until > Date() {
                if let domain, Settings.domainRule(for: domain)?.on == false { return false }
                return o.enabled
            }
            overrides[id] = nil
        }
        return Settings.allowed(bundleID: bundleID, domain: domain, isWebField: isWebField)
    }

    func temporaryOverride(for bundleID: String?) -> Bool? {
        guard let id = bundleID, let o = overrides[id] else { return nil }
        if Settings.isSensitive(id), Settings.appRules[id] != true {
            overrides[id] = nil
            return nil
        }
        if o.until > Date() { return o.enabled }
        overrides[id] = nil
        return nil
    }

    func clearOverride(for bundleID: String?) {
        guard let id = bundleID else { return }
        overrides[id] = nil
    }

    func setTemporaryOverride(for bundleID: String, enabled: Bool, duration: TimeInterval = 300) {
        guard !(Settings.isSensitive(bundleID) && Settings.appRules[bundleID] != true) else { return }
        overrides[bundleID] = (enabled: enabled, until: Date().addingTimeInterval(duration))
    }

    private func toggleCurrentAppTemporarily() {
        guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier else { return }
        let name = app.localizedName ?? "this app"
        if Settings.isSensitive(id), Settings.appRules[id] != true {
            StatusHUD.shared.show("Enable \(name) in Settings", symbol: "lock.shield", accent: false)
            return
        }
        let next = !isAllowed(id)
        overrides[id] = (enabled: next, until: Date().addingTimeInterval(300))
        resetWritingContext()
        ScreenContext.shared.screenMayHaveChanged()
        Backdrop.invalidate()
        StatusHUD.shared.show(next ? "Enabled in \(name) (5 min)" : "Paused in \(name) (5 min)",
                              symbol: next ? "checkmark.circle" : "pause.circle",
                              accent: next)
    }

    // MARK: Suggest

    private func schedule(afterMs ms: Int = Settings.debounceMs) {
        debounce?.cancel()
        let w = DispatchWorkItem { [weak self] in
            self?.debounce = nil
            self?.trigger()
        }
        debounce = w
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms), execute: w)
    }

    private var lastContext: FieldContext?
    private var tracker = WritingTracker()

    // Secure Input can stop keyboard events without changing focus. Check only while something is on screen.
    private func updateInputMonitor() {
        guard suggestion != nil || choices.isVisible else {
            inputMonitor?.invalidate()
            inputMonitor = nil
            return
        }
        guard inputMonitor == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, !self.canAccessFields else { return }
            self.interruptInput()
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        inputMonitor = timer
    }

    private func interruptInput() {
        cancelPendingCommits()
        resetWritingContext()
        ScreenContext.shared.screenMayHaveChanged()
        CoreAIEngine.shared.clearContextCache()
        AX.invalidateDomainCache()
        Backdrop.invalidate()
    }

    func resetWritingContext() {
        if !canAccessFields { cancelPendingCommits() }
        dismiss()
        tracker.reset()
        lastTrackedCaret = 0
        lastContext = nil
        lastAcceptance = nil
    }

    /// Check the field, its contents and current rules again after asynchronous work.
    private func currentContext(matching expected: FieldContext) -> FieldContext? {
        guard canAccessFields, let now = readContext(), expected.matches(now),
              isAllowed(now.bundleID, domain: now.domain, isWebField: now.isWebField) else { return nil }
        return now
    }

    /// Reuse one vocabulary snapshot across spelling checks and the response to this keystroke.
    private func vocabulary(for ctx: FieldContext) -> (word: (String) -> Bool, prefix: (String) -> Bool) {
        let words = Set(Settings.knownVocabulary(bundleID: ctx.bundleID, domain: ctx.domain).map { $0.lowercased() })
        let isWord = { [ignoredSessionTypos, history] (word: String) in
            let lower = word.lowercased()
            return ignoredSessionTypos.contains(lower) || words.contains(lower)
                || (Settings.recordWriting && history.knowsWord(word))
        }
        let isPrefix = { [history] (word: String) in
            let lower = word.lowercased()
            if words.contains(where: { $0 != lower && $0.hasPrefix(lower) }) { return true }
            return Settings.recordWriting && !history.completions(of: word, limit: 1).isEmpty
        }
        return (isWord, isPrefix)
    }

    func trigger(force: Bool = false) {
        debounce?.cancel()
        debounce = nil
        guard canAccessFields else { return interruptInput() }
        guard let ctx = readContext(),
              isAllowed(ctx.bundleID, domain: ctx.domain, isWebField: ctx.isWebField) else {
            resetWritingContext()
            return
        }
        if SensitiveText.containsCredential(before: ctx.prefix, after: ctx.suffix) {
            cancelPendingCommits()
            return resetWritingContext()
        }
        if !force, isEscapePaused(for: ctx) { return }
        generation += 1
        let gen = generation
        overlay.fieldStyle = ctx.style
        overlay.coverText = ctx.hasTextAfter
        overlay.coverUntilX = ctx.textAfterMaxX
        overlay.fieldMaxX = ctx.fieldMaxX
        overlay.backdrop = nil
        lazy var windowTitle: String? = ctx.hasWindowTitle ? ctx.windowTitle : AX.windowTitle(of: ctx.element)
        func prepareBackdrop() {
            guard !ctx.isPractice, Settings.matchAppearance,
                  Settings.screenRuleAllows(bundleID: ctx.bundleID, domain: ctx.domain, isWebField: ctx.isWebField) else { return }
            // Strip to the right of the caret, where the suggestion will go; sampled while the model works.
            let p = ctx.caretPoint
            Backdrop.sample(CGRect(x: p.x + 1, y: p.y - ctx.lineHeight / 2, width: 160, height: ctx.lineHeight),
                            pid: ctx.pid, title: windowTitle) { [weak self] c in
                guard let self, gen == self.generation, let c else { return }
                self.overlay.backdrop = c
                self.overlay.refresh()
            }
        }
        verifyPendingCommits(using: ctx)
        updateContext(ctx)

        if Settings.emojiCompletion {
            if Settings.emojiEmoticons, let (item, length) = Emoji.emoticon(in: ctx.prefix) {
                guard ctx.canReplaceVisibleSuffix(length) else { return }
                prepareBackdrop()
                emoji = ([item], 0, length, ctx.caretRect)
                suggestion = item.char
                anchorRect = ctx.caretRect
                overlay.showEmoji([item], selected: 0, at: ctx.caretRect)
                return
            }
            if let (q, length) = Emoji.query(in: ctx.prefix) {
                guard ctx.canReplaceVisibleSuffix(length) else { return }
                let items = Emoji.search(q)
                if !items.isEmpty {
                    prepareBackdrop()
                    emoji = (items, 0, length, ctx.caretRect)
                    suggestion = items[0].char
                    anchorRect = ctx.caretRect
                    overlay.showEmoji(items, selected: 0, at: ctx.caretRect)
                }
                return   // never run the model on a half-typed ":shortcode"
            }
        }
        if Settings.pauseLowPower, ProcessInfo.processInfo.isLowPowerModeEnabled { return }
        if !force, thermalState() == .critical { return }
        if Settings.pauseOnBattery, Controller.onBattery { return }
        if Settings.batteryOnDemand, !force, Controller.onBattery { return }

        let known = vocabulary(for: ctx)
        if Settings.typoGuard {
            if let match = Controller.detectTypo(in: ctx.prefix, knownWord: known.word, knownPrefix: known.prefix) {
                if Settings.suggestFixes, let fix = match.fix, ctx.canReplaceVisibleSuffix(match.deleteCount) {
                    prepareBackdrop()
                    suggestion = fix
                    fixDelete = match.deleteCount
                    fixWord = match.word
                    fixTrailingSpace = match.trailingSpace
                    anchorRect = ctx.caretRect
                    let length = match.word.utf16.count
                    let start = ctx.caretIndex - length - (match.trailingSpace ? 1 : 0)
                    let typoRect = ctx.isPractice ? nil : AX.screenRect(ctx.element, location: start, length: length)
                    overlay.show(fix, at: ctx.caretRect, isFix: true, typo: typoRect)
                }
                return
            }
        }
        // A space or punctuation ends the current word. No model or screen read can help there.
        let limit = Settings.maxTokens(bundleID: ctx.bundleID, domain: ctx.domain)
        if limit == 0, ctx.prefix.reversed().drop(while: { $0 == "'" || $0 == "’" }).first?.isLetter != true { return }
        prepareBackdrop()
        guard !ctx.isPractice, Settings.screenAllowed(bundleID: ctx.bundleID, domain: ctx.domain, isWebField: ctx.isWebField) else {
            return suggest(ctx, screen: nil, generation: gen, limit: limit, knownWord: known.word)
        }
        // Wait briefly for a fresh window capture (~0.15–0.25 s); if OCR takes longer, start with available context
        // while the capture finishes populating the cache for the next keystroke.
        let field = ctx.hasFieldFrame ? ctx.fieldFrame : AX.fieldFrame(of: ctx.element)
        ScreenContext.shared.prepare(pid: ctx.pid, caret: ctx.caretPoint, title: windowTitle, timeout: 0.25) { [weak self] in
            guard let self, gen == self.generation else { return }
            guard self.canAccessFields else { return self.interruptInput() }
            let screen = ScreenContext.shared.text(pid: ctx.pid, caret: ctx.caretPoint, title: windowTitle, field: field, excluding: ctx.prefix)
            self.suggest(ctx, screen: screen, generation: gen, limit: limit, knownWord: known.word)
        }
    }

    private func suggest(_ ctx: FieldContext, screen: String?, generation gen: Int, limit: Int,
                         knownWord: @escaping (String) -> Bool) {
        var displayed = false
        var finished = false
        streamingTypedPrefix = ""
        let wordOnly = limit == 0
        let screenGeneration = screen == nil ? nil : ScreenContext.currentMessageCacheGeneration
        func show(_ raw: String?, final: Bool) {
            guard gen == generation, !finished else { return }
            guard canAccessFields else { return interruptInput() }
            if let screenGeneration, screenGeneration != ScreenContext.currentMessageCacheGeneration { return dismiss() }
            if !final && raw == "" {
                if displayed || suggestion != nil || overlay.isVisible {
                    suggestion = nil
                    overlay.hide()
                }
                return
            }
            finished = final
            var text = Controller.displayText(raw ?? "", prefix: ctx.prefix, suffix: ctx.suffix, bundleID: ctx.bundleID,
                                              maxTokens: limit, knownWord: knownWord)
            let typedSoFar = streamingTypedPrefix
            if !typedSoFar.isEmpty {
                guard let remaining = Controller.advanceSuggestion(text, typed: typedSoFar) else {
                    if final {
                        dismiss()
                        schedule()
                    } else if displayed || suggestion != nil || overlay.isVisible {
                        suggestion = nil
                        overlay.hide()
                    }
                    return
                }
                text = remaining
            }
            let expected = typedSoFar.isEmpty ? ctx : ctx.inserting(typedSoFar)
            guard !text.isEmpty else {
                if final && displayed {
                    dismiss()
                } else if !final && (displayed || suggestion != nil || overlay.isVisible) {
                    suggestion = nil
                    overlay.hide()
                }
                return
            }
            // Use one field snapshot for both the expected state and the delayed-editor fallback.
            guard let now = readContext(), isAllowed(now.bundleID, domain: now.domain, isWebField: now.isWebField) else {
                return dismiss()
            }
            if expected.matches(now) {
                if final { streamingTypedPrefix = "" }
                if suggestion != text || final {
                    suggestion = text
                    anchorRect = now.caretRect
                    overlay.fieldStyle = now.style
                    overlay.fieldMaxX = now.fieldMaxX
                    overlay.show(text, at: now.caretRect, provisional: !final)
                }
                if !displayed {
                    displayed = true
                    if !ctx.isPractice { Settings.shown += 1 }
                }
                if final && Settings.alternativesMode == 1 && !wordOnly { scheduleAlternatives(for: text) }
            } else if !typedSoFar.isEmpty, pendingInsertions.contains(where: { $0.matches(now) }) {
                // Accessibility has not yet reported the typed character: keep the final text anchored until verifyWork snaps.
                if final { streamingTypedPrefix = "" }
                suggestion = text
                overlay.show(text, at: anchorRect, provisional: !final)
                if !displayed {
                    displayed = true
                    if !ctx.isPractice { Settings.shown += 1 }
                }
            } else {
                // Discard the whole stream when the editor changes, including any queued final reply.
                dismiss()
            }
        }
        let preview: ((String) -> Void)? = wordOnly ? nil : { text in
            DispatchQueue.main.async { show(text, final: false) }
        }
        llm.complete(for: ctx, screen: screen, preview: preview) { raw in
            DispatchQueue.main.async { show(raw, final: true) }
        }
    }

    // At the Medium limit, avoid separating an article, possessive or preposition from the word that follows.
    static let phraseStarts: Set<String> = [
        "a", "an", "the", "my", "our", "your", "their", "his", "her", "its", "next",
        "at", "by", "from", "to", "in", "on", "of", "for", "with", "about", "behind", "כדי",
        "el", "la", "los", "las", "un", "una", "unos", "unas", "mi", "mis", "tu", "tus", "su", "sus",
        "al", "de", "del", "en", "con", "por", "para", "sobre",
        "le", "les", "du", "au", "aux", "des", "une", "dans", "sur", "avec", "mon", "ma", "mes", "notre", "votre",
        "der", "die", "das", "ein", "eine", "mit", "für", "von", "zu", "zum", "zur", "mein", "meine", "unser",
        "il", "lo", "gli", "di", "da", "per", "nel", "nella", "mio", "mia",
        "um", "uma", "com", "em", "dos", "das", "ao", "meu", "minha", "nosso", "nossa",
    ]

    // At a soft length limit, keep one more word if it completes a verb or a short noun phrase.
    private static let leadingVerbs: Set<String> = [
        "can", "could", "would", "should", "will", "must", "might", "have", "has", "had",
        "is", "are", "was", "were", "look", "looks", "seem", "seems",
        "está", "están", "estaba", "estamos", "estoy", "estás",
    ]
    private static let modifiers: Set<String> = [
        "new", "old", "first", "last", "same", "other", "different", "latest", "main", "final", "updated",
        "buen", "buena", "gran", "poco", "nuevo", "nueva", "mismo", "misma",
    ]

    static func clean(_ raw: String, prefix: String, suffix: String = "", maxTokens: Int = Settings.maxTokens) -> String {
        var t = String(raw.prefix { !$0.isNewline })
        // Don't start with a second space if the prefix already ends in one.
        if prefix.last == " ", t.first == " " { t.removeFirst() }
        if t.trimmingCharacters(in: .whitespaces).isEmpty { return "" }
        // An echo retry can use extra tokens. Check the speaker on the full result first, then apply
        // the Short and Medium display limits without losing the joining space or cutting a word.
        if maxTokens == 6 || maxTokens == 12 {
            var limit = maxTokens == 6 ? 2 : 4
            let words = t.split(whereSeparator: \.isWhitespace).filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
            if maxTokens == 12, words.count > limit {
                if words.count == limit + 1, ChatCompletion.endsInQuestion(t) { return t }
                let last = words[limit - 1].lowercased()
                let next = words[limit].lowercased()
                if ["i", "we", "you", "he", "she", "they"].contains(last),
                   ["can", "could", "would", "will", "should", "do", "did"].contains(next.filter(\.isLetter)) {
                    // Finish short clauses such as "as soon as I can".
                    limit += 1
                } else if last == "right", ["away", "now", "back", "here", "there"].contains(next.filter(\.isLetter)) {
                    limit += 1
                } else if phraseStarts.contains(last) {
                    // Keep "hearing from you". Stop before a longer group such as "behind the change".
                    let needsMore = phraseStarts.contains(next) || (last == "to" && next == "be" && words.count > limit + 1)
                    limit += needsMore ? -1 : 1
                } else if !phraseStarts.contains(next),
                          leadingVerbs.contains(last) || (modifiers.contains(last) && phraseStarts.contains(words[limit - 2].lowercased())) {
                    limit += 1
                }
            }
            if words.count > limit {
                return ChatCompletion.stripSuffixOverlap(String(t[..<words[limit - 1].endIndex]), suffix: suffix)
            }
        }
        return t
    }

    /// Apply the same editor rules to previews, final suggestions, alternatives and live model checks.
    static func displayText(_ raw: String, prefix: String, suffix: String = "", bundleID: String? = nil,
                            maxTokens: Int = Settings.maxTokens, knownWord: (String) -> Bool = { _ in false }) -> String {
        let cleaned = clean(raw, prefix: prefix, suffix: suffix, maxTokens: maxTokens)
        let text = ChatCompletion.matchTypography(cleaned, prefix: prefix, bundleID: bundleID)
        guard maxTokens == 0 else { return text }
        return ChatCompletion.stripSuffixOverlap(restOfWord(text, after: prefix, knownWord: knownWord), suffix: suffix)
    }

    /// "Current word only": the letters that finish the word being typed, or nothing if the caret isn't mid-word.
    /// Accepts system dictionary words plus user-approved custom vocabulary and learned terms.
    static func restOfWord(_ text: String, after prefix: String, knownWord: (String) -> Bool = { _ in false }) -> String {
        func part(_ c: Character) -> Bool { c.isLetter || c == "'" || c == "’" }
        let rest = String(text.prefix(while: part))
        let tail = String(prefix.reversed().prefix(while: part).reversed())
        guard tail.contains(where: \.isLetter), rest.last?.isLetter == true else { return "" }
        let word = (tail + rest).replacingOccurrences(of: "’", with: "'")
        return Spelling.isWord(word, in: prefix) || Spelling.isWord(word) || knownWord(word) ? rest : ""
    }

    // MARK: Labs: alternative words and synonyms

    static let alternativesPrompt = """
        You are an inline autocomplete engine suggesting 5 alternative continuations for text being typed at the cursor ‸.
        Rules:
        - You are the writer continuing their own sentence, NEVER replying to them.
        - Each option must append directly after the last word before ‸ to form a grammatically valid continuation.
        - Give 5 different options, each 1 to 3 words long, each starting with a different word.
        - Start in lowercase unless a new sentence begins. Match the language and tone.
        - Output one option per line: no numbering, no bullets, no quotes, no explanations.
        """
    static let synonymsPrompt = """
            You are a thesaurus. Give 5 words or short phrases that could replace the text marked with « » in the passage, \
            with the same meaning and the same grammatical form (tense, number, gender). One per line: no numbering, no quotes, \
            no explanations. Use the passage's language.
            """

    static func alternativesUserPrompt(place: String?, prefix: String, instruction: String? = nil) -> String {
        let cue = ChatCompletion.senderCue(for: prefix)
        let rule = instruction.map { "[Instructions for this app: \($0)]\n" } ?? ""
        return "[Writing in \(place ?? "an app")]\n\(rule)\n\(cue)Give 5 continuations after ‸:\n\(prefix)‸"
    }

    /// Apply the same checks as the inline suggestion. Different options may become identical after joining.
    static func alternativeOptions(_ items: [String], after prefix: String, suffix: String = "", current: String? = nil,
                                   bundleID: String? = nil, maxTokens: Int = Settings.maxTokens,
                                   knownWord: (String) -> Bool = { _ in false }) -> [String] {
        func key(_ text: String) -> String {
            text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        var seen = Set([key(current ?? "")]), options: [String] = []
        for item in items {
            let reply = continuingCase(item, after: prefix)
            let finished = ChatCompletion.finish(reply, cut: false, context: "", prefix: prefix, suffix: suffix)
            let option = displayText(finished, prefix: prefix, suffix: suffix, bundleID: bundleID,
                                     maxTokens: maxTokens, knownWord: knownWord)
            guard option.contains(where: \.isLetter), seen.insert(key(option)).inserted else { continue }
            options.append(option)
            if options.count == 5 { break }
        }
        return options
    }

    private let choices = ChoicesPanel()
    private enum ChoiceKind { case alternatives, synonyms(AX.Selection) }
    private var choiceKind: ChoiceKind?
    private var choiceTimer: DispatchWorkItem?
    private var choiceGeneration = 0

    private func closeChoices() {
        choiceGeneration += 1
        choiceTimer?.cancel()
        choiceTimer = nil
        llm.cancelList()
        choices.hide()
        choiceKind = nil
        updateInputMonitor()
    }

    /// After a short pause on the same suggestion, offer other ways to continue.
    private func scheduleAlternatives(for text: String) {
        choiceTimer?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.suggestion == text else { return }
            self.showAlternatives()
        }
        choiceTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1200), execute: w)
    }

    private func showAlternatives() {
        guard Settings.alternativesMode != 0, !isTemporarilyPaused, !isSecureInput(),
              let current = suggestion, overlay.isVisible, emoji == nil, fixDelete == nil,
              let origin = lastContext, let ctx = currentContext(matching: origin),
              ChatCompletion.signature(after: ctx.prefix, suffix: ctx.suffix, profile: "") == nil,
              ChatCompletion.amount(after: ctx.prefix, suffix: ctx.suffix) == nil,
              ChatCompletion.personalDetail(after: ctx.prefix, suffix: ctx.suffix, profile: "", context: "") == nil else { return }
        let limit = Settings.maxTokens(bundleID: ctx.bundleID, domain: ctx.domain)
        if limit == 0, ctx.prefix.last?.isLetter != true { return }
        let knownWord = vocabulary(for: ctx).word
        closeChoices()
        let gen = choiceGeneration
        let system = Controller.alternativesPrompt
        let user = Controller.alternativesUserPrompt(place: ctx.place, prefix: ctx.prefix,
                                                     instruction: Settings.instruction(for: ctx.bundleID, domain: ctx.domain))
        choiceKind = .alternatives
        llm.list(system: system, user: user, count: 6) { [weak self] items in
            DispatchQueue.main.async {
                guard let self, gen == self.choiceGeneration, Settings.alternativesMode != 0,
                      !self.isTemporarilyPaused, !self.isSecureInput(), self.suggestion == current,
                      self.currentContext(matching: ctx) != nil else { return }
                let options = Controller.alternativeOptions(items, after: ctx.prefix, suffix: ctx.suffix, current: current,
                                                            bundleID: ctx.bundleID, maxTokens: limit, knownWord: knownWord)
                guard !options.isEmpty else {
                    self.choiceKind = nil
                    return
                }
                self.choices.show(options, heading: "Other words", below: ctx.caretRect)
            }
        }
    }

    /// A selection may have just been made: look for one shortly (automatic synonyms only).
    private func scheduleSelectionCheck() {
        guard Settings.synonymsMode == 1, Settings.enabled, !isTemporarilyPaused, !isSecureInput() else { return }
        choiceTimer?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.showSynonyms() }
        choiceTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(selectionDelayMs), execute: w)
    }

    private func allowedSelection() -> AX.Selection? {
        guard Settings.enabled, Settings.synonymsMode != 0, !isTemporarilyPaused, !isSecureInput(),
              let sel = readSelection(),
              !SensitiveText.containsCredential(before: sel.before, selected: sel.selected, after: sel.after) else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(sel.element, &pid)
        guard isAllowed(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                        domain: sel.domain, isWebField: sel.isWebField) else { return nil }
        return sel
    }

    private func showSynonyms() {
        guard let sel = allowedSelection() else { return }
        dismiss()
        let gen = choiceGeneration
        let system = Controller.synonymsPrompt
        let user = "Passage: …\(sel.before)«\(sel.text)»\(sel.after)…\n\nReplace: \(sel.text)"
        choiceKind = .synonyms(sel)
        llm.list(system: system, user: user, count: 5) { [weak self] items in
            DispatchQueue.main.async {
                guard let self, gen == self.choiceGeneration else { return }
                let options = items.filter { $0.caseInsensitiveCompare(sel.text) != .orderedSame }
                guard !options.isEmpty, let current = self.allowedSelection(), sel.matches(current) else {
                    self.choiceKind = nil
                    return
                }
                self.choices.show(options.map { Controller.matchCase($0, to: sel.text) }, heading: "Synonyms", below: sel.rect)
                self.updateInputMonitor()
            }
        }
    }

    /// Mid-sentence, "Moving forward" → "moving forward" (only when the lowercase word exists, so "I" and names stay).
    static func continuingCase(_ option: String, after prefix: String) -> String {
        let end = prefix.trimmingCharacters(in: .whitespaces).last
        guard let end, !".!?\n:".contains(end), let first = option.first, first.isUppercase else { return option }
        let word = String(option.prefix { $0.isLetter || $0 == "'" || $0 == "’" })
        guard word != "I", !word.hasPrefix("I'"), !word.hasPrefix("I’"), word.count > 1 || word == "A",
              Spelling.isWord(word.lowercased()) else { return option }
        return option.prefix(1).lowercased() + option.dropFirst()
    }

    /// "Big" → "Large", "BIG" → "LARGE".
    static func matchCase(_ word: String, to original: String) -> String {
        if original.count > 1, original == original.uppercased(), original != original.lowercased() { return word.uppercased() }
        if let f = original.first, f.isUppercase { return word.prefix(1).uppercased() + word.dropFirst() }
        return word
    }

    private func currentChoice() -> ChoiceKind? {
        switch choiceKind {
        case .alternatives?:
            guard Settings.alternativesMode != 0, let origin = lastContext,
                  currentContext(matching: origin) != nil else { return nil }
            return .alternatives
        case .synonyms(let original)?:
            guard let current = allowedSelection(), original.matches(current) else { return nil }
            return .synonyms(current)
        case nil:
            return nil
        }
    }

    private func applyChoice(_ text: String) -> Bool {
        defer { dismiss() }
        switch currentChoice() {
        case .alternatives?: insertAccepted(text)
        case .synonyms(let selection)?: type(selection.replacing(with: text))
        case nil: return false
        }
        return true
    }

    func dismiss() {
        closeChoices()
        debounce?.cancel()
        debounce = nil
        verifyWork?.cancel()
        verifyWork = nil
        generation += 1
        llm.cancel()
        suggestion = nil
        countedAcceptance = false
        streamingTypedPrefix = ""
        pendingInsertions.removeAll()
        fixDelete = nil
        fixWord = nil
        fixTrailingSpace = false
        emoji = nil
        overlay.hide()
    }

    // MARK: Typo guard

    struct TypoMatch: Equatable {
        let word: String
        let fix: String?
        let deleteCount: Int
        let trailingSpace: Bool
    }

    /// The word being typed, if the caret is right after letters.
    static func currentWord(_ prefix: String) -> String? {
        let w = String(prefix.reversed().prefix { $0.isLetter }.reversed())
        return w.count >= 3 ? w : nil
    }

    /// Checks for a suspected typo either mid-word or right after a single trailing space.
    /// Words (and prefixes of words) learned in custom vocabulary or writing history are skipped.
    static func detectTypo(in prefix: String,
                           knownWord: (String) -> Bool = { Settings.recordWriting && History.shared.knowsWord($0) },
                           knownPrefix: (String) -> Bool = { _ in false }) -> TypoMatch? {
        if let word = currentWord(prefix) {
            guard !knownWord(word), !knownPrefix(word) else { return nil }
            guard let typo = checkTypo(word, in: prefix) else { return nil }
            return TypoMatch(word: word, fix: typo, deleteCount: word.count, trailingSpace: false)
        }
        // Finished word right before a single trailing space ("I will recieve ").
        guard prefix.hasSuffix(" "), !prefix.hasSuffix("  ") else { return nil }
        let beforeSpace = String(prefix.dropLast())
        guard let word = currentWord(beforeSpace), !knownWord(word) else { return nil }
        // Skip acronyms, camelCase, and mid-sentence capitalized proper nouns.
        guard word != word.uppercased(), word.dropFirst().allSatisfy(\.isLowercase) else { return nil }
        if word.first?.isUppercase == true {
            let prior = beforeSpace.dropLast(word.count).trimmingCharacters(in: .whitespaces)
            let startsSentence = prior.isEmpty || prior.last.map { ".!?\n".contains($0) } == true
            guard startsSentence else { return nil }
        }
        guard !Spelling.isWord(word, in: beforeSpace), !Spelling.isWord(word) else { return nil }
        let all = NSRange(location: 0, length: word.utf16.count)
        let sc = NSSpellChecker.shared
        let lang = Spelling.languages(for: beforeSpace).first ?? sc.language()
        guard let fix = sc.correction(forWordRange: all, in: word, language: lang, inSpellDocumentWithTag: 0),
              fix.caseInsensitiveCompare(word) != .orderedSame,
              !fix.contains(where: \.isWhitespace) else { return nil }
        return TypoMatch(word: word, fix: fix, deleteCount: word.count + 1, trailingSpace: true)
    }

    /// nil = looks fine; .some(fix) = suspected typo (fix may be nil if there's no good guess).
    /// nil: not a typo. .some(nil): a typo without a fix. `text` is what was typed, for its language: a Spanish
    /// half-word isn't an English typo ("mañan" can still become "mañana").
    static func checkTypo(_ word: String, in text: String) -> String?? {
        guard !Spelling.isWord(word, in: text), !Spelling.isWord(word) else { return nil }   // a word in any supported language
        // Misspelled as-is; fine if it can still grow into a real word in one of them.
        guard Spelling.completion(of: word, in: text) == nil else { return nil }
        let all = NSRange(location: 0, length: word.utf16.count)
        let sc = NSSpellChecker.shared
        return .some(sc.correction(forWordRange: all, in: word, language: Spelling.languages(for: text).first ?? sc.language(),
                                   inSpellDocumentWithTag: 0))
    }

    static var onBattery: Bool {
        guard let t = IOPSGetProvidingPowerSourceType(nil)?.takeRetainedValue() as String? else { return false }
        return t == kIOPMBatteryPowerKey
    }

    private func recordSentences(from ctx: FieldContext, accepted: Bool) {
        guard Settings.recordingAllowed(bundleID: ctx.bundleID, domain: ctx.domain, isWebField: ctx.isWebField),
              !ctx.isPractice else {
            tracker.reset()
            lastTrackedCaret = 0
            return
        }
        lastTrackedCaret = ctx.caretIndex
        for sentence in tracker.observe(ctx, accepted: accepted)
        where Settings.recordWithoutAccept || sentence.accepted {
            history.add(sentence.text, app: ctx.bundleID, domain: ctx.domain)
        }
    }

    private func updateContext(_ ctx: FieldContext, accepted: Bool = false) {
        lastContext = ctx
        recordSentences(from: ctx, accepted: accepted)
    }

    /// Confirms that synthetic keystrokes actually landed in the target editor before updating history or statistics.
    /// Checks trailing text so moving the caret past existing text cannot spoof a rejected insertion.
    static func didConfirmInsertion(origin: FieldContext, expected: FieldContext, inserted: String, in now: FieldContext) -> Bool {
        guard origin.sameField(as: now),
              now.trailingLength == expected.trailingLength,
              now.suffix == expected.suffix else { return false }
        if expected.matches(now) { return true }
        let extra = now.caretIndex - expected.caretIndex
        guard extra >= 0, extra <= 128 else { return false }
        let ns = now.rawPrefix as NSString
        guard extra <= ns.length else { return false }
        let beforeExtra = ns.substring(to: ns.length - extra)
        guard beforeExtra.hasSuffix(inserted) else { return false }
        let compareLen = min(beforeExtra.count, expected.rawPrefix.count)
        guard compareLen >= inserted.count else { return false }
        return beforeExtra.suffix(compareLen) == expected.rawPrefix.suffix(compareLen)
    }

    private func cancelPendingCommits() {
        commitWork?.cancel()
        commitWork = nil
        pendingCommits.removeAll()
        commitRetries = 0
    }

    private func scheduleCommitVerification() {
        commitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.verifyPendingCommits() }
        commitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(commitDelayMs), execute: work)
    }

    func verifyPendingCommits(using preRead: FieldContext? = nil) {
        guard !pendingCommits.isEmpty else { return }
        guard canAccessFields else {
            cancelPendingCommits()
            return
        }
        guard let now = preRead ?? readContext(),
              isAllowed(now.bundleID, domain: now.domain, isWebField: now.isWebField) else {
            if preRead == nil {
                commitWork?.cancel()
                commitWork = nil
                if commitRetries < Self.maxCommitRetries {
                    commitRetries += 1
                    scheduleCommitVerification()
                } else {
                    cancelPendingCommits()
                }
            }
            return
        }
        // Slow editor: the field still matches the state before we posted events.
        // Leave the timer intact when invoked via preRead; retry up to maxCommitRetries on timer ticks.
        if let first = pendingCommits.first, first.origin.matches(now) {
            if preRead == nil {
                commitWork?.cancel()
                commitWork = nil
                if commitRetries < Self.maxCommitRetries {
                    commitRetries += 1
                    scheduleCommitVerification()
                } else {
                    cancelPendingCommits()
                }
            }
            return
        }

        commitWork?.cancel()
        commitWork = nil
        let commits = pendingCommits
        var remaining: [PendingCommit] = []
        var confirmedAny = false
        var counts = Stats.Day()
        for commit in commits {
            if Self.didConfirmInsertion(origin: commit.origin, expected: commit.expected,
                                        inserted: commit.text, in: now) {
                confirmedAny = true
                switch commit.kind {
                case .completion(let firstOfCompletion):
                    // Never replay an older caret position into WritingTracker if newer typing already advanced it.
                    if commit.expected.caretIndex >= lastTrackedCaret {
                        recordSentences(from: commit.expected, accepted: true)
                    }
                    guard !commit.origin.isPractice else { continue }
                    if firstOfCompletion { Settings.accepted += 1 }
                    Settings.wordsAccepted += counts.record(commit.text, app: commit.origin.bundleID, startingCompletion: firstOfCompletion)
                case .fix:
                    guard !commit.origin.isPractice else { continue }
                    Settings.fixesApplied += 1
                case .emoji(let char):
                    guard !commit.origin.isPractice else { continue }
                    Settings.emojiInserted += 1
                    Emoji.recordUse(char)
                    counts.record(char, app: commit.origin.bundleID)
                }
            } else if commit.origin.matches(now) || !remaining.isEmpty {
                // Partial catch-up after rapid chained Tabs: keep still-pending later commits for retry.
                remaining.append(commit)
            }
        }
        if counts.chars > 0 { Stats.shared.record(counts) }
        pendingCommits = remaining
        if remaining.isEmpty {
            commitRetries = 0
        } else {
            if confirmedAny { commitRetries = 0 }
            if commitRetries < Self.maxCommitRetries {
                if !confirmedAny { commitRetries += 1 }
                scheduleCommitVerification()
            } else {
                cancelPendingCommits()
            }
        }
    }

    private func trackInsertion(_ text: String, from origin: FieldContext, to expected: FieldContext,
                                replacing replaced: String = "", kind: CommitKind) {
        // Only consecutive word accepts from this suggestion share one undo action.
        let record: AcceptanceRecord
        if case .completion(false) = kind, let previous = lastAcceptance, previous.replaced.isEmpty,
           previous.contextAfter.matches(origin) {
            record = AcceptanceRecord(id: previous.id, contextAfter: expected,
                                      inserted: previous.inserted + text, replaced: "")
        } else {
            record = AcceptanceRecord(id: UUID(), contextAfter: expected, inserted: text, replaced: replaced)
        }
        lastAcceptance = record
        commitRetries = 0
        pendingCommits.append(PendingCommit(acceptanceID: record.id, origin: origin, expected: expected,
                                            text: text, kind: kind))
        scheduleCommitVerification()
    }

    private func insertAccepted(_ text: String) {
        guard let ctx = lastContext else { return }
        pendingInsertions.append(ctx)
        type(text)
        let updated = ctx.inserting(text)
        lastContext = updated
        // Multiple Tab presses may accept parts of the same visible suggestion.
        let first = !countedAcceptance
        if first { countedAcceptance = true }
        trackInsertion(text, from: ctx, to: updated, kind: .completion(firstOfCompletion: first))
    }

    private func applyFix(delete n: Int, with text: String) {
        let addSpace = fixTrailingSpace
        guard let ctx = lastContext, ctx.canReplaceVisibleSuffix(n) else { return dismiss() }
        let inserted = addSpace ? text + " " : text
        dismiss()
        trackInsertion(inserted, from: ctx, to: ctx.replacingSuffix(n, with: inserted),
                       replacing: String(ctx.rawPrefix.suffix(n)), kind: .fix)
        deleteBackward(n)
        type(inserted)
        refill()
    }

    /// The suggestion was used up: ask for the next one as if the person had paused there. Typing in the
    /// meantime reschedules it. Keep at least 100 ms so the target editor finishes applying synthetic keystrokes.
    private func refill() { schedule(afterMs: min(max(Settings.debounceMs, 100), 150)) }

    private func acceptEmoji(_ item: Emoji.Item, delete n: Int) {
        guard let ctx = lastContext, ctx.canReplaceVisibleSuffix(n) else { return dismiss() }
        dismiss()
        trackInsertion(item.char, from: ctx, to: ctx.replacingSuffix(n, with: item.char),
                       replacing: String(ctx.rawPrefix.suffix(n)), kind: .emoji(char: item.char))
        deleteBackward(n)
        type(item.char)
    }

    @discardableResult
    func undoLastAcceptance() -> Bool {
        guard canAccessFields, let record = lastAcceptance else { return false }
        let shortenedBy = record.replaced.utf16.count - record.inserted.utf16.count
        guard let now = readContext(), record.contextAfter.matchesAfterReplacement(now, shortenedBy: shortenedBy),
              isAllowed(now.bundleID, domain: now.domain, isWebField: now.isWebField),
              now.rawPrefix.hasSuffix(record.inserted) else {
            lastAcceptance = nil
            return false
        }
        lastAcceptance = nil
        pendingCommits.removeAll { $0.acceptanceID == record.id }
        if pendingCommits.isEmpty { cancelPendingCommits() }
        dismiss()
        deleteBackward(record.inserted.count)
        if !record.replaced.isEmpty { type(record.replaced) }
        StatusHUD.shared.show("Undid Suggestion", symbol: "arrow.uturn.backward", accent: false)
        return true
    }

    private func postTab() {
        let src = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: 48, keyDown: down) else { continue }
            e.setIntegerValueField(.eventSourceUserData, value: syntheticMarker)
            e.flags = []
            postEvent(e)
        }
    }

    private func deleteBackward(_ n: Int) {
        let src = CGEventSource(stateID: .privateState)
        for _ in 0..<n {
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: 51, keyDown: down) else { continue }
                e.setIntegerValueField(.eventSourceUserData, value: syntheticMarker)
                e.flags = []
                postEvent(e)
            }
        }
    }

    // MARK: Accept

    private func advanceWidth(_ text: String, style: TextStyle?, lineHeight: CGFloat) -> CGFloat {
        let font = style?.font ?? NSFont.systemFont(ofSize: max(11, min(lineHeight * 0.8, 20)))
        return (text as NSString).size(withAttributes: [.font: font]).width
    }

    private func acceptWord(_ text: String) {
        let (word, rest) = Controller.splitWord(text, suffix: lastContext?.suffix ?? "")
        insertAccepted(word)
        guard !rest.trimmingCharacters(in: .whitespaces).isEmpty else {
            dismiss()
            return refill()
        }
        keepRemainder(rest, advancedBy: word, afterMs: 85, rescheduleOnMismatch: false)
    }

    /// What one press of the word key inserts, and what stays in the suggestion.
    static func splitWord(_ text: String, suffix: String = "") -> (word: String, rest: String) {
        // Leading whitespace, then a run of word characters (or, failing that, any non-space run).
        var idx = text.startIndex
        let isWordChar: (Character) -> Bool = { $0.isLetter || $0.isNumber || "'’-".contains($0) }
        while idx < text.endIndex, text[idx].isWhitespace { idx = text.index(after: idx) }
        if idx < text.endIndex, isWordChar(text[idx]) {
            while idx < text.endIndex, isWordChar(text[idx]) { idx = text.index(after: idx) }
        } else {
            while idx < text.endIndex, !text[idx].isWhitespace { idx = text.index(after: idx) }
        }
        // Mid-line acceptance must leave a boundary even after punctuation, decimals or identifiers.
        // Keep the entire adjacent token and its separator together when another word follows the caret.
        if suffix.first.map({ $0.isLetter || $0.isNumber || $0 == "_" }) == true {
            while idx < text.endIndex, !text[idx].isWhitespace { idx = text.index(after: idx) }
            if idx < text.endIndex { idx = text.index(after: idx) }
            return (String(text[..<idx]), String(text[idx...]))
        }
        if Settings.punctuationMode == 2 {
            while idx < text.endIndex, !text[idx].isWhitespace, !isWordChar(text[idx]) { idx = text.index(after: idx) }
        }
        if idx < text.endIndex, text[idx] == " ", Settings.includeTrailingSpace || text.index(after: idx) == text.endIndex {
            idx = text.index(after: idx)
        }
        return (String(text[..<idx]), String(text[idx...]))
    }

    private func accept(_ text: String) {
        // "Never" include trailing punctuation: keep it in the suggestion for another press.
        var take = text, rest = ""
        if Settings.punctuationMode == 0 {
            let punct = text.reversed().prefix { $0.isPunctuation && $0 != "'" && $0 != "’" }
            if punct.count < text.count { take = String(text.dropLast(punct.count)); rest = String(punct.reversed()) }
        }
        insertAccepted(take)
        guard !rest.isEmpty else {
            dismiss()
            return refill()
        }
        keepRemainder(rest, advancedBy: take, afterMs: 85, rescheduleOnMismatch: false)
    }

    /// Returns the remaining suggestion after typing `typed`, matching straight and curly quotes equivalently.
    static func advanceSuggestion(_ suggestion: String, typed: String) -> String? {
        guard !typed.isEmpty else { return nil }
        if suggestion.hasPrefix(typed) { return String(suggestion.dropFirst(typed.count)) }
        func norm(_ c: Character) -> String {
            String(String.UnicodeScalarView(c.unicodeScalars.map { s -> Unicode.Scalar in
                switch s {
                case "\u{2018}", "\u{2019}": return "'"
                case "\u{201C}", "\u{201D}": return "\""
                default: return s
                }
            }))
        }
        var idx = suggestion.startIndex
        for ch in typed {
            guard idx < suggestion.endIndex, norm(suggestion[idx]) == norm(ch) else { return nil }
            idx = suggestion.index(after: idx)
        }
        return String(suggestion[idx...])
    }

    private static func typedString(from event: CGEvent) -> String? {
        var count = 0
        event.keyboardGetUnicodeString(maxStringLength: 0, actualStringLength: &count, unicodeString: nil)
        guard count > 0, count <= 8 else { return nil }
        var buffer = [UniChar](repeating: 0, count: count)
        event.keyboardGetUnicodeString(maxStringLength: count, actualStringLength: &count, unicodeString: &buffer)
        let text = String(utf16CodeUnits: buffer, count: count)
        return text.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) } ? text : nil
    }

    private func advanceTypeAhead(typed: String, remainder: String) {
        guard let previous = lastContext else {
            dismiss()
            return schedule()
        }
        let expected = previous.inserting(typed)
        pendingInsertions.append(previous)
        lastContext = expected
        if overlay.isPreview {
            // Keep compatible in-flight generation running while the user types into the preview.
            streamingTypedPrefix += typed
            suggestion = remainder
            let dx = advanceWidth(typed, style: expected.style, lineHeight: expected.lineHeight)
            let isRTL = ChatCompletion.startsRightToLeft(typed) || ChatCompletion.startsRightToLeft(remainder)
            anchorRect.origin.x += isRTL ? -dx : dx
            let wrapped = isRTL
                ? (expected.fieldMinX.map { anchorRect.minX < $0 + 4 } ?? false)
                : (expected.fieldMaxX.map { anchorRect.minX > $0 - 4 } ?? false)
            if !wrapped {
                overlay.fieldStyle = expected.style
                overlay.fieldMaxX = expected.fieldMaxX
                overlay.show(remainder, at: anchorRect, provisional: true)
            } else {
                overlay.hide()
            }
            verifyWork?.cancel()
            let gen = generation
            let work = DispatchWorkItem { [weak self] in
                guard let self, gen == self.generation else { return }
                self.verifyWork = nil
                self.pendingInsertions.removeAll()
                guard let ctx = self.currentContext(matching: expected) else {
                    self.dismiss()
                    self.schedule()
                    return
                }
                self.verifyPendingCommits(using: ctx)
                self.updateContext(ctx)
                self.anchorRect = ctx.caretRect
                if let current = self.suggestion {
                    self.overlay.fieldStyle = ctx.style
                    self.overlay.fieldMaxX = ctx.fieldMaxX
                    self.overlay.show(current, at: ctx.caretRect, provisional: self.overlay.isPreview)
                }
            }
            verifyWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(typeAheadVerifyDelayMs), execute: work)
            return
        }
        keepRemainder(remainder, advancedBy: typed, afterMs: 35, rescheduleOnMismatch: true)
    }

    /// Keeps the remaining suggestion live without hiding the overlay between rapid keystrokes or Tab presses,
    /// then verifies against Accessibility and snaps to the true caret once the target app finishes updating.
    private func keepRemainder(_ rest: String, advancedBy inserted: String, afterMs: Int, rescheduleOnMismatch: Bool) {
        closeChoices()
        debounce?.cancel()
        debounce = nil
        verifyWork?.cancel()
        generation += 1
        let gen = generation
        llm.cancel()
        streamingTypedPrefix = ""
        fixDelete = nil
        fixWord = nil
        fixTrailingSpace = false
        emoji = nil
        suggestion = rest

        guard let expected = lastContext else { return dismiss() }
        let dx = advanceWidth(inserted, style: expected.style, lineHeight: expected.lineHeight)
        let isRTL = ChatCompletion.startsRightToLeft(inserted) || ChatCompletion.startsRightToLeft(rest)
        anchorRect.origin.x += isRTL ? -dx : dx
        let wrapped = isRTL
            ? (expected.fieldMinX.map { anchorRect.minX < $0 + 4 } ?? false)
            : (expected.fieldMaxX.map { anchorRect.minX > $0 - 4 } ?? false)
        if !wrapped {
            overlay.fieldStyle = expected.style
            overlay.fieldMaxX = expected.fieldMaxX
            overlay.show(rest, at: anchorRect)
        } else {
            overlay.hide()
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self, gen == self.generation, self.suggestion == rest else { return }
            self.verifyWork = nil
            self.pendingInsertions.removeAll()
            guard let ctx = self.currentContext(matching: expected) else {
                self.dismiss()
                if rescheduleOnMismatch { self.schedule() }
                return
            }
            self.verifyPendingCommits(using: ctx)
            if rescheduleOnMismatch {
                self.updateContext(ctx)
            } else {
                self.lastContext = ctx
            }
            self.anchorRect = ctx.caretRect
            self.overlay.fieldStyle = ctx.style
            self.overlay.fieldMaxX = ctx.fieldMaxX
            self.overlay.show(rest, at: ctx.caretRect)
            if Settings.alternativesMode == 1, Settings.maxTokens(bundleID: ctx.bundleID, domain: ctx.domain) != 0 {
                self.scheduleAlternatives(for: rest)
            }
        }
        verifyWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(afterMs), execute: work)
    }

    /// Keep a visible character together in one key event. For longer sequences, split only between Unicode scalars.
    static func typingChunks(_ text: String) -> [[UniChar]] {
        var result: [[UniChar]] = [], chunk: [UniChar] = []
        func append(_ units: String.UTF16View) {
            if chunk.count + units.count > 16 {
                result.append(chunk)
                chunk.removeAll(keepingCapacity: true)
            }
            chunk.append(contentsOf: units)
        }
        for character in text {
            let units = String(character).utf16
            if units.count <= 16 { append(units) }
            else { for scalar in character.unicodeScalars { append(String(scalar).utf16) } }
        }
        if !chunk.isEmpty { result.append(chunk) }
        return result
    }

    private func type(_ text: String) {
        let src = CGEventSource(stateID: .privateState)
        for chunk in Self.typingChunks(text) {
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) else { continue }
                e.setIntegerValueField(.eventSourceUserData, value: syntheticMarker)
                e.flags = []
                e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                postEvent(e)
            }
        }
    }
}
