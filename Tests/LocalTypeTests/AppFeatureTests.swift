import AppKit
import CryptoKit
import XCTest
@testable import LocalType

final class AppFeatureTests: IsolatedSettingsTestCase {
    func testSessionPreferencesKeepTypedOverridesOutOfTheOriginalSettings() {
        let stored = SessionPreferences(["instructions": "Original", "batteryShorter": true, "maxTokens": 12])
        let session = SessionPreferences(fallback: stored)
        XCTAssertEqual(session.string(forKey: "instructions"), "Original")
        session.set("Example", forKey: "instructions")
        session.set(false, forKey: "batteryShorter")
        session.set(32, forKey: "maxTokens")
        XCTAssertFalse(session.bool(forKey: "batteryShorter"))
        XCTAssertEqual(session.integer(forKey: "maxTokens"), 32)
        XCTAssertEqual(session.string(forKey: "instructions"), "Example")
        session.removeObject(forKey: "instructions")
        XCTAssertEqual(session.string(forKey: "instructions"), "Original")
        XCTAssertEqual(stored.string(forKey: "instructions"), "Original")
        XCTAssertTrue(stored.bool(forKey: "batteryShorter"))
        XCTAssertEqual(stored.integer(forKey: "maxTokens"), 12)
        XCTAssertNil(SessionPreferences().object(forKey: "maxTokens"))
    }

    func testCaretWindowUsesBoundedUTF16ReadsAndValidatesBothSides() throws {
        let before = String(repeating: "🌊", count: 1000)
        let after = String(repeating: "abc", count: 200)
        let all = before + after
        let caret = before.utf16.count, count = all.utf16.count
        var requests: [NSRange] = []
        func read(_ start: Int, _ length: Int) -> String? {
            let range = NSRange(location: start, length: length)
            requests.append(range)
            return (all as NSString).substring(with: range)
        }
        let window = try XCTUnwrap(AX.textWindow(caret: caret, total: count, read: read) {
            XCTFail("The full document was unnecessary")
            return nil
        })
        XCTAssertEqual(window.rawPrefix, String(before.suffix(750)))
        XCTAssertEqual(window.after, String(after.prefix(256)))
        XCTAssertEqual(window.trailingLength, after.utf16.count)
        XCTAssertEqual(requests, [NSRange(location: 500, length: 1500), NSRange(location: 2000, length: 256)])
        for failAt in [500, 2000] {
            let fallback = try XCTUnwrap(AX.textWindow(caret: caret, total: count, read: { start, length in
                start == failAt ? "partial" : read(start, length)
            }, fullText: { all }))
            XCTAssertEqual(fallback.rawPrefix, window.rawPrefix)
            XCTAssertEqual(fallback.after, window.after)
            XCTAssertNil(AX.textWindow(caret: caret, total: count, read: { start, length in
                start == failAt ? nil : read(start, length)
            }, fullText: { nil }))
        }
        requests.removeAll()
        let end = try XCTUnwrap(AX.textWindow(caret: count, total: count, read: read, fullText: { nil }))
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(end.after, "")
        XCTAssertEqual(end.trailingLength, 0)
    }

    func testCaretWindowRejectsInvalidOffsetsBeforeReadingTheField() {
        for bad in [Int.min, -1, 0, NSNotFound, Int.max - 1] {
            XCTAssertNil(AX.textWindow(caret: bad, total: Int.max, read: { _, _ in
                XCTFail("Unexpected range request"); return nil
            }, fullText: { XCTFail("Unexpected full read"); return nil }))
        }
        XCTAssertNil(AX.textWindow(caret: 12, total: nil, read: { _, _ in nil }, fullText: { "short" }))
    }

    func testInvalidLengthsDelaysAndPersonalizationUseDefaults() {
        for value in [Int.min, -1, Int.max] {
            Settings.maxTokens = value
            Settings.debounceMs = value
            XCTAssertEqual(Settings.maxTokens, 12)
            XCTAssertEqual(Settings.effectiveMaxTokens, Settings.mediumGenerationLimit)
            XCTAssertEqual(Settings.debounceMs, 150)
        }
        for value in [Double.nan, -.infinity, .infinity, -1, 2] {
            Settings.personalization = value
            XCTAssertEqual(Settings.personalization, 0.5)
        }
        Settings.preferences.set("invalid", forKey: "maxTokens")
        XCTAssertFalse(Settings.currentWordOnly)
        Settings.preferences.set("64", forKey: "maxTokens")
        XCTAssertEqual(Settings.effectiveMaxTokens, 64)
        Settings.maxTokens = 0
        XCTAssertTrue(Settings.currentWordOnly)
        XCTAssertEqual(Settings.effectiveMaxTokens, 5)
        Settings.debounceMs = 400
        Settings.personalization = 0
        XCTAssertEqual(Settings.debounceMs, 400)
        XCTAssertEqual(Settings.personalization, 0)
    }

    func testUnknownModesDisableExtraShortcutsAndKeepLegacyPunctuation() {
        Settings.alternativesMode = -1
        Settings.synonymsMode = 3
        Settings.emojiGender = Int.max
        Settings.suggestionStyle = 2
        XCTAssertEqual(Settings.alternativesMode, 0)
        XCTAssertEqual(Settings.synonymsMode, 0)
        XCTAssertEqual(Settings.emojiGender, 0)
        XCTAssertEqual(Settings.suggestionStyle, 0)
        XCTAssertEqual(Settings.punctuationMode, 1)
        Settings.preferences.set(true, forKey: "includeTrailingPunct")
        XCTAssertEqual(Settings.punctuationMode, 2)
        Settings.punctuationMode = 0
        XCTAssertEqual(Settings.punctuationMode, 0)
    }

    func testStatisticsPersistAcrossLaunchAndReset() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stats = Stats(directory: directory)
        let today = Date()
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: today))
        let outside = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -7, to: today))
        stats.record("Outside this week", app: "Other", at: outside)
        stats.record("It's ready", app: "Mail", at: yesterday)
        stats.record(" Check my e-mail.", app: "Mail", at: today)
        stats.record("👩🏽‍💻", app: "Chat", at: today)
        stats.record(".", app: nil, at: today)
        stats.record("", app: nil, at: today)
        let reopened = Stats(directory: directory)
        XCTAssertEqual(reopened.today.words, 3)
        XCTAssertEqual(reopened.today.completions, 3)
        XCTAssertEqual(reopened.today.chars, " Check my e-mail.👩🏽‍💻.".count)
        XCTAssertEqual(reopened.today.apps["Mail"], 3)
        let week = reopened.summary(span: 7, metric: .completions)
        XCTAssertEqual(week.total, 4)
        XCTAssertEqual(week.words, 5)
        XCTAssertEqual(week.perActiveDay, 2)
        for grouping in Stats.Grouping.allCases {
            let buckets = reopened.series(span: 7, grouping: grouping, metric: .words)
            XCTAssertEqual(buckets.map(\.1).reduce(0, +), 5)
            XCTAssertEqual(buckets.map(\.0), buckets.map(\.0).sorted())
        }
        XCTAssertTrue(reopened.series(span: 0, grouping: .day, metric: .characters).isEmpty)
        reopened.reset()
        XCTAssertTrue(Stats(directory: directory).days.isEmpty)
        XCTAssertEqual(reopened.summary(span: 7, metric: .words).perActiveDay, 0)
    }

    func testStatisticsKeepUnreadableFileAndRecoverUnwrittenCounts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("stats.json")
        let original = Stats(directory: directory)
        original.record("earlier work", app: "Mail")
        let valid = try Data(contentsOf: url)
        let unavailable = Data("{incomplete".utf8)
        try unavailable.write(to: url)

        let stats = Stats(directory: directory)
        stats.record("new draft", app: "Chat")
        XCTAssertTrue(stats.needsRetry)
        XCTAssertFalse(stats.flush())
        XCTAssertEqual(try Data(contentsOf: url), unavailable)
        XCTAssertEqual(stats.today.words, 2)
        try valid.write(to: url)
        stats.record(" completed", app: "Chat", startingCompletion: false)
        let restored = Stats(directory: directory).today
        XCTAssertEqual(restored.words, 5)
        XCTAssertEqual(restored.completions, 2)
        XCTAssertEqual(restored.apps, ["Mail": 2, "Chat": 3])
        XCTAssertEqual(stats.today.words, restored.words)
        XCTAssertFalse(stats.needsRetry)
    }

    func testStatisticsCreateMissingDirectoryAndRetryAfterWriteFailure() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: directory) }
        let stats = Stats(directory: directory)
        stats.record("first two", app: "Notes")
        XCTAssertEqual(Stats(directory: directory).today.words, 2)
        let url = directory.appendingPathComponent("stats.json")
        try fm.removeItem(at: url)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        stats.record(" three", app: "Notes", startingCompletion: false)
        XCTAssertTrue(stats.needsRetry)
        XCTAssertEqual(stats.today.words, 3)
        XCTAssertFalse(stats.reset())
        XCTAssertEqual(stats.today.words, 3)
        try fm.removeItem(at: url)
        XCTAssertTrue(stats.flush())
        XCTAssertTrue(stats.flush())
        XCTAssertFalse(stats.needsRetry)
        XCTAssertEqual(Stats(directory: directory).today.words, 3)
        stats.record(" four", app: "Notes", startingCompletion: false)
        XCTAssertEqual(Stats(directory: directory).today.words, 4)
        XCTAssertTrue(stats.reset())
        XCTAssertTrue(Stats(directory: directory).days.isEmpty)
    }

    @MainActor
    func testStatisticsRetryRestoresCountsAndClearsWarningInSettings() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("stats.json")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stats = Stats(directory: directory)
        stats.record("new words", app: "Notes")
        let settings = SettingsWindow(rememberWindow: false, stats: stats, hasSyncKey: { false })
        let window = try XCTUnwrap(settings.prepare(page: 9))
        func retry(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == "Retry" { return button }
            return view.subviews.lazy.compactMap(retry).first
        }
        let content = try XCTUnwrap(window.contentView)
        let button = try XCTUnwrap(retry(in: content))
        try FileManager.default.removeItem(at: url)
        button.performClick(nil)
        XCTAssertNil(retry(in: content))
        XCTAssertFalse(stats.needsRetry)
        XCTAssertEqual(Stats(directory: directory).today.words, 2)
    }

    func testStatisticsRejectNegativeCountsAndHandleLargeSavedCounts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("stats.json")
        let today = Date()
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: today))
        let invalid = try JSONEncoder().encode([Stats.key(today): Stats.Day(words: -1)])
        try invalid.write(to: url)
        let stats = Stats(directory: directory)
        XCTAssertTrue(stats.needsRetry)
        stats.record("new draft", app: "Chat")
        XCTAssertEqual(try Data(contentsOf: url), invalid)
        let full = Stats.Day(completions: .max, words: .max, chars: .max, apps: ["Chat": .max])
        try JSONEncoder().encode([Stats.key(today): full, Stats.key(yesterday): full]).write(to: url)
        XCTAssertTrue(stats.flush())
        XCTAssertEqual(stats.today.words, Int.max)
        XCTAssertEqual(stats.summary(span: 7, metric: .characters).total, Int.max)
        XCTAssertEqual(stats.topApps(span: 7).first?.words, Int.max)
    }

    func testStatisticsBatchesRetainAppCountsAcrossRestarts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stats = Stats(directory: directory)
        var batch = Stats.Day()
        XCTAssertEqual(batch.record(" check", app: "Mail"), 1)
        XCTAssertEqual(batch.record(" the report", app: "Mail", startingCompletion: false), 2)
        XCTAssertEqual(batch.record("📬", app: "Mail"), 0)
        XCTAssertEqual(batch.record(" mañana", app: "Chat"), 1)
        stats.record(batch)
        let saved = Stats(directory: directory).today
        XCTAssertEqual(saved.completions, 3)
        XCTAssertEqual(saved.chars, " check the report📬 mañana".count)
        XCTAssertEqual(saved.words, 4)
        XCTAssertEqual(saved.apps, ["Mail": 3, "Chat": 1])
    }

    func testSeveralTabPressesCountTheFullTextAndOneCompletion() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stats = Stats(directory: directory)
        stats.record(" check", app: "Mail")
        stats.record(" the", app: "Mail", startingCompletion: false)
        stats.record(" report.", app: "Mail", startingCompletion: false)
        let saved = Stats(directory: directory).today
        XCTAssertEqual(saved.completions, 1)
        XCTAssertEqual(saved.words, 3)
        XCTAssertEqual(saved.apps["Mail"], 3)
        XCTAssertEqual(saved.chars, " check the report.".count)
    }

    func testSavedTimeUnitsAndWordCounting() {
        XCTAssertTrue(Stats.timeSaved(words: 1).contains("seconds"))
        XCTAssertTrue(Stats.timeSaved(words: 120).contains("minutes"))
        XCTAssertTrue(Stats.timeSaved(words: 4000).contains("hours"))
        XCTAssertEqual(Stats.wordCount("... — ? 😊"), 0)
        XCTAssertEqual(Stats.wordCount(" mañana  I'll check-in at 4."), 5)
    }

    func testUpdateVersionsCompareWholeComponents() {
        XCTAssertTrue(Updates.isNewer("0.10.0", than: "0.9.9"))
        XCTAssertTrue(Updates.isNewer("1.2.0.1", than: "1.2"))
        XCTAssertFalse(Updates.isNewer("1.2", than: "1.2.0"))
        XCTAssertFalse(Updates.isNewer("1.0", than: "1.0"))
        XCTAssertFalse(Updates.isNewer("2.12", than: "3.0"))
    }

    func testUpdaterRejectsMissingAssetsBeforeDownloading() async {
        for url in [nil, URL(string: "https://example.invalid/fixture.zip")] {
            let done = expectation(description: "Rejected incomplete release")
            let updater = Updater()
            let release = Updates.Release(version: "1.0", url: Updates.repoURL, notes: "", zip: url, sha256: nil)
            updater.install(release) { step in
                guard case .failed(let reason) = step else { return XCTFail("Started an unverified download") }
                XCTAssertTrue(reason.contains(url == nil ? "download" : "checksum"))
                done.fulfill()
            }
            await fulfillment(of: [done], timeout: 1)
        }
    }

    @MainActor
    func testUpdateWindowDisablesInstallUntilADownloadHasAValidChecksum() throws {
        _ = NSApplication.shared
        let controller = UpdateWindow()
        func button(in view: NSView) -> NSButton? {
            if let item = view as? NSButton, item.title == "Install and Relaunch" { return item }
            return view.subviews.compactMap(button).first
        }
        let zip = URL(string: "https://example.invalid/fixture.zip")
        for checksum in [nil, "", "bad", String(repeating: "g", count: 64), String(repeating: "A1", count: 32)] {
            let release = Updates.Release(version: "1.2.3", url: Updates.repoURL, notes: checksum == nil ? "" : "# Title\n- Details",
                                          zip: zip, sha256: checksum)
            let window = try XCTUnwrap(controller.prepare(release))
            let install = try XCTUnwrap(button(in: XCTUnwrap(window.contentView)))
            XCTAssertEqual(install.isEnabled, checksum?.hasPrefix("A1") == true)
            XCTAssertFalse(window.isVisible)
        }
    }

    @MainActor
    func testPracticeBoxRejectsSelectionsAndRespectsLineEndings() throws {
        _ = NSApplication.shared
        let saved = Settings.completeInside
        defer { Settings.completeInside = saved }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let editor = NSTextView(frame: .init(x: 0, y: 0, width: 400, height: 100))
        window.contentView = editor
        let prefix = "A quick update 🌊"
        editor.identifier = AX.practiceID
        editor.string = prefix + " today.\r\nNew paragraph."
        editor.setSelectedRange(NSRange(location: prefix.utf16.count, length: 1))
        Settings.completeInside = true
        XCTAssertNil(AX.ownContext(editor))
        editor.setSelectedRange(NSRange(location: prefix.utf16.count, length: 0))
        let context = try XCTUnwrap(AX.ownContext(editor))
        XCTAssertEqual(context.suffix, " today.")
        XCTAssertEqual(context.prefix, prefix)
        XCTAssertTrue(context.isPractice)
        // Caret strictly inside a word must not trigger mid-line completion.
        editor.setSelectedRange(NSRange(location: "A quick up".utf16.count, length: 0))
        XCTAssertNil(AX.ownContext(editor))
        XCTAssertTrue(AX.isInsideWord(prefix: "docu", suffix: "ment"))
        XCTAssertFalse(AX.isInsideWord(prefix: "docu", suffix: " ment"))
        Settings.completeInside = false
        XCTAssertNil(AX.ownContext(editor))
        editor.setSelectedRange(NSRange(location: (prefix + " today.").utf16.count, length: 0))
        XCTAssertEqual(AX.ownContext(editor)?.suffix, "")
    }

    @MainActor
    func testBackdropUsesMostFrequentColorAndIgnoresTextPixels() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 10, bitsPerComponent: 8, bytesPerRow: 160,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for (background, foreground) in [(NSColor.white, NSColor.black), (.black, .white)] {
            context.setFillColor(background.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 10))
            context.setFillColor(foreground.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 10))
            let image = try XCTUnwrap(context.makeImage())
            let sampled = try XCTUnwrap(Backdrop.dominant(image))
            XCTAssertEqual(Backdrop.luminance(sampled), Backdrop.luminance(background), accuracy: 0.02)
        }
    }

    @MainActor
    func testSuggestionAndChoicePanelsCanRefreshAndDismissWithoutFocus() throws {
        let app = NSApplication.shared
        let key = app.keyWindow
        let caret = NSRect(x: -16000, y: -16000, width: 1, height: 16)
        let overlay = Overlay()
        let choices = ChoicesPanel()
        defer { overlay.hide(); choices.hide() }
        overlay.show(" one more", at: caret, provisional: true)
        XCTAssertTrue(overlay.isVisible)
        overlay.backdrop = .white
        overlay.refresh()
        overlay.show("receive", at: caret, isFix: true, typo: caret)
        overlay.showEmoji([try XCTUnwrap(Emoji.search("fire").first)], selected: 0, at: caret)
        choices.show(["one", "two"], heading: "Other words", below: caret)
        XCTAssertTrue(choices.isVisible)
        XCTAssertEqual(choices.items, ["one", "two"])
        XCTAssertNil(choices.selectedIndex)
        choices.moveSelection(delta: 1)
        XCTAssertEqual(choices.selectedIndex, 0)
        choices.moveSelection(delta: -1)
        XCTAssertEqual(choices.selectedIndex, 1)
        choices.show(["good"], heading: "Synonyms", below: caret)
        XCTAssertEqual(choices.items, ["good"])
        XCTAssertNil(choices.selectedIndex)
        XCTAssertEqual(app.keyWindow, key)
        overlay.hide()
        choices.hide()
        XCTAssertFalse(overlay.isVisible)
        XCTAssertFalse(choices.isVisible)
        XCTAssertTrue(choices.items.isEmpty)
        XCTAssertFalse(choices.contains(cgPoint: .zero))
    }

    func testOverlayContrastInkFallsBackWhenFieldColorBlendsWithBackdrop() {
        let onDark = Overlay.contrastInk(fieldColor: .black, backdrop: NSColor(white: 0.1, alpha: 1), alpha: 0.6)
        XCTAssertGreaterThan(Backdrop.luminance(onDark), 0.9)
        let onLight = Overlay.contrastInk(fieldColor: .white, backdrop: NSColor(white: 0.95, alpha: 1), alpha: 0.6)
        XCTAssertLessThan(Backdrop.luminance(onLight), 0.1)
        let tint = NSColor(srgbRed: 0.15, green: 0.2, blue: 0.65, alpha: 1)
        let preserved = Overlay.contrastInk(fieldColor: tint, backdrop: .white, alpha: 0.6)
        XCTAssertEqual(preserved.blueComponent, 0.65, accuracy: 0.02)
        XCTAssertGreaterThan(Backdrop.luminance(Overlay.contrastInk(fieldColor: nil, backdrop: .black, alpha: 0.6)), 0.9)
        XCTAssertLessThan(Backdrop.luminance(Overlay.contrastInk(fieldColor: nil, backdrop: .white, alpha: 0.6)), 0.1)
    }

    @MainActor
    func testLastCharacterUTF16LengthAndRTLBubbleLayout() {
        XCTAssertEqual(AX.lastCharacterUTF16Length(in: "hello", caret: 5), 1)
        XCTAssertEqual(AX.lastCharacterUTF16Length(in: "hi 😊", caret: 5), 2)
        XCTAssertEqual(AX.lastCharacterUTF16Length(in: "hi 👋🏽", caret: 7), 4)
        XCTAssertEqual(AX.lastCharacterUTF16Length(in: "😊", caret: 1), 1)
        XCTAssertEqual(AX.lastCharacterUTF16Length(in: "", caret: 0), 0)

        let savedStyle = Settings.suggestionStyle
        defer { Settings.suggestionStyle = savedStyle }
        Settings.suggestionStyle = 0
        let app = NSApplication.shared
        let key = app.keyWindow
        let caret = NSRect(x: -16000, y: -16000, width: 1, height: 16)
        let overlay = Overlay()
        defer { overlay.hide() }

        overlay.show(" hello", at: caret)
        XCTAssertTrue(overlay.isVisible)
        XCTAssertFalse(overlay.isBubbleVisible)

        overlay.show(" مرحبا بكم", at: caret)
        XCTAssertTrue(overlay.isVisible)
        XCTAssertTrue(overlay.isBubbleVisible)
        XCTAssertEqual(app.keyWindow, key)
    }

    @MainActor
    func testHistoryWindowCopiesAndDeletesSelectedRowsWithoutTouchingUserClipboard() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = SymmetricKey(size: .bits256)
        let history = History(directory: dir) { key }
        history.add("First recorded sentence for testing.", app: "com.apple.TextEdit")
        history.add("Second recorded sentence for testing.", app: "com.apple.mail")
        XCTAssertEqual(history.count, 2)

        let controller = HistoryWindow(history: history)
        let window = try XCTUnwrap(controller.prepare())
        XCTAssertFalse(window.isVisible)
        XCTAssertNil(controller.selectedTextForCopy())

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        // Rows appear newest-first; selecting row 0 picks the second recorded sentence.
        controller.selectRows(IndexSet([0]))
        let copied = controller.copySelected(to: pasteboard)
        XCTAssertEqual(copied, "Second recorded sentence for testing.")
        XCTAssertEqual(pasteboard.string(forType: .string), "Second recorded sentence for testing.")

        controller.deleteSelected()
        XCTAssertEqual(history.count, 1)
        XCTAssertEqual(history.entries.map(\.text), ["First recorded sentence for testing."])
    }

    @MainActor
    func testVisibleHistoryFollowsRemoteChangesWithoutSchedulingAnotherSync() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256)
        let history = History(directory: dir) { key }
        history.add("Keep this sentence selected.", app: "A")
        let original = try XCTUnwrap(history.entries.first)
        let controller = HistoryWindow(history: history)
        let window = try XCTUnwrap(controller.prepare())
        window.setFrameOrigin(NSPoint(x: -16000, y: -16000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        controller.selectRows([0])
        let schedule = Sync.Schedule(enabled: { true }, sync: {})
        schedule.update()
        let newer = History.Entry(text: "A new sentence from the other Mac.", date: original.date.addingTimeInterval(1), app: "B")
        XCTAssertEqual(history.merge([.init(entries: [newer], deleted: [:])]), 1)
        XCTAssertEqual(controller.selectedTextForCopy(), original.text)
        controller.selectRows([0])
        XCTAssertEqual(controller.selectedTextForCopy(), newer.text)
        XCTAssertEqual(history.merge([.init(entries: [], deleted: [History.fingerprint(newer.text): newer.date])]), 1)
        XCTAssertNil(controller.selectedTextForCopy())
        XCTAssertNil(schedule.pending)
        controller.selectRows([0])
        XCTAssertEqual(controller.selectedTextForCopy(), original.text)
        history.add("An unrelated local sentence.", app: "A")
        XCTAssertEqual(controller.selectedTextForCopy(), original.text)
        XCTAssertNotNil(schedule.pending)
        controller.deleteSelected()
        XCTAssertEqual(history.entries.map(\.text), ["An unrelated local sentence."])
    }

    func testResolveCaretRectPrefersInsertionPointAndFallsBackByDirection() {
        let prev = CGRect(x: 100, y: 200, width: 12, height: 18)
        let validRTL = CGRect(x: 100, y: 200, width: 0, height: 18)
        let resolvedValid = AX.resolveCaretRect(insertionPoint: validRTL, previousChar: prev, isRTL: true)
        XCTAssertEqual(resolvedValid.x, 100)

        let offLine = CGRect(x: 100, y: 260, width: 0, height: 18)
        XCTAssertEqual(AX.resolveCaretRect(insertionPoint: offLine, previousChar: prev, isRTL: false).x, 112)
        XCTAssertEqual(AX.resolveCaretRect(insertionPoint: nil, previousChar: prev, isRTL: false).x, 112)
        XCTAssertEqual(AX.resolveCaretRect(insertionPoint: nil, previousChar: prev, isRTL: true).x, 100)
    }

    func testStatsTopAppsRanksBySpanAndTieBreaksDeterministically() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }

        let stats = Stats(directory: dir)
        let today = Date()
        let twoDaysAgo = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -2, to: today))
        let tenDaysAgo = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -10, to: today))

        stats.record("old message outside seven day span", app: "com.old.app", at: tenDaysAgo)
        stats.record("one two three four", app: "com.apple.mail", at: today)
        stats.record("five six", app: "com.apple.mail", at: twoDaysAgo)
        stats.record("alpha beta gamma", app: "com.tinyspeck.slackmacgap", at: today)
        stats.record("one two three", app: "com.apple.Notes", at: today)
        stats.record("hello world", app: "com.zeta.app", at: today)
        stats.record("hi", app: "com.beta.app", at: today)
        stats.record("yo", app: "com.alpha.app", at: today)

        let top = stats.topApps(span: 7, limit: 5)
        XCTAssertEqual(top.map(\.bundleID), [
            "com.apple.mail",
            "com.apple.Notes",
            "com.tinyspeck.slackmacgap",
            "com.zeta.app",
            "com.alpha.app",
        ])
        XCTAssertEqual(top.map(\.words), [6, 3, 3, 2, 1])
        XCTAssertTrue(stats.topApps(span: 0, limit: 5).isEmpty)
        XCTAssertTrue(stats.topApps(span: 7, limit: 0).isEmpty)
    }

    func testMultilingualAndDevEmojiAliases() {
        let cases: [(String, String)] = [
            ("feu", "🔥"), ("coeur", "❤️"), ("merci", "🙏"),
            ("herz", "❤️"), ("danke", "🙏"), ("kaffee", "☕"),
            ("cuore", "❤️"), ("grazie", "🙏"),
            ("obrigado", "🙏"), ("fogo", "🔥"),
            ("wip", "🚧"), ("todo", "📝"), ("done", "✅"), ("pr", "🔀"), ("thumbs_up", "👍"),
        ]
        for (query, expected) in cases {
            XCTAssertEqual(Emoji.search(query).first?.char, expected, "Emoji alias :\(query)")
        }
    }

    @MainActor
    func testStatisticsTopAppsDividesByTotalSpanWordsAndLayoutsAtMinimumWidth() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }

        let stats = Stats(directory: dir)
        let today = Date()
        func makeWords(_ count: Int) -> String {
            Array(repeating: "word", count: count).joined(separator: " ")
        }

        let longApp = "com.organization.extremely.long.enterprise.application.identifier.for.minimum.width.statistics.layout.verification"
        // Record 100 words total across 8 apps (top 5 sum = 80, remaining 3 apps = 20).
        stats.record(makeWords(26), app: longApp, at: today)
        stats.record(makeWords(20), app: "com.test.second", at: today)
        stats.record(makeWords(14), app: "com.test.third", at: today)
        stats.record(makeWords(11), app: "com.test.fourth", at: today)
        stats.record(makeWords(9), app: "com.test.fifth", at: today)
        stats.record(makeWords(8), app: "com.test.sixth", at: today)
        stats.record(makeWords(7), app: "com.test.seventh", at: today)
        stats.record(makeWords(5), app: "com.test.eighth", at: today)

        let settings = SettingsWindow(rememberWindow: false, stats: stats, hasSyncKey: { false })
        let window = try XCTUnwrap(settings.prepare(page: 9))
        XCTAssertEqual(window.title, "Statistics")
        XCTAssertFalse(window.isVisible)

        window.setContentSize(window.minSize)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()

        func collectLabels(_ view: NSView) -> [NSTextField] {
            var out: [NSTextField] = []
            if let tf = view as? NSTextField { out.append(tf) }
            for sub in view.subviews { out += collectLabels(sub) }
            return out
        }
        let labels = collectLabels(content)
        let strings = Set(labels.map(\.stringValue))

        // Percentages must divide by total span words (100), not the top-5 sum (80, which would give 33%, 25%, 18%, 14%, 11%).
        for expected in ["26 words (26%)", "20 words (20%)", "14 words (14%)", "11 words (11%)", "9 words (9%)"] {
            XCTAssertTrue(strings.contains(expected), "Missing expected Top Apps share label: \(expected) in \(strings)")
        }
        XCTAssertFalse(strings.contains("8 words (8%)"))

        // Verify minimum-width layout keeps the page column inside the scroll clip view without clipping the percentage label.
        func findContentScroll(_ view: NSView) -> NSScrollView? {
            if let sv = view as? NSScrollView, !(sv.documentView is NSTableView), !(sv.documentView is NSTextView) {
                return sv
            }
            return view.subviews.lazy.compactMap(findContentScroll).first
        }
        let pageScroll = try XCTUnwrap(findContentScroll(content))
        let doc = try XCTUnwrap(pageScroll.documentView)
        doc.layoutSubtreeIfNeeded()
        let pageStack = try XCTUnwrap(doc.subviews.first)
        XCTAssertLessThanOrEqual(pageStack.frame.width, doc.frame.width + 1)

        let longTitleField = try XCTUnwrap(labels.first { $0.stringValue == longApp })
        let topCountField = try XCTUnwrap(labels.first { $0.stringValue == "26 words (26%)" })
        XCTAssertGreaterThan(longTitleField.frame.width, 40)
        XCTAssertGreaterThanOrEqual(topCountField.frame.width + 1, topCountField.intrinsicContentSize.width)
    }

    @MainActor
    func testEmojiOverlayRefreshesBackdropAndChoicesPanelPreservesAdjacentHover() {
        _ = NSApplication.shared
        let overlay = Overlay()
        let item = Emoji.Item(char: "🔥", name: "fire", words: ["fire"])
        let caret = NSRect(x: 200, y: 200, width: 0, height: 18)
        overlay.backdrop = nil
        overlay.showEmoji([item], selected: 0, at: caret)
        XCTAssertTrue(overlay.isVisible)
        XCTAssertFalse(overlay.isPreview)
        XCTAssertNil(overlay.appearanceName)
        overlay.backdrop = .black
        overlay.refresh()
        XCTAssertEqual(overlay.appearanceName, .darkAqua)
        overlay.backdrop = .white
        overlay.refresh()
        XCTAssertEqual(overlay.appearanceName, .aqua)
        overlay.hide()

        let choices = ChoicesPanel()
        choices.show(["first", "second", "third"], heading: "Other words", below: NSRect(x: 200, y: 9000, width: 10, height: 18))
        XCTAssertTrue(choices.isVisible)
        XCTAssertTrue(choices.hasRenderedRows)
        if let screen = NSScreen.main {
            XCTAssertLessThanOrEqual(choices.frame.maxY, screen.visibleFrame.maxY)
        }
        choices.simulateHoverEnter(row: 0)
        choices.simulateHoverEnter(row: 1)
        choices.simulateHoverExit(row: 0)
        XCTAssertEqual(choices.selectedIndex, 1)
        choices.moveSelection(delta: 1)
        choices.simulateHoverExit(row: 1)
        XCTAssertEqual(choices.selectedIndex, 2)
        choices.hide()
        XCTAssertFalse(choices.isVisible)
        XCTAssertFalse(choices.hasRenderedRows)
    }

    @MainActor
    func testStatusHUDSecondShowDuringFadeOutStaysVisible() async {
        _ = NSApplication.shared
        let hud = StatusHUD()
        hud.show("First", symbol: "pause.circle", duration: 0.05)
        XCTAssertTrue(hud.isVisible)
        try? await Task.sleep(for: .milliseconds(90))
        hud.show("Second", symbol: "text.cursor", duration: 0.6)
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(hud.isVisible)
    }
}
