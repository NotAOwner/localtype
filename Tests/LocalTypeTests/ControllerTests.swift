import AppKit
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

        init(_ text: String, suffix: String = "") {
            field = FieldContext(element: AXUIElementCreateApplication(getpid()), prefix: text, rawPrefix: text,
                                 caretRect: NSRect(x: -16000, y: -16000, width: 1, height: 16),
                                 lineHeight: 16, bundleID: "test.editor", appName: "Test", pid: getpid(),
                                 domain: nil, caretIndex: text.utf16.count, style: nil,
                                 hasTextAfter: !suffix.isEmpty, textAfterMaxX: nil, isPractice: true,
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
            if event.getIntegerValueField(.keyboardEventKeycode) == 51 { backspaces += 1; return }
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
                                    readSelection: { editor.selection }, postEvent: editor.receive)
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
        XCTAssertEqual(controller.suggestion, "heck")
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
}
