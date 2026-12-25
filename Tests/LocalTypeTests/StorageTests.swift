import CryptoKit
import XCTest
@testable import LocalType

final class StorageTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var model: URL { directory.appendingPathComponent("model.litertlm") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    // A fixed-size fixture for the staging and replacement tests. Native model
    // validation is exercised separately against a real Core AI model.
    private func fixture(_ byte: UInt8) -> Data {
        Data("LITERTLM".utf8) + Data(repeating: byte, count: 32)
    }

    private func checkFixture(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), data.count == 40,
              data.starts(with: Data("LITERTLM".utf8)) else { return "Invalid fixture" }
        return nil
    }

    func testReimportSameFileAndAliasesIsANoOp() throws {
        let alias = directory.appendingPathComponent("alias.litertlm")
        let link = directory.appendingPathComponent("link.litertlm")
        try fixture(1).write(to: model)
        try FileManager.default.linkItem(at: model, to: alias)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: model)
        for source in [model, alias, link] {
            XCTAssertNil(ModelStore.install(source, at: model, validate: checkFixture))
            XCTAssertEqual(try Data(contentsOf: model), fixture(1))
        }
    }

    func testBadReplacementLeavesInstalledModelIntact() throws {
        let source = directory.appendingPathComponent("incoming")
        try fixture(1).write(to: model)
        XCTAssertNotNil(ModelStore.install(source, at: model, validate: checkFixture))
        for bad in [Data(), Data("LITERTLM".utf8), Data(repeating: 9, count: 64), fixture(2).dropLast()] {
            for moving in [false, true] {
                try bad.write(to: source)
                XCTAssertNotNil(ModelStore.install(source, at: model, moving: moving, validate: checkFixture))
                XCTAssertEqual(try Data(contentsOf: model), fixture(1))
            }
        }
    }

    func testValidImportPreservesSourceAndDownloadReplacesIt() throws {
        let source = directory.appendingPathComponent("incoming")
        try fixture(2).write(to: source)
        XCTAssertNil(ModelStore.install(source, at: model, validate: checkFixture))
        XCTAssertEqual(try Data(contentsOf: source), fixture(2))
        XCTAssertEqual(try Data(contentsOf: model), fixture(2))
        try fixture(3).write(to: source)
        XCTAssertNil(ModelStore.install(source, at: model, moving: true, validate: checkFixture))
        XCTAssertEqual(try Data(contentsOf: model), fixture(3))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["model.litertlm"])
    }

    private var encrypted: URL { directory.appendingPathComponent("history.enc") }
    private let key = SymmetricKey(size: .bits256)

    func testLockedHistoryRecoversBeforeNextWrite() throws {
        let original = "This was written before the key became unavailable."
        let added = "This was written after the key returned."
        History(directory: directory, key: { self.key }).add(original, app: "A")
        let bytes = try Data(contentsOf: encrypted)
        var available: SymmetricKey?
        let history = History(directory: directory) { available }
        history.deleteAll()
        history.add("This must not replace the original.", app: "B")
        XCTAssertEqual(try Data(contentsOf: encrypted), bytes)
        available = key
        history.add(added, app: "B")
        let reopened = History(directory: directory) { self.key }
        XCTAssertEqual(reopened.entries.map(\.text), [original, added])
    }

    func testUnreadableHistoryDoesNotOverwriteLocalOrCloudCopy() throws {
        let cloud = directory.appendingPathComponent("mock-cloud")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: false)
        let bytes = Data("invalid store".utf8)
        let cloudFile = cloud.appendingPathComponent("history-fixture.lthist")
        try bytes.write(to: cloudFile)
        for data in [bytes, try XCTUnwrap(Vault.seal(bytes, with: key))] {
            try data.write(to: encrypted)
            let history = History(directory: directory) { self.key }
            history.merge([])
            if case .ok = Sync.run(key: key, history: history, folder: cloud, deviceID: "fixture") {
                XCTFail("Synced unreadable history")
            }
            XCTAssertEqual(try Data(contentsOf: encrypted), data)
            XCTAssertEqual(try Data(contentsOf: cloudFile), bytes)
        }
    }

    func testUnsavedMergeDoesNotReplaceCloudHistory() throws {
        let history = History(directory: directory) { nil }
        let cloud = directory.appendingPathComponent("mock-cloud")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: false)
        let cloudFile = cloud.appendingPathComponent("history-fixture.lthist")
        let bytes = Data("previous cloud copy".utf8)
        try bytes.write(to: cloudFile)
        if case .ok = Sync.run(key: key, history: history, folder: cloud, deviceID: "fixture") {
            XCTFail("Synced without a local encryption key")
        }
        XCTAssertEqual(try Data(contentsOf: cloudFile), bytes)
    }

    func testLegacyHistorySurvivesFailedMigrationAndRetries() throws {
        let legacy = directory.appendingPathComponent("history.json")
        let entry = History.Entry(text: "An older entry that should survive.", date: Date(), app: nil)
        let data = try JSONEncoder().encode([entry])
        try data.write(to: legacy)
        var available: SymmetricKey?
        let history = History(directory: directory) { available }
        XCTAssertEqual(try Data(contentsOf: legacy), data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: encrypted.path))
        available = key
        XCTAssertTrue(history.ensureLoaded())
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertEqual(History(directory: directory, key: { self.key }).entries.first?.text, entry.text)
    }

    func testRewrittenSentenceSurvivesMergeWithStaleCopyInEitherOrder() {
        let now = Date()
        let text = "The same sentence written again."
        let old = History.Entry(text: text, date: now.addingTimeInterval(-60), app: "A")
        let new = History.Entry(text: text, date: now, app: "B")
        let deletion = [History.fingerprint(text): now.addingTimeInterval(-30)]
        for pair in [[old, new], [new, old]] {
            let history = History(directory: directory.appendingPathComponent(UUID().uuidString)) { self.key }
            XCTAssertEqual(history.merge([.init(entries: pair, deleted: deletion)]), 1)
            XCTAssertEqual(history.entries.map(\.app), ["B"])
            XCTAssertEqual(history.merge([.init(entries: [old], deleted: [:])]), 0)
            XCTAssertEqual(history.entries.map(\.app), ["B"])
            XCTAssertEqual(history.merge([.init(entries: [], deleted: [History.fingerprint(text): now])]), 1)
            XCTAssertTrue(history.entries.isEmpty)
        }
    }
}
