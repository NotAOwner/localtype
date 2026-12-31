import AppKit
import ApplicationServices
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
    func testChoiceNavigationPassesThroughAfterAFieldOrSelectionChange() async throws {
        enableChoiceShortcuts()
        for code: CGKeyCode in [125, 126, 53] {
            let editor = Editor("We should")
            let ctrl = controller(editor)
            ctrl.trigger()
            try XCTUnwrap(editor.replies.first)(" call")
            await drainMainQueue()
            XCTAssertTrue(try consumes(0, in: ctrl, flags: .maskControl))
            await drainMainQueue()
            try XCTUnwrap(editor.lists.first)(["call", "review the notes", "check again"])
            await drainMainQueue()
            editor.field = Editor("Another draft").field
            XCTAssertFalse(try consumes(code, in: ctrl))
            XCTAssertNil(ctrl.suggestion)
            XCTAssertFalse(try consumes(18, in: ctrl))

            editor.selection = AX.Selection(element: editor.field.element, domain: "editor.test", location: 0,
                                            selected: "Another", rect: editor.field.caretRect, before: "", after: " draft")
            XCTAssertTrue(try consumes(1, in: ctrl, flags: .maskControl))
            await drainMainQueue()
            try XCTUnwrap(editor.lists.last)(["another", "different", "other"])
            await drainMainQueue()
            editor.selection = nil
            XCTAssertFalse(try consumes(code, in: ctrl))
            XCTAssertFalse(try consumes(19, in: ctrl))
            XCTAssertEqual(editor.inserted, "")
        }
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
    func testUndoShorterReplacementInLongDocumentChecksAllKnownText() throws {
        let earlier = String(repeating: "📝ab", count: 420)
        func field(_ ending: String) -> FieldContext {
            // A new Accessibility snapshot fills the entire window from earlier in the document.
            Editor(earlier + ending).field.inserting("")
        }
        for changed in [false, true] {
            let editor = Editor("")
            editor.field = field("Look :fire:")
            let ctrl = controller(editor)
            ctrl.trigger()
            XCTAssertTrue(try consumes(48, in: ctrl))
            XCTAssertEqual(editor.inserted, "🔥")
            editor.field = field(changed ? "Book 🔥" : "Look 🔥")
            XCTAssertEqual(editor.field.rawPrefix.utf16.count, FieldContext.windowSize)
            editor.inserted = ""
            editor.backspaces = 0
            XCTAssertEqual(ctrl.undoLastAcceptance(), !changed)
            XCTAssertEqual(editor.inserted, changed ? "" : ":fire:")
            XCTAssertEqual(editor.backspaces, changed ? 0 : 1)
        }
    }

    @MainActor
    func testTemporaryPauseCancelsAnUnconfirmedEditAndOldUndo() async throws {
        let editor = Editor("We should", isPractice: false)
        let ctrl = controller(editor)
        ctrl.trigger()
        try XCTUnwrap(editor.replies.last)(" check this")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: ctrl))
        editor.field = editor.field.inserting(" check")
        ctrl.pauseGlobally(for: 60)
        ctrl.resumeGlobalPause()
        ctrl.verifyPendingCommits()
        XCTAssertFalse(ctrl.undoLastAcceptance())
        XCTAssertEqual(Settings.accepted, 0)
        XCTAssertEqual(editor.backspaces, 0)
    }

    @MainActor
    func testUndoStopsAtTheMostRecentSuggestionEvenWhenTheEditorRefills() async throws {
        let editor = Editor("We should")
        let ctrl = controller(editor)
        ctrl.trigger()
        try XCTUnwrap(editor.replies.last)(" check this")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: ctrl, flags: .maskAlternate))
        editor.field = editor.field.inserting(" check this")
        // The automatic refill starts a new suggestion with no intervening user keystroke.
        ctrl.trigger()
        try XCTUnwrap(editor.replies.last)(" again tomorrow")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: ctrl))
        editor.field = editor.field.inserting(" again")
        XCTAssertTrue(try consumes(48, in: ctrl))
        editor.field = editor.field.inserting(" tomorrow")
        XCTAssertTrue(ctrl.undoLastAcceptance())
        XCTAssertEqual(editor.backspaces, " again tomorrow".count)
        XCTAssertFalse(ctrl.undoLastAcceptance())
    }

    @MainActor
    func testImmediateUndoDiscardsUnconfirmedAcceptanceBeforeRetyping() async throws {
        Settings.matchAppearance = false
        let editor = Editor("We should", isPractice: false)
        let ctrl = Controller(llm: editor, readContext: { editor.field }, isSecureInput: { false },
                              commitDelayMs: 60_000, postEvent: editor.receive)
        defer { ctrl.dismiss() }
        ctrl.trigger()
        try XCTUnwrap(editor.replies.last)(" check")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: ctrl))
        editor.field = editor.field.inserting(" check")
        XCTAssertTrue(ctrl.undoLastAcceptance())
        // The writer retypes the same word before the delayed verification runs.
        editor.field = Editor("We should check", isPractice: false).field
        ctrl.verifyPendingCommits()
        XCTAssertEqual(Settings.accepted, 0)
        XCTAssertEqual(Settings.wordsAccepted, 0)
    }

    @MainActor
    func testInterruptedKeyEventsDiscardPendingRepliesUntilAFreshTrigger() async throws {
        for interruption: CGEventType in [.tapDisabledByTimeout, .tapDisabledByUserInput] {
            let editor = Editor("We should")
            let ctrl = controller(editor)
            ctrl.trigger()
            let preview = try XCTUnwrap(editor.previews.first ?? nil)
            preview(" check")
            await drainMainQueue()
            XCTAssertEqual(ctrl.suggestion, " check")
            let event = try XCTUnwrap(CGEvent(source: nil))
            XCTAssertNotNil(ctrl.handle(type: interruption, event: event))
            XCTAssertNil(ctrl.suggestion)
            try XCTUnwrap(editor.replies.first)(" check the report")
            await drainMainQueue()
            XCTAssertFalse(try consumes(48, in: ctrl))
            XCTAssertTrue(editor.inserted.isEmpty)
            ctrl.trigger()
            try XCTUnwrap(editor.replies.last)(" review the plan")
            await drainMainQueue()
            XCTAssertEqual(ctrl.suggestion, " review the plan")
        }
    }

    @MainActor
    func testSecureInputStopsWindowReadsAndPassesGlobalShortcutThrough() async throws {
        var secure = false
        let editor = Editor("We should", isPractice: false)
        let ctrl = Controller(llm: editor, readContext: { editor.field }, isSecureInput: { secure },
                              sameWindow: { _, _ in XCTFail("Read a window during Secure Input"); return true },
                              postEvent: editor.receive)
        defer { ctrl.dismiss() }
        Settings.keyToggleGlobal = Shortcut(code: 8, flags: [.control, .option], label: "C")
        for event: AX.WindowEvent in [.focusedElementChanged(editor.field.element), .windowMoved(editor.field.element)] {
            secure = false
            ctrl.trigger()
            try XCTUnwrap(editor.replies.last)(" check this")
            await drainMainQueue()
            XCTAssertNotNil(ctrl.suggestion)
            secure = true
            ctrl.handleWindowEvent(event)
            XCTAssertNil(ctrl.suggestion)
            XCTAssertFalse(try consumes(8, in: ctrl, flags: [.maskControl, .maskAlternate]))
            await drainMainQueue()
            XCTAssertTrue(Settings.enabled)
        }
    }

    @MainActor
    func testSecureInputHidesSuggestionsAndSynonymsWithoutFurtherKeyEvents() async throws {
        enableChoiceShortcuts()
        let editor = Editor("We should")
        var secure = false
        var reads = 0
        var secureChecks = 0
        let ctrl = Controller(llm: editor, readContext: { reads += 1; return editor.field },
                              readSelection: { reads += 1; return editor.selection },
                              isSecureInput: { secureChecks += 1; return secure }, postEvent: editor.receive)
        defer { ctrl.dismiss() }
        ctrl.trigger()
        try XCTUnwrap(editor.replies.first)(" check this")
        await drainMainQueue()
        XCTAssertNotNil(ctrl.suggestion)
        let before = reads
        secure = true
        for _ in 0..<100 where ctrl.suggestion != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(ctrl.suggestion)
        XCTAssertEqual(reads, before)

        secure = false
        editor.selection = AX.Selection(element: editor.field.element, domain: "editor.test", location: 3,
                                        selected: "should", rect: editor.field.caretRect, before: "We ", after: "")
        XCTAssertTrue(try consumes(1, in: ctrl, flags: .maskControl))
        await drainMainQueue()
        try XCTUnwrap(editor.lists.last)(["could", "must"])
        await drainMainQueue()
        XCTAssertTrue(try consumes(125, in: ctrl))
        let selectionReads = reads, initialChecks = secureChecks
        secure = true
        for _ in 0..<100 where secureChecks == initialChecks { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertGreaterThan(secureChecks, initialChecks)
        XCTAssertEqual(reads, selectionReads)
        let afterDismissal = secureChecks
        secure = false
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(secureChecks, afterDismissal, "The monitor must stop when no suggestion or list is visible")
        XCTAssertFalse(try consumes(36, in: ctrl))
        XCTAssertTrue(editor.inserted.isEmpty)
    }

    @MainActor
    func testSecureInputDuringAVisiblePreviewImmediatelyDropsItAndItsReply() async throws {
        var secure = false
        var reads = 0
        let editor = Editor("We should")
        let ctrl = Controller(llm: editor, readContext: { reads += 1; return editor.field },
                              isSecureInput: { secure }, postEvent: editor.receive)
        defer { ctrl.dismiss() }
        ctrl.trigger()
        let preview = try XCTUnwrap(editor.previews.first ?? nil)
        preview(" check")
        await drainMainQueue()
        XCTAssertEqual(ctrl.suggestion, " check")
        let before = reads
        secure = true
        XCTAssertFalse(try consumes(48, in: ctrl))
        XCTAssertNil(ctrl.suggestion)
        XCTAssertEqual(reads, before)
        secure = false
        try XCTUnwrap(editor.replies.last)(" check this")
        await drainMainQueue()
        XCTAssertNil(ctrl.suggestion)
        XCTAssertFalse(try consumes(48, in: ctrl))
        XCTAssertTrue(editor.inserted.isEmpty)
    }

    @MainActor
    func testPreviewCannotPersistOrReappearAfterFieldChanges() async throws {
        let editor = Editor("We should")
        let ctrl = controller(editor)
        ctrl.trigger()
        let preview = try XCTUnwrap(editor.previews.first ?? nil)
        preview(" check")
        await drainMainQueue()
        XCTAssertEqual(ctrl.suggestion, " check")
        let original = editor.field
        editor.field = Editor("A new draft").field
        preview(" check this")
        await drainMainQueue()
        XCTAssertNil(ctrl.suggestion)
        editor.field = original
        try XCTUnwrap(editor.replies.last)(" check this again")
        await drainMainQueue()
        XCTAssertNil(ctrl.suggestion)
    }

    @MainActor
    func testInvisibleEditorMarkersInsideAReplacementCannotDeleteUnrelatedText() throws {
        for raw in ["Look :fi\u{200B}re:", "I will rec\u{200B}ieve ", "Look :\u{200B}-)"] {
            let editor = Editor("")
            editor.field = editor.field.inserting(raw)
            let ctrl = controller(editor)
            ctrl.trigger()
            XCTAssertNil(ctrl.suggestion, raw)
            XCTAssertFalse(try consumes(48, in: ctrl))
            XCTAssertEqual(editor.backspaces, 0)
            XCTAssertTrue(editor.inserted.isEmpty)
        }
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
    func testOrdinaryTextFieldsWithCredentialsDoNotRequestSuggestionsOrSynonyms() async throws {
        enableChoiceShortcuts()
        for (prefix, suffix) in [("My password: ", ""), ("Here is the API key = ", ""), ("OTP:", " 123456"),
                                 ("Mi contraseña: ", ""), ("A note. ", "Access token: demo-value")] {
            let editor = Editor(prefix, suffix: suffix)
            let ctrl = controller(editor)
            ctrl.trigger(force: true)
            XCTAssertTrue(editor.replies.isEmpty, prefix)
            XCTAssertNil(ctrl.suggestion)
            editor.selection = AX.Selection(element: editor.field.element, domain: nil, location: prefix.utf16.count,
                                            selected: "exampleword", rect: editor.field.caretRect, before: prefix, after: suffix)
            _ = try consumes(1, in: ctrl, flags: .maskControl)
            await drainMainQueue()
            XCTAssertTrue(editor.lists.isEmpty, prefix + " | " + suffix)
        }
    }

    @MainActor
    func testWordOnlySkipsModelWorkAtBoundariesButKeepsFixesAndEmoji() async throws {
        Settings.maxTokens = 12
        Settings.domainLengths = ["example.test": 0]
        for prefix in ["We can ", "Well done!", "Number 4", "One more\n", "😊", "Report: "] {
            let editor = Editor(prefix, domain: "mail.example.test")
            let ctrl = controller(editor)
            ctrl.trigger()
            XCTAssertTrue(editor.replies.isEmpty, prefix)
            XCTAssertNil(ctrl.suggestion, prefix)
        }
        let emoji = Editor("Hi :fire:", domain: "example.test")
        let emojiCtrl = controller(emoji)
        emojiCtrl.trigger()
        XCTAssertEqual(emojiCtrl.suggestion, "🔥")
        XCTAssertTrue(emoji.replies.isEmpty)
        let typo = Editor("I will recieve ", domain: "example.test")
        let typoCtrl = controller(typo)
        typoCtrl.trigger()
        XCTAssertEqual(typoCtrl.suggestion, "receive")
        XCTAssertTrue(typo.replies.isEmpty)
        let contraction = Editor("I don’", domain: "example.test")
        let wordCtrl = controller(contraction)
        wordCtrl.trigger()
        try XCTUnwrap(contraction.replies.first)("t agree.")
        await drainMainQueue()
        XCTAssertEqual(wordCtrl.suggestion, "t")
    }

    @MainActor
    func testEscapeInAnotherFieldDoesNotIgnoreATypoOrConsumeTheKey() throws {
        let editor = Editor("I will recieve ")
        let ctrl = controller(editor)
        ctrl.trigger()
        XCTAssertEqual(ctrl.suggestion, "receive")
        editor.field = Editor("Other field").field
        XCTAssertFalse(try consumes(53, in: ctrl))
        XCTAssertNil(ctrl.suggestion)
        editor.field = Editor("I will recieve ").field
        ctrl.trigger(force: true)
        XCTAssertEqual(ctrl.suggestion, "receive")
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

    @MainActor
    func testWindowEventsDismissOverlayCancelInFlightAndKeepSameFocusedElement() async throws {
        let savedRecord = Settings.recordWriting
        defer { Settings.recordWriting = savedRecord }
        Settings.recordWriting = false
        Settings.enabled = true
        Settings.appRules = ["test.editor": true]
        Settings.pauseOnBattery = false
        Settings.batteryOnDemand = false
        Settings.pauseLowPower = false

        let editor = Editor("We should", isPractice: false)
        let ctrl = Controller(llm: editor, readContext: { editor.field }, readSelection: { nil },
                              isSecureInput: { false }, postEvent: editor.receive)
        defer { ctrl.dismiss() }

        // Window move while suggestion is visible dismisses overlay immediately.
        ctrl.trigger()
        try XCTUnwrap(editor.replies.first)(" check the report.")
        await drainMainQueue()
        XCTAssertEqual(ctrl.suggestion, " check the report.")
        ctrl.handleWindowEvent(.windowMoved(nil))
        XCTAssertNil(ctrl.suggestion)

        // Window resize while generation is in flight invalidates the late response.
        ctrl.trigger()
        let lateReply = try XCTUnwrap(editor.replies.last)
        ctrl.handleWindowEvent(.windowResized(nil))
        lateReply(" late response.")
        await drainMainQueue()
        XCTAssertNil(ctrl.suggestion)

        // Same focused element notification preserves active suggestion; different element resets it.
        ctrl.trigger()
        try XCTUnwrap(editor.replies.last)(" stay active.")
        await drainMainQueue()
        XCTAssertEqual(ctrl.suggestion, " stay active.")
        ctrl.handleWindowEvent(.focusedElementChanged(editor.field.element))
        XCTAssertEqual(ctrl.suggestion, " stay active.")

        let otherElement = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier + 1)
        ctrl.handleWindowEvent(.focusedElementChanged(otherElement))
        XCTAssertNil(ctrl.suggestion)

        // Window miniaturization also cancels active suggestions.
        ctrl.trigger()
        try XCTUnwrap(editor.replies.last)(" minimize test.")
        await drainMainQueue()
        XCTAssertEqual(ctrl.suggestion, " minimize test.")
        ctrl.handleWindowEvent(.windowMiniaturized(nil))
        XCTAssertNil(ctrl.suggestion)
    }

    @MainActor
    func testUnrelatedWindowResizeMoveAndMiniaturizeDoNotDisturbActiveSuggestionOrTyping() async throws {
        let savedRecord = Settings.recordWriting
        let savedDebounce = Settings.debounceMs
        defer { Settings.recordWriting = savedRecord; Settings.debounceMs = savedDebounce }
        Settings.recordWriting = false
        Settings.debounceMs = 40
        Settings.enabled = true
        Settings.appRules = ["test.editor": true]
        Settings.pauseOnBattery = false
        Settings.batteryOnDemand = false
        Settings.pauseLowPower = false

        let editor = Editor("We should", isPractice: false)
        let otherWindowEl = AXUIElementCreateApplication(getpid() + 1)
        var sameWindowChecks = 0
        let ctrl = Controller(llm: editor, readContext: { editor.field }, readSelection: { nil },
                              isSecureInput: { false }, sameWindow: { _, _ in sameWindowChecks += 1; return false },
                              postEvent: editor.receive)
        defer { ctrl.dismiss() }

        ctrl.trigger()
        try XCTUnwrap(editor.replies.first)(" check the report.")
        await drainMainQueue()
        XCTAssertEqual(ctrl.suggestion, " check the report.")

        ctrl.handleWindowEvent(.windowResized(otherWindowEl))
        ctrl.handleWindowEvent(.windowMoved(otherWindowEl))
        ctrl.handleWindowEvent(.windowMiniaturized(otherWindowEl))
        XCTAssertEqual(sameWindowChecks, 3)
        XCTAssertEqual(ctrl.suggestion, " check the report.")
        XCTAssertEqual(ctrl.finalSuggestion, " check the report.")

        // Typing with a pending debounce is also undisturbed by unrelated window resize.
        XCTAssertFalse(try consumes(0, in: ctrl, text: "a"))
        ctrl.handleWindowEvent(.windowResized(otherWindowEl))
        XCTAssertEqual(sameWindowChecks, 4)
        let deadline = Date().addingTimeInterval(1.0)
        while editor.replies.count < 2 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(editor.replies.count, 2)

        // After focus clears lastContext, an unrelated move or minimize before the first field read must NOT cancel the pending first suggestion.
        ctrl.resetWritingContext()
        XCTAssertFalse(try consumes(0, in: ctrl, text: "a"))
        ctrl.handleWindowEvent(.windowMoved(otherWindowEl))
        ctrl.handleWindowEvent(.windowMiniaturized(otherWindowEl))
        let firstReadDeadline = Date().addingTimeInterval(1.0)
        while editor.replies.count < 3 && Date() < firstReadDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(editor.replies.count, 3)
    }

    @MainActor
    func testActiveWindowResizePreservesDebounceAndVerifyWorkAndDismissesVisibleOverlay() async throws {
        let savedRecord = Settings.recordWriting
        let savedDebounce = Settings.debounceMs
        defer { Settings.recordWriting = savedRecord; Settings.debounceMs = savedDebounce }
        Settings.recordWriting = false
        Settings.debounceMs = 40
        Settings.enabled = true
        Settings.appRules = ["test.editor": true]
        Settings.pauseOnBattery = false
        Settings.batteryOnDemand = false
        Settings.pauseLowPower = false
        Settings.resetStats()

        let editor = Editor("We should", isPractice: false)
        let ctrl = Controller(llm: editor, readContext: { editor.field }, readSelection: { nil },
                              isSecureInput: { false }, sameWindow: { _, _ in true }, commitDelayMs: 60_000,
                              postEvent: editor.receive)
        defer { ctrl.dismiss() }

        // 1. Active-window resize during pending debounce preserves typing trigger.
        XCTAssertFalse(try consumes(0, in: ctrl, text: "a"))
        ctrl.handleWindowEvent(.windowResized(editor.field.element))
        let deadline = Date().addingTimeInterval(1.0)
        while editor.replies.isEmpty && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(editor.replies.count, 1)

        // 2. Active-window resize during verifyWork / pendingInsertions preserves remainder and pending commits.
        try XCTUnwrap(editor.replies.first)(" check the report.")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: ctrl))
        XCTAssertEqual(ctrl.suggestion, " the report.")
        ctrl.handleWindowEvent(.windowResized(editor.field.element))
        XCTAssertEqual(ctrl.suggestion, " the report.")
        editor.field = editor.field.inserting(" check")
        ctrl.verifyPendingCommits()
        XCTAssertEqual(Settings.accepted, 1)
        XCTAssertEqual(Settings.wordsAccepted, 1)

        // 3. Active-window resize with a visible overlay (and no verifyWork) dismisses overlay without clearing pending commits.
        Settings.resetStats()
        ctrl.dismiss()
        ctrl.trigger()
        try XCTUnwrap(editor.replies.last)(" review")
        await drainMainQueue()
        XCTAssertTrue(try consumes(48, in: ctrl, flags: .maskAlternate))   // queues pending commit, clears verifyWork
        ctrl.trigger()
        try XCTUnwrap(editor.replies.last)(" tomorrow.")
        await drainMainQueue()
        XCTAssertEqual(ctrl.suggestion, " tomorrow.")
        ctrl.handleWindowEvent(.windowResized(editor.field.element))
        XCTAssertNil(ctrl.suggestion)
        editor.field = editor.field.inserting(" review")
        ctrl.verifyPendingCommits()
        XCTAssertEqual(Settings.accepted, 1)
        XCTAssertEqual(Settings.wordsAccepted, 1)
    }

    @MainActor
    func testRepeatedSameFocusedElementInvalidatesDomainCacheWhilePreservingSuggestion() async throws {
        let savedRecord = Settings.recordWriting
        let savedDomain = Settings.domainRules
        let savedScreen = Settings.domainScreenRules
        let savedRec = Settings.domainRecordRules
        defer {
            Settings.recordWriting = savedRecord
            Settings.domainRules = savedDomain
            Settings.domainScreenRules = savedScreen
            Settings.domainRecordRules = savedRec
            AX.invalidateDomainCache()
        }
        Settings.recordWriting = false
        Settings.domainRules = [:]
        Settings.domainScreenRules = [:]
        Settings.domainRecordRules = [:]
        Settings.enabled = true
        Settings.appRules = ["test.editor": true]
        Settings.pauseOnBattery = false
        Settings.batteryOnDemand = false
        Settings.pauseLowPower = false
        AX.invalidateDomainCache()

        let editor = Editor("We should", isPractice: false)
        let ctrl = Controller(llm: editor, readContext: { editor.field }, readSelection: { nil },
                              isSecureInput: { false }, postEvent: editor.receive)
        defer { ctrl.dismiss() }

        var lookups = 0
        let first = AX.resolveWebInfo(of: editor.field.element, title: "Tab") {
            lookups += 1
            return .web(domain: "allowed.example")
        }
        XCTAssertEqual(first, .web(domain: "allowed.example"))
        XCTAssertEqual(lookups, 1)
        // Confirm cache hit prior to focusedElementChanged.
        let cached = AX.resolveWebInfo(of: editor.field.element, title: "Tab") {
            lookups += 1
            return .web(domain: "other.example")
        }
        XCTAssertEqual(cached, .web(domain: "allowed.example"))
        XCTAssertEqual(lookups, 1)

        ctrl.trigger()
        try XCTUnwrap(editor.replies.first)(" stay active.")
        await drainMainQueue()
        XCTAssertEqual(ctrl.suggestion, " stay active.")

        ctrl.handleWindowEvent(.focusedElementChanged(editor.field.element))
        XCTAssertEqual(ctrl.suggestion, " stay active.")

        // Domain cache must have been invalidated even though the same element kept the suggestion alive.
        let refreshed = AX.resolveWebInfo(of: editor.field.element, title: "Tab") {
            lookups += 1
            return .web(domain: "bank.example")
        }
        XCTAssertEqual(refreshed, .web(domain: "bank.example"))
        XCTAssertEqual(lookups, 2)
    }

    @MainActor
    func testPreviewWithdrawalHidesEarlierPreviewAndStillAllowsFinalSuggestion() async throws {
        let savedRecord = Settings.recordWriting
        defer { Settings.recordWriting = savedRecord }
        Settings.recordWriting = false
        Settings.enabled = true
        Settings.maxTokens = 32
        Settings.appRules = ["test.editor": true]
        Settings.pauseOnBattery = false
        Settings.batteryOnDemand = false
        Settings.pauseLowPower = false
        Settings.resetStats()

        let editor = Editor("We should", isPractice: false)
        let ctrl = Controller(llm: editor, readContext: { editor.field }, readSelection: { nil },
                              isSecureInput: { false }, postEvent: editor.receive)
        defer { ctrl.dismiss() }

        ctrl.trigger()
        let preview = try XCTUnwrap(editor.previews.first ?? nil)
        let done = try XCTUnwrap(editor.replies.first)

        preview(" review")
        await drainMainQueue()
        XCTAssertEqual(ctrl.suggestion, " review")
        XCTAssertNil(ctrl.finalSuggestion)
        XCTAssertEqual(Settings.shown, 1)

        // Explicit withdrawal hides preview without cancelling the in-flight request/retry.
        preview("")
        await drainMainQueue()
        XCTAssertNil(ctrl.suggestion)
        XCTAssertNil(ctrl.finalSuggestion)

        // Final suggestion (e.g. from retry) still arrives and displays cleanly without double-counting shown.
        done(" check the report.")
        await drainMainQueue()
        XCTAssertEqual(ctrl.finalSuggestion, " check the report.")
        XCTAssertEqual(Settings.shown, 1)
        XCTAssertTrue(try consumes(48, in: ctrl))
        XCTAssertEqual(editor.inserted, " check")

        // Pressing Tab right after explicit withdrawal cannot accept the withdrawn preview.
        let tabEditor = Editor("We should", isPractice: false)
        let tabCtrl = Controller(llm: tabEditor, readContext: { tabEditor.field }, readSelection: { nil },
                                 isSecureInput: { false }, postEvent: tabEditor.receive)
        defer { tabCtrl.dismiss() }
        tabCtrl.trigger()
        let tabPreview = try XCTUnwrap(tabEditor.previews.first ?? nil)
        tabPreview(" review")
        await drainMainQueue()
        XCTAssertEqual(tabCtrl.suggestion, " review")
        tabPreview("")
        await drainMainQueue()
        XCTAssertNil(tabCtrl.suggestion)
        XCTAssertFalse(try consumes(48, in: tabCtrl))
        XCTAssertTrue(tabEditor.inserted.isEmpty)
    }

    @MainActor
    func testStreamingIncompatibleFinalCompleteConsumptionCancellationAndDelayedAX() async throws {
        let savedDebounce = Settings.debounceMs
        defer { Settings.debounceMs = savedDebounce }
        Settings.debounceMs = 30

        // 1. Incompatible final chunk after type-ahead dismisses and reschedules.
        let incompatible = Editor("We should")
        let incompCtrl = controller(incompatible)
        incompCtrl.trigger()
        try XCTUnwrap(incompatible.previews.first ?? nil)(" review")
        await drainMainQueue()
        XCTAssertFalse(try consumes(49, in: incompCtrl, text: " "))
        incompatible.field = incompatible.field.inserting(" ")
        XCTAssertFalse(try consumes(15, in: incompCtrl, text: "r"))
        incompatible.field = incompatible.field.inserting("r")
        XCTAssertEqual(incompCtrl.suggestion, "eview")
        try XCTUnwrap(incompatible.replies.first)(" check the report.")
        await drainMainQueue()
        XCTAssertNil(incompCtrl.suggestion)
        let deadline = Date().addingTimeInterval(1.0)
        while incompatible.replies.count < 2 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(incompatible.replies.count, 2)

        // 2. Complete consumption of preview via type-ahead dismisses and ignores stale final reply.
        let consumed = Editor("We should")
        let consumedCtrl = controller(consumed)
        consumedCtrl.trigger()
        try XCTUnwrap(consumed.previews.first ?? nil)(" go")
        await drainMainQueue()
        XCTAssertFalse(try consumes(49, in: consumedCtrl, text: " "))
        consumed.field = consumed.field.inserting(" ")
        XCTAssertFalse(try consumes(5, in: consumedCtrl, text: "g"))
        consumed.field = consumed.field.inserting("g")
        XCTAssertEqual(consumedCtrl.suggestion, "o")
        XCTAssertFalse(try consumes(31, in: consumedCtrl, text: "o"))
        consumed.field = consumed.field.inserting("o")
        XCTAssertNil(consumedCtrl.suggestion)
        try XCTUnwrap(consumed.replies.first)(" go now.")
        await drainMainQueue()
        XCTAssertNil(consumedCtrl.suggestion)

        // 3. Cancellation during streaming suppresses late preview and final reply.
        let cancelled = Editor("We should")
        let cancelCtrl = controller(cancelled)
        cancelCtrl.trigger()
        let cancelPreview = try XCTUnwrap(cancelled.previews.first ?? nil)
        let cancelDone = try XCTUnwrap(cancelled.replies.first)
        cancelPreview(" review")
        await drainMainQueue()
        XCTAssertEqual(cancelCtrl.suggestion, " review")
        cancelCtrl.dismiss()
        cancelPreview(" review soon")
        cancelDone(" review soon.")
        await drainMainQueue()
        XCTAssertNil(cancelCtrl.suggestion)

        // 4. Delayed AX updates during streaming, preview withdrawal, and final reply.
        let delayed = Editor("We should")
        let delayCtrl = Controller(llm: delayed, readContext: { delayed.field }, readSelection: { nil },
                                   isSecureInput: { false }, typeAheadVerifyDelayMs: 60_000, postEvent: delayed.receive)
        defer { delayCtrl.dismiss() }
        delayCtrl.trigger()
        let delayPreview = try XCTUnwrap(delayed.previews.first ?? nil)
        let delayDone = try XCTUnwrap(delayed.replies.first)
        delayPreview(" review")
        await drainMainQueue()
        XCTAssertFalse(try consumes(49, in: delayCtrl, text: " "))
        // Intentionally do not update delayed.field yet so AX lags behind.
        delayPreview(" review the")
        await drainMainQueue()
        XCTAssertEqual(delayCtrl.suggestion, "review the")
        delayPreview("")
        await drainMainQueue()
        XCTAssertNil(delayCtrl.suggestion)
        delayDone(" review the report.")
        await drainMainQueue()
        XCTAssertEqual(delayCtrl.finalSuggestion, "review the report.")
    }

    @MainActor
    func testWindowObserverFailedPartialRegistrationShutdownOrderAndStaleCallbacks() {
        final class MockHandle {
            let pid: pid_t
            let token: UInt64
            let deliver: (UInt64, String, AXUIElement) -> Void
            init(pid: pid_t, token: UInt64, deliver: @escaping (UInt64, String, AXUIElement) -> Void) {
                self.pid = pid; self.token = token; self.deliver = deliver
            }
        }
        var log: [String] = []
        var createdHandles: [MockHandle] = []
        var notificationResults: [String: AXError] = [:]
        let backend = AX.ObserverBackend(
            create: { pid, deliver, token in
                let handle = MockHandle(pid: pid, token: token, deliver: deliver)
                createdHandles.append(handle)
                log.append("create:\(pid)")
                return handle
            },
            addNotification: { _, name in
                log.append("add:\(name)")
                return notificationResults[name] ?? .cannotComplete
            },
            addSource: { _ in log.append("addSource") },
            removeSource: { _ in log.append("removeSource") },
            removeNotification: { _, name in log.append("remove:\(name)") }
        )
        var events: [String] = []
        let observer = AX.WindowObserver(backend: backend) { event in
            switch event {
            case .windowMoved: events.append("moved")
            case .windowResized: events.append("resized")
            case .windowMiniaturized: events.append("miniaturized")
            case .focusedWindowChanged: events.append("focusedWindow")
            case .focusedElementChanged: events.append("focusedElement")
            }
        }
        let testPID = getpid() + 1000
        let fakeEl = AXUIElementCreateApplication(testPID)

        // All notifications fail: PID is not locked in and source is not added so retry works.
        observer.observe(pid: testPID)
        XCTAssertEqual(observer.observedPID, 0)
        XCTAssertFalse(log.contains("addSource"))

        // Partial registration succeeds on retry.
        log.removeAll()
        notificationResults = [
            kAXMovedNotification: .success,
            kAXResizedNotification: .notificationAlreadyRegistered,
        ]
        observer.observe(pid: testPID)
        XCTAssertEqual(observer.observedPID, testPID)
        XCTAssertEqual(log.last, "addSource")

        let activeHandle = createdHandles.last!
        activeHandle.deliver(activeHandle.token, kAXMovedNotification, fakeEl)
        activeHandle.deliver(activeHandle.token, kAXResizedNotification, fakeEl)
        XCTAssertEqual(events, ["moved", "resized"])

        // Shutdown removes runloop source FIRST, then only the registered notifications.
        log.removeAll()
        observer.stop()
        XCTAssertEqual(observer.observedPID, 0)
        XCTAssertEqual(log, [
            "removeSource",
            "remove:\(kAXMovedNotification)",
            "remove:\(kAXResizedNotification)",
        ])

        // Obsolete callback from stopped observer is ignored.
        activeHandle.deliver(activeHandle.token, kAXMovedNotification, fakeEl)
        XCTAssertEqual(events, ["moved", "resized"])
    }

    func testCoreAIStreamBufferProcessesChunksArrivingDuringPreviewImmediately() {
        var previews: [String] = []
        let secondPreviewArrived = DispatchSemaphore(value: 0)
        weak var bufferRef: CoreAIEngine.StreamBuffer?
        let buffer = CoreAIEngine.StreamBuffer(preview: { chunk in
            previews.append(chunk)
            if previews.count == 1 {
                let delivered = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    bufferRef?.append(text: "world ", isFinal: false)
                    delivered.signal()
                }
                delivered.wait()
            } else if previews.count == 2 {
                secondPreviewArrived.signal()
            }
        }, parseJSON: false)
        bufferRef = buffer

        let finished = DispatchSemaphore(value: 0)
        var output = ""
        DispatchQueue.global().async {
            output = (try? buffer.wait()) ?? ""
            finished.signal()
        }

        buffer.append(text: "hello ", isFinal: false)
        XCTAssertEqual(secondPreviewArrived.wait(timeout: .now() + 2), .success)
        buffer.append(text: "today.", isFinal: true)
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        withExtendedLifetime(buffer) {
            XCTAssertEqual(previews, ["hello", "hello world"])
            XCTAssertEqual(output, "hello world today.")
        }
    }

    @MainActor
    func testProgressiveStreamingGrowsWordByWordAndPreservesTypeAheadWithoutDoubleCounting() async throws {
        let savedRecord = Settings.recordWriting
        defer { Settings.recordWriting = savedRecord }
        Settings.recordWriting = false
        Settings.enabled = true
        Settings.maxTokens = 32
        Settings.appRules = ["test.editor": true]
        Settings.pauseOnBattery = false
        Settings.batteryOnDemand = false
        Settings.pauseLowPower = false
        Settings.resetStats()

        final class ProgressiveLLM: SuggestionSource {
            var preview: ((String) -> Void)?
            var done: ((String?) -> Void)?
            func complete(for field: FieldContext, screen: String?, preview: ((String) -> Void)?, completion: @escaping (String?) -> Void) {
                self.preview = preview
                self.done = completion
            }
            func cancel() {}
            func list(system: String, user: String, count: Int, completion: @escaping ([String]) -> Void) { completion([]) }
            func cancelList() {}
        }

        let editor = Editor("We should", isPractice: false)
        let source = ProgressiveLLM()
        let ctrl = Controller(llm: source, readContext: { editor.field }, readSelection: { nil },
                              isSecureInput: { false }, postEvent: editor.receive)
        defer { ctrl.dismiss() }

        ctrl.trigger()
        let preview = try XCTUnwrap(source.preview)
        let done = try XCTUnwrap(source.done)

        preview(" meet")
        await drainMainQueue()
        XCTAssertEqual(ctrl.suggestion, " meet")
        XCTAssertNil(ctrl.finalSuggestion)
        XCTAssertEqual(Settings.shown, 1)

        preview(" meet soon")
        await drainMainQueue()
        XCTAssertEqual(ctrl.suggestion, " meet soon")
        XCTAssertNil(ctrl.finalSuggestion)
        XCTAssertEqual(Settings.shown, 1)

        // User types " m" while streaming is still in progress.
        XCTAssertFalse(try consumes(49, in: ctrl, text: " "))
        editor.field = editor.field.inserting(" ")
        XCTAssertFalse(try consumes(46, in: ctrl, text: "m"))
        editor.field = editor.field.inserting("m")
        XCTAssertEqual(ctrl.suggestion, "eet soon")

        preview(" meet soon to")
        await drainMainQueue()
        XCTAssertEqual(ctrl.suggestion, "eet soon to")
        XCTAssertNil(ctrl.finalSuggestion)

        done(" meet soon to discuss.")
        await drainMainQueue()
        XCTAssertEqual(ctrl.finalSuggestion, "eet soon to discuss.")
        XCTAssertEqual(Settings.shown, 1)
    }
}
