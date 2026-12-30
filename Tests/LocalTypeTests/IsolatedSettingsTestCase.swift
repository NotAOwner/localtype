import XCTest
@testable import LocalType

/// Keep Foundation's typed accessors, but never read or write a shared preferences file.
private final class TestPreferences: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
}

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
        Settings.preferences = TestPreferences()
        addTeardownBlock { Settings.preferences = previous }
    }
}
