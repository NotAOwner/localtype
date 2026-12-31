import XCTest
@testable import LocalType

class IsolatedSettingsTestCase: XCTestCase {
    // The Settings search index opens History, Statistics and Models, even in a plain "swift test" run.
    // Their singletons live for the whole test process, so the temporary folder must do the same.
    private static let support: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LocalTypeTests.\(UUID().uuidString)", isDirectory: true)
        precondition(setenv("LOCALTYPE_SUPPORT_DIR", url.path, 1) == 0)
        atexit { try? FileManager.default.removeItem(at: IsolatedSettingsTestCase.support) }
        return url
    }()

    override func setUpWithError() throws {
        try super.setUpWithError()
        let expected = IsolatedSettingsTestCase.support
        _ = try XCTUnwrap(AppPaths.support == expected ? expected : nil, "Unexpected test data directory")
        let previous = Settings.preferences
        Settings.preferences = SessionPreferences()
        addTeardownBlock { Settings.preferences = previous }
    }
}
