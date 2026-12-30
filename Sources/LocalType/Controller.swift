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
    private let postEvent: (CGEvent) -> Void

    init(llm: SuggestionSource = LLM(), readContext: (() -> FieldContext?)? = nil,
         readSelection: (() -> AX.Selection?)? = nil,
         isSecureInput: @escaping () -> Bool = { SecureInput.isEnabled },
         thermalState: @escaping () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
         postEvent: @escaping (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) }) {
        self.llm = llm
        self.contextReader = readContext
        self.selectionReader = readSelection
        self.isSecureInput = isSecureInput
        self.thermalState = thermalState
        self.postEvent = postEvent
        choices.onSelect = { [weak self] index in
            guard let self, self.choices.items.indices.contains(index) else { return }
            _ = self.applyChoice(self.choices.items[index])
        }
    }

    private func readContext() -> FieldContext? {
        if let contextReader { return contextReader() }
        return AX.readContext(allowing: isAllowed)
    }

    private func readSelection() -> AX.Selection? {
        if let selectionReader { return selectionReader() }
        return AX.readSelection(allowing: isAllowed)
    }
    private let overlay = Overlay()
    private var tap: CFMachPort?
    private var debounce: DispatchWorkItem?
    private var generation = 0
    private(set) var suggestion: String?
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
    // The target may still report a previous state during rapid Tab presses.
    private var pendingInsertions: [FieldContext] = []
    private struct AcceptanceRecord {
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
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                        options: .defaultTap, eventsOfInterest: mask,
                                        callback: { _, type, event, _ in
            Controller.shared.handle(type: type, event: event)
        }, userInfo: nil) else { return false }
        tap = t
        // Ask each app that comes to the front for its accessibility tree (needed by Chromium/Electron apps).
        if let front = NSWorkspace.shared.frontmostApplication { AX.enableAccessibility(for: front) }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { AX.enableAccessibility(for: app) }
            Controller.shared.resetWritingContext()
            ScreenContext.shared.screenMayHaveChanged()
            AX.invalidateDomainCache()
            Backdrop.invalidate()
        }
        let src = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == syntheticMarker {
            return Unmanaged.passUnretained(event)
        }
        if type == .leftMouseUp {   // a click or drag may have just selected a word (synonyms)
            if choices.isVisible, choices.contains(cgPoint: event.location) {
                return Unmanaged.passUnretained(event)
            }
            DispatchQueue.main.async { self.scheduleSelectionCheck() }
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
        guard Settings.enabled, !isTemporarilyPaused else { return Unmanaged.passUnretained(event) }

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
            let digits: [Int64: Int] = [18: 1, 19: 2, 20: 3, 21: 4, 23: 5]
            if flags.isEmpty, let n = digits[code], n <= choices.items.count {
                // A stale menu must not swallow a digit meant for the new field.
                if applyChoice(choices.items[n - 1]) { return nil }
            }
            if flags.isEmpty, code == 125 || code == 126 {
                choices.moveSelection(delta: code == 125 ? 1 : -1)
                return nil
            }
            if let idx = choices.selectedIndex, choices.items.indices.contains(idx) {
                let confirm = (flags.isEmpty && (code == 36 || code == 76))
                    || Settings.keyAcceptWord?.matches(code: code, cgFlags: cg) == true
                    || Settings.keyAcceptAll?.matches(code: code, cgFlags: cg) == true
                if confirm, applyChoice(choices.items[idx]) { return nil }
            }
            if code == 53 && flags.isEmpty {
                closeChoices()
                return nil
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
        let isAcceptWord = Settings.keyAcceptWord?.matches(code: code, cgFlags: cg) == true
        let isAcceptAll = Settings.keyAcceptAll?.matches(code: code, cgFlags: cg) == true
        // A field may have changed without a click or keystroke. Recheck before deleting any user text.
        if suggestion != nil, isAcceptWord || isAcceptAll {
            guard overlay.isVisible, let origin = lastContext, let now = readContext(),
                  isAllowed(now.bundleID, domain: now.domain),
                  origin.matches(now) || pendingInsertions.contains(where: { $0.matches(now) }) else {
                dismiss()
                return Unmanaged.passUnretained(event)
            }
        }
        if let e = emoji {
            if isAcceptWord || isAcceptAll {
                acceptEmoji(e.items[e.index], delete: e.delete)
                return nil
            }
            // ↓ / ↑ step through the other matches; arrows reach the app again once the emoji is gone.
            if e.items.count > 1, flags.isEmpty, code == 125 || code == 126 {
                let next = (e.index + (code == 125 ? 1 : e.items.count - 1)) % e.items.count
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
            if code == 53 && flags.isEmpty {   // Esc: clear the suggestion; the app doesn't see this press
                if let dismissedTypo = fixWord { ignoredSessionTypos.insert(dismissedTypo.lowercased()) }
                dismiss()
                if Settings.escapePauses { pausedUntil = Date().addingTimeInterval(5) }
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

    private var pausedUntil = Date.distantPast
    private(set) var globalPauseUntil = Date.distantPast
    private var globalResumeWork: DispatchWorkItem?
    private var overrides: [String: (enabled: Bool, until: Date)] = [:]

    var isTemporarilyPaused: Bool { globalPauseUntil > Date() }

    func pauseGlobally(for seconds: TimeInterval) {
        globalResumeWork?.cancel()
        guard seconds > 0 else { resumeGlobalPause(); return }
        globalPauseUntil = Date().addingTimeInterval(seconds)
        dismiss()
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

    func isAllowed(_ bundleID: String?, domain: String? = nil) -> Bool {
        if let id = bundleID, let o = overrides[id] {
            if o.until > Date() {
                if let domain, Settings.domainRule(for: domain)?.on == false { return false }
                return o.enabled
            }
            overrides[id] = nil
        }
        return Settings.allowed(bundleID: bundleID, domain: domain)
    }

    func temporaryOverride(for bundleID: String?) -> Bool? {
        guard let id = bundleID, let o = overrides[id] else { return nil }
        if o.until > Date() { return o.enabled }
        overrides[id] = nil
        return nil
    }

    func clearOverride(for bundleID: String?) {
        guard let id = bundleID else { return }
        overrides[id] = nil
    }

    private func toggleCurrentAppTemporarily() {
        guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier else { return }
        let next = !isAllowed(id)
        overrides[id] = (enabled: next, until: Date().addingTimeInterval(300))
        resetWritingContext()
        ScreenContext.shared.screenMayHaveChanged()
        Backdrop.invalidate()
        let name = app.localizedName ?? "this app"
        StatusHUD.shared.show(next ? "Enabled in \(name) (5 min)" : "Paused in \(name) (5 min)",
                              symbol: next ? "checkmark.circle" : "pause.circle",
                              accent: next)
    }

    // MARK: Suggest

    private func schedule(afterMs ms: Int = Settings.debounceMs) {
        debounce?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.trigger() }
        debounce = w
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms), execute: w)
    }

    private var lastContext: FieldContext?
    private var tracker = WritingTracker()

    func resetWritingContext() {
        dismiss()
        tracker.reset()
        lastContext = nil
        lastAcceptance = nil
    }

    /// Check the field, its contents and current rules again after asynchronous work.
    private func currentContext(matching expected: FieldContext) -> FieldContext? {
        guard Settings.enabled, let now = readContext(), expected.matches(now),
              isAllowed(now.bundleID, domain: now.domain) else { return nil }
        return now
    }

    func trigger(force: Bool = false) {
        guard !isSecureInput() else {
            resetWritingContext()
            return
        }
        guard !isTemporarilyPaused || force else {
            resetWritingContext()
            return
        }
        guard Date() >= pausedUntil || force else { return }
        guard Settings.enabled, let ctx = readContext(), isAllowed(ctx.bundleID, domain: ctx.domain) else {
            resetWritingContext()
            return
        }
        generation += 1
        let gen = generation
        overlay.fieldStyle = ctx.style
        overlay.coverText = ctx.hasTextAfter
        overlay.coverUntilX = ctx.textAfterMaxX
        overlay.fieldMaxX = ctx.fieldMaxX
        overlay.backdrop = nil
        let windowTitle = ctx.isPractice ? nil : AX.windowTitle(of: ctx.element)
        if Settings.matchAppearance, !ctx.isPractice, Settings.screenRuleAllows(bundleID: ctx.bundleID, domain: ctx.domain) {
            // Strip to the right of the caret, where the suggestion will go; sampled while the model works.
            let p = ctx.caretPoint
            Backdrop.sample(CGRect(x: p.x + 1, y: p.y - ctx.lineHeight / 2, width: 160, height: ctx.lineHeight),
                            pid: ctx.pid, title: windowTitle) { [weak self] c in
                guard let self, gen == self.generation, let c else { return }
                self.overlay.backdrop = c
                self.overlay.refresh()
            }
        }
        updateContext(ctx)

        if Settings.emojiCompletion {
            if Settings.emojiEmoticons, let (item, length) = Emoji.emoticon(in: ctx.prefix) {
                emoji = ([item], 0, length, ctx.caretRect)
                suggestion = item.char
                anchorRect = ctx.caretRect
                overlay.showEmoji([item], selected: 0, at: ctx.caretRect)
                return
            }
            if let (q, length) = Emoji.query(in: ctx.prefix) {
                let items = Emoji.search(q)
                if !items.isEmpty {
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

        if Settings.typoGuard {
            let knownVocab = Set(Settings.knownVocabulary(bundleID: ctx.bundleID, domain: ctx.domain).map { $0.lowercased() })
            let isKnown: (String) -> Bool = { word in
                let lower = word.lowercased()
                return self.ignoredSessionTypos.contains(lower) || knownVocab.contains(lower)
                    || (Settings.recordWriting && History.shared.knowsWord(word))
            }
            if let match = Controller.detectTypo(in: ctx.prefix, knownWord: isKnown) {
                if Settings.suggestFixes, let fix = match.fix {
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
        guard Settings.screenAllowed(bundleID: ctx.bundleID, domain: ctx.domain), !ctx.isPractice else {
            return suggest(ctx, screen: nil, generation: gen)
        }
        // A new capture after a click, another tab or a sent message takes ~0.2 s: worth the wait, rather than a
        // suggestion about what was on screen before.
        let field = AX.fieldFrame(of: ctx.element)
        ScreenContext.shared.prepare(pid: ctx.pid, caret: ctx.caretPoint, title: windowTitle, timeout: 0.5) { [weak self] in
            guard let self, gen == self.generation else { return }
            let screen = ScreenContext.shared.text(pid: ctx.pid, caret: ctx.caretPoint, title: windowTitle, field: field, excluding: ctx.prefix)
            self.suggest(ctx, screen: screen, generation: gen)
        }
    }

    private func suggest(_ ctx: FieldContext, screen: String?, generation gen: Int) {
        var displayed = false
        var finished = false
        func show(_ raw: String?, final: Bool) {
            guard gen == generation, !finished else { return }
            finished = final
            var text = raw.map { Controller.clean($0, prefix: ctx.prefix, suffix: ctx.suffix) } ?? ""
            text = ChatCompletion.matchTypography(text, prefix: ctx.prefix, bundleID: ctx.bundleID)
            if Settings.currentWordOnly {
                text = ChatCompletion.stripSuffixOverlap(Controller.restOfWord(text, after: ctx.prefix), suffix: ctx.suffix)
            }
            guard !text.isEmpty, let now = currentContext(matching: ctx) else {
                if final && displayed { dismiss() }
                return
            }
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
            if final && Settings.alternativesMode == 1 { scheduleAlternatives(for: text) }
        }
        let preview: ((String) -> Void)? = Settings.currentWordOnly ? nil : { text in
            DispatchQueue.main.async { show(text, final: false) }
        }
        llm.complete(for: ctx, screen: screen, preview: preview) { raw in
            DispatchQueue.main.async { show(raw, final: true) }
        }
    }

    // At the Medium limit, avoid separating an article, possessive or preposition from the word that follows.
    static let phraseStarts: Set<String> = [
        "a", "an", "the", "my", "our", "your", "their", "his", "her", "its", "next",
        "at", "by", "from", "to", "in", "on", "of", "for", "with", "about", "behind",
        "el", "la", "los", "las", "un", "una", "unos", "unas", "mi", "mis", "tu", "tus", "su", "sus",
        "al", "de", "del", "en", "con", "por", "para", "sobre",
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
                if phraseStarts.contains(words[limit - 1].lowercased()) {
                    // Keep "hearing from you". If the next word still needs a noun, stop before "behind the".
                    limit += phraseStarts.contains(words[limit].lowercased()) ? -1 : 1
                }
            }
            if words.count > limit {
                return ChatCompletion.stripSuffixOverlap(String(t[..<words[limit - 1].endIndex]), suffix: suffix)
            }
        }
        return t
    }

    /// "Current word only": the letters that finish the word being typed, or nothing if the caret isn't mid-word.
    /// Only real words: this mode is spelling help, so a garbled completion is worse than none.
    static func restOfWord(_ text: String, after prefix: String) -> String {
        func part(_ c: Character) -> Bool { c.isLetter || c == "'" || c == "’" }
        let rest = String(text.prefix(while: part))
        let tail = String(prefix.reversed().prefix(while: part).reversed())
        guard tail.contains(where: \.isLetter), rest.last?.isLetter == true else { return "" }
        let word = (tail + rest).replacingOccurrences(of: "’", with: "'")
        return Spelling.isWord(word) ? rest : ""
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
    static func alternativeOptions(_ items: [String], after prefix: String, suffix: String = "", current: String? = nil) -> [String] {
        func key(_ text: String) -> String {
            text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        var seen = Set([key(current ?? "")]), options: [String] = []
        for item in items {
            let reply = continuingCase(item, after: prefix)
            let option = ChatCompletion.finish(reply, cut: false, context: "", prefix: prefix, suffix: suffix)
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
        guard Settings.alternativesMode != 0, let current = suggestion, overlay.isVisible, emoji == nil, fixDelete == nil,
              let origin = lastContext, let ctx = currentContext(matching: origin),
              ChatCompletion.signature(after: ctx.prefix, suffix: ctx.suffix, profile: "") == nil,
              ChatCompletion.amount(after: ctx.prefix, suffix: ctx.suffix) == nil,
              ChatCompletion.personalDetail(after: ctx.prefix, suffix: ctx.suffix, profile: "", context: "") == nil else { return }
        closeChoices()
        let gen = choiceGeneration
        let system = Controller.alternativesPrompt
        let user = Controller.alternativesUserPrompt(place: ctx.place, prefix: ctx.prefix,
                                                     instruction: Settings.instruction(for: ctx.bundleID, domain: ctx.domain))
        choiceKind = .alternatives
        llm.list(system: system, user: user, count: 6) { [weak self] items in
            DispatchQueue.main.async {
                guard let self, gen == self.choiceGeneration, Settings.alternativesMode != 0, self.suggestion == current,
                      self.currentContext(matching: ctx) != nil else { return }
                let options = Controller.alternativeOptions(items, after: ctx.prefix, suffix: ctx.suffix, current: current)
                guard !options.isEmpty else { return }
                self.choices.show(options, heading: "Other words", below: ctx.caretRect)
            }
        }
    }

    /// A selection may have just been made: look for one shortly (automatic synonyms only).
    private func scheduleSelectionCheck() {
        guard Settings.synonymsMode == 1, Settings.enabled else { return }
        choiceTimer?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.showSynonyms() }
        choiceTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(700), execute: w)
    }

    private func allowedSelection() -> AX.Selection? {
        guard Settings.enabled, Settings.synonymsMode != 0, let sel = readSelection() else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(sel.element, &pid)
        guard isAllowed(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, domain: sel.domain) else { return nil }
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
                guard !options.isEmpty, let current = self.allowedSelection(), sel.matches(current) else { return }
                self.choices.show(options.map { Controller.matchCase($0, to: sel.text) }, heading: "Synonyms", below: sel.rect)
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

    private func applyChoice(_ text: String) -> Bool {
        defer { dismiss() }
        switch choiceKind {
        case .alternatives?:
            guard Settings.alternativesMode != 0, let origin = lastContext, currentContext(matching: origin) != nil else { return false }
            insertAccepted(text)
        case .synonyms(let original)?:
            guard let current = allowedSelection(), original.matches(current) else { return false }
            type(current.replacing(with: text))
        case nil:
            return false
        }
        return true
    }

    func dismiss() {
        closeChoices()
        debounce?.cancel()
        verifyWork?.cancel()
        verifyWork = nil
        generation += 1
        llm.cancel()
        suggestion = nil
        countedAcceptance = false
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
    /// Words learned in the user's writing history are skipped.
    static func detectTypo(in prefix: String, knownWord: (String) -> Bool = { Settings.recordWriting && History.shared.knowsWord($0) }) -> TypoMatch? {
        if let word = currentWord(prefix) {
            guard !knownWord(word) else { return nil }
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
        guard !Spelling.isWord(word) else { return nil }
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
        guard !Spelling.isWord(word) else { return nil }   // a word in any of the user's languages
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

    private func updateContext(_ ctx: FieldContext, accepted: Bool = false) {
        lastContext = ctx
        guard Settings.recordWriting, !ctx.isPractice else {
            tracker.reset()
            return
        }
        for sentence in tracker.observe(ctx, accepted: accepted)
        where Settings.recordWithoutAccept || sentence.accepted {
            History.shared.add(sentence.text, app: ctx.bundleID)
        }
    }

    private func insertAccepted(_ text: String) {
        guard let ctx = lastContext else { return }
        pendingInsertions.append(ctx)
        type(text)
        let updated = ctx.inserting(text)
        if let prev = lastAcceptance, prev.replaced.isEmpty, prev.contextAfter.matches(ctx) {
            lastAcceptance = AcceptanceRecord(contextAfter: updated, inserted: prev.inserted + text, replaced: "")
        } else {
            lastAcceptance = AcceptanceRecord(contextAfter: updated, inserted: text, replaced: "")
        }
        // Process final punctuation now, even if the user never types another key.
        updateContext(updated, accepted: true)
        guard !ctx.isPractice else { return }
        // Multiple Tab presses may accept parts of the same visible suggestion.
        let first = !countedAcceptance
        if first {
            Settings.accepted += 1
            countedAcceptance = true
        }
        Settings.wordsAccepted += Stats.wordCount(text)
        Stats.shared.record(text, app: ctx.bundleID, startingCompletion: first)
    }

    private func applyFix(delete n: Int, with text: String) {
        let addSpace = fixTrailingSpace
        let ctx = lastContext
        let inserted = addSpace ? text + " " : text
        dismiss()
        if let ctx {
            let replaced = String(ctx.prefix.suffix(min(n, ctx.prefix.count)))
            lastAcceptance = AcceptanceRecord(contextAfter: ctx.replacingSuffix(n, with: inserted),
                                              inserted: inserted, replaced: replaced)
        }
        if ctx?.isPractice == false { Settings.fixesApplied += 1 }
        deleteBackward(n)
        type(inserted)
        refill()
    }

    /// The suggestion was used up: ask for the next one as if the person had paused there. Typing in the
    /// meantime reschedules it. At least 150 ms, so the app has applied the inserted text before it's read back.
    private func refill() { schedule(afterMs: max(Settings.debounceMs, 150)) }

    private func acceptEmoji(_ item: Emoji.Item, delete n: Int) {
        let ctx = lastContext
        dismiss()
        if let ctx {
            let replaced = String(ctx.prefix.suffix(min(n, ctx.prefix.count)))
            lastAcceptance = AcceptanceRecord(contextAfter: ctx.replacingSuffix(n, with: item.char),
                                              inserted: item.char, replaced: replaced)
        }
        if ctx?.isPractice == false {
            Settings.emojiInserted += 1
            Emoji.recordUse(item.char)
        }
        deleteBackward(n)
        type(item.char)
        if let ctx, !ctx.isPractice { Stats.shared.record(item.char, app: ctx.bundleID) }
    }

    @discardableResult
    func undoLastAcceptance() -> Bool {
        guard let record = lastAcceptance else { return false }
        guard let now = readContext(), record.contextAfter.matches(now) else {
            lastAcceptance = nil
            return false
        }
        lastAcceptance = nil
        dismiss()
        deleteBackward(record.inserted.count)
        if !record.replaced.isEmpty { type(record.replaced) }
        StatusHUD.shared.show("Undid Suggestion", symbol: "arrow.uturn.backward", accent: false)
        return true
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
        if Settings.punctuationMode == 2 {
            while idx < text.endIndex, !text[idx].isWhitespace, !isWordChar(text[idx]) { idx = text.index(after: idx) }
        }
        // A user can stop after any Tab. Keep each word separated from text already in the field.
        let needsSpace = suffix.first.map { $0.isLetter || $0.isNumber } ?? false
        if idx < text.endIndex, text[idx] == " ", needsSpace || Settings.includeTrailingSpace || text.index(after: idx) == text.endIndex {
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
        func norm(_ c: Character) -> Character {
            switch c {
            case "’", "‘": return "'"
            case "“", "”": return "\""
            default: return c
            }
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
        pendingInsertions.append(previous)
        lastContext = previous.inserting(typed)
        keepRemainder(remainder, advancedBy: typed, afterMs: 35, rescheduleOnMismatch: true)
    }

    /// Keeps the remaining suggestion live without hiding the overlay between rapid keystrokes or Tab presses,
    /// then verifies against Accessibility and snaps to the true caret once the target app finishes updating.
    private func keepRemainder(_ rest: String, advancedBy inserted: String, afterMs: Int, rescheduleOnMismatch: Bool) {
        closeChoices()
        debounce?.cancel()
        verifyWork?.cancel()
        generation += 1
        let gen = generation
        llm.cancel()
        fixDelete = nil
        fixWord = nil
        fixTrailingSpace = false
        emoji = nil
        suggestion = rest

        guard let expected = lastContext else { return dismiss() }
        let dx = advanceWidth(inserted, style: expected.style, lineHeight: expected.lineHeight)
        anchorRect.origin.x += dx
        let wrapped = expected.fieldMaxX.map { anchorRect.minX > $0 - 4 } ?? false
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
            if rescheduleOnMismatch {
                self.updateContext(ctx)
            } else {
                self.lastContext = ctx
            }
            self.anchorRect = ctx.caretRect
            self.overlay.fieldStyle = ctx.style
            self.overlay.fieldMaxX = ctx.fieldMaxX
            self.overlay.show(rest, at: ctx.caretRect)
            if Settings.alternativesMode == 1 { self.scheduleAlternatives(for: rest) }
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
