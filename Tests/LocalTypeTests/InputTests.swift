import AppKit
import XCTest
@testable import LocalType

final class InputTests: IsolatedSettingsTestCase {
    func testTypingNeverSplitsAnEmojiOrCombiningSequenceAcrossKeyEvents() throws {
        XCTAssertTrue(Controller.typingChunks("").isEmpty)
        for glyph in ["👋🏽", "🚀", "🇪🇸", "👩‍💻", "👨‍👩‍👧‍👦", "e\u{301}"] {
            for offset in 0...16 {
                let text = String(repeating: "a", count: offset) + glyph + " mañana"
                let chunks = Controller.typingChunks(text)
                XCTAssertTrue(chunks.allSatisfy { (1...16).contains($0.count) })
                let parts = try chunks.map { try XCTUnwrap(String(validating: $0, as: UTF16.self)) }
                XCTAssertTrue(parts.contains { $0.contains(glyph) })
                XCTAssertEqual(parts.joined().utf16.map { $0 }, Array(text.utf16))
            }
        }
        let oversized = "🚀" + String(repeating: "\u{301}", count: 40)
        let chunks = Controller.typingChunks(oversized)
        XCTAssertTrue(chunks.allSatisfy { (1...16).contains($0.count) })
        XCTAssertEqual(chunks.flatMap { $0 }, Array(oversized.utf16))
    }

    func testShortcutsRoundTripAndMatchOnlyTheirModifiers() throws {
        let key = Shortcut(code: 48, flags: [.control, .option, .capsLock], label: "⇥")
        XCTAssertEqual(try XCTUnwrap(Shortcut(key.string)), key)
        XCTAssertEqual(key.display, "⌃⌥⇥")
        XCTAssertTrue(key.matches(code: 48, cgFlags: [.maskControl, .maskAlternate, .maskAlphaShift]))
        XCTAssertFalse(key.matches(code: 48, cgFlags: [.maskControl, .maskAlternate, .maskShift]))
        XCTAssertFalse(key.matches(code: 49, cgFlags: [.maskControl, .maskAlternate]))
        XCTAssertNil(Shortcut("invalid"))
        XCTAssertNil(Shortcut("48|abc|Tab"))
        XCTAssertEqual(Shortcut("42|0||")?.label, "|")
    }

    @MainActor
    func testChangingShortcutRecorderAndClosingSettingsReleaseTheKeyboard() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let first = ShortcutRecorder(), second = ShortcutRecorder()
        window.contentView?.addSubview(first)
        window.contentView?.addSubview(second)
        first.performClick(nil)
        XCTAssertTrue(ShortcutRecorder.isRecording)
        XCTAssertEqual(first.title, "Press keys…")
        second.performClick(nil)
        XCTAssertEqual(first.title, "Record Shortcut")
        XCTAssertEqual(second.title, "Press keys…")
        second.removeFromSuperview()
        XCTAssertFalse(ShortcutRecorder.isRecording)
        first.performClick(nil)
        window.close()
        XCTAssertFalse(ShortcutRecorder.isRecording)

        first.performClick(nil)
        XCTAssertTrue(ShortcutRecorder.isRecording)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertFalse(ShortcutRecorder.isRecording)

        first.performClick(nil)
        XCTAssertTrue(ShortcutRecorder.isRecording)
        NotificationCenter.default.post(name: NSWindow.willMiniaturizeNotification, object: window)
        XCTAssertFalse(ShortcutRecorder.isRecording)

        first.performClick(nil)
        XCTAssertTrue(ShortcutRecorder.isRecording)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        XCTAssertFalse(ShortcutRecorder.isRecording)
        XCTAssertEqual(first.title, "Record Shortcut")
    }

    @MainActor
    func testShortcutParsingMasksFlagsLabelsFunctionKeysAndRequiresModifiersWhenConfigured() throws {
        _ = NSApplication.shared
        // Stray non-modifier bits in persisted flags must be masked out so matching still works.
        let parsed = try XCTUnwrap(Shortcut("8|\(NSEvent.ModifierFlags([.control, .option, .numericPad, .capsLock]).rawValue)|C"))
        XCTAssertEqual(parsed.flags, NSEvent.ModifierFlags([.control, .option]).rawValue)
        XCTAssertTrue(parsed.matches(code: 8, cgFlags: [.maskControl, .maskAlternate]))

        XCTAssertEqual(Shortcut.label(for: 96, charactersIgnoringModifiers: "\u{F708}"), "F5")
        XCTAssertEqual(Shortcut.label(for: 117, charactersIgnoringModifiers: "\u{F728}"), "⌦")
        XCTAssertEqual(Shortcut.label(for: 115, charactersIgnoringModifiers: "\u{F729}"), "↖")
        XCTAssertEqual(Shortcut.label(for: 14, charactersIgnoringModifiers: ""), "Key 14")

        let recorder = ShortcutRecorder()
        recorder.requiresModifiers = true
        var recorded: Shortcut?
        recorder.onChange = { recorded = $0 }
        // Bare printable key must be rejected for global shortcuts, while function keys and modifier combos succeed.
        recorder.acceptRecordedKey(code: 0, flags: [], charactersIgnoringModifiers: "a")
        XCTAssertNil(recorded)
        recorder.acceptRecordedKey(code: 96, flags: [], charactersIgnoringModifiers: "\u{F708}")
        XCTAssertEqual(recorded?.label, "F5")
        recorder.acceptRecordedKey(code: 0, flags: [.command, .shift], charactersIgnoringModifiers: "a")
        XCTAssertEqual(recorded?.display, "⇧⌘A")
    }

    func testEmojiDetectionIgnoresURLsLabelsAndTimes() {
        for text in [":", "Note:", "10:30", "https://example.com", "abc:fire", ":a", "foo:)", " :fire bar"] {
            XCTAssertNil(Emoji.query(in: text), text)
            XCTAssertNil(Emoji.emoticon(in: text), text)
        }
        for (text, query, length) in [("Hi :FIRE:", "fire", 6), ("(:thumbs_up", "thumbs_up", 10),
                                       ("Hello :", "", 1), (":+1:", "+1", 4)] {
            XCTAssertEqual(Emoji.query(in: text)?.query, query)
            XCTAssertEqual(Emoji.query(in: text)?.length, length)
        }
        XCTAssertEqual(Emoji.emoticon(in: "Great :-)")?.item.char, "🙂")
        XCTAssertEqual(Emoji.emoticon(in: "Great :-)")?.length, 3)
        XCTAssertEqual(Emoji.emoticon(in: "Hi <3")?.item.char, "❤️")
    }

    func testEmojiPreferencesRankingAndUniqueFavorites() {
        let tone = Settings.emojiSkinTone, gender = Settings.emojiGender
        let neutral = Settings.emojiIncludeNeutral, usage = Settings.emojiUsage
        defer {
            Settings.emojiSkinTone = tone
            Settings.emojiGender = gender
            Settings.emojiIncludeNeutral = neutral
            Settings.emojiUsage = usage
        }
        Settings.emojiSkinTone = 3
        Settings.emojiGender = 1
        Settings.emojiIncludeNeutral = true
        Settings.emojiUsage = [:]
        XCTAssertEqual(Emoji.search("fire").first?.char, "🔥")
        XCTAssertEqual(Emoji.search("+1").map(\.char), ["👍🏽", "👍"])
        XCTAssertEqual(Emoji.search("technolo").first?.char, "👩🏽‍💻")
        Emoji.recordUse("👍🏽")
        Emoji.recordUse("👍🏽")
        Emoji.recordUse("👍")
        let favorites = Emoji.search("", limit: 5).map(\.char)
        XCTAssertEqual(favorites.first, "👍🏽")
        XCTAssertEqual(Set(favorites).count, 5)
        XCTAssertTrue(Emoji.search("fire", limit: 0).isEmpty)
        Settings.emojiSkinTone = Int.max
        XCTAssertEqual(Settings.emojiSkinTone, 0)
        XCTAssertEqual(Emoji.search("thumbsup").first?.char, "👍")
        XCTAssertEqual(Emoji.search("fuego").first?.char, "🔥")
        XCTAssertEqual(Emoji.search("corazon").first?.char, "❤️")
        XCTAssertEqual(Emoji.search("lgtm").first?.char, "👍")
        XCTAssertEqual(Emoji.search("idea").first?.char, "💡")
    }

    func testWordAcceptanceHonorsSpacesPunctuationAndContractions() {
        let mode = Settings.punctuationMode, space = Settings.includeTrailingSpace
        defer { Settings.punctuationMode = mode; Settings.includeTrailingSpace = space }
        for punctuation in 0...2 {
            Settings.punctuationMode = punctuation
            for withSpace in [true, false] {
                Settings.includeTrailingSpace = withSpace
                let text = " I’ll send e-mail, tomorrow."
                let one = Controller.splitWord(text), two = Controller.splitWord(one.rest), three = Controller.splitWord(two.rest)
                XCTAssertEqual(one.word, withSpace ? " I’ll " : " I’ll")
                XCTAssertEqual(three.word.trimmingCharacters(in: .whitespaces), punctuation == 2 ? "e-mail," : "e-mail")
                XCTAssertEqual(one.word + two.word + three.word + three.rest, text)
            }
        }
    }

    func testMidlineTabNeverLeavesPartOfATokenGluedToAnExistingWord() {
        for mode in 0...2 {
            Settings.punctuationMode = mode
            Settings.includeTrailingSpace = false
            for (suggestion, expected) in [("report, then review ", "report, "), ("3.14 and ", "3.14 "),
                                           ("user_name and ", "user_name "), ("hello\u{00a0}to ", "hello\u{00a0}"),
                                           ("سريع، ثم ", "سريع، ")] {
                let part = Controller.splitWord(suggestion, suffix: "today")
                XCTAssertEqual(part.word, expected)
                XCTAssertEqual(part.word + part.rest, suggestion)
            }
        }
    }

    func testCaretCannotSplitIdentifiersNumbersOrContractions() {
        for (left, right) in [("Order", "42"), ("€12", "50"), ("1.", "25"), ("3", ".14"),
                              ("user", "_id"), ("user_", "name"), ("we", "’re"), ("don'", "t"),
                              ("e", "-mail"), ("cost", "٣"), ("نسخة", "٢")] {
            XCTAssertTrue(AX.isInsideWord(prefix: left, suffix: right), left + "|" + right)
        }
        for (left, right) in [("Hi! ", "Sarah"), ("Report", "."), ("Hi", ", then"), ("'Hello'", " "),
                              ("Hello", "…"), ("time ", "12:00"), ("It costs ", "€25")] {
            XCTAssertFalse(AX.isInsideWord(prefix: left, suffix: right), left + "|" + right)
        }
    }

    func testAlternativeListParsingRemovesLabelsAndDuplicates() {
        let raw = "1. “One”\n2) one\n• Two\n* 'Three'\n- ‸\n" + String(repeating: "a", count: 41) + "\nFour"
        XCTAssertEqual(LLM.parseList(raw, count: 3), ["One", "Two", "Three"])
        XCTAssertTrue(LLM.parseList(raw, count: 0).isEmpty)
        XCTAssertEqual(Controller.matchCase("large", to: "BIG"), "LARGE")
        XCTAssertEqual(Controller.matchCase("large", to: "Big"), "Large")
        XCTAssertEqual(Controller.matchCase("large", to: "big"), "large")
    }

    func testSiteRulesUseTheClosestParentAndCannotEnableProtectedApps() {
        let defaults = Settings.enabledByDefault, enabled = Settings.useScreen
        let apps = Settings.appRules, sites = Settings.domainRules
        let appScreen = Settings.appScreenRules, siteScreen = Settings.domainScreenRules
        defer {
            Settings.enabledByDefault = defaults
            Settings.useScreen = enabled
            Settings.appRules = apps
            Settings.domainRules = sites
            Settings.appScreenRules = appScreen
            Settings.domainScreenRules = siteScreen
        }
        Settings.enabledByDefault = true
        Settings.useScreen = true
        Settings.appRules = [:]
        Settings.appScreenRules = [:]
        Settings.domainRules = ["example.org": false, "mail.example.org": true]
        Settings.domainScreenRules = Settings.domainRules
        XCTAssertFalse(Settings.allowed(bundleID: "browser", domain: "WWW.Example.ORG."))
        XCTAssertFalse(Settings.screenAllowed(bundleID: "browser", domain: "chat.example.org."))
        XCTAssertTrue(Settings.allowed(bundleID: "browser", domain: "work.mail.example.org"))
        XCTAssertTrue(Settings.allowed(bundleID: "browser", domain: "notexample.org"))
        let id = "com.apple.KeychainAccess"
        XCTAssertFalse(Settings.allowed(bundleID: id, domain: "mail.example.org"))
        XCTAssertFalse(Settings.screenAllowed(bundleID: id, domain: "mail.example.org"))
        Settings.appRules = [id: true]
        XCTAssertTrue(Settings.allowed(bundleID: id))
        XCTAssertFalse(Settings.screenAllowed(bundleID: id))
        Settings.appScreenRules = [id: true]
        XCTAssertTrue(Settings.screenAllowed(bundleID: id))
        Settings.useScreen = false
        XCTAssertFalse(Settings.screenAllowed(bundleID: id, domain: "mail.example.org"))
    }
}
