import AppKit
import CryptoKit
import XCTest
@testable import LocalType

final class StressAndStateMachineTests: IsolatedSettingsTestCase {
    func testSpellingCacheEvictsOneOldResultAndKeepsMissingValues() {
        let memo = Memo<String, Int?>(limit: 3)
        var calls = 0
        func read(_ key: String) -> Int? {
            memo.value(key) {
                calls += 1
                return key == "missing" ? nil : calls
            }
        }
        XCTAssertEqual(read("a"), 1)
        XCTAssertNil(read("missing"))
        XCTAssertNil(read("missing"))
        XCTAssertEqual(read("b"), 3)
        XCTAssertEqual(read("c"), 4)
        XCTAssertEqual(read("b"), 3)
        XCTAssertNil(read("missing"))
        XCTAssertEqual(calls, 4)
        XCTAssertEqual(read("a"), 5)
        XCTAssertEqual(read("b"), 3)
    }

    func testConcurrentCacheReadsAndNestedComputationsAreIndependent() {
        let memo = Memo<Int, Int>(limit: 7)
        DispatchQueue.concurrentPerform(iterations: 2000) { i in
            let key = i % 23
            let value = memo.value(key) { memo.value(key + 50) { key + 50 } - 50 }
            XCTAssertEqual(value, key)
        }
    }

    private final class MockEditor: SuggestionSource {
        var field: FieldContext
        var previews: [((String) -> Void)?] = []
        var replies: [(String?) -> Void] = []
        var lists: [([String]) -> Void] = []
        var insertedLog: [(bundleID: String?, domain: String?, text: String)] = []
        var backspaces = 0
        var axReads = 0

        init(_ text: String, bundleID: String? = "test.sm", domain: String? = nil, isPractice: Bool = false) {
            field = Self.make(text, bundleID: bundleID, domain: domain, isPractice: isPractice)
        }

        static func make(_ text: String, suffix: String = "", bundleID: String? = "test.sm", domain: String? = nil,
                         isPractice: Bool = false) -> FieldContext {
            FieldContext(
                element: AXUIElementCreateApplication(getpid()),
                prefix: FieldContext.visiblePrefix(text),
                rawPrefix: text,
                caretRect: NSRect(x: -16000, y: -16000, width: 1, height: 16),
                lineHeight: 16,
                bundleID: bundleID,
                appName: "Mock",
                pid: getpid(),
                domain: domain,
                caretIndex: text.utf16.count,
                style: nil,
                hasTextAfter: !suffix.isEmpty,
                textAfterMaxX: nil,
                isPractice: isPractice,
                trailingLength: suffix.utf16.count,
                suffix: suffix
            )
        }

        func complete(for field: FieldContext, screen: String?, preview: ((String) -> Void)?, completion: @escaping (String?) -> Void) {
            previews.append(preview)
            replies.append(completion)
        }
        func cancel() {}
        func cancelList() {}
        func list(system: String, user: String, count: Int, completion: @escaping ([String]) -> Void) {
            lists.append(completion)
        }

        func receive(_ event: CGEvent) {
            guard event.type == .keyDown else { return }
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            if code == 51 { backspaces += 1; return }
            var count = 0
            var buffer = [UniChar](repeating: 0, count: 16)
            event.keyboardGetUnicodeString(maxStringLength: 16, actualStringLength: &count, unicodeString: &buffer)
            let s = String(utf16CodeUnits: buffer, count: count)
            if !s.isEmpty { insertedLog.append((field.bundleID, field.domain, s)) }
        }
    }

    @MainActor
    private func key(_ code: CGKeyCode, flags: CGEventFlags = [], text: String = "") throws -> CGEvent {
        let e = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
        e.flags = flags
        if !text.isEmpty { e.keyboardSetUnicodeString(stringLength: text.utf16.count, unicodeString: Array(text.utf16)) }
        return e
    }

    @MainActor
    private func consumes(_ code: CGKeyCode, in ctrl: Controller, flags: CGEventFlags = [], text: String = "") throws -> Bool {
        let e = try key(code, flags: flags, text: text)
        return ctrl.handle(type: .keyDown, event: e) == nil
    }

    private func drainMain() async {
        await withCheckedContinuation { resume in DispatchQueue.main.async { resume.resume() } }
    }

    @MainActor
    func testTargetedControllerInterleavingSequences() async throws {
        _ = NSApplication.shared
        Settings.enabled = true
        Settings.appRules = ["test.sm": true, "test.other": true]
        Settings.pauseOnBattery = false
        Settings.batteryOnDemand = false
        Settings.pauseLowPower = false
        Settings.recordWriting = false
        Settings.resetStats()

        // 1. Rapid 3-word Tab: partial catch-up (1 word), unchanged twice, then final 2 words -> 1 completion, 3 words.
        let rapid = MockEditor("We should")
        let rapidCtrl = Controller(llm: rapid, readContext: { rapid.axReads += 1; return rapid.field },
                                   readSelection: { nil }, isSecureInput: { false }, commitDelayMs: 60_000,
                                   postEvent: rapid.receive)
        defer { rapidCtrl.dismiss() }
        rapidCtrl.trigger()
        try XCTUnwrap(rapid.replies.first)(" check the report soon.")
        await drainMain()
        XCTAssertTrue(try consumes(48, in: rapidCtrl))   // " check"
        XCTAssertTrue(try consumes(48, in: rapidCtrl))   // " the"
        XCTAssertTrue(try consumes(48, in: rapidCtrl))   // " report"
        rapid.field = rapid.field.inserting(" check")
        rapidCtrl.verifyPendingCommits()
        XCTAssertEqual(Settings.accepted, 1)
        XCTAssertEqual(Settings.wordsAccepted, 1)
        rapidCtrl.verifyPendingCommits()   // unchanged retry 1
        rapidCtrl.verifyPendingCommits()   // unchanged retry 2
        XCTAssertEqual(Settings.wordsAccepted, 1)
        rapid.field = rapid.field.inserting(" the report")
        rapidCtrl.verifyPendingCommits()
        XCTAssertEqual(Settings.accepted, 1)
        XCTAssertEqual(Settings.wordsAccepted, 3)

        // 2. Preview -> typing -> Escape -> late final reply stays dismissed.
        let esc = MockEditor("We should")
        let escCtrl = Controller(llm: esc, readContext: { esc.field }, readSelection: { nil },
                                 isSecureInput: { false }, postEvent: esc.receive)
        defer { escCtrl.dismiss() }
        escCtrl.trigger()
        try XCTUnwrap(esc.previews.first ?? nil)(" review")
        await drainMain()
        _ = try consumes(49, in: escCtrl, text: " ")
        esc.field = esc.field.inserting(" ")
        XCTAssertTrue(try consumes(53, in: escCtrl))
        try XCTUnwrap(esc.replies.first)(" review the draft.")
        await drainMain()
        XCTAssertNil(escCtrl.suggestion)

        // 3. Tab -> undo -> delayed confirmation must NOT count undone insertion.
        Settings.resetStats()
        let undoEd = MockEditor("We should")
        let undoCtrl = Controller(llm: undoEd, readContext: { undoEd.field }, readSelection: { nil },
                                  isSecureInput: { false }, commitDelayMs: 60_000, postEvent: undoEd.receive)
        defer { undoCtrl.dismiss() }
        undoCtrl.trigger()
        try XCTUnwrap(undoEd.replies.first)(" check it.")
        await drainMain()
        XCTAssertTrue(try consumes(48, in: undoCtrl))
        undoEd.field = undoEd.field.inserting(" check")
        XCTAssertTrue(undoCtrl.undoLastAcceptance())
        undoEd.field = MockEditor.make("We should")
        for _ in 0..<5 { undoCtrl.verifyPendingCommits() }
        XCTAssertEqual(Settings.accepted, 0)
        XCTAssertEqual(Settings.wordsAccepted, 0)

        // 4. Emoji picker -> Secure Input activates -> Tab passes straight through to the app.
        var secure = false
        let secEd = MockEditor("Look :fire:")
        let secCtrl = Controller(llm: secEd, readContext: { secEd.field }, readSelection: { nil },
                                 isSecureInput: { secure }, postEvent: secEd.receive)
        defer { secCtrl.dismiss() }
        secCtrl.trigger()
        XCTAssertEqual(secCtrl.suggestion, "🔥")
        secure = true
        XCTAssertFalse(try consumes(48, in: secCtrl))
        XCTAssertTrue(secEd.insertedLog.isEmpty)

        // 5. Identical drafts in two different browser domains never cross-confirm or insert into wrong tab.
        Settings.resetStats()
        let tabEd = MockEditor("We should", domain: "mail.example.test")
        let tabCtrl = Controller(llm: tabEd, readContext: { tabEd.field }, readSelection: { nil },
                                 isSecureInput: { false }, commitDelayMs: 60_000, postEvent: tabEd.receive)
        defer { tabCtrl.dismiss() }
        tabCtrl.trigger()
        try XCTUnwrap(tabEd.replies.first)(" confirm tomorrow.")
        await drainMain()
        tabEd.field = MockEditor.make("We should", domain: "bank.example.test")
        XCTAssertFalse(try consumes(48, in: tabCtrl))
        XCTAssertTrue(tabEd.insertedLog.isEmpty)
        XCTAssertNil(tabCtrl.suggestion)
    }

    @MainActor
    func testRandomizedControllerStateMachineInvariants() async throws {
        _ = NSApplication.shared
        var rng = SeededRNG(seed: 0x57A7_E001)
        Settings.enabled = true
        Settings.appRules = ["test.sm": true, "test.other": true]
        Settings.pauseOnBattery = false
        Settings.batteryOnDemand = false
        Settings.pauseLowPower = false
        Settings.recordWriting = false

        let samples = [" check the draft.", " send it tomorrow.", " review the changes.", " confirm at noon."]

        for seq in 0..<80 {
            Settings.resetStats()
            var secure = false
            var axAvailable = true
            let editor = MockEditor("We should", bundleID: "test.sm", domain: "a.example")
            let ctrl = Controller(
                llm: editor,
                readContext: {
                    editor.axReads += 1
                    return axAvailable ? editor.field : nil
                },
                readSelection: { nil },
                isSecureInput: { secure },
                commitDelayMs: 60_000,
                postEvent: editor.receive
            )
            defer { ctrl.dismiss() }

            var pendingReplyIndex = 0
            for step in 0..<50 {
                let restricted = secure || ctrl.isTemporarilyPaused
                let readsBefore = editor.axReads
                let action = rng.int(in: 0...11)
                switch action {
                case 0: // trigger
                    ctrl.trigger(force: rng.int(in: 0...3) == 0)
                case 1: // deliver preview if available
                    if pendingReplyIndex < editor.previews.count, let p = editor.previews[pendingReplyIndex] {
                        p(" check")
                        await drainMain()
                    }
                case 2: // deliver final reply
                    if pendingReplyIndex < editor.replies.count {
                        let cb = editor.replies[pendingReplyIndex]
                        pendingReplyIndex += 1
                        cb(rng.pick(samples))
                        await drainMain()
                    }
                case 3: // Tab accept word
                    let activeDomain = editor.field.domain
                    let beforeLog = editor.insertedLog.count
                    _ = try consumes(48, in: ctrl)
                    if editor.insertedLog.count > beforeLog {
                        XCTAssertFalse(restricted, "seq=\(seq) step=\(step) inserted while restricted")
                        let added = editor.insertedLog[beforeLog...].map(\.text).joined()
                        XCTAssertEqual(editor.insertedLog.last?.domain, activeDomain)
                        if rng.int(in: 0...2) != 0 { editor.field = editor.field.inserting(added) }
                    }
                case 4: // Option-Tab accept all
                    let beforeLog = editor.insertedLog.count
                    _ = try consumes(48, in: ctrl, flags: .maskAlternate)
                    if editor.insertedLog.count > beforeLog {
                        XCTAssertFalse(restricted, "seq=\(seq) step=\(step) accepted all while restricted")
                        let added = editor.insertedLog[beforeLog...].map(\.text).joined()
                        if rng.int(in: 0...2) != 0 { editor.field = editor.field.inserting(added) }
                    }
                case 5: // Escape
                    _ = try consumes(53, in: ctrl)
                case 6: // Scroll wheel
                    let scroll = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -1, wheel2: 0, wheel3: 0))
                    _ = ctrl.handle(type: .scrollWheel, event: scroll) != nil
                case 7: // Switch website or app
                    let nextDomain = rng.pick(["a.example", "b.example", nil])
                    let nextApp = rng.pick(["test.sm", "test.other"])
                    editor.field = MockEditor.make("Draft \(step)", bundleID: nextApp, domain: nextDomain)
                case 8: // Toggle Secure Input or global pause
                    if rng.int(in: 0...1) == 0 {
                        secure.toggle()
                    } else if ctrl.isTemporarilyPaused {
                        ctrl.resumeGlobalPause()
                    } else {
                        ctrl.pauseGlobally(for: 60)
                    }
                case 9: // Verify pending commits
                    ctrl.verifyPendingCommits()
                case 10: // Toggle transient AX outage
                    axAvailable.toggle()
                default: // Type ordinary letter
                    let ch = rng.pick(["a", "c", " ", "e"])
                    _ = try consumes(0, in: ctrl, text: ch)
                    if axAvailable { editor.field = editor.field.inserting(ch) }
                }

                // Core privacy invariant: NO Accessibility read may happen while Secure Input or global pause was already active.
                if restricted && action != 8 {
                    XCTAssertEqual(editor.axReads, readsBefore,
                                   "AX read during restriction seq=\(seq) step=\(step) action=\(action)")
                }
            }
        }
    }

    func testConcurrentSyncStressOffMainInvalidateAndWriteLockUnderTSan() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let cloud = dir.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyA = SymmetricKey(size: .bits256)
        let keyB = SymmetricKey(size: .bits256)
        let history = History(directory: dir) { keyA }
        history.add("Stress-test sentence for concurrent background sync.", app: "com.apple.TextEdit")

        // 1. Off-main-thread invalidate() raced with an immediate main-thread replacement must NEVER cancel the replacement!
        let runner = Sync.BackgroundRunner()
        let replacementOK = expectation(description: "Replacement queued after off-main invalidate succeeds")
        runner.start(
            manual: false,
            isAllowed: { true },
            prepare: { .success(.init(key: keyA, folder: cloud, deviceID: "mac1", history: history)) },
            afterReadHook: {
                // Invalidate from this background queue, then immediately enqueue replacement on main!
                _ = runner.invalidate()
                DispatchQueue.main.sync {
                    runner.start(
                        manual: true,
                        isAllowed: { true },
                        prepare: { .success(.init(key: keyB, folder: cloud, deviceID: "mac1", history: history)) },
                        done: { result in
                            if case .ok = result { replacementOK.fulfill() }
                            else { XCTFail("Off-main invalidate cancelled newer replacement: \(result)") }
                        }
                    )
                }
            }
        )
        wait(for: [replacementOK], timeout: 3)
        let finalBytes = try Data(contentsOf: cloud.appendingPathComponent("history-mac1.lthist"))
        XCTAssertNotNil(Vault.open(finalBytes, with: keyB))
        XCTAssertNil(Vault.open(finalBytes, with: keyA))

        // 2. Concurrent burst: multiple manual + scheduled + re-entrant callback + off-main invalidation under TSan.
        let burstRunner = Sync.BackgroundRunner()
        let keyC = SymmetricKey(size: .bits256)
        let manualCalls = 8
        let allManualResolved = expectation(description: "Every manual sync receives exactly one callback")
        allManualResolved.expectedFulfillmentCount = manualCalls

        let countLock = NSLock()
        var resolvedPerID = [Int: Int]()

        // Seed an unreadable remote file alongside a valid one.
        try Data("not-valid-ciphertext".utf8).write(to: cloud.appendingPathComponent("history-corrupt.lthist"))

        for i in 0..<manualCalls {
            burstRunner.start(
                manual: true,
                isAllowed: { true },
                prepare: { .success(.init(key: keyC, folder: cloud, deviceID: "mac1", history: history)) },
                done: { _ in
                    countLock.lock()
                    resolvedPerID[i, default: 0] += 1
                    let count = resolvedPerID[i]!
                    countLock.unlock()
                    XCTAssertEqual(count, 1, "Manual callback \(i) fired more than once")
                    allManualResolved.fulfill()
                }
            )
            burstRunner.start(
                manual: false,
                isAllowed: { true },
                prepare: { .success(.init(key: keyC, folder: cloud, deviceID: "mac1", history: history)) }
            )
            if i == 3 {
                DispatchQueue.global(qos: .userInitiated).async { _ = burstRunner.invalidate() }
            }
        }
        wait(for: [allManualResolved], timeout: 5)
    }

    func testDiverseChatAppLayoutsAndScreenColumnIsolation() throws {
        // 1. 3-column Slack layout: channels sidebar (0..220), main channel (220..760), thread pane (760..1100).
        let slackWindow = CGRect(x: 0, y: 0, width: 1100, height: 760)
        let threadField = CGRect(x: 780, y: 690, width: 300, height: 48)
        let threadCaret = CGPoint(x: 790, y: 710)
        let slackLines: [ScreenContext.Line] = [
            .init(text: "#general CHANNEL-CANARY unread 5", rect: CGRect(x: 16, y: 120, width: 180, height: 18)),
            .init(text: "MAIN-CANARY Database migration finished yesterday", rect: CGRect(x: 240, y: 200, width: 480, height: 20)),
            .init(text: "Alex: The Redis cache is still timing out on eu-west.", rect: CGRect(x: 785, y: 540, width: 280, height: 20)),
            .init(text: "Can you check the connection pool limit?", rect: CGRect(x: 785, y: 580, width: 280, height: 20)),
        ]
        let slackSelected = try XCTUnwrap(ScreenContext.select(slackLines, window: slackWindow, caret: threadCaret,
                                                               field: threadField, typed: "The remaining issue is", limit: 1200))
        XCTAssertTrue(slackSelected.contains("Redis cache"))
        XCTAssertFalse(slackSelected.contains("CHANNEL-CANARY"))
        XCTAssertFalse(slackSelected.contains("MAIN-CANARY"))

        // 2. Discord 4-zone layout: server rail, channel list, chat column, right member list.
        let discordWindow = CGRect(x: -1400, y: 0, width: 1200, height: 800)   // second display negative coordinates!
        let discordField = CGRect(x: -1080, y: 720, width: 620, height: 44)
        let discordCaret = CGPoint(x: -1060, y: 740)
        let discordLines: [ScreenContext.Line] = [
            .init(text: "SERVER-CANARY 99+ pings", rect: CGRect(x: -1380, y: 100, width: 140, height: 18)),
            .init(text: "MEMBER-CANARY Online — 42", rect: CGRect(x: -400, y: 150, width: 180, height: 18)),
            .init(text: "Raid tonight is cancelled because Marco is sick.", rect: CGRect(x: -1070, y: 600, width: 520, height: 20)),
        ]
        let discordSelected = try XCTUnwrap(ScreenContext.select(discordLines, window: discordWindow, caret: discordCaret,
                                                                 field: discordField, typed: "Looks like", limit: 1200))
        XCTAssertTrue(discordSelected.contains("cancelled"))
        XCTAssertFalse(discordSelected.contains("SERVER-CANARY"))
        XCTAssertFalse(discordSelected.contains("MEMBER-CANARY"))

        // 3. 320-pt narrow mobile-width WhatsApp layout with left/right bubbles, timestamps, and Arabic question.
        let mobileWindow = CGRect(x: 0, y: 0, width: 320, height: 640)
        let mobileField = CGRect(x: 12, y: 580, width: 296, height: 44)
        let mobileLines: [ScreenContext.Line] = [
            .init(text: "14:20", rect: CGRect(x: 260, y: 420, width: 40, height: 14)),
            .init(text: "هل تأتي؟", rect: CGRect(x: 190, y: 480, width: 110, height: 22)),
        ]
        let mobileSelected = try XCTUnwrap(ScreenContext.select(mobileLines, window: mobileWindow, caret: CGPoint(x: 280, y: 600),
                                                                field: mobileField, typed: "", limit: 600))
        XCTAssertTrue(mobileSelected.contains("هل تأتي؟"))
        XCTAssertEqual(ScreenContext.latestMessage(in: mobileSelected), "هل تأتي؟")

        // 4. High-contrast Backdrop luminance check.
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 32, height: 12, bitsPerComponent: 8, bytesPerRow: 128,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(NSColor(srgbRed: 0.05, green: 0.05, blue: 0.05, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 12))
        let darkImg = try XCTUnwrap(ctx.makeImage())
        let dom = try XCTUnwrap(Backdrop.dominant(darkImg))
        XCTAssertLessThan(Backdrop.luminance(dom), 0.1)
    }

    func testLargeScaleDocumentWindowingScreenLinesAndCacheLengthSwitching() throws {
        // 1. 1 MB document stays cleanly bounded to FieldContext.windowSize on insert.
        let oneMB = String(repeating: "a", count: 1_000_000)
        let largeField = FieldContext(
            element: AXUIElementCreateApplication(getpid()),
            prefix: String(oneMB.suffix(FieldContext.windowSize)),
            rawPrefix: String(oneMB.suffix(FieldContext.windowSize)),
            caretRect: NSRect(x: 0, y: 0, width: 0, height: 16),
            lineHeight: 16, bundleID: "test.large", appName: "Large", pid: getpid(),
            domain: nil, caretIndex: oneMB.utf16.count, style: nil,
            hasTextAfter: false, textAfterMaxX: nil, isPractice: true
        )
        let after = largeField.inserting(" world")
        XCTAssertEqual(after.caretIndex, 1_000_006)
        XCTAssertEqual(after.rawPrefix.utf16.count, FieldContext.windowSize)
        XCTAssertTrue(after.rawPrefix.hasSuffix(" world"))

        // 2. 10,000 recognized screen lines select quickly and honor length + column isolation.
        let window = CGRect(x: 0, y: 0, width: 1200, height: 1000)
        let field = CGRect(x: 300, y: 920, width: 850, height: 50)
        var lines: [ScreenContext.Line] = []
        lines.reserveCapacity(10_000)
        for i in 0..<10_000 {
            let x: CGFloat = i.isMultiple(of: 2) ? 20 : 320
            let text = i.isMultiple(of: 2) ? "SIDEBAR-NOISE-\(i)" : "Chat message number \(i) discussing deployment"
            lines.append(.init(text: text, rect: CGRect(x: x, y: CGFloat(i % 900), width: 220, height: 16)))
        }
        let selected = try XCTUnwrap(ScreenContext.select(lines, window: window, caret: CGPoint(x: 330, y: 940),
                                                          field: field, typed: "", limit: 1200))
        XCTAssertLessThanOrEqual(selected.count, 1200)
        XCTAssertFalse(selected.contains("SIDEBAR-NOISE"))

        // 3. 500-request 3-slot KV cache stress across length sequence 0 -> 6 -> 12 -> 32 -> 6 -> 64 -> 12 -> 0.
        let effectiveSequence = [5, 6, 14, 32, 6, 64, 14, 5]
        var cache = SystemSessionCache<Int>(capacity: 3)
        var created = 0
        var deleted = 0
        for i in 0..<500 {
            let tokens = effectiveSequence[i % effectiveSequence.count]
            _ = try cache.get(
                system: i < 250 ? "sys-v1" : "sys-v2",
                maxTokens: tokens,
                create: { created += 1; return created },
                delete: { _ in deleted += 1 }
            )
        }
        XCTAssertLessThan(created, 500)
        XCTAssertEqual(cache.count, 3)
        cache.clear { _ in deleted += 1 }
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(created, deleted, "Every created session must be deleted without leaks")
    }
}
