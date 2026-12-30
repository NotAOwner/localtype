import AppKit
import CryptoKit
import XCTest
@testable import LocalType

final class AppFeatureTests: IsolatedSettingsTestCase {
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
}
