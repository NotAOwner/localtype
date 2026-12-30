import AppKit
import XCTest
@testable import LocalType

final class StartupTests: IsolatedSettingsTestCase {
    @MainActor
    func testMenuExplainsMissingPermissionsModelAndPauseWithoutLoading() throws {
        let application = NSApplication.shared
        let delegate = AppDelegate { _, _ in XCTFail("No model should be loaded.") }
        let menu = delegate.makeMenu()
        menu.delegate = nil
        let status = try XCTUnwrap(menu.items.first)
        func title() -> String { status.attributedTitle?.string ?? "" }

        delegate.startWhenTrusted(prompt: true) { prompt in
            XCTAssertTrue(prompt)
            return false
        }
        delegate.checkModel()
        XCTAssertTrue(title().contains("Needs Accessibility access"))
        XCTAssertTrue(title().contains("Open Setup"))
        XCTAssertNotNil(status.action)
        delegate.startWhenTrusted(prompt: false) { prompt in
            XCTAssertFalse(prompt)
            return true
        }
        delegate.checkModel()
        XCTAssertTrue(title().contains("Choose a Core AI model"))
        XCTAssertNotNil(status.action)
        delegate.application(application, open: [try XCTUnwrap(URL(string: "https://example.test/toggle"))])
        XCTAssertTrue(Settings.enabled)
        delegate.application(application, open: [try XCTUnwrap(URL(string: "localtype://toggle"))])
        XCTAssertFalse(Settings.enabled)
        delegate.checkModel()
        XCTAssertTrue(title().contains("Paused"))
        XCTAssertNil(status.action)
    }

    @MainActor
    func testRetryAndPauseIgnoreOlderLoadsOfTheSameModel() async throws {
        _ = NSApplication.shared
        let model = ModelStore.directory.appendingPathComponent("test.litertlm")
        try Data("fixture".utf8).write(to: model)
        defer { try? FileManager.default.removeItem(at: model) }
        Settings.coreAIModel = model.lastPathComponent
        var completions: [(Error?) -> Void] = []
        let delegate = AppDelegate { url, completion in
            XCTAssertEqual(url, model)
            completions.append(completion)
        }
        let menu = delegate.makeMenu()
        menu.delegate = nil
        let status = try XCTUnwrap(menu.items.first)
        func title() -> String { status.attributedTitle?.string ?? "" }
        func drain() async {
            await withCheckedContinuation { resume in DispatchQueue.main.async { resume.resume() } }
        }
        delegate.startWhenTrusted(prompt: false) { _ in true }
        delegate.checkModel()
        XCTAssertTrue(title().contains("Preparing test"))
        try XCTUnwrap(completions.first)(CocoaError(.fileReadCorruptFile))
        await drain()
        XCTAssertTrue(title().contains("Try Again"))
        let retry = try XCTUnwrap(status.action)
        XCTAssertTrue(NSApp.sendAction(retry, to: status.target, from: status))
        delegate.checkModel()
        XCTAssertEqual(completions.count, 3)
        try XCTUnwrap(completions.last)(nil)
        await drain()
        XCTAssertTrue(title().contains("Ready"))
        XCTAssertNil(status.action)
        try XCTUnwrap(completions.dropFirst().first)(CocoaError(.fileReadCorruptFile))
        await drain()
        XCTAssertTrue(title().contains("Ready"))

        delegate.checkModel()
        Settings.enabled = false
        delegate.checkModel()
        try XCTUnwrap(completions.last)(nil)
        await drain()
        XCTAssertTrue(title().contains("Paused"))
        XCTAssertEqual(completions.count, 4)
    }

    @MainActor
    func testMissingModelSelectionOnlyFallsBackWhenEnabled() throws {
        _ = NSApplication.shared
        let model = ModelStore.directory.appendingPathComponent("other.litertlm")
        try Data("fixture".utf8).write(to: model)
        defer { try? FileManager.default.removeItem(at: model) }
        Settings.coreAIModel = "missing.litertlm"
        Settings.enabled = false
        let delegate = AppDelegate { _, _ in XCTFail("Selection changes must not prepare a model twice.") }
        delegate.checkModel()
        XCTAssertEqual(Settings.coreAIModel, "missing.litertlm")
        Settings.enabled = true
        delegate.checkModel()
        XCTAssertEqual(Settings.coreAIModel, model.lastPathComponent)
    }

    @MainActor
    func testMenuUsesTheCurrentAppAndClosestDomainRule() throws {
        _ = NSApplication.shared
        let enabled = Settings.enabled, apps = Settings.appRules, sites = Settings.domainRules
        defer { Settings.enabled = enabled; Settings.appRules = apps; Settings.domainRules = sites }
        Settings.enabled = true
        Settings.appRules = ["test.editor": true]
        Settings.domainRules = ["example.test": true, "mail.example.test": false]
        let delegate = AppDelegate()
        let menu = delegate.makeMenu()
        menu.delegate = nil
        delegate.updateMenu(words: 1, bundleID: "test.editor", name: "Editor", domain: "WWW.Work.Mail.Example.Test.")
        let toggle = try XCTUnwrap(menu.item(withTitle: "Enabled"))
        let app = try XCTUnwrap(menu.item(withTitle: "Disable in Editor"))
        let site = try XCTUnwrap(menu.item(withTitle: "Enable on mail.example.test"))
        let words = try XCTUnwrap(menu.items.first { $0.attributedTitle?.string.contains("1 word typed") == true })
        XCTAssertFalse(words.isHidden)
        XCTAssertEqual(toggle.state, .on)
        for item in [site, app, toggle] {
            let action = try XCTUnwrap(item.action)
            XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
        }
        XCTAssertEqual(Settings.domainRules, ["example.test": true, "mail.example.test": true])
        XCTAssertEqual(Settings.appRules["test.editor"], false)
        XCTAssertFalse(Settings.enabled)
        delegate.updateMenu(words: 0, bundleID: nil, name: nil, domain: nil)
        XCTAssertEqual(toggle.state, .off)
        XCTAssertTrue(words.isHidden)
        XCTAssertTrue(app.isHidden)
        XCTAssertTrue(site.isHidden)
        delegate.updateMenu(words: 2, bundleID: "com.apple.Passwords", name: "Passwords", domain: "example.test")
        XCTAssertTrue(site.isHidden)
        XCTAssertEqual(app.title, "Enable in Passwords")
        XCTAssertTrue(words.attributedTitle?.string.contains("2 words typed") == true)
    }

    @MainActor
    func testAccessoryButtonUsesVisiblePortionOfFieldsOnEitherDisplay() {
        _ = NSApplication.shared
        _ = AccessoryButton.shared
        let displays = [NSRect(x: 0, y: 30, width: 1200, height: 840), NSRect(x: -900, y: 0, width: 900, height: 700)]
        func position(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> NSPoint? {
            AccessoryButton.position(field: CGRect(x: x, y: y, width: width, height: height),
                                     primaryHeight: 900, screens: displays)
        }
        XCTAssertEqual(position(100, 100, 400, 60), NSPoint(x: 472, y: 772))
        XCTAssertEqual(position(-800, 300, 400, 60), NSPoint(x: -428, y: 572))
        XCTAssertEqual(position(1040, 100, 450, 60), NSPoint(x: 1172, y: 772))
        XCTAssertEqual(position(100, 30, 200, 16), NSPoint(x: 272, y: 846))
        XCTAssertNil(position(100, 100, 52, 200))
        XCTAssertNil(position(100, 100, 400, 10))
        XCTAssertNil(position(1400, 100, 400, 60))
    }

    @MainActor
    func testSettingsNavigationAndSearchWorkWithoutShowingTheWindow() throws {
        _ = NSApplication.shared
        let last = SettingsWindow.lastPage
        let settings = SettingsWindow(rememberWindow: false, hasSyncKey: { false })
        let window = try XCTUnwrap(settings.prepare(page: 99))
        XCTAssertEqual(window.title, "General")
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let item = view as? T { return item }
            return view.subviews.lazy.compactMap { find(type, in: $0) }.first
        }
        let content = try XCTUnwrap(window.contentView)
        let search = try XCTUnwrap(find(NSSearchField.self, in: content))
        let table = try XCTUnwrap(find(NSTableView.self, in: content))
        func filter(_ text: String) {
            search.stringValue = text
            settings.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        }
        filter("SYNONYMS")
        XCTAssertEqual(table.numberOfRows, 1)
        XCTAssertEqual(window.title, "Labs")
        filter("nothing-can-match-all-of-this")
        XCTAssertEqual(table.numberOfRows, 0)
        XCTAssertNil(settings.tableView(table, viewFor: nil, row: 0))
        filter("")
        XCTAssertEqual(table.numberOfRows, 11)
        XCTAssertEqual(table.selectedRow, 8)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(SettingsWindow.lastPage, last)
    }

    func testStartupCanCreateEmptyModelAndHistoryViews() async {
        await MainActor.run {
            // AppDelegate initializes ModelsWindow before setup or model selection.
            // Both controllers construct an EmptyStateView even with no window open.
            let app = NSApplication.shared
            let visible = app.windows.filter(\.isVisible)
            _ = ModelsWindow.shared
            _ = HistoryWindow.shared
            XCTAssertEqual(app.windows.filter(\.isVisible), visible)
        }
    }

    func testEmptyStateSetsSpacingOnTheArrangedTitle() async throws {
        try await MainActor.run {
            _ = NSApplication.shared
            let view = EmptyStateView(symbol: "tray", title: "No models", message: "Choose a model.")
            let stack = try XCTUnwrap(view.subviews.compactMap { $0 as? NSStackView }.first)
            let title = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSTextField }
                .first { $0.stringValue == "No models" })
            XCTAssertEqual(stack.customSpacing(after: title), LT.Space.sm)
        }
    }

    @MainActor
    func testSecureInputTimedPauseAndQuickInstructionsInMenu() throws {
        _ = NSApplication.shared
        XCTAssertEqual(SecureInput.ownerPID(in: [["kCGSSessionSecureInputPID": NSNumber(value: 4242)]]), 4242)
        XCTAssertNil(SecureInput.ownerPID(in: [["kCGSSessionSecureInputPID": NSNumber(value: 0)]]))
        XCTAssertNil(SecureInput.ownerPID(in: nil))

        var secureOwner: String? = "Terminal"
        let ctrl = Controller(readContext: { nil }, readSelection: { nil }, isSecureInput: { secureOwner != nil })
        let delegate = AppDelegate(preload: { _, done in done(nil) }, secureInputOwner: { secureOwner }, controller: ctrl)
        let menu = delegate.makeMenu()
        menu.delegate = nil
        let status = try XCTUnwrap(menu.items.first)
        func statusText() -> String { status.attributedTitle?.string ?? "" }

        Settings.enabled = true
        Settings.appRules = ["test.editor": true]
        Settings.appInstructions = [:]
        Settings.domainInstructions = [:]
        delegate.startWhenTrusted(prompt: false) { _ in true }
        delegate.updateMenu(words: 0, bundleID: "test.editor", name: "Editor", domain: nil)
        XCTAssertTrue(statusText().contains("Secure Input in Terminal"))
        XCTAssertNotNil(menu.item(withTitle: "Instructions for Editor…"))

        Settings.appInstructions = ["test.editor": "Keep replies concise."]
        secureOwner = nil
        ctrl.pauseGlobally(for: 900)
        delegate.updateMenu(words: 0, bundleID: "test.editor", name: "Editor", domain: nil)
        XCTAssertTrue(statusText().contains("Paused until"))
        XCTAssertTrue(statusText().contains("Resume"))
        XCTAssertNotNil(menu.item(withTitle: "Edit Instructions for Editor…"))
        let resume = try XCTUnwrap(menu.item(withTitle: "Resume Suggestions"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(resume.action), to: resume.target, from: resume))
        XCTAssertFalse(ctrl.isTemporarilyPaused)

        Settings.domainInstructions = ["mail.example.test": "Formal tone."]
        delegate.updateMenu(words: 0, bundleID: "test.editor", name: "Editor", domain: "mail.example.test")
        XCTAssertNotNil(menu.item(withTitle: "Edit Instructions for mail.example.test…"))

        delegate.updateMenu(words: 0, bundleID: "com.apple.Passwords", name: "Passwords", domain: nil)
        XCTAssertTrue(menu.items.filter { $0.title.contains("Instructions") }.allSatisfy(\.isHidden))

        let app = NSApplication.shared
        delegate.application(app, open: [try XCTUnwrap(URL(string: "localtype://pause/30"))])
        XCTAssertTrue(ctrl.isTemporarilyPaused)
        delegate.application(app, open: [try XCTUnwrap(URL(string: "localtype://resume"))])
        XCTAssertFalse(ctrl.isTemporarilyPaused)
        delegate.application(app, open: [try XCTUnwrap(URL(string: "localtype://pause"))])
        XCTAssertTrue(ctrl.isTemporarilyPaused)
        delegate.application(app, open: [try XCTUnwrap(URL(string: "localtype://toggle"))])
        XCTAssertFalse(ctrl.isTemporarilyPaused)
        XCTAssertTrue(Settings.enabled)
    }

    @MainActor
    func testMenuScreenContextToggleRespectsGlobalSettingAppsWebsitesAndSensitiveApps() throws {
        _ = NSApplication.shared
        Settings.useScreen = false
        Settings.appRules = ["test.editor": true]
        Settings.appScreenRules = [:]
        Settings.domainScreenRules = [:]

        let delegate = AppDelegate()
        let menu = delegate.makeMenu()
        menu.delegate = nil

        // Hidden when global screen context is off.
        delegate.updateMenu(words: 0, bundleID: "test.editor", name: "Editor", domain: nil)
        XCTAssertTrue(menu.items.filter { $0.title.contains("Screen Context") }.allSatisfy(\.isHidden))

        // App toggle when global screen context is on.
        Settings.useScreen = true
        delegate.updateMenu(words: 0, bundleID: "test.editor", name: "Editor", domain: nil)
        let appScreen = try XCTUnwrap(menu.item(withTitle: "Disable Screen Context in Editor"))
        XCTAssertFalse(appScreen.isHidden)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(appScreen.action), to: appScreen.target, from: appScreen))
        XCTAssertEqual(Settings.appScreenRules["test.editor"], false)
        delegate.updateMenu(words: 0, bundleID: "test.editor", name: "Editor", domain: nil)
        XCTAssertEqual(appScreen.title, "Enable Screen Context in Editor")

        // Website toggle overrides app rule and targets closest domain.
        Settings.domainScreenRules = ["example.test": false]
        delegate.updateMenu(words: 0, bundleID: "test.editor", name: "Editor", domain: "mail.example.test")
        XCTAssertEqual(appScreen.title, "Enable Screen Context on example.test")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(appScreen.action), to: appScreen.target, from: appScreen))
        XCTAssertEqual(Settings.domainScreenRules["example.test"], true)

        // Sensitive password manager without explicit opt-in hides the toggle.
        delegate.updateMenu(words: 0, bundleID: "com.apple.Passwords", name: "Passwords", domain: nil)
        XCTAssertTrue(appScreen.isHidden)
    }
}
