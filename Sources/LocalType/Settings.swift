import Foundation
import ServiceManagement

extension Notification.Name {
    static let settingsChanged = Notification.Name("LocalTypeSettingsChanged")
}

/// Command-line checks and unit tests can change settings without writing a preferences file.
final class SessionPreferences: UserDefaults {
    private let lock = NSLock()
    private var values: [String: Any]
    private let fallback: UserDefaults?

    init(_ initial: [String: Any] = [:], fallback: UserDefaults? = nil) {
        values = initial
        self.fallback = fallback
        super.init(suiteName: nil)!
    }

    override func object(forKey key: String) -> Any? {
        lock.withLock { values[key] } ?? fallback?.object(forKey: key)
    }
    override func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
    override func removeObject(forKey key: String) { set(nil, forKey: key) }
}

enum Settings {
    static var preferences: UserDefaults = {
        guard CommandLine.arguments.dropFirst().first?.hasPrefix("--selftest") == true else { return .standard }
        let env = ProcessInfo.processInfo.environment
        guard env["LOCALTYPE_SUPPORT_DIR"] != nil, let model = env["LOCALTYPE_TEST_MODEL"] else {
            return SessionPreferences(fallback: .standard)
        }
        // The automated runner uses only its temporary model, synthetic profile and explicit command-line overrides.
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        return SessionPreferences(arguments.merging(["coreAIModel": model, "instructions": "My name is Alex.",
                                                     "pauseLowPower": false]) { given, _ in given })
    }()
    private static var d: UserDefaults { preferences }

    /// Validate stored values before converting lengths to Int32 or scheduling a delay.
    private static func integer(_ key: String, in range: ClosedRange<Int>, fallback: Int = 0) -> Int {
        let raw = d.object(forKey: key)
        guard let value = (raw as? Int) ?? (raw as? String).flatMap(Int.init),
              range.contains(value) else { return fallback }
        return value
    }

    static var enabled: Bool {
        get { (d.object(forKey: "enabled") == nil ? true : d.bool(forKey: "enabled")) }
        set { d.set(newValue, forKey: "enabled"); notify() }
    }
    /// The selected Core AI model file in LocalType's model directory.
    static var coreAIModel: String {
        get { d.string(forKey: "coreAIModel") ?? "" }
        set { d.set(newValue, forKey: "coreAIModel"); notify() }
    }
    /// Token budget for a completion; 0 = "current word only" (finish the word being typed, never the next one).
    static var maxTokens: Int {
        get { integer("maxTokens", in: 0...64, fallback: 12) }
        set { d.set(newValue, forKey: "maxTokens") }
    }
    static var currentWordOnly: Bool { maxTokens == 0 }
    static func currentWordOnly(bundleID: String?, domain: String? = nil) -> Bool {
        maxTokens(bundleID: bundleID, domain: domain) == 0
    }
    // Two extra tokens give the model room to finish the phrase when it repeats the start of the draft.
    // The Medium display limit still applies after the repeated words are removed.
    static let mediumGenerationLimit = 14
    static var effectiveMaxTokens: Int { effectiveMaxTokens(bundleID: nil, domain: nil) }

    static func maxTokens(bundleID: String?, domain: String? = nil) -> Int {
        if let domain, let match = matchDomain(domain, in: domainLengths), (0...64).contains(match.value) {
            return match.value
        }
        if let id = bundleID, let value = appLengths[id], (0...64).contains(value) {
            return value
        }
        return maxTokens
    }

    static func effectiveMaxTokens(bundleID: String?, domain: String? = nil) -> Int {
        let length = maxTokens(bundleID: bundleID, domain: domain)
        let n = length == 0 ? 5 : length
        if batteryShorter, Controller.onBattery { return max(4, n * 2 / 3) }
        return n == 12 ? mediumGenerationLimit : n
    }

    // Battery power
    /// On battery, suggestions appear only when asked for with the force-activate shortcut.
    static var batteryOnDemand: Bool {
        get { d.bool(forKey: "batteryOnDemand") }
        set { d.set(newValue, forKey: "batteryOnDemand") }
    }
    /// Model to use on battery (same naming as the current backend's model); "" = the usual one.
    static var batteryModel: String {
        get { d.string(forKey: "batteryModel") ?? "" }
        set { d.set(newValue, forKey: "batteryModel") }
    }
    static var batteryShorter: Bool {
        get { d.bool(forKey: "batteryShorter") }
        set { d.set(newValue, forKey: "batteryShorter") }
    }
    /// The battery model when it applies right now, else nil.
    static var batteryModelNow: String? {
        !batteryModel.isEmpty && Controller.onBattery ? batteryModel : nil
    }
    static var debounceMs: Int {
        get { integer("debounceMs", in: 0...60_000, fallback: 150) }
        set { d.set(newValue, forKey: "debounceMs") }
    }
    /// Free-form writing-style / language hint prepended to the prompt.
    static var instructions: String {
        get { d.string(forKey: "instructions") ?? "" }
        set { d.set(newValue, forKey: "instructions") }
    }
    /// 0 = inline ghost text in the field's own font, 1 = in a small bubble.
    static var suggestionStyle: Int {
        get { integer("suggestionStyle", in: 0...1) }
        set { d.set(newValue, forKey: "suggestionStyle") }
    }
    /// Floating button at the corner of the focused text field that opens LocalType's menu.
    static var showAccessoryButton: Bool {
        get { d.bool(forKey: "showAccessoryButton") }
        set { d.set(newValue, forKey: "showAccessoryButton"); notify() }
    }
    static var showMenuBarIcon: Bool {
        get { (d.object(forKey: "showMenuBarIcon") == nil ? true : d.bool(forKey: "showMenuBarIcon")) }
        set { d.set(newValue, forKey: "showMenuBarIcon"); notify() }
    }
    /// When false, completions are off everywhere except apps in `enabledApps`.
    static var enabledByDefault: Bool {
        get { (d.object(forKey: "enabledByDefault") == nil ? true : d.bool(forKey: "enabledByDefault")) }
        set { d.set(newValue, forKey: "enabledByDefault"); notify() }
    }
    /// Per-app rules: bundle ID → completions on/off. Apps without a rule follow `enabledByDefault`.
    static var appRules: [String: Bool] {
        get {
            if let r = d.dictionary(forKey: "appRules") as? [String: Bool] { return r }
            var r: [String: Bool] = [:]   // older builds kept two lists
            for id in d.stringArray(forKey: "disabledApps") ?? [] { r[id] = false }
            for id in d.stringArray(forKey: "enabledApps") ?? [] { r[id] = true }
            return r
        }
        set { d.set(newValue, forKey: "appRules"); notify() }
    }
    /// Credential and password-manager apps stay off by default unless explicitly enabled in App Settings.
    static let sensitiveBundleIDs: Set<String> = [
        "com.apple.Passwords",
        "com.apple.keychainaccess",
        "com.apple.SecurityAgent",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.dashlane.Dashlane",
        "com.lastpass.LastPass",
    ]
    /// Per-website rules (any browser): domain → on/off. A rule for "google.com" also covers "mail.google.com".
    static var domainRules: [String: Bool] {
        get { d.dictionary(forKey: "domainRules") as? [String: Bool] ?? [:] }
        set { d.set(newValue, forKey: "domainRules"); notify() }
    }
    /// Per-app custom writing instructions: bundle ID → instructions.
    static var appInstructions: [String: String] {
        get { d.dictionary(forKey: "appInstructions") as? [String: String] ?? [:] }
        set { d.set(newValue, forKey: "appInstructions"); notify() }
    }
    /// Per-website custom writing instructions: domain → instructions.
    static var domainInstructions: [String: String] {
        get { d.dictionary(forKey: "domainInstructions") as? [String: String] ?? [:] }
        set { d.set(newValue, forKey: "domainInstructions"); notify() }
    }
    /// Per-app screen context overrides: bundle ID → allowed/disallowed.
    static var appScreenRules: [String: Bool] {
        get { d.dictionary(forKey: "appScreenRules") as? [String: Bool] ?? [:] }
        set { d.set(newValue, forKey: "appScreenRules"); notify() }
    }
    /// Per-website screen context overrides: domain → allowed/disallowed.
    static var domainScreenRules: [String: Bool] {
        get { d.dictionary(forKey: "domainScreenRules") as? [String: Bool] ?? [:] }
        set { d.set(newValue, forKey: "domainScreenRules"); notify() }
    }
    /// Per-app completion length overrides: bundle ID → maxTokens (0, 6, 12, 32, 64).
    static var appLengths: [String: Int] {
        get { d.dictionary(forKey: "appLengths") as? [String: Int] ?? [:] }
        set { d.set(newValue, forKey: "appLengths"); notify() }
    }
    /// Per-website completion length overrides: domain → maxTokens (0, 6, 12, 32, 64).
    static var domainLengths: [String: Int] {
        get { d.dictionary(forKey: "domainLengths") as? [String: Int] ?? [:] }
        set { d.set(newValue, forKey: "domainLengths"); notify() }
    }
    /// Per-app history recording overrides: bundle ID → allowed/disallowed.
    static var appRecordRules: [String: Bool] {
        get { d.dictionary(forKey: "appRecordRules") as? [String: Bool] ?? [:] }
        set { d.set(newValue, forKey: "appRecordRules"); notify() }
    }
    /// Per-website history recording overrides: domain → allowed/disallowed.
    static var domainRecordRules: [String: Bool] {
        get { d.dictionary(forKey: "domainRecordRules") as? [String: Bool] ?? [:] }
        set { d.set(newValue, forKey: "domainRecordRules"); notify() }
    }
    static func canonicalHost(_ host: String) -> String {
        var h = host.lowercased()
        while h.hasSuffix(".") { h.removeLast() }
        if h.hasPrefix("www.") { h.removeFirst(4) }
        return h
    }

    static func isSensitive(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return sensitiveBundleIDs.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    private static func matchDomain<T>(_ host: String, in rules: [String: T]) -> (domain: String, value: T)? {
        var h = canonicalHost(host)
        while true {
            if let v = rules[h] { return (h, v) }
            guard let dot = h.firstIndex(of: "."), h[h.index(after: dot)...].contains(".") else { return nil }
            h = String(h[h.index(after: dot)...])
        }
    }
    /// The most specific website rule that covers `host`, if any.
    static func domainRule(for host: String) -> (domain: String, on: Bool)? {
        matchDomain(host, in: domainRules).map { ($0.domain, $0.value) }
    }
    /// The most specific website screen-context rule that covers `host`, if any.
    static func domainScreenRule(for host: String) -> (domain: String, on: Bool)? {
        matchDomain(host, in: domainScreenRules).map { ($0.domain, $0.value) }
    }
    /// The most specific website completion-length rule that covers `host`, if any (ignoring out-of-range stored values).
    static func domainLengthRule(for host: String) -> (domain: String, maxTokens: Int)? {
        var h = canonicalHost(host)
        while true {
            if let v = domainLengths[h], (0...64).contains(v) { return (h, v) }
            guard let dot = h.firstIndex(of: "."), h[h.index(after: dot)...].contains(".") else { return nil }
            h = String(h[h.index(after: dot)...])
        }
    }
    /// Effective fallback completion length if `removingDomain` is cleared from `domainLengths`.
    static func fallbackMaxTokens(bundleID: String?, removingDomain: String) -> Int {
        var h = canonicalHost(removingDomain)
        while let dot = h.firstIndex(of: "."), h[h.index(after: dot)...].contains(".") {
            h = String(h[h.index(after: dot)...])
            if let v = domainLengths[h], (0...64).contains(v) { return v }
        }
        return maxTokens(bundleID: bundleID, domain: nil)
    }
    /// The most specific website writing-recording rule that covers `host`, if any.
    static func domainRecordRule(for host: String) -> (domain: String, on: Bool)? {
        matchDomain(host, in: domainRecordRules).map { ($0.domain, $0.value) }
    }
    static var hasDomainCompletionExclusion: Bool { domainRules.values.contains(false) }

    static func allowed(bundleID: String?, domain: String? = nil, isWebField: Bool = false) -> Bool {
        if let id = bundleID, isSensitive(id), appRules[id] != true { return false }
        if isWebField && domain == nil && hasDomainCompletionExclusion { return false }
        if let domain, let r = domainRule(for: domain) { return r.on }
        if let id = bundleID, let on = appRules[id] { return on }
        return enabledByDefault
    }
    static var hasDomainScreenExclusion: Bool { domainScreenRules.values.contains(false) }
    static var hasDomainRecordingExclusion: Bool { domainRecordRules.values.contains(false) }

    /// An explicit screen exclusion also prevents sampling the field's background.
    /// Fails closed inside a web page when URL lookup fails and any website screen exclusion exists.
    static func screenRuleAllows(bundleID: String?, domain: String? = nil, isWebField: Bool = false) -> Bool {
        if let id = bundleID, isSensitive(id), appScreenRules[id] != true { return false }
        if isWebField && domain == nil && hasDomainScreenExclusion { return false }
        if let domain, let r = matchDomain(domain, in: domainScreenRules) { return r.value }
        if let id = bundleID, let on = appScreenRules[id] { return on }
        return true
    }
    static func screenAllowed(bundleID: String?, domain: String? = nil, isWebField: Bool = false) -> Bool {
        useScreen && screenRuleAllows(bundleID: bundleID, domain: domain, isWebField: isWebField)
    }
    /// Fails closed inside a web page when URL lookup fails and any website recording exclusion exists.
    static func recordingRuleAllows(bundleID: String?, domain: String? = nil, isWebField: Bool = false) -> Bool {
        if let id = bundleID, isSensitive(id), appRecordRules[id] != true { return false }
        if isWebField && domain == nil && hasDomainRecordingExclusion { return false }
        if let domain, let r = matchDomain(domain, in: domainRecordRules) { return r.value }
        if let id = bundleID, let on = appRecordRules[id] { return on }
        return true
    }
    static func recordingAllowed(bundleID: String?, domain: String? = nil, isWebField: Bool = false) -> Bool {
        recordWriting && recordingRuleAllows(bundleID: bundleID, domain: domain, isWebField: isWebField)
    }
    /// Most specific custom AI instruction for this website or app, trimmed to a single line.
    static func instruction(for bundleID: String?, domain: String? = nil) -> String? {
        func clean(_ raw: String?) -> String? {
            guard let raw else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: " ")
            return trimmed.isEmpty ? nil : trimmed
        }
        if let domain, let match = matchDomain(domain, in: domainInstructions), let text = clean(match.value) {
            return text
        }
        if let id = bundleID, let text = clean(appInstructions[id]) {
            return text
        }
        return nil
    }

    /// User-defined words (names, acronyms, domain terms) protected from typo fixes and offered as unfinished-word hints.
    static var customVocabulary: [String] {
        get { d.stringArray(forKey: "customVocabulary") ?? [] }
        set {
            var seen = Set<String>(), cleaned: [String] = []
            for raw in newValue {
                for piece in raw.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isNewline || $0.isWhitespace }) {
                    let word = piece.trimmingCharacters(in: CharacterSet(charactersIn: "'’-.,;:!?\"“”()[]"))
                    guard word.count >= 2, word.contains(where: \.isLetter) else { continue }
                    if seen.insert(word.lowercased()).inserted { cleaned.append(word) }
                }
            }
            d.set(cleaned, forKey: "customVocabulary")
        }
    }

    /// Custom words from the personal vocabulary list plus global and active per-app/website instructions.
    static func knownVocabulary(bundleID: String? = nil, domain: String? = nil) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for word in customVocabulary + instructionWords(bundleID: bundleID, domain: domain) {
            if seen.insert(word.lowercased()).inserted { out.append(word) }
        }
        return out
    }

    /// Custom words from global and active per-app/website instructions, preserving original casing.
    static func instructionWords(bundleID: String? = nil, domain: String? = nil) -> [String] {
        let combined = [instruction(for: bundleID, domain: domain), instructions]
            .compactMap { $0 }
            .joined(separator: "\n")
        guard !combined.isEmpty else { return [] }
        var seen = Set<String>(), out: [String] = []
        for raw in combined.split(whereSeparator: { !($0.isLetter || $0 == "'" || $0 == "’" || $0 == "-") }) {
            let word = raw.trimmingCharacters(in: CharacterSet(charactersIn: "'’-"))
            guard word.count >= 2, word.contains(where: \.isLetter) else { continue }
            if seen.insert(word.lowercased()).inserted { out.append(word) }
        }
        return out
    }
    /// Code editors and terminals keep straight ASCII quotes even when macOS Smart Quotes is enabled.
    static let codeBundleIDs: Set<String> = [
        "com.apple.dt.Xcode",
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92",   // Cursor
        "dev.zed.Zed",
        "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable",
        "com.sublimetext.4",
        "com.barebones.bbedit",
        "com.panic.Nova",
        "org.alacritty",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
    ]

    static func isCodeApp(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        if id.hasPrefix("com.jetbrains.") { return true }
        return codeBundleIDs.contains { $0.lowercased() == id }
    }

    static var matchSmartQuotes: Bool {
        get { d.object(forKey: "matchSmartQuotes") == nil ? true : d.bool(forKey: "matchSmartQuotes") }
        set { d.set(newValue, forKey: "matchSmartQuotes") }
    }

    static var systemSmartQuotesEnabled: Bool {
        guard let value = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["NSAutomaticQuoteSubstitutionEnabled"] as? Bool else {
            return true
        }
        return value
    }

    /// Suggest even when there is text after the caret on the same line.
    static var completeInside: Bool {
        get { (d.object(forKey: "completeInside") == nil ? false : d.bool(forKey: "completeInside")) }
        set { d.set(newValue, forKey: "completeInside"); notify() }
    }
    static var typoGuard: Bool {
        get { (d.object(forKey: "typoGuard") == nil ? true : d.bool(forKey: "typoGuard")) }
        set { d.set(newValue, forKey: "typoGuard") }
    }
    static var suggestFixes: Bool {
        get { (d.object(forKey: "suggestFixes") == nil ? true : d.bool(forKey: "suggestFixes")) }
        set { d.set(newValue, forKey: "suggestFixes") }
    }
    static var pauseOnBattery: Bool {
        get { (d.object(forKey: "pauseOnBattery") == nil ? false : d.bool(forKey: "pauseOnBattery")) }
        set { d.set(newValue, forKey: "pauseOnBattery") }
    }
    static var pauseLowPower: Bool {
        get { (d.object(forKey: "pauseLowPower") == nil ? true : d.bool(forKey: "pauseLowPower")) }
        set { d.set(newValue, forKey: "pauseLowPower") }
    }
    // Statistics (local only)
    static var shown: Int { get { d.integer(forKey: "statShown") } set { d.set(newValue, forKey: "statShown") } }
    static var accepted: Int { get { d.integer(forKey: "statAccepted") } set { d.set(newValue, forKey: "statAccepted") } }
    static var wordsAccepted: Int { get { d.integer(forKey: "statWords") } set { d.set(newValue, forKey: "statWords") } }
    static var fixesApplied: Int { get { d.integer(forKey: "statFixes") } set { d.set(newValue, forKey: "statFixes") } }
    static var emojiInserted: Int { get { d.integer(forKey: "statEmoji") } set { d.set(newValue, forKey: "statEmoji") } }
    static func resetStats() { shown = 0; accepted = 0; wordsAccepted = 0; fixesApplied = 0; emojiInserted = 0 }

    // Context / personalization
    /// Read the window you're typing in (screen capture + on-device text recognition) for context.
    static var useScreen: Bool {
        get { d.bool(forKey: "useScreen") }
        set { d.set(newValue, forKey: "useScreen"); notify() }
    }
    /// Sample the field's background with a tiny screenshot so suggestions match it (needs Screen Recording).
    static var matchAppearance: Bool {
        get { (d.object(forKey: "matchAppearance") == nil ? true : d.bool(forKey: "matchAppearance")) }
        set { d.set(newValue, forKey: "matchAppearance"); notify() }
    }
    // Labs
    /// Alternative words for the current suggestion: 0 = off, 1 = after a short pause, 2 = only with the shortcut.
    static var alternativesMode: Int {
        get { integer("alternativesMode", in: 0...2) }
        set { d.set(newValue, forKey: "alternativesMode") }
    }
    /// Synonyms for a selected word or phrase: 0 = off, 1 = automatically, 2 = only with the shortcut.
    static var synonymsMode: Int {
        get { integer("synonymsMode", in: 0...2) }
        set { d.set(newValue, forKey: "synonymsMode") }
    }
    /// Sync the typing history between Macs through iCloud Drive (end-to-end encrypted with a passphrase).
    static var syncHistory: Bool {
        get { d.bool(forKey: "syncHistory") }
        set {
            guard newValue != d.bool(forKey: "syncHistory") else { return }
            d.set(newValue, forKey: "syncHistory")
            Sync.update()
        }
    }
    /// ":name" suggests an emoji.
    static var emojiCompletion: Bool {
        get { (d.object(forKey: "emojiCompletion") == nil ? true : d.bool(forKey: "emojiCompletion")) }
        set { d.set(newValue, forKey: "emojiCompletion") }
    }
    /// Text emoticons like ":-)" or "<3" offer the matching emoji.
    static var emojiEmoticons: Bool {
        get { (d.object(forKey: "emojiEmoticons") == nil ? true : d.bool(forKey: "emojiEmoticons")) }
        set { d.set(newValue, forKey: "emojiEmoticons") }
    }
    /// 0 = neutral (yellow), 1…5 = light … dark.
    static var emojiSkinTone: Int {
        get { integer("emojiSkinTone", in: 0...5) }
        set { d.set(newValue, forKey: "emojiSkinTone") }
    }
    /// Also offer the neutral variant next to the preferred skin tone.
    static var emojiIncludeNeutral: Bool {
        get { d.bool(forKey: "emojiIncludeNeutral") }
        set { d.set(newValue, forKey: "emojiIncludeNeutral") }
    }
    /// 0 = gender-neutral, 1 = female, 2 = male (people emoji with separate variants).
    static var emojiGender: Int {
        get { integer("emojiGender", in: 0...2) }
        set { d.set(newValue, forKey: "emojiGender") }
    }
    /// How often each emoji was inserted; ranks frequent ones first.
    static var emojiUsage: [String: Int] {
        get { d.dictionary(forKey: "emojiUsage") as? [String: Int] ?? [:] }
        set { d.set(newValue, forKey: "emojiUsage") }
    }
    static var autoCheckUpdates: Bool {
        get { (d.object(forKey: "autoCheckUpdates") == nil ? true : d.bool(forKey: "autoCheckUpdates")) }
        set { d.set(newValue, forKey: "autoCheckUpdates") }
    }
    static var lastUpdateCheck: Date {
        get { d.object(forKey: "lastUpdateCheck") as? Date ?? .distantPast }
        set { d.set(newValue, forKey: "lastUpdateCheck") }
    }
    static var onboardingDone: Bool {
        get { d.bool(forKey: "onboardingDone") }
        set { d.set(newValue, forKey: "onboardingDone") }
    }
    static var useClipboard: Bool {
        get { d.bool(forKey: "useClipboard") }
        set { d.set(newValue, forKey: "useClipboard"); notify() }
    }
    static var recordWriting: Bool {
        get { d.bool(forKey: "recordWriting") }
        set {
            guard newValue != d.bool(forKey: "recordWriting") else { return }
            d.set(newValue, forKey: "recordWriting")
            Sync.update()
            notify()
        }
    }
    static var recordWithoutAccept: Bool {
        get { (d.object(forKey: "recordWithoutAccept") == nil ? true : d.bool(forKey: "recordWithoutAccept")) }
        set { d.set(newValue, forKey: "recordWithoutAccept"); notify() }
    }
    /// 0 = off … 1 = max (how many of your own past sentences are shown to the model).
    static var personalization: Double {
        get {
            guard let value = d.object(forKey: "personalization") as? Double, (0...1).contains(value) else { return 0.5 }
            return value
        }
        set { d.set(newValue, forKey: "personalization") }
    }
    // Shortcuts
    static var includeTrailingSpace: Bool {
        get { d.bool(forKey: "includeTrailingSpace") }
        set { d.set(newValue, forKey: "includeTrailingSpace") }
    }
    /// Trailing punctuation when accepting: 0 = never, 1 = only with the full completion, 2 = always.
    /// Punctuation left out stays in the suggestion, so another press inserts it.
    static var punctuationMode: Int {
        get { integer("punctuationMode", in: 0...2, fallback: d.bool(forKey: "includeTrailingPunct") ? 2 : 1) }
        set { d.set(newValue, forKey: "punctuationMode") }
    }
    /// true = Esc dismisses and pauses suggestions for a few seconds.
    static var escapePauses: Bool {
        get { (d.object(forKey: "escapePauses") == nil ? true : d.bool(forKey: "escapePauses")) }
        set { d.set(newValue, forKey: "escapePauses") }
    }
    private static func shortcut(_ key: String, _ def: Shortcut?) -> Shortcut? {
        if d.object(forKey: key) != nil { return Shortcut(d.string(forKey: key) ?? "") }
        return def
    }
    private static func setShortcut(_ key: String, _ v: Shortcut?) { d.set(v?.string ?? "", forKey: key) }
    static var keyAcceptAll: Shortcut? {
        get { shortcut("keyAcceptAll", Shortcut(code: 48, flags: .option, label: "⇥")) }
        set { setShortcut("keyAcceptAll", newValue) }
    }
    static var keyAcceptWord: Shortcut? {
        get { shortcut("keyAcceptWord", Shortcut(code: 48, flags: [], label: "⇥")) }
        set { setShortcut("keyAcceptWord", newValue) }
    }
    static var keyForce: Shortcut? {
        get { shortcut("keyForce", nil) }
        set { setShortcut("keyForce", newValue) }
    }
    static var keyToggleApp: Shortcut? {
        get { shortcut("keyToggleApp", nil) }
        set { setShortcut("keyToggleApp", newValue) }
    }
    static var keyAlternatives: Shortcut? {
        get { shortcut("keyAlternatives", nil) }
        set { setShortcut("keyAlternatives", newValue) }
    }
    static var keySynonyms: Shortcut? {
        get { shortcut("keySynonyms", nil) }
        set { setShortcut("keySynonyms", newValue) }
    }
    static var keyToggleGlobal: Shortcut? {
        get { shortcut("keyToggleGlobal", Shortcut(code: 8, flags: [.control, .option], label: "C")) }
        set { setShortcut("keyToggleGlobal", newValue) }
    }
    static var keyUndo: Shortcut? {
        get { shortcut("keyUndo", nil) }
        set { setShortcut("keyUndo", newValue) }
    }
    static var keyPassTab: Shortcut? {
        get { shortcut("keyPassTab", nil) }
        set { setShortcut("keyPassTab", newValue) }
    }

    static var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do { newValue ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
            catch { NSLog("Launch at login failed: \(error)") }
        }
    }

    private static func notify() {
        NotificationCenter.default.post(name: .settingsChanged, object: nil)
    }
}
