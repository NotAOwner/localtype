import AppKit
import CryptoKit
import XCTest
@testable import LocalType

// Use the real keyboard handler with a practice field. No event tap or system-wide keystrokes.
final class ControllerTests: IsolatedSettingsTestCase {
    private final class Editor: SuggestionSource {
        var field: FieldContext
        var previews: [((String) -> Void)?] = []
        var replies: [(String?) -> Void] = []
        var lists: [([String]) -> Void] = []
        var selection: AX.Selection?
        var inserted = ""
        var backspaces = 0
        var tabs = 0

        init(_ text: String, suffix: String = "", bundleID: String? = "test.editor", domain: String? = nil, isPractice: Bool = true) {
            field = FieldContext(element: AXUIElementCreateApplication(getpid()), prefix: text, rawPrefix: text,
                                 caretRect: NSRect(x: -16000, y: -16000, width: 1, height: 16),
                                 lineHeight: 16, bundleID: bundleID, appName: "Test", pid: getpid(),
                                 domain: domain, caretIndex: text.utf16.count, style: nil,
                                 hasTextAfter: !suffix.isEmpty, textAfterMaxX: nil, isPractice: isPractice,
                                 trailingLength: suffix.utf16.count, suffix: suffix)
        }

        func complete(for field: FieldContext, screen: String?, preview: ((String) -> Void)?, completion: @escaping (String?) -> Void) {
            previews.append(preview)
            replies.append(completion)
        }

        // Keep pending callbacks to simulate a model that was already returning a result during cancellation.
        func cancel() {}
        func cancelList() {}
        func list(system: String, user: String, count: Int, completion: @escaping ([String]) -> Void) {
            lists.append(completion)
        }

        func receive(_ event: CGEvent) {
            guard event.type == .keyDown else { return }
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            if code == 51 { backspaces += 1; return }
            if code == 48 { tabs += 1; return }
            var count = 0
            var buffer = [UniChar](repeating: 0, count: 16)
            event.keyboardGetUnicodeString(maxStringLength: 16, actualStringLength: &count, unicodeString: &buffer)
            inserted += String(utf16CodeUnits: buffer, count: count)
        }
    }

    @MainActor
    private func controller(_ editor: Editor) -> Controller {
        _ = NSApplication.shared
        let battery = Settings.pauseOnBattery, demand = Settings.batteryOnDemand, lowPower = Settings.pauseLowPower
        let enabled = Settings.enabled, rules = Settings.appRules
        let controller = Controller(llm: editor, readContext: { editor.field },
                                    readSelection: { editor.selection }, isSecureInput: { false },
                                    postEvent: editor.receive)
        Settings.enabled = true
        Settings.appRules = ["test.editor": true]
        Settings.pauseOnBattery = false
        Settings.batteryOnDemand = false
        Settings.pauseLowPower = false
        addTeardownBlock { @MainActor in
            controller.dismiss()
            editor.previews.removeAll()
            editor.replies.removeAll()
            editor.lists.removeAll()
            Settings.enabled = enabled
            Settings.appRules = rules
            Settings.pauseOnBattery = battery
            Settings.batteryOnDemand = demand
            Settings.pauseLowPower = lowPower
        }
        return controller
    }

    @MainActor
    private func consumes(_ code: CGKeyCode, in controller: Controller, flags: CGEventFlags = [], text: String = "") throws -> Bool {
        let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
        key.flags = flags
        if !text.isEmpty { key.keyboardSetUnicodeString(stringLength: text.utf16.count, unicodeString: Array(text.utf16)) }
        return controller.handle(type: .keyDown, event: key) == nil
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { resume in DispatchQueue.main.async { resume.resume() } }
    }

    @MainActor
    private func enableChoiceShortcuts() {
        let alternatives = Settings.alternativesMode, synonyms = Settings.synonymsMode
        let a = Settings.keyAlternatives, s = Settings.keySynonyms, rules = Settings.domainRules
        Settings.domainRules = ["editor.test": true]
        Settings.keyAlternatives = Shortcut(code: 0, flags: .control, label: "A")
        Settings.keySynonyms = Shortcut(code: 1, flags: .control, label: "S")
        Settings.alternativesMode = 2
        Settings.synonymsMode = 2
        addTeardownBlock {
            Settings.keyAlternatives = a
            Settings.keySynonyms = s
            Settings.alternativesMode = alternatives
            Settings.synonymsMode = synonyms
            Settings.domainRules = rules
        }
    }

    @MainActor
    func testEveryPartialAcceptKeepsAWordBoundaryBeforeExistingText() async throws {
        let saved = Settings.includeTrailingSpace
        defer { Settings.includeTrailingSpace = saved }
        Settings.includeTrailingSpace = false
        let editor = Editor("Please check", suffix: "today.")
        let controller = controller(editor)
        controller.trigger()
        try XCTUnwrap(editor.replies.first)(" the new report ")
        await drainMainQueue()
        for expected in [" the ", " the new ", " the new report "] {
            XCTAssertTrue(try consumes(48, in: controller))
            XCTAssertEqual(editor.inserted, expected)
        }
        XCTAssertNil(controller.suggestion)
    }

    @MainActor
    func testWordOnlyModeSeparatesTheNextWordInTheField() async throws {
        let saved = Settings.maxTokens
        defer { Settings.maxTokens = saved }
        Settings.maxTokens = 0
        let editor = Editor("Please send the docum", suffix: "today.")
        let controller = controller(editor)
        controller.trigger()
        try XCTUnwrap(editor.replies.first)("ent ")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: controller))
        XCTAssertEqual(editor.inserted, "ent ")
    }

    @MainActor
    func testDisabledChoicesPassTheirShortcutsToTheEditor() async throws {
        enableChoiceShortcuts()
        Settings.alternativesMode = 0
        Settings.synonymsMode = 0
        let editor = Editor("We should")
        let controller = controller(editor)
        controller.trigger()
        try XCTUnwrap(editor.replies.first)(" check the report")
        await drainMainQueue()
        XCTAssertFalse(try consumes(0, in: controller, flags: .maskControl))
        XCTAssertFalse(try consumes(1, in: controller, flags: .maskControl))
        await drainMainQueue()
        XCTAssertTrue(editor.lists.isEmpty)
    }

    @MainActor
    func testChoosingAnAlternativeRechecksTheTextOnBothSidesOfTheCursor() async throws {
        enableChoiceShortcuts()
        for changed in [false, true] {
            let editor = Editor("We should", suffix: " today.")
            let controller = controller(editor)
            controller.trigger()
            try XCTUnwrap(editor.replies.first)(" call")
            await drainMainQueue()
            XCTAssertTrue(try consumes(0, in: controller, flags: .maskControl))
            await drainMainQueue()
            try XCTUnwrap(editor.lists.first)(["call", "review the notes today"])
            await drainMainQueue()
            if changed { editor.field.suffix = " later." }
            XCTAssertEqual(try consumes(18, in: controller), !changed)
            await drainMainQueue()
            XCTAssertEqual(editor.inserted, changed ? "" : " review the notes")
            XCTAssertNil(controller.suggestion)
        }
    }

    @MainActor
    func testSynonymShortcutPreservesCaseAndRespectsChangesBeforeAcceptance() async throws {
        enableChoiceShortcuts()
        for change in ["none", "selection", "website"] {
            let editor = Editor("It was")
            let controller = controller(editor)
            editor.selection = AX.Selection(element: editor.field.element, domain: "editor.test", location: 6,
                                            selected: " GOOD  ", rect: editor.field.caretRect, before: "It was", after: "today.")
            XCTAssertTrue(try consumes(1, in: controller, flags: .maskControl))
            await drainMainQueue()
            try XCTUnwrap(editor.lists.first)(["good", "better", "great"])
            await drainMainQueue()
            if change == "selection" { editor.selection = nil }
            if change == "website" { Settings.domainRules = ["editor.test": false] }
            XCTAssertEqual(try consumes(19, in: controller), change == "none")
            await drainMainQueue()
            XCTAssertEqual(editor.inserted, change == "none" ? " GREAT  " : "")
            XCTAssertEqual(editor.backspaces, 0)
        }
    }

    @MainActor
    func testEscClosesOnlyTheChoiceListAndLateOptionsStayHidden() async throws {
        enableChoiceShortcuts()
        let editor = Editor("We should")
        let controller = controller(editor)
        controller.trigger()
        try XCTUnwrap(editor.replies.first)(" call")
        await drainMainQueue()
        for _ in 0..<2 {
            XCTAssertTrue(try consumes(0, in: controller, flags: .maskControl))
            await drainMainQueue()
        }
        XCTAssertEqual(editor.lists.count, 2)
        try XCTUnwrap(editor.lists.last)(["review"])
        await drainMainQueue()
        XCTAssertTrue(try consumes(53, in: controller))
        await drainMainQueue()
        try XCTUnwrap(editor.lists.first)(["check"])
        await drainMainQueue()
        XCTAssertEqual(controller.suggestion, " call")
        XCTAssertTrue(try consumes(48, in: controller))
        XCTAssertEqual(editor.inserted, " call")
    }

    @MainActor
    func testRapidTabAndOptionTabWithDelayedFieldUpdates() async throws {
        let editor = Editor("We should")
        let controller = controller(editor)
        let original = Settings.accepted
        XCTAssertFalse(try consumes(48, in: controller))
        controller.trigger()
        try XCTUnwrap(editor.replies.first)(" check the report.")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: controller))
        XCTAssertEqual(controller.suggestion, " the report.")
        XCTAssertTrue(try consumes(48, in: controller))
        XCTAssertEqual(editor.inserted, " check the")
        XCTAssertTrue(try consumes(48, in: controller, flags: .maskAlternate))
        XCTAssertEqual(editor.inserted, " check the report.")
        XCTAssertNil(controller.suggestion)
        XCTAssertFalse(try consumes(48, in: controller))
        XCTAssertEqual(Settings.accepted, original, "A practice field must not change the statistics.")
    }

    @MainActor
    func testOnlyTheFinalVisibleSuggestionIsReadyForFullAcceptance() async throws {
        let editor = Editor("We should ")
        let controller = controller(editor)
        controller.trigger()
        try XCTUnwrap(editor.previews.first ?? nil)("check")
        await drainMainQueue()
        XCTAssertEqual(controller.suggestion, "check")
        XCTAssertNil(controller.finalSuggestion)
        try XCTUnwrap(editor.replies.first)("check the report")
        await drainMainQueue()
        XCTAssertEqual(controller.finalSuggestion, "check the report")
        try XCTUnwrap(editor.previews.first ?? nil)("ignore")
        await drainMainQueue()
        XCTAssertEqual(controller.finalSuggestion, "check the report")
        controller.dismiss()
        XCTAssertNil(controller.finalSuggestion)
    }

    @MainActor
    func testTypingIntoPreviewCancelsLateCompletionAndAvoidsRepeatingText() async throws {
        let editor = Editor("We should ")
        let controller = controller(editor)
        controller.trigger()
        try XCTUnwrap(editor.previews.first ?? nil)("check")
        await drainMainQueue()
        XCTAssertFalse(try consumes(8, in: controller, text: "c"))
        editor.field = editor.field.inserting("c")
        try XCTUnwrap(editor.replies.first)("check the report")
        await drainMainQueue()
        XCTAssertEqual(controller.suggestion, "heck the report")
        XCTAssertTrue(try consumes(48, in: controller))
        XCTAssertEqual(editor.inserted, "heck")
        XCTAssertEqual(editor.replies.count, 1)
    }

    @MainActor
    func testRapidSecondTabDoesNotInsertIntoAModifiedField() async throws {
        let editor = Editor("We should")
        let controller = controller(editor)
        controller.trigger()
        try XCTUnwrap(editor.replies.first)(" check the report")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: controller))
        editor.field = Editor("Another draft").field
        XCTAssertFalse(try consumes(48, in: controller))
        XCTAssertNil(controller.suggestion)
        XCTAssertEqual(editor.inserted, " check")
    }

    @MainActor
    func testEscapeDismissesPreviewAndLateReplyCannotRestoreIt() async throws {
        let editor = Editor("We should ")
        let controller = controller(editor)
        controller.trigger()
        try XCTUnwrap(editor.previews.first ?? nil)("check")
        await drainMainQueue()
        XCTAssertTrue(try consumes(53, in: controller))
        try XCTUnwrap(editor.replies.first)("check this")
        await drainMainQueue()
        XCTAssertNil(controller.suggestion)
        XCTAssertFalse(try consumes(53, in: controller))
        XCTAssertTrue(editor.inserted.isEmpty)
    }

    @MainActor
    func testEmojiAndTypoNeverDeleteChangedText() throws {
        for prefix in ["Look :fire:", "I will recieve "] {
            let editor = Editor(prefix)
            let controller = controller(editor)
            controller.trigger()
            XCTAssertNotNil(controller.suggestion)
            editor.field = Editor("Other text").field
            XCTAssertFalse(try consumes(48, in: controller))
            XCTAssertEqual(editor.backspaces, 0)
            XCTAssertTrue(editor.inserted.isEmpty)
        }
    }

    @MainActor
    func testEmojiAndTypoReplaceOnlyTheExpectedCharacters() throws {
        for (prefix, deleted, inserted) in [("Look :fire:", 6, "🔥"), ("I will recieve ", 8, "receive ")] {
            let editor = Editor(prefix)
            let controller = controller(editor)
            controller.trigger()
            XCTAssertTrue(try consumes(48, in: controller))
            XCTAssertEqual(editor.backspaces, deleted)
            XCTAssertEqual(editor.inserted, inserted)
            XCTAssertTrue(editor.replies.isEmpty)
        }
    }

    func testSynonymsPreserveSelectedSpacesAndRequireTheOriginalSelection() {
        let field = AXUIElementCreateApplication(getpid())
        func selection(_ location: Int, _ site: String) -> AX.Selection {
            .init(element: field, domain: site, location: location, selected: " good  ", rect: .zero,
                  before: "It is", after: "today.")
        }
        let original = selection(5, "example.org")
        XCTAssertEqual(original.text, "good")
        XCTAssertEqual(original.replacing(with: "great"), " great  ")
        XCTAssertTrue(original.matches(selection(5, "example.org")))
        XCTAssertFalse(original.matches(selection(6, "example.org")))
        XCTAssertFalse(original.matches(selection(5, "example.net")))
    }

    @MainActor
    func testAlternativesDoNotRunOnPersonalDetailPrompts() async throws {
        enableChoiceShortcuts()
        for prompt in ["My name is", "My email address is", "Our meeting starts at"] {
            let editor = Editor(prompt)
            let controller = controller(editor)
            controller.trigger()
            try XCTUnwrap(editor.replies.first)(" Alex")
            await drainMainQueue()
            XCTAssertTrue(try consumes(0, in: controller, flags: .maskControl))
            await drainMainQueue()
            XCTAssertTrue(editor.lists.isEmpty, prompt)
        }
    }

    @MainActor
    func testSecureInputBlocksSuggestionsAndDismissesActiveOverlay() async throws {
        var secure = false
        let editor = Editor("We should")
        let controller = Controller(llm: editor, readContext: { editor.field }, readSelection: { editor.selection },
                                    isSecureInput: { secure }, postEvent: editor.receive)
        Settings.enabled = true
        Settings.appRules = ["test.editor": true]
        Settings.pauseOnBattery = false
        Settings.batteryOnDemand = false
        Settings.pauseLowPower = false
        defer { controller.dismiss() }

        controller.trigger()
        try XCTUnwrap(editor.replies.first)(" check the report")
        await drainMainQueue()
        XCTAssertEqual(controller.suggestion, " check the report")

        secure = true
        controller.trigger(force: true)
        XCTAssertNil(controller.suggestion)
        XCTAssertEqual(editor.replies.count, 1)
    }

    @MainActor
    func testGlobalTimedPauseBlocksSuggestionsUntilResumed() async throws {
        let editor = Editor("We should")
        let controller = controller(editor)
        controller.pauseGlobally(for: 60)
        XCTAssertTrue(controller.isTemporarilyPaused)
        controller.trigger()
        XCTAssertTrue(editor.replies.isEmpty)
        controller.resumeGlobalPause()
        XCTAssertFalse(controller.isTemporarilyPaused)
        controller.trigger()
        XCTAssertEqual(editor.replies.count, 1)
    }

    @MainActor
    func testChoicesPanelSupportsArrowNavigationAndReturnAcceptance() async throws {
        enableChoiceShortcuts()
        let editor = Editor("We should")
        let controller = controller(editor)
        controller.trigger()
        try XCTUnwrap(editor.replies.first)(" call")
        await drainMainQueue()
        XCTAssertTrue(try consumes(0, in: controller, flags: .maskControl))
        await drainMainQueue()
        try XCTUnwrap(editor.lists.first)(["call", "review the notes", "check again"])
        await drainMainQueue()
        // Down twice selects "check again", Up once returns to "review the notes", Return inserts it.
        XCTAssertTrue(try consumes(125, in: controller))
        XCTAssertTrue(try consumes(125, in: controller))
        XCTAssertTrue(try consumes(126, in: controller))
        XCTAssertTrue(try consumes(36, in: controller))
        await drainMainQueue()
        XCTAssertEqual(editor.inserted, " review the notes")
        XCTAssertNil(controller.suggestion)
    }

    @MainActor
    func testInstructionWordsPreventFalseTypoGuard() {
        let savedInstr = Settings.instructions
        let savedRecord = Settings.recordWriting
        defer { Settings.instructions = savedInstr; Settings.recordWriting = savedRecord }
        Settings.instructions = "Working on ZxqvbnApp."
        Settings.recordWriting = false
        let editor = Editor("I opened ZxqvbnApp ")
        let controller = controller(editor)
        controller.trigger()
        XCTAssertEqual(editor.replies.count, 1)
    }

    @MainActor
    func testDismissingATypoFixWithEscapeIgnoresThatWordForTheSession() throws {
        let editor = Editor("I will recieve ")
        let controller = controller(editor)
        controller.trigger()
        XCTAssertEqual(controller.suggestion, "receive")
        XCTAssertTrue(editor.replies.isEmpty)
        XCTAssertTrue(try consumes(53, in: controller))
        XCTAssertNil(controller.suggestion)
        controller.trigger(force: true)
        XCTAssertEqual(editor.replies.count, 1)
    }

    @MainActor
    func testCustomVocabularySkipsTypoGuard() {
        let saved = Settings.customVocabulary
        defer { Settings.customVocabulary = saved }
        Settings.customVocabulary = ["RecieveApp"]
        let editor = Editor("I opened RecieveApp ")
        let controller = controller(editor)
        controller.trigger()
        XCTAssertEqual(editor.replies.count, 1)
    }

    @MainActor
    func testUndoShortcutRevertsChainedTabsTypoFixAndEmojiSafely() async throws {
        let savedUndo = Settings.keyUndo
        defer { Settings.keyUndo = savedUndo }
        Settings.keyUndo = Shortcut(code: 51, flags: [.control, .option], label: "⌫")

        // Chained Tab accepts undo in one press when the field matches.
        let editor = Editor("We should")
        let controller = controller(editor)
        controller.trigger()
        try XCTUnwrap(editor.replies.first)(" check the report.")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: controller))
        editor.field = editor.field.inserting(" check")
        XCTAssertTrue(try consumes(48, in: controller))
        editor.field = editor.field.inserting(" the")
        XCTAssertEqual(editor.inserted, " check the")
        XCTAssertTrue(try consumes(51, in: controller, flags: [.maskControl, .maskAlternate]))
        XCTAssertEqual(editor.backspaces, " check the".count)
        // Pressing undo again has nothing left to revert.
        XCTAssertFalse(try consumes(51, in: controller, flags: [.maskControl, .maskAlternate]))

        // Typo fix undo deletes the fix and restores the original word.
        let typoEditor = Editor("I will recieve ")
        let typoCtrl = self.controller(typoEditor)
        typoCtrl.trigger()
        XCTAssertTrue(try consumes(48, in: typoCtrl))
        typoEditor.field = typoEditor.field.replacingSuffix(8, with: "receive ")
        typoEditor.inserted = ""
        typoEditor.backspaces = 0
        XCTAssertTrue(try consumes(51, in: typoCtrl, flags: [.maskControl, .maskAlternate]))
        XCTAssertEqual(typoEditor.backspaces, "receive ".count)
        XCTAssertEqual(typoEditor.inserted, "recieve ")

        // Changed text prevents undo from deleting unrelated user edits.
        let staleEditor = Editor("Look :fire:")
        let staleCtrl = self.controller(staleEditor)
        staleCtrl.trigger()
        XCTAssertTrue(try consumes(48, in: staleCtrl))
        staleEditor.field = Editor("Different text").field
        staleEditor.backspaces = 0
        XCTAssertFalse(try consumes(51, in: staleCtrl, flags: [.maskControl, .maskAlternate]))
        XCTAssertEqual(staleEditor.backspaces, 0)
    }

    @MainActor
    func testCriticalThermalStateSkipsAutomaticTriggersButAllowsForced() {
        let editor = Editor("We should")
        let ctrl = Controller(llm: editor, readContext: { editor.field }, readSelection: { nil },
                              isSecureInput: { false }, thermalState: { .critical }, postEvent: editor.receive)
        Settings.enabled = true
        Settings.appRules = ["test.editor": true]
        Settings.pauseOnBattery = false
        Settings.batteryOnDemand = false
        Settings.pauseLowPower = false
        defer { ctrl.dismiss() }

        ctrl.trigger()
        XCTAssertTrue(editor.replies.isEmpty)
        ctrl.trigger(force: true)
        XCTAssertEqual(editor.replies.count, 1)
    }

    @MainActor
    func testPerAppCompletionLengthClampsShortAndWordOnlyInController() async throws {
        let savedMax = Settings.maxTokens
        let savedAppLengths = Settings.appLengths
        defer { Settings.maxTokens = savedMax; Settings.appLengths = savedAppLengths }

        Settings.maxTokens = 32
        Settings.appLengths = ["test.editor": 6]
        let shortEditor = Editor("We should")
        let shortCtrl = controller(shortEditor)
        shortCtrl.trigger()
        XCTAssertNotNil(shortEditor.previews.first ?? nil)
        try XCTUnwrap(shortEditor.replies.first)(" review the quarterly report tomorrow.")
        await drainMainQueue()
        XCTAssertEqual(shortCtrl.suggestion, " review the")

        Settings.appLengths = ["test.editor": 0]
        let wordEditor = Editor("We are build")
        let wordCtrl = controller(wordEditor)
        wordCtrl.trigger()
        XCTAssertNil(wordEditor.previews.first ?? nil)
        try XCTUnwrap(wordEditor.replies.first)("ing the new release.")
        await drainMainQueue()
        XCTAssertEqual(wordCtrl.suggestion, "ing")
    }

    @MainActor
    func testEmojiPickerSupportsRightAndLeftArrows() throws {
        let matches = Emoji.search("heart")
        XCTAssertGreaterThan(matches.count, 1)
        let editor = Editor("Send :heart")
        let ctrl = controller(editor)
        ctrl.trigger()
        let first = try XCTUnwrap(ctrl.suggestion)
        XCTAssertEqual(first, matches[0].char)
        XCTAssertTrue(try consumes(124, in: ctrl))
        XCTAssertEqual(ctrl.suggestion, matches[1].char)
        XCTAssertTrue(try consumes(123, in: ctrl))
        XCTAssertEqual(ctrl.suggestion, first)
    }

    @MainActor
    func testSynonymsRespectGlobalPauseAndSecureInput() throws {
        enableChoiceShortcuts()
        var secure = false
        let editor = Editor("Big update")
        editor.selection = AX.Selection(element: editor.field.element, domain: "editor.test", location: 0, selected: "Big",
                                        rect: NSRect(x: -16000, y: -16000, width: 30, height: 16), before: "", after: " update")
        Settings.enabled = true
        Settings.appRules = ["test.editor": true]

        // Global pause passes synonym shortcut through and blocks automatic selection checks past the real timer.
        var selectionReads = 0
        let pausedCtrl = Controller(llm: editor, readContext: { editor.field },
                                    readSelection: { selectionReads += 1; return editor.selection },
                                    isSecureInput: { secure }, selectionDelayMs: 20, postEvent: editor.receive)
        defer { pausedCtrl.dismiss() }
        Settings.synonymsMode = 1
        pausedCtrl.pauseGlobally(for: 60)
        XCTAssertFalse(try consumes(1, in: pausedCtrl, flags: .maskControl))
        let mouseUp = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                                            mouseCursorPosition: .zero, mouseButton: .left))
        XCTAssertNotNil(pausedCtrl.handle(type: .leftMouseUp, event: mouseUp))
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        XCTAssertEqual(selectionReads, 0)
        XCTAssertTrue(editor.lists.isEmpty)
        pausedCtrl.resumeGlobalPause()

        // Secure Input blocks both shortcut and mouse-selection synonym triggers past the real timer.
        secure = true
        XCTAssertFalse(try consumes(1, in: pausedCtrl, flags: .maskControl))
        XCTAssertNotNil(pausedCtrl.handle(type: .leftMouseUp, event: mouseUp))
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        XCTAssertEqual(selectionReads, 0)
        XCTAssertTrue(editor.lists.isEmpty)

        // When resumed and Secure Input is off, automatic mouse selection triggers after selectionDelayMs.
        secure = false
        XCTAssertNotNil(pausedCtrl.handle(type: .leftMouseUp, event: mouseUp))
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        XCTAssertEqual(selectionReads, 1)
        XCTAssertEqual(editor.lists.count, 1)
    }

    @MainActor
    func testTemporaryAppOverrideCannotBypassSensitivePasswordManager() {
        let savedRules = Settings.appRules
        defer { Settings.appRules = savedRules }
        Settings.appRules = [:]
        let ctrl = Controller(readContext: { nil }, readSelection: { nil })
        ctrl.setTemporaryOverride(for: "com.apple.Passwords", enabled: true)
        XCTAssertNil(ctrl.temporaryOverride(for: "com.apple.Passwords"))
        XCTAssertFalse(ctrl.isAllowed("com.apple.Passwords"))
        // Once explicitly enabled in App Settings, temporary pause override works as expected.
        Settings.appRules = ["com.apple.Passwords": true]
        XCTAssertTrue(ctrl.isAllowed("com.apple.Passwords"))
        ctrl.setTemporaryOverride(for: "com.apple.Passwords", enabled: false)
        XCTAssertFalse(ctrl.isAllowed("com.apple.Passwords"))
    }

    @MainActor
    func testInsertionConfirmationPreventsFailedInsertsAndCountsConfirmedChainedTabs() async throws {
        let savedRecord = Settings.recordWriting
        defer { Settings.recordWriting = savedRecord }
        Settings.recordWriting = false
        Settings.resetStats()

        // Failed insertion: target editor ignores synthetic events across all retries -> zero stats recorded.
        let blocked = Editor("We should", isPractice: false)
        let blockedCtrl = Controller(llm: blocked, readContext: { blocked.field }, readSelection: { nil },
                                     isSecureInput: { false }, commitDelayMs: 60_000, postEvent: blocked.receive)
        Settings.enabled = true
        Settings.appRules = ["test.editor": true]
        Settings.pauseOnBattery = false
        Settings.batteryOnDemand = false
        Settings.pauseLowPower = false
        defer { blockedCtrl.dismiss() }
        blockedCtrl.trigger()
        try XCTUnwrap(blocked.replies.first)(" check the report.")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: blockedCtrl))
        for _ in 0..<5 { blockedCtrl.verifyPendingCommits() }
        XCTAssertEqual(Settings.accepted, 0)
        XCTAssertEqual(Settings.wordsAccepted, 0)

        // Mid-line spoof check: editor rejects insertion, user moves caret past existing " review" -> NOT confirmed.
        let midLine = Editor("We should", suffix: " review tomorrow", isPractice: false)
        let midCtrl = Controller(llm: midLine, readContext: { midLine.field }, readSelection: { nil },
                                 isSecureInput: { false }, commitDelayMs: 60_000, postEvent: midLine.receive)
        defer { midCtrl.dismiss() }
        midCtrl.trigger()
        try XCTUnwrap(midLine.replies.first)(" review the report")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: midCtrl))
        // Simulate caret moving right over existing " review" (trailingLength shrinks from 16 to 9).
        midLine.field = Editor("We should review", suffix: " tomorrow", isPractice: false).field
        midCtrl.verifyPendingCommits()
        XCTAssertEqual(Settings.accepted, 0)
        XCTAssertEqual(Settings.wordsAccepted, 0)

        // Slow editor: unchanged on first two checks, then updated -> confirmed on retry!
        let slow = Editor("We should", isPractice: false)
        let slowCtrl = Controller(llm: slow, readContext: { slow.field }, readSelection: { nil },
                                  isSecureInput: { false }, commitDelayMs: 60_000, postEvent: slow.receive)
        defer { slowCtrl.dismiss() }
        slowCtrl.trigger()
        try XCTUnwrap(slow.replies.first)(" check the report.")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: slowCtrl))
        slowCtrl.verifyPendingCommits()   // retry 1: still unchanged
        XCTAssertEqual(Settings.accepted, 0)
        slow.field = slow.field.inserting(" check")
        XCTAssertTrue(try consumes(48, in: slowCtrl))
        slow.field = slow.field.inserting(" the now")
        slowCtrl.verifyPendingCommits()
        XCTAssertEqual(Settings.accepted, 1)
        XCTAssertEqual(Settings.wordsAccepted, 2)

        // Typo fix and emoji counters also require confirmed insertion.
        let fixEditor = Editor("I will recieve ", isPractice: false)
        let fixCtrl = Controller(llm: fixEditor, readContext: { fixEditor.field }, readSelection: { nil },
                                 isSecureInput: { false }, commitDelayMs: 60_000, postEvent: fixEditor.receive)
        defer { fixCtrl.dismiss() }
        fixCtrl.trigger()
        XCTAssertTrue(try consumes(48, in: fixCtrl))
        for _ in 0..<5 { fixCtrl.verifyPendingCommits() }
        XCTAssertEqual(Settings.fixesApplied, 0)
        fixCtrl.trigger()
        XCTAssertTrue(try consumes(48, in: fixCtrl))
        fixEditor.field = fixEditor.field.replacingSuffix(8, with: "receive ")
        fixCtrl.verifyPendingCommits()
        XCTAssertEqual(Settings.fixesApplied, 1)

        let emojiEditor = Editor("Look :fire:", isPractice: false)
        let emojiCtrl = Controller(llm: emojiEditor, readContext: { emojiEditor.field }, readSelection: { nil },
                                   isSecureInput: { false }, commitDelayMs: 60_000, postEvent: emojiEditor.receive)
        defer { emojiCtrl.dismiss() }
        emojiCtrl.trigger()
        XCTAssertTrue(try consumes(48, in: emojiCtrl))
        for _ in 0..<5 { emojiCtrl.verifyPendingCommits() }
        XCTAssertEqual(Settings.emojiInserted, 0)
        emojiCtrl.trigger()
        XCTAssertTrue(try consumes(48, in: emojiCtrl))
        emojiEditor.field = emojiEditor.field.replacingSuffix(6, with: "🔥")
        emojiCtrl.verifyPendingCommits()
        XCTAssertEqual(Settings.emojiInserted, 1)
    }

    @MainActor
    func testWordOnlyModeFiltersAlternativesAndAcceptsCustomVocabulary() {
        XCTAssertEqual(Controller.restOfWord("App works", after: "We built Zxqvbn", knownWord: { $0 == "ZxqvbnApp" }), "App")
        XCTAssertEqual(Controller.restOfWord("App works", after: "We built Zxqvbn"), "")
        let filtered = Controller.alternativeOptions([" the report", "ing the draft", "xyz yesterday", "s fast"],
                                                     after: "We are build", maxTokens: 0)
        XCTAssertEqual(filtered, ["ing", "s"])
    }

    @MainActor
    func testEmojiArrowsValidateFieldEscapePauseIsFieldScopedAndScrollOrPassTabDismisses() async throws {
        let savedEscape = Settings.escapePauses
        let savedPassTab = Settings.keyPassTab
        defer { Settings.escapePauses = savedEscape; Settings.keyPassTab = savedPassTab }

        // Stale emoji picker must not consume arrow keys once focus changed.
        let emojiEditor = Editor("Send :heart")
        let emojiCtrl = controller(emojiEditor)
        emojiCtrl.trigger()
        XCTAssertNotNil(emojiCtrl.suggestion)
        emojiEditor.field = Editor("Another text box").field
        XCTAssertFalse(try consumes(124, in: emojiCtrl))
        XCTAssertNil(emojiCtrl.suggestion)

        // Escape pause applies only to the same field; switching domains immediately re-enables suggestions.
        Settings.escapePauses = true
        let editor = Editor("We should", domain: "mail.example.test")
        let ctrl = controller(editor)
        ctrl.trigger()
        try XCTUnwrap(editor.replies.first)(" meet tomorrow.")
        await drainMainQueue()
        XCTAssertTrue(try consumes(53, in: ctrl))
        ctrl.trigger()
        XCTAssertEqual(editor.replies.count, 1)
        editor.field = Editor("We should", domain: "docs.example.test").field
        ctrl.trigger()
        XCTAssertEqual(editor.replies.count, 2)

        // Scroll wheel dismisses visible suggestion and passes the event through.
        try XCTUnwrap(editor.replies.last)(" review the draft.")
        await drainMainQueue()
        XCTAssertNotNil(ctrl.suggestion)
        let scroll = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -2, wheel2: 0, wheel3: 0))
        XCTAssertNotNil(ctrl.handle(type: .scrollWheel, event: scroll))
        XCTAssertNil(ctrl.suggestion)

        // Pass Tab shortcut dismisses the visible suggestion and sends a literal Tab key to the app.
        Settings.keyPassTab = Shortcut(code: 48, flags: .shift, label: "⇥")
        ctrl.trigger()
        try XCTUnwrap(editor.replies.last)(" review the draft.")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: ctrl, flags: .maskShift))
        XCTAssertNil(ctrl.suggestion)
        XCTAssertEqual(editor.tabs, 1)
    }

    @MainActor
    func testTypeAheadDuringStreamingKeepsInFlightGenerationAlive() async throws {
        let editor = Editor("We should")
        let ctrl = controller(editor)
        ctrl.trigger()
        let preview = try XCTUnwrap(editor.previews.first ?? nil)
        preview(" review")
        await drainMainQueue()
        XCTAssertEqual(ctrl.suggestion, " review")
        XCTAssertNil(ctrl.finalSuggestion)

        // Typing matching characters advances the preview without starting a new request.
        XCTAssertFalse(try consumes(49, in: ctrl, text: " "))
        editor.field = editor.field.inserting(" ")
        XCTAssertFalse(try consumes(15, in: ctrl, text: "r"))
        editor.field = editor.field.inserting("r")
        XCTAssertEqual(ctrl.suggestion, "eview")
        XCTAssertEqual(editor.replies.count, 1)

        // Final reply from the same generation seamlessly appends the remaining words.
        try XCTUnwrap(editor.replies.first)(" review the quarterly report.")
        await drainMainQueue()
        XCTAssertEqual(ctrl.finalSuggestion, "eview the quarterly report.")

        // Final reply arriving BEFORE Accessibility reports the typed character stays visible until field catches up.
        let lagging = Editor("We should")
        let lagCtrl = controller(lagging)
        lagCtrl.trigger()
        try XCTUnwrap(lagging.previews.first ?? nil)(" review")
        await drainMainQueue()
        XCTAssertFalse(try consumes(49, in: lagCtrl, text: " "))
        // Intentionally do NOT update lagging.field yet; final response arrives first!
        try XCTUnwrap(lagging.replies.first)(" review the quarterly report.")
        await drainMainQueue()
        XCTAssertEqual(lagCtrl.finalSuggestion, "review the quarterly report.")
    }

    @MainActor
    func testDelayedCallbacksNeverReadAccessibilityDuringSecureInputOrPause() async throws {
        var secure = false
        var reads = 0
        let editor = Editor("We should", isPractice: false)
        let ctrl = Controller(llm: editor, readContext: { reads += 1; return editor.field }, readSelection: { nil },
                              isSecureInput: { secure }, commitDelayMs: 60_000, postEvent: editor.receive)
        Settings.enabled = true
        Settings.appRules = ["test.editor": true]
        Settings.pauseOnBattery = false
        Settings.batteryOnDemand = false
        Settings.pauseLowPower = false
        defer { ctrl.dismiss() }

        ctrl.trigger()
        let lateReply = try XCTUnwrap(editor.replies.first)
        // Activate Secure Input before the model reply arrives: no AX read and no suggestion displayed.
        secure = true
        let readsBefore = reads
        lateReply(" finish the checklist.")
        await drainMainQueue()
        XCTAssertEqual(reads, readsBefore)
        XCTAssertNil(ctrl.suggestion)

        // Pending commit must not read Accessibility once globally paused.
        secure = false
        ctrl.trigger()
        try XCTUnwrap(editor.replies.last)(" check it.")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: ctrl))
        ctrl.pauseGlobally(for: 60)
        let readsAfterPause = reads
        ctrl.verifyPendingCommits()
        XCTAssertEqual(reads, readsAfterPause)
    }

    @MainActor
    func testRapidTypingPreservesHistoryAcceptanceOrderPassTabValidatesFieldAndCustomPrefixSkipsTypo() async throws {
        let savedRecord = Settings.recordWriting
        let savedWithout = Settings.recordWithoutAccept
        let savedVocab = Settings.customVocabulary
        let savedPassTab = Settings.keyPassTab
        defer {
            Settings.recordWriting = savedRecord
            Settings.recordWithoutAccept = savedWithout
            Settings.customVocabulary = savedVocab
            Settings.keyPassTab = savedPassTab
        }

        // Custom vocabulary prefix ("Zxqv" for "ZxqvbnApp") must not trigger the typo guard.
        Settings.customVocabulary = ["ZxqvbnApp"]
        let vocabEditor = Editor("I opened Zxqv")
        let vocabCtrl = controller(vocabEditor)
        vocabCtrl.trigger()
        XCTAssertEqual(vocabEditor.replies.count, 1)

        // Pass Tab must validate the active field and pass through without posting synthetic Tab after focus changes.
        Settings.keyPassTab = Shortcut(code: 48, flags: .shift, label: "⇥")
        let stalePass = Editor("We should")
        let stalePassCtrl = controller(stalePass)
        stalePassCtrl.trigger()
        try XCTUnwrap(stalePass.replies.first)(" review it.")
        await drainMainQueue()
        stalePass.field = Editor("Another window").field
        XCTAssertFalse(try consumes(48, in: stalePassCtrl, flags: .maskShift))
        XCTAssertEqual(stalePass.tabs, 0)
        XCTAssertNil(stalePassCtrl.suggestion)

        // Rapid Tab acceptance + continued typing preserves accepted sentence attribution in isolated History.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256)
        let history = History(directory: dir) { key }
        Settings.recordWriting = true
        Settings.recordWithoutAccept = false
        let editor = Editor("We should review", isPractice: false)
        let ctrl = Controller(llm: editor, readContext: { editor.field }, readSelection: { nil },
                              isSecureInput: { false }, commitDelayMs: 60_000, history: history, postEvent: editor.receive)
        defer { ctrl.dismiss() }
        ctrl.trigger()
        try XCTUnwrap(editor.replies.first)(" the quarterly report today.")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: ctrl))   // accepts " the"
        editor.field = editor.field.inserting(" the")
        XCTAssertFalse(try consumes(49, in: ctrl, text: " "))
        editor.field = editor.field.inserting(" quarterly report today.")
        // Triggering reads the newer state and verifies pending commits BEFORE updating tracker!
        ctrl.trigger()
        XCTAssertEqual(history.entries.map(\.text), ["We should review the quarterly report today."])
    }

    @MainActor
    func testPartialChainedTabCatchupPreReadTimerPreservationAndForceDuringPause() async throws {
        let savedRecord = Settings.recordWriting
        defer { Settings.recordWriting = savedRecord }
        Settings.recordWriting = false
        Settings.resetStats()

        // Partial catch-up after two rapid Tabs: first confirms while second stays pending for next tick.
        let partial = Editor("We should", isPractice: false)
        let partialCtrl = Controller(llm: partial, readContext: { partial.field }, readSelection: { nil },
                                     isSecureInput: { false }, commitDelayMs: 60_000, postEvent: partial.receive)
        Settings.enabled = true
        Settings.appRules = ["test.editor": true]
        Settings.pauseOnBattery = false
        Settings.batteryOnDemand = false
        Settings.pauseLowPower = false
        defer { partialCtrl.dismiss() }
        partialCtrl.trigger()
        try XCTUnwrap(partial.replies.first)(" check the report.")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: partialCtrl))   // Tab #1: " check"
        XCTAssertTrue(try consumes(48, in: partialCtrl))   // Tab #2: " the" (editor hasn't applied either yet!)
        partial.field = partial.field.inserting(" check")   // Editor applies ONLY Tab #1 so far.
        partialCtrl.verifyPendingCommits()
        XCTAssertEqual(Settings.accepted, 1)
        XCTAssertEqual(Settings.wordsAccepted, 1)
        partial.field = partial.field.inserting(" the")     // Editor now catches up to Tab #2.
        partialCtrl.verifyPendingCommits()
        XCTAssertEqual(Settings.accepted, 1)
        XCTAssertEqual(Settings.wordsAccepted, 2)

        // Unchanged preRead from trigger() must NOT cancel the scheduled commit verification timer.
        Settings.resetStats()
        let timerEditor = Editor("We should", isPractice: false)
        let timerCtrl = Controller(llm: timerEditor, readContext: { timerEditor.field }, readSelection: { nil },
                                   isSecureInput: { false }, commitDelayMs: 30, postEvent: timerEditor.receive)
        defer { timerCtrl.dismiss() }
        timerCtrl.trigger()
        try XCTUnwrap(timerEditor.replies.first)(" check it.")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: timerCtrl))
        // Simulate an unchanged preRead before the 30 ms timer fires.
        timerCtrl.verifyPendingCommits(using: timerEditor.field)
        timerEditor.field = timerEditor.field.inserting(" check")
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(Settings.accepted, 1)
        XCTAssertEqual(Settings.wordsAccepted, 1)

        // Queued forced trigger must NOT read Accessibility while globally paused.
        var reads = 0
        let pausedEditor = Editor("We should", isPractice: false)
        let pausedCtrl = Controller(llm: pausedEditor, readContext: { reads += 1; return pausedEditor.field },
                                    readSelection: { nil }, isSecureInput: { false }, postEvent: pausedEditor.receive)
        defer { pausedCtrl.dismiss() }
        pausedCtrl.pauseGlobally(for: 60)
        pausedCtrl.trigger(force: true)
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(pausedEditor.replies.isEmpty)
    }
}
