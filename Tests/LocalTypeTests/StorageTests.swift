import ApplicationServices
import CryptoKit
import XCTest
@testable import LocalType

final class StorageTests: IsolatedSettingsTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var model: URL { directory.appendingPathComponent("model.litertlm") }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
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

    func testModelListAndDeletionProtectFoldersAndLinkedFiles() throws {
        let store = ModelStore(directory: directory)
        let fm = FileManager.default
        let folder = directory.appendingPathComponent("folder.litertlm", isDirectory: true)
        let document = folder.appendingPathComponent("keep.txt")
        let link = directory.appendingPathComponent("link.LITERTLM")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try fixture(1).write(to: document)
        try fixture(2).write(to: model)
        try fm.createSymbolicLink(at: link, withDestinationURL: model)
        try fm.createSymbolicLink(at: directory.appendingPathComponent("other.litertlm"), withDestinationURL: folder)
        try fm.createSymbolicLink(atPath: directory.appendingPathComponent("missing.litertlm").path,
                                  withDestinationPath: "no-such-file")
        XCTAssertEqual(store.list().map(\.name), ["link.LITERTLM", "model.litertlm"])
        XCTAssertEqual(store.list().map(\.size), [40, 40])
        for name in ["folder.litertlm", "other.litertlm", "model.litertlm\0.litertlm", "folder.litertlm/../model.litertlm"] {
            try store.delete(name)
        }
        XCTAssertEqual(try Data(contentsOf: document), fixture(1))
        try store.delete(link.lastPathComponent)
        XCTAssertFalse(fm.fileExists(atPath: link.path))
        XCTAssertEqual(try Data(contentsOf: model), fixture(2))
        XCTAssertEqual(store.list().map(\.name), ["model.litertlm"])
    }

    func testImportRejectsWrongTypeHeaderAndCatalogChecksumBeforeReplacingModel() throws {
        let folder = directory.appendingPathComponent("Models", isDirectory: true)
        let store = ModelStore(directory: folder)
        let catalogName = try XCTUnwrap(ModelStore.catalog.first?.file)
        let source = directory.appendingPathComponent(catalogName)
        let installed = folder.appendingPathComponent(catalogName)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try fixture(1).write(to: installed)
        XCTAssertNotNil(store.importFile(directory.appendingPathComponent("wrong.gguf")))
        try Data("invalid model".utf8).write(to: source)
        XCTAssertTrue(store.importFile(source)?.contains("LiteRT-LM") == true)
        try fixture(2).write(to: source)
        XCTAssertTrue(store.importFile(source)?.contains("checksum") == true)
        XCTAssertEqual(try Data(contentsOf: source), fixture(2))
        XCTAssertEqual(try Data(contentsOf: installed), fixture(1))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [catalogName])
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

    func testReimportChecksInvalidFilesEvenWhenTheyAlreadyOccupyTheDestination() throws {
        let alias = directory.appendingPathComponent("alias.litertlm")
        let link = directory.appendingPathComponent("link.litertlm")
        let bad = Data("damaged model".utf8)
        try bad.write(to: model)
        try FileManager.default.linkItem(at: model, to: alias)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: model)
        for source in [model, alias, link] {
            XCTAssertEqual(ModelStore.install(source, at: model, validate: checkFixture), "Invalid fixture")
            XCTAssertEqual(try Data(contentsOf: source), bad)
        }
        let store = ModelStore(directory: directory)
        XCTAssertTrue(store.importFile(model)?.contains("LiteRT-LM") == true)
        XCTAssertEqual(try Data(contentsOf: model), bad)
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

    @MainActor
    func testCancellingModelDownloadAllowsImmediateRetryAndIgnoresOldCallbacks() async throws {
        let store = ModelStore(directory: directory)
        let incoming = directory.appendingPathComponent("download")
        try fixture(1).write(to: model)
        try fixture(2).write(to: incoming)
        let entry = ModelStore.Entry(file: model.lastPathComponent, title: "Test", url: incoming,
                                     sha256: String(repeating: "0", count: 64))
        var responses: [String?] = []
        store.download(entry, progress: { _, _ in }) { responses.append($0) }
        XCTAssertTrue(store.isBusy)
        store.download(entry, progress: { _, _ in }) { error in
            XCTAssertTrue(error?.contains("already") == true)
        }
        store.cancelDownload()
        XCTAssertEqual(responses, ["Download cancelled."])
        XCTAssertFalse(store.isBusy)
        let retry = expectation(description: "Rejected a download with the wrong checksum")
        var verified = false
        store.download(entry) { _, fraction in
            if store.isInstalling {
                verified = true
                XCTAssertEqual(fraction, 1)
                XCTAssertTrue(store.isBusy)
            }
        } done: { error in
            XCTAssertTrue(error?.contains("checksum") == true)
            retry.fulfill()
        }
        await fulfillment(of: [retry], timeout: 5)
        XCTAssertTrue(verified)
        XCTAssertEqual(responses, ["Download cancelled."])
        XCTAssertFalse(store.isBusy)
        XCTAssertFalse(store.isInstalling)
        XCTAssertEqual(try Data(contentsOf: model), fixture(1))
        XCTAssertEqual(try Data(contentsOf: incoming), fixture(2))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), ["download", "model.litertlm"])
    }

    @MainActor
    func testMissingDownloadClearsProgressAndPreservesCurrentModel() async throws {
        try fixture(3).write(to: model)
        let store = ModelStore(directory: directory)
        let missing = ModelStore.Entry(file: model.lastPathComponent, title: "Test",
                                       url: directory.appendingPathComponent("missing"), sha256: "")
        let done = expectation(description: "Failed to fetch missing model")
        store.download(missing, progress: { _, _ in }) { error in
            XCTAssertNotNil(error)
            XCTAssertFalse(store.isBusy)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(try Data(contentsOf: model), fixture(3))
    }

    @MainActor
    func testInvalidDownloadDestinationNeverStartsATransfer() {
        let store = ModelStore(directory: directory)
        let entry = ModelStore.Entry(file: "../test.litertlm", title: "Test", url: model, sha256: "")
        var result: String?
        store.download(entry, progress: { _, _ in XCTFail("Unexpected progress") }) { result = $0 }
        XCTAssertEqual(result, "Invalid model filename.")
        XCTAssertFalse(store.isBusy)
    }

    func testDeletingSelectedModelClearsBothChoicesAndKeepsOtherModels() throws {
        let store = ModelStore(directory: directory)
        try fixture(1).write(to: model)
        try fixture(2).write(to: directory.appendingPathComponent("spare.litertlm"))
        store.activeName = model.lastPathComponent
        Settings.batteryModel = model.lastPathComponent
        try store.delete("spare.litertlm")
        XCTAssertEqual(store.activeName, model.lastPathComponent)
        XCTAssertEqual(Settings.batteryModel, model.lastPathComponent)
        try store.delete(model.lastPathComponent)
        XCTAssertTrue(store.activeName.isEmpty)
        XCTAssertTrue(Settings.batteryModel.isEmpty)
        XCTAssertTrue(store.list().isEmpty)
    }

    private var encrypted: URL { directory.appendingPathComponent("history.enc") }
    private let key = SymmetricKey(size: .bits256)

    func testLegacyMigrationCopiesOnlyMissingPreferencesAndEncryptsHistoryOnce() throws {
        let old = directory.appendingPathComponent("old", isDirectory: true)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: false)
        let source = old.appendingPathComponent("history.json")
        let sentence = "This is an earlier example of my writing."
        let entry = History.Entry(text: sentence, date: Date(), app: "TextEdit")
        try JSONEncoder().encode([entry]).write(to: source)
        Settings.maxTokens = 6
        AppPaths.migrateLegacyData(from: old, to: directory, preferences: Settings.preferences) {
            ["maxTokens": 12, "instructions": "Use short sentences.", "NSWindow Frame": "private",
             "disabledApps": ["test.editor"]]
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(Settings.maxTokens, 6)
        XCTAssertEqual(Settings.instructions, "Use short sentences.")
        XCTAssertEqual(Settings.appRules, ["test.editor": false])
        XCTAssertNil(Settings.preferences.object(forKey: "NSWindow Frame"))
        let history = History(directory: directory) { self.key }
        XCTAssertEqual(history.entries, [entry])
        let bytes = try Data(contentsOf: encrypted)
        XCTAssertNil(bytes.range(of: Data(sentence.utf8)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.json").path))

        try Data("later".utf8).write(to: source)
        AppPaths.migrateLegacyData(from: old, to: directory, preferences: Settings.preferences) {
            XCTFail("Read old preferences twice"); return nil
        }
        XCTAssertEqual(try Data(contentsOf: source), Data("later".utf8))
        XCTAssertEqual(try Data(contentsOf: encrypted), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.json").path))
    }

    func testLegacyMigrationPreservesExistingHistoryAndRejectsDirectoryAsHistory() throws {
        let old = directory.appendingPathComponent("old", isDirectory: true)
        let source = old.appendingPathComponent("history.json")
        let target = directory.appendingPathComponent("history.json")
        let fm = FileManager.default
        try fm.createDirectory(at: old, withIntermediateDirectories: false)
        try Data("earlier".utf8).write(to: source)
        try Data("current".utf8).write(to: target)
        AppPaths.migrateLegacyData(from: old, to: directory, preferences: Settings.preferences) { nil }
        XCTAssertEqual(try Data(contentsOf: source), Data("earlier".utf8))
        XCTAssertEqual(try Data(contentsOf: target), Data("current".utf8))
        try fm.removeItem(at: target)
        try fm.removeItem(at: source)
        try fm.createDirectory(at: source, withIntermediateDirectories: false)
        AppPaths.migrateLegacyData(from: old, to: directory, preferences: Settings.preferences) { nil }
        XCTAssertTrue(fm.fileExists(atPath: source.path))
        XCTAssertFalse(fm.fileExists(atPath: target.path))
    }

    func testSyncMatchesWholeDeviceNamesAndKeepsTheCloudCopyOnReadFailure() throws {
        let cloud = directory.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: false)
        let history = History(directory: directory) { self.key }
        let sentence = "This was typed on a different Mac."
        let other = History.Store(entries: [.init(text: sentence, date: Date(), app: nil)], deleted: [:])
        let file = cloud.appendingPathComponent("history-mac2.lthist")
        try XCTUnwrap(Vault.seal(JSONEncoder().encode(other), with: key)).write(to: file)
        guard case .ok(let added, let macs) = Sync.run(key: key, history: history, folder: cloud, deviceID: "mac")
        else { return XCTFail("Could not sync distinct device IDs") }
        XCTAssertEqual(added, 1)
        XCTAssertEqual(macs, 2)
        XCTAssertEqual(history.entries.map(\.text), [sentence])
        let mine = cloud.appendingPathComponent("history-mac.lthist")
        let data = try Data(contentsOf: mine)
        try FileManager.default.createDirectory(at: cloud.appendingPathComponent("history-unreadable.lthist"),
                                               withIntermediateDirectories: false)
        guard case .failed = Sync.run(key: key, history: history, folder: cloud, deviceID: "mac")
        else { return XCTFail("Unreadable iCloud data reported success") }
        XCTAssertEqual(try Data(contentsOf: mine), data)
    }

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

    func testFailedEditsDoNotChangeHistoryOrItsSearchResults() throws {
        var available: SymmetricKey? = key
        let history = History(directory: directory) { available }
        history.add("This sentence contains LocalType.", app: "A")
        history.add("A second sentence mentions LocalType.", app: "B")
        let snapshot = history.store
        let data = try Data(contentsOf: encrypted)
        XCTAssertTrue(history.knowsWord("LocalType"))
        XCTAssertEqual(history.relevant(to: "LocalType", limit: 3).count, 2)
        available = nil
        XCTAssertFalse(history.deleteAll())
        XCTAssertFalse(history.delete(app: "A"))
        XCTAssertFalse(history.delete(snapshot.entries))
        history.add("This change cannot be saved.", app: "A")
        XCTAssertEqual(history.entries, snapshot.entries)
        XCTAssertTrue(history.deleted.isEmpty)
        XCTAssertTrue(history.knowsWord("LocalType"))
        XCTAssertEqual(try Data(contentsOf: encrypted), data)
        available = key
        XCTAssertTrue(history.delete(snapshot.entries))
        XCTAssertEqual(history.deleted.count, 2)
        XCTAssertTrue(history.entries.isEmpty)
        XCTAssertEqual(History(directory: directory) { self.key }.count, 0)
    }

    func testStaleSelectionDoesNotDeleteRewrittenSentences() throws {
        let history = History(directory: directory) { self.key }
        history.add("We should check this change.", app: "A")
        let stale = try XCTUnwrap(history.entries.first)
        let newer = History.Entry(text: stale.text, date: stale.date.addingTimeInterval(5), app: "B")
        _ = history.merge([.init(entries: [newer], deleted: [:])])
        XCTAssertTrue(history.delete(stale))
        XCTAssertEqual(history.entries, [newer])
        XCTAssertTrue(history.deleted.isEmpty)
        XCTAssertTrue(history.delete(newer))
        XCTAssertEqual(history.merge([.init(entries: [newer], deleted: [:])]), 0)
        XCTAssertTrue(history.entries.isEmpty)
    }

    func testFullHistoryFindsRecentMatchesAndForgetsRemovedWriting() throws {
        let history = History(directory: directory) { self.key }
        let now = Date()
        let samples = (0..<2000).map { i in
            History.Entry(text: "I reviewed the deployment checklist for task \(i) with the team.",
                          date: now.addingTimeInterval(Double(i - 2000)), app: i.isMultiple(of: 2) ? "A" : "B")
        }
        XCTAssertEqual(history.merge([.init(entries: samples, deleted: [:])]), 2000)
        func search() -> [String] {
            history.relevant(to: "We reviewed the deployment checklist", app: "A", limit: 2)
        }
        let expected = [samples[1998].text, samples[1996].text]
        XCTAssertEqual(search(), expected)
        let start = Date()
        for _ in 0..<20 { XCTAssertEqual(search(), expected) }
        print("Full history search (mean of 20): \(Date().timeIntervalSince(start) * 50) ms")
        XCTAssertTrue(history.knowsWord("deployment"))
        history.delete(app: "A")
        XCTAssertEqual(search().first, samples[1999].text)
        history.add("I reviewed the deployment checklist again just now.", app: "A")
        XCTAssertEqual(search().first, history.entries.last?.text)
        history.deleteAll()
        XCTAssertTrue(search().isEmpty)
        XCTAssertFalse(history.knowsWord("deployment"))
        XCTAssertEqual(History(directory: directory) { self.key }.count, 0)
    }

    func testFullHistoryWordCompletionsKeepRankingAndForgetDeletedWords() throws {
        let history = History(directory: directory) { self.key }
        let now = Date()
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        let samples = (0..<2000).map { i in
            let n = i / 2
            let suffix = String([letters[n / 676], letters[n / 26 % 26], letters[n % 26]])
            return History.Entry(text: "I tested Nova\(suffix) and \(suffix)works for item \(i).",
                                 date: now.addingTimeInterval(Double(i - 2000)), app: i.isMultiple(of: 2) ? "A" : "B")
        }
        XCTAssertEqual(history.merge([.init(entries: samples, deleted: [:])]), 2000)
        let queries = ["No", "nov", "NOVA", "Novaa", "novaab", "Novaabc", "aa", "zz", "item", "tes"]
        let answers = [
            ["Novaaaa", "Novaaab", "Novaaac"], ["novaaaa", "novaaab", "novaaac"],
            ["NOVAaaa", "NOVAaab", "NOVAaac"], ["Novaaaa", "Novaaab", "Novaaac"],
            ["novaaba", "novaabb", "novaabc"], [], ["aaaworks", "aabworks", "aacworks"], [], [], ["tested"],
        ]
        XCTAssertEqual(queries.map { history.completions(of: $0) }, answers)
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<20 {
            XCTAssertEqual(queries.map { history.completions(of: $0) }, answers)
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        print("Full history word completion (mean of 200): \(elapsed * 5) ms")
        XCTAssertEqual(history.completions(of: "Nova", limit: 1), ["Novaaaa"])
        XCTAssertEqual(history.completions(of: "Nova", limit: 0), [])
        XCTAssertEqual(history.completions(of: "N"), [])
        history.delete(app: "B")
        XCTAssertEqual(history.completions(of: "Nova"), [])
        history.add("I tested Novabbb with a new collaborator today.", app: "C")
        XCTAssertEqual(history.completions(of: "Nova"), ["Novabbb"])
    }

    func testHistoryAtCapacityRemovesOldWordsAndPhrasesAfterEachSave() {
        let history = History(directory: directory) { self.key }
        let now = Date()
        let samples = (0..<2000).map { i in
            let topic = i < 2 ? "Ravenwood" : "Elmwood"
            return History.Entry(text: "I reviewed the \(topic) project checklist for task \(i).",
                                 date: now.addingTimeInterval(Double(i - 2000)), app: "A")
        }
        XCTAssertEqual(history.merge([.init(entries: samples, deleted: [:])]), 2000)
        func checkHistory(_ added: Int) {
            XCTAssertEqual(history.count, 2000)
            XCTAssertEqual(history.knowsWord("Ravenwood"), added == 0)
            XCTAssertEqual(history.completions(of: "Ra"), added == 0 ? ["Ravenwood"] : [])
            XCTAssertEqual(history.relevant(to: "Ravenwood", limit: 3), samples.prefix(2).dropFirst(added).reversed().map(\.text))
            XCTAssertEqual(history.completions(of: "Ba"), added >= 2 ? ["Bayview"] : [])
            XCTAssertEqual(history.relevant(to: "Bayview", limit: 3), history.entries.suffix(min(3, added)).reversed().map(\.text))
        }
        checkHistory(0)
        var saveTime = 0.0, searchTime = 0.0
        let passes = 6
        for i in 1...passes {
            let start = ProcessInfo.processInfo.systemUptime
            history.add("I reviewed the Bayview project checklist for task \(i).", app: "B")
            let saved = ProcessInfo.processInfo.systemUptime
            checkHistory(i)
            saveTime += saved - start
            searchTime += ProcessInfo.processInfo.systemUptime - saved
        }
        print("Full history update (mean of \(passes)): save \(saveTime * 1000 / Double(passes)) ms, next queries \(searchTime * 1000 / Double(passes)) ms")
    }

    func testIncrementalHistoryMatchesReloadAfterEvictionDeletionAndMerge() {
        let history = History(directory: directory) { self.key }
        let topics = ["NorthStar", "NORTHSTAR", "Café", "Cafetería", "élève", "co-worker", "d’accord", "صباح", "נפגש"]
        func sample(_ i: Int) -> String {
            if i == 1 { return "Password: synthetic sample only." } // Legacy entry omitted from search.
            let topic = topics[i % topics.count]
            return "Revisar \(topic) and \(topic) with our team, item \(i)."
        }
        let now = Date()
        let originals = (0..<2000).map { i in
            History.Entry(text: sample(i), date: now.addingTimeInterval(Double(i - 2000)), app: "Mail")
        }
        XCTAssertEqual(history.merge([.init(entries: originals, deleted: [:])]), 2000)
        func compareToDisk() {
            let reloaded = History(directory: directory) { self.key }
            for topic in topics + ["synthetic", "our team", "Revisar NorthStar"] {
                let prefix = String(topic.prefix(2))
                XCTAssertEqual(history.knowsWord(topic), reloaded.knowsWord(topic), topic)
                XCTAssertEqual(history.completions(of: prefix), reloaded.completions(of: prefix), prefix)
                XCTAssertEqual(history.relevant(to: topic, app: "Mail", limit: 5),
                               reloaded.relevant(to: topic, app: "Mail", limit: 5), topic)
            }
        }
        XCTAssertTrue(history.knowsWord("Café"))
        for i in 2000..<2020 {
            history.add(sample(i), app: "Chat", domain: "team.test")
            if [2000, 2001, 2019].contains(i) { compareToDisk() }
        }
        XCTAssertTrue(history.delete(domain: "team.test"))
        history.add(sample(2020), app: "Mail")
        compareToDisk()
        let synced = History.Entry(text: sample(2021), date: Date(), app: "Mail")
        XCTAssertEqual(history.merge([.init(entries: [synced], deleted: [:])]), 1)
        compareToDisk()
    }

    func testWordCompletionRankIncludesFrequencyLengthAndTypedCase() {
        let history = History(directory: directory) { self.key }
        history.add("Café Cafeteria Castle Casting Camp, first meeting.", app: "A")
        history.add("A café cafeteria castle casting camp comes next.", app: "A")
        history.add("The Cafeteria owner works with us.", app: "B")
        XCTAssertEqual(history.completions(of: "CA", limit: 5), ["CAfeteria", "CAfé", "CAmp", "CAstle", "CAsting"])
        XCTAssertEqual(history.completions(of: "caF"), ["caFeteria", "caFé"])
        XCTAssertEqual(history.completions(of: "café"), [])
    }

    func testEqualDateHistoryMergesAgreeRegardlessOfArrivalOrder() throws {
        let now = Date()
        let entries = [
            History.Entry(text: "Write down the review.", date: now, app: "Z", domain: "z.example"),
            History.Entry(text: "An earlier item by name.", date: now, app: "B"),
            History.Entry(text: "Write down the review.", date: now, app: "A", domain: "a.example"),
            History.Entry(text: "Write down the review.", date: now, app: "Z", domain: "a.example"),
        ]
        let a = History(directory: directory.appendingPathComponent("a")) { self.key }
        let b = History(directory: directory.appendingPathComponent("b")) { self.key }
        XCTAssertEqual(a.merge([.init(entries: entries, deleted: [:])]), 2)
        XCTAssertEqual(b.merge([.init(entries: entries.reversed(), deleted: [:])]), 2)
        XCTAssertEqual(a.entries, b.entries)
        XCTAssertEqual(a.entries.map(\.text), [entries[1].text, entries[0].text])
        XCTAssertEqual(a.merge([b.store]), 0)
        XCTAssertEqual(a.entries, b.entries)
    }

    func testPersonalizationPrefersSameAppBigramsAndLearnsRecurringVocabulary() {
        let history = History(directory: directory.appendingPathComponent(UUID().uuidString)) { self.key }
        history.add("Please review the deployment checklist before noon.", app: "com.apple.mail")
        history.add("Let me know if you want to pair on LocalType today.", app: "com.tinyspeck.slackmacgap")
        history.add("I just pushed a LocalType update for testing.", app: "com.tinyspeck.slackmacgap")
        history.add("Let me know when the slides are ready for review.", app: "com.apple.mail")

        // Personal vocabulary requires >= 2 recorded sentences.
        XCTAssertTrue(history.knowsWord("LocalType"))
        XCTAssertTrue(history.knowsWord("localtype"))
        XCTAssertFalse(history.knowsWord("checklist"))
        XCTAssertEqual(history.completions(of: "LocalT"), ["LocalType"])
        XCTAssertEqual(history.completions(of: "localt"), ["localtype"])

        // Same-app bigram match ranks ahead of another app with the same phrase.
        let mailMatches = history.relevant(to: "Let me know", app: "com.apple.mail", limit: 2)
        XCTAssertEqual(mailMatches.first, "Let me know when the slides are ready for review.")

        let slackMatches = history.relevant(to: "Let me know", app: "com.tinyspeck.slackmacgap", limit: 2)
        XCTAssertEqual(slackMatches.first, "Let me know if you want to pair on LocalType today.")
    }

    func testCredentialsStayOutOfNewWritingAndOldPersonalizationExamples() {
        let history = History(directory: directory) { self.key }
        let labels = ["WiFi password: exampleword only.", "The verification code is 123456.",
                      "API_KEY=exampleword for the sample.", "Mi contraseña: sólo para las pruebas."]
        for text in labels { history.add(text, app: "fixture") }
        XCTAssertEqual(history.entries, [])
        // A previous app version or another device might already have saved these sentences.
        let old = labels.map { History.Entry(text: $0, date: Date(), app: "older") }
        XCTAssertEqual(history.merge([.init(entries: old, deleted: [:])]), labels.count)
        XCTAssertFalse(history.knowsWord("exampleword"))
        XCTAssertTrue(history.completions(of: "exampl").isEmpty)
        XCTAssertEqual(history.relevant(to: "verification code", app: "older", limit: 3), [])
        XCTAssertEqual(history.count, labels.count)
        let safe = "Please reset your password before Friday."
        history.add(safe, app: "fixture")
        XCTAssertEqual(history.relevant(to: "reset your password", app: "fixture", limit: 3), [safe])
    }

    func testDeletionTombstonesPersistBeyondNinetyDays() {
        let history = History(directory: directory.appendingPathComponent(UUID().uuidString)) { self.key }
        let text = "Deleted sentence from a year ago."
        let deletedAt = Date().addingTimeInterval(-400 * 24 * 3600)
        let olderEntry = History.Entry(text: text, date: deletedAt.addingTimeInterval(-3600), app: "com.apple.TextEdit")
        let tombstone = [History.fingerprint(text): deletedAt]
        XCTAssertEqual(history.merge([.init(entries: [], deleted: tombstone)]), 0)
        XCTAssertNotNil(history.deleted[History.fingerprint(text)])
        // An offline Mac reconnecting over a year later must not resurrect the deleted entry.
        XCTAssertEqual(history.merge([.init(entries: [olderEntry], deleted: [:])]), 0)
        XCTAssertTrue(history.entries.isEmpty)
        XCTAssertNotNil(history.deleted[History.fingerprint(text)])
    }

    func testSyncedDeletionCoversEquivalentUnicodeFromDifferentEditors() throws {
        let composed = "El café de mañana abre a las siete."
        let decomposed = composed.decomposedStringWithCanonicalMapping
        let history = History(directory: directory) { self.key }
        history.add(composed, app: "A")
        let first = try XCTUnwrap(history.entries.first)
        let offline = History.Entry(text: decomposed, date: first.date, app: "B")
        XCTAssertTrue(history.delete(first))
        let reopened = History(directory: directory) { self.key }
        XCTAssertEqual(reopened.merge([.init(entries: [offline], deleted: [:])]), 0)
        XCTAssertTrue(reopened.entries.isEmpty)
        let deletion = try XCTUnwrap(reopened.deleted[History.fingerprint(composed)])
        // An older version on another Mac matches the original bytes only.
        XCTAssertEqual(reopened.deleted[History.fingerprint(decomposed)], deletion)
        let rewritten = History.Entry(text: decomposed, date: deletion.addingTimeInterval(1), app: "C")
        XCTAssertEqual(reopened.merge([.init(entries: [rewritten, offline], deleted: [:])]), 1)
        XCTAssertEqual(reopened.entries, [rewritten])
    }

    func testLegacyDeletionUsesTheNewestTimeAcrossBothAccentEncodings() {
        let sentence = "Réunion prévue vendredi après-midi."
        let now = Date()
        let older = History.Entry(text: sentence, date: now.addingTimeInterval(-5), app: "A")
        let deleted = [History.fingerprint(sentence): now.addingTimeInterval(-10),
                       History.fingerprint(sentence.decomposedStringWithCanonicalMapping): now]
        let history = History(directory: directory) { self.key }
        XCTAssertEqual(history.merge([.init(entries: [older], deleted: deleted)]), 0)
        XCTAssertTrue(history.entries.isEmpty)
        XCTAssertEqual(history.merge([.init(entries: [older], deleted: [:])]), 0)
        XCTAssertTrue(history.entries.isEmpty)
    }

    func testHistorySeparatesPersonalizationByWebsiteDomainAndRecordingRules() {
        let savedRecord = Settings.recordWriting
        let savedAppRec = Settings.appRecordRules
        let savedSiteRec = Settings.domainRecordRules
        defer {
            Settings.recordWriting = savedRecord
            Settings.appRecordRules = savedAppRec
            Settings.domainRecordRules = savedSiteRec
        }

        let history = History(directory: directory.appendingPathComponent(UUID().uuidString)) { self.key }
        history.add("Please review the quarterly budget summary before Friday.", app: "com.google.Chrome", domain: "mail.google.com")
        history.add("Please review the quarterly budget summary in this pull request.", app: "com.google.Chrome", domain: "github.com")
        let gmail = history.relevant(to: "Please review the quarterly budget summary", app: "com.google.Chrome",
                                     domain: "WWW.Mail.Google.com.", limit: 2)
        XCTAssertEqual(gmail.first, "Please review the quarterly budget summary before Friday.")

        Settings.recordWriting = true
        Settings.appRecordRules = ["com.google.Chrome": true, "com.apple.Notes": false]
        Settings.domainRecordRules = ["bank.example.com": false]
        XCTAssertFalse(Settings.recordingAllowed(bundleID: "com.apple.Notes"))
        XCTAssertFalse(Settings.recordingAllowed(bundleID: "com.google.Chrome", domain: "secure.bank.example.com"))
        XCTAssertTrue(Settings.recordingAllowed(bundleID: "com.google.Chrome", domain: "mail.google.com"))
        XCTAssertFalse(Settings.recordingAllowed(bundleID: "com.apple.Passwords"))
    }

    func testSystemSessionCacheLRUOrderPromptChangeFailureAndClear() throws {
        struct Boom: Error {}
        var cache = SystemSessionCache<Int>(capacity: 3)
        var nextID = 1
        var deleted: [Int] = []
        var evictedKeys: [Int] = []
        var promptChanges = 0

        func fetch(_ system: String, _ tokens: Int, fail: Bool = false) throws -> Int {
            try cache.get(
                system: system,
                maxTokens: tokens,
                create: {
                    if fail { throw Boom() }
                    defer { nextID += 1 }
                    return nextID
                },
                delete: { deleted.append($0) },
                onEvict: { evictedKeys.append($0) },
                onPromptChange: { promptChanges += 1 }
            )
        }

        let s6 = try fetch("sysA", 6)
        let s12 = try fetch("sysA", 12)
        let s32 = try fetch("sysA", 32)
        XCTAssertEqual(cache.count, 3)
        XCTAssertEqual(try fetch("sysA", 6), s6) // cache hit moves 6 to MRU; 12 is now LRU

        // Failed creation leaves existing entries intact.
        XCTAssertThrowsError(try fetch("sysA", 64, fail: true))
        XCTAssertEqual(cache.count, 3)
        XCTAssertTrue(deleted.isEmpty)

        // Adding a 4th length evicts 12 (the LRU), not 6.
        let s64 = try fetch("sysA", 64)
        XCTAssertEqual(evictedKeys, [12])
        XCTAssertEqual(deleted, [s12])
        XCTAssertEqual(cache.order, [32, 6, 64])

        // Changing system prompt clears all 3 remaining sessions.
        let b12 = try fetch("sysB", 12)
        XCTAssertEqual(promptChanges, 2)
        XCTAssertEqual(deleted, [s12, s32, s6, s64])
        XCTAssertEqual(cache.count, 1)

        cache.clear { deleted.append($0) }
        XCTAssertEqual(deleted, [s12, s32, s6, s64, b12])
        XCTAssertEqual(cache.count, 0)
    }

    func testWebFieldWithUnknownDomainFailsClosedWhenWebsiteExclusionExists() {
        let savedRecord = Settings.recordWriting
        let savedAppRec = Settings.appRecordRules
        let savedSiteRec = Settings.domainRecordRules
        let savedSiteScreen = Settings.domainScreenRules
        defer {
            Settings.recordWriting = savedRecord
            Settings.appRecordRules = savedAppRec
            Settings.domainRecordRules = savedSiteRec
            Settings.domainScreenRules = savedSiteScreen
        }

        Settings.recordWriting = true
        Settings.appRecordRules = ["com.google.Chrome": true]
        Settings.domainRecordRules = [:]
        Settings.domainScreenRules = [:]
        // Without website exclusions, browsers whose AXWebArea hides URL still work normally.
        XCTAssertTrue(Settings.recordingAllowed(bundleID: "com.google.Chrome", domain: nil, isWebField: true))
        XCTAssertTrue(Settings.screenRuleAllows(bundleID: "com.google.Chrome", domain: nil, isWebField: true))

        // Once any website exclusion exists, a web field whose domain lookup failed fails closed.
        Settings.domainRecordRules = ["bank.example.com": false]
        Settings.domainScreenRules = ["bank.example.com": false]
        XCTAssertFalse(Settings.recordingAllowed(bundleID: "com.google.Chrome", domain: nil, isWebField: true))
        XCTAssertFalse(Settings.screenRuleAllows(bundleID: "com.google.Chrome", domain: nil, isWebField: true))
        // Native apps and web fields with a known allowed domain remain unaffected.
        XCTAssertTrue(Settings.recordingAllowed(bundleID: "com.apple.TextEdit", domain: nil, isWebField: false))
        XCTAssertTrue(Settings.recordingAllowed(bundleID: "com.google.Chrome", domain: "docs.example.com", isWebField: true))

        // Ancestry classification: only chains cleanly reaching AXWindow/AXApplication are confirmed native.
        func classify(_ chain: [(role: String?, url: URL?, hasNext: Bool)], maxDepth: Int = 40) -> AX.WebContext {
            var i = 0
            return AX.classifyWebAncestry(maxDepth: maxDepth) {
                guard i < chain.count else { return nil }
                defer { i += 1 }
                return chain[i]
            }
        }
        let native = classify([(kAXTextAreaRole, nil, true), (kAXScrollAreaRole, nil, true), (kAXWindowRole, nil, false)])
        XCTAssertEqual(native, .native)
        XCTAssertTrue(Settings.recordingAllowed(bundleID: "com.apple.TextEdit", domain: native.domain, isWebField: native.isWebOrUnknown))

        let webOK = classify([(kAXTextAreaRole, nil, true), ("AXWebArea", URL(string: "https://www.docs.example.com/edit"), false)])
        XCTAssertEqual(webOK, .web(domain: "docs.example.com"))
        XCTAssertTrue(Settings.recordingAllowed(bundleID: "com.google.Chrome", domain: webOK.domain, isWebField: webOK.isWebOrUnknown))

        let webNoURL = classify([(kAXTextAreaRole, nil, true), ("AXWebArea", nil, false)])
        XCTAssertEqual(webNoURL, .unknown)
        XCTAssertFalse(Settings.recordingAllowed(bundleID: "com.google.Chrome", domain: webNoURL.domain, isWebField: webNoURL.isWebOrUnknown))

        // Failed parent lookup before reaching window root fails closed as .unknown.
        let brokenParent = classify([(kAXTextAreaRole, nil, true), ("AXGroup", nil, false)])
        XCTAssertEqual(brokenParent, .unknown)
        XCTAssertFalse(Settings.recordingAllowed(bundleID: "com.google.Chrome", domain: brokenParent.domain, isWebField: brokenParent.isWebOrUnknown))
        XCTAssertFalse(Settings.screenRuleAllows(bundleID: "com.google.Chrome", domain: brokenParent.domain, isWebField: brokenParent.isWebOrUnknown))

        // Depth-limit cutoff (>maxDepth nested containers) fails closed as .unknown.
        let tooDeep = classify(Array(repeating: ("AXGroup", nil, true), count: 5), maxDepth: 4)
        XCTAssertEqual(tooDeep, .unknown)
        XCTAssertFalse(Settings.recordingAllowed(bundleID: "com.google.Chrome", domain: tooDeep.domain, isWebField: tooDeep.isWebOrUnknown))
    }

    func testPerDomainHistoryCountAndDeletion() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256)
        let history = History(directory: dir) { key }

        history.add("First sentence typed on GitHub pull request.", app: "com.google.Chrome", domain: "www.GITHUB.com")
        history.add("Second sentence typed on GitHub issue comment.", app: "com.google.Chrome", domain: "github.com")
        history.add("Third sentence typed on Gmail compose box.", app: "com.google.Chrome", domain: "mail.google.com")
        history.add("Fourth sentence typed in native TextEdit.", app: "com.apple.TextEdit", domain: nil)

        XCTAssertEqual(history.count(domain: "www.github.com."), 2)
        XCTAssertEqual(history.count(domain: "mail.google.com"), 1)
        XCTAssertTrue(history.delete(domain: "GITHUB.COM"))
        XCTAssertEqual(history.count(domain: "github.com"), 0)
        XCTAssertEqual(history.count(domain: "mail.google.com"), 1)
        XCTAssertEqual(history.count, 2)
        XCTAssertEqual(history.deleted.count, 2)
    }

    func testFieldEligibilityFailsClosedOnErrorsProtectedFieldsUnverifiedWebAreaAndNilBundleID() {
        // Valid plain text field with .noValue subrole and settable AXValue passes.
        XCTAssertEqual(
            AX.evaluateEligibility(
                role: kAXTextFieldRole, subroleStatus: .noValue, subrole: nil,
                valueSettableStatus: .success, valueSettable: true,
                allowWebArea: true, bundleID: "com.apple.Notes"
            ),
            .eligible
        )
        // Plain text area with .attributeUnsupported settable passes only with positive AXEditable == true.
        XCTAssertEqual(
            AX.evaluateEligibility(
                role: kAXTextAreaRole, subroleStatus: .attributeUnsupported, subrole: nil,
                valueSettableStatus: .attributeUnsupported, valueSettable: false,
                editableStatus: .success, isEditable: true,
                allowWebArea: false, bundleID: "com.apple.TextEdit"
            ),
            .eligible
        )
        XCTAssertEqual(
            AX.evaluateEligibility(
                role: kAXTextAreaRole, subroleStatus: .noValue, subrole: nil,
                valueSettableStatus: .attributeUnsupported, valueSettable: false,
                editableStatus: .attributeUnsupported, isEditable: false,
                allowWebArea: false, bundleID: "com.apple.TextEdit"
            ),
            .ineligible(.protectedField(kind: "unverified field"))
        )

        // Failed subrole lookups MUST fail closed before reading any text.
        for err: AXError in [.cannotComplete, .apiDisabled, .invalidUIElement, .failure] {
            XCTAssertEqual(
                AX.evaluateEligibility(
                    role: kAXTextFieldRole, subroleStatus: err, subrole: nil,
                    valueSettableStatus: .success, valueSettable: true,
                    allowWebArea: true, bundleID: "com.apple.Notes"
                ),
                .ineligible(.protectedField(kind: "unverified field"))
            )
        }
        // Password and search subroles fail closed.
        XCTAssertEqual(
            AX.evaluateEligibility(
                role: kAXTextFieldRole, subroleStatus: .success, subrole: kAXSecureTextFieldSubrole,
                valueSettableStatus: .success, valueSettable: true,
                allowWebArea: true, bundleID: "com.apple.Safari"
            ),
            .ineligible(.protectedField(kind: "password field"))
        )
        XCTAssertEqual(
            AX.evaluateEligibility(
                role: kAXTextFieldRole, subroleStatus: .success, subrole: "AXSearchField",
                valueSettableStatus: .success, valueSettable: true,
                allowWebArea: true, bundleID: "com.apple.Safari"
            ),
            .ineligible(.protectedField(kind: "search field"))
        )

        // Read-only field and failed settable checks fail closed.
        XCTAssertEqual(
            AX.evaluateEligibility(
                role: kAXTextAreaRole, subroleStatus: .noValue, subrole: nil,
                valueSettableStatus: .success, valueSettable: false,
                allowWebArea: true, bundleID: "com.apple.Notes"
            ),
            .ineligible(.protectedField(kind: "read-only field"))
        )
        for err: AXError in [.cannotComplete, .apiDisabled, .invalidUIElement, .noValue] {
            XCTAssertEqual(
                AX.evaluateEligibility(
                    role: kAXTextFieldRole, subroleStatus: .noValue, subrole: nil,
                    valueSettableStatus: err, valueSettable: false,
                    allowWebArea: true, bundleID: "com.apple.Notes"
                ),
                .ineligible(.protectedField(kind: "unverified field"))
            )
        }

        // AXWebArea requires positive editability proof (AXEditable == true OR settable AXValue == true).
        XCTAssertFalse(
            AX.evaluateEligibility(
                role: "AXWebArea", subroleStatus: .noValue, subrole: nil,
                valueSettableStatus: .attributeUnsupported, valueSettable: false,
                editableStatus: .attributeUnsupported, isEditable: false,
                allowWebArea: true, bundleID: "com.google.Chrome"
            ).isEligible
        )
        XCTAssertFalse(
            AX.evaluateEligibility(
                role: "AXWebArea", subroleStatus: .noValue, subrole: nil,
                valueSettableStatus: .success, valueSettable: false,
                editableStatus: .success, isEditable: false,
                allowWebArea: true, bundleID: "com.google.Chrome"
            ).isEligible
        )
        XCTAssertEqual(
            AX.evaluateEligibility(
                role: "AXWebArea", subroleStatus: .noValue, subrole: nil,
                valueSettableStatus: .attributeUnsupported, valueSettable: false,
                editableStatus: .success, isEditable: true,
                allowWebArea: true, bundleID: "com.google.Chrome"
            ),
            .eligible
        )
        XCTAssertEqual(
            AX.evaluateEligibility(
                role: "AXWebArea", subroleStatus: .noValue, subrole: nil,
                valueSettableStatus: .success, valueSettable: true,
                editableStatus: .attributeUnsupported, isEditable: false,
                allowWebArea: true, bundleID: "com.google.Chrome"
            ),
            .eligible
        )
        XCTAssertEqual(
            AX.evaluateEligibility(
                role: "AXWebArea", subroleStatus: .noValue, subrole: nil,
                valueSettableStatus: .success, valueSettable: true,
                editableStatus: .success, isEditable: true,
                allowWebArea: false, bundleID: "com.google.Chrome"
            ),
            .ineligible(.unsupportedRole("AXWebArea"))
        )

        // Missing or empty bundle ID fails closed so unresolved processes never bypass app rules.
        XCTAssertEqual(
            AX.evaluateEligibility(
                role: kAXTextFieldRole, subroleStatus: .noValue, subrole: nil,
                valueSettableStatus: .success, valueSettable: true,
                allowWebArea: true, bundleID: nil
            ),
            .ineligible(.blockedApp(name: "unknown app", sensitive: false))
        )
        XCTAssertEqual(
            AX.evaluateEligibility(
                role: kAXTextFieldRole, subroleStatus: .noValue, subrole: nil,
                valueSettableStatus: .success, valueSettable: true,
                allowWebArea: true, bundleID: ""
            ),
            .ineligible(.blockedApp(name: "unknown app", sensitive: false))
        )
    }

    func testWebsiteOverridesNeverFollowAnEditorToADifferentTabWithTheSameTitle() {
        defer { AX.invalidateDomainCache() }
        let el = AXUIElementCreateApplication(getpid())
        let origin = AX.WebContext.web(domain: "allowed.example")
        let other = AX.WebContext.web(domain: "another.example")
        let setups: [() -> Void] = [
            { Settings.domainRules = ["allowed.example": true] },
            { Settings.domainScreenRules = ["allowed.example": true] },
            { Settings.domainRecordRules = ["allowed.example": true] },
            { Settings.domainInstructions = ["allowed.example": "Only for this website"] },
            { Settings.domainLengths = ["allowed.example": 6] },
        ]
        for configure in setups {
            Settings.domainRules = [:]
            Settings.domainScreenRules = [:]
            Settings.domainRecordRules = [:]
            Settings.domainInstructions = [:]
            Settings.domainLengths = [:]
            AX.invalidateDomainCache()
            XCTAssertEqual(AX.resolveWebInfo(of: el, title: "Editor") { origin }, origin)
            configure()
            XCTAssertEqual(AX.resolveWebInfo(of: el, title: "Editor") { other }, other)
        }
    }

    func testAnUnreadableWindowTitleOrFailedLookupDiscardsTheOldDomain() {
        defer { AX.invalidateDomainCache() }
        let el = AXUIElementCreateApplication(getpid())
        for missing: String? in [nil, "", "   "] {
            AX.invalidateDomainCache()
            let first = AX.WebContext.web(domain: "initial.example")
            XCTAssertEqual(AX.resolveWebInfo(of: el, title: missing) { first }, first)
            XCTAssertEqual(AX.resolveWebInfo(of: el, title: missing) { .unknown }, .unknown)
            XCTAssertEqual(AX.resolveWebInfo(of: el, title: "Inbox") { first }, first)
            XCTAssertEqual(AX.resolveWebInfo(of: el, title: "Other") { .unknown }, .unknown)
            XCTAssertEqual(AX.resolveWebInfo(of: el, title: "Inbox") { .native }, .native)
        }
    }

    func testAnExpiredLookupNeverStartsAReadAndRejectsLateWebResults() {
        for invalid in [0, -0.5, 0.0009, Double.infinity, Double.nan] {
            XCTAssertNil(AX.webLookupTimeout(remaining: invalid))
        }
        XCTAssertEqual(AX.webLookupTimeout(remaining: 0.003), 0.003)
        XCTAssertEqual(AX.webLookupTimeout(remaining: 1), 0.25)
        var clock: TimeInterval = 10
        let url = URL(string: "https://example.com/")
        XCTAssertEqual(AX.classifyWebAncestry(deadline: 0, now: { clock }) {
            XCTFail("No time left to read an element")
            return ("AXWebArea", url, false)
        }, .unknown)
        XCTAssertEqual(AX.classifyWebAncestry(deadline: 0.125, now: { clock }) {
            clock += 0.125
            return ("AXWebArea", url, false)
        }, .unknown)
        for address in ["https://./", "https://..invalid/", "https://domain..example/"] {
            XCTAssertEqual(AX.classifyWebAncestry { ("AXWebArea", URL(string: address), false) }, .unknown)
        }
    }

    func testDomainCacheBypassedWhenWebsiteExclusionsExistAndWebAncestryDeadlineFailsClosed() {
        let savedDomain = Settings.domainRules
        let savedScreen = Settings.domainScreenRules
        let savedRec = Settings.domainRecordRules
        defer {
            Settings.domainRules = savedDomain
            Settings.domainScreenRules = savedScreen
            Settings.domainRecordRules = savedRec
            AX.invalidateDomainCache()
        }
        Settings.domainRules = [:]
        Settings.domainScreenRules = [:]
        Settings.domainRecordRules = [:]
        AX.invalidateDomainCache()

        let el = AXUIElementCreateApplication(getpid())
        let t0 = Date()
        var calls = 0

        // Without website exclusions, repeated lookups within 1.5 s reuse domainCache.
        XCTAssertFalse(AX.hasWebsiteOverrides)
        let cached1 = AX.resolveWebInfo(of: el, title: "Browser", now: t0) {
            calls += 1
            return .web(domain: "docs.example")
        }
        XCTAssertEqual(cached1, .web(domain: "docs.example"))
        XCTAssertEqual(calls, 1)
        let cached2 = AX.resolveWebInfo(of: el, title: "Browser", now: t0.addingTimeInterval(0.5)) {
            calls += 1
            return .web(domain: "bank.example")
        }
        XCTAssertEqual(cached2, .web(domain: "docs.example"))
        XCTAssertEqual(calls, 1)

        // Adding ANY website exclusion (completion, screen, or recording) bypasses domainCache immediately.
        let exclusionSetups: [() -> Void] = [
            { Settings.domainRules = ["bank.example": false]; Settings.domainScreenRules = [:]; Settings.domainRecordRules = [:] },
            { Settings.domainRules = [:]; Settings.domainScreenRules = ["bank.example": false]; Settings.domainRecordRules = [:] },
            { Settings.domainRules = [:]; Settings.domainScreenRules = [:]; Settings.domainRecordRules = ["bank.example": false] },
        ]
        for setup in exclusionSetups {
            setup()
            XCTAssertTrue(AX.hasWebsiteOverrides)
            let before = calls
            let fresh = AX.resolveWebInfo(of: el, title: "Browser", now: t0.addingTimeInterval(0.6)) {
                calls += 1
                return .web(domain: "bank.example")
            }
            XCTAssertEqual(fresh, .web(domain: "bank.example"))
            XCTAssertEqual(calls, before + 1)
        }

        // Ancestor traversal exceeding the 0.15 s wall-clock deadline fails closed as .unknown.
        var clock: TimeInterval = 0
        var idx = 0
        let slowChain: [(role: String?, url: URL?, hasNext: Bool)] = [
            (kAXTextAreaRole, nil, true),
            ("AXGroup", nil, true),
            ("AXGroup", nil, true),
            ("AXWebArea", URL(string: "https://docs.example/page"), false),
        ]
        let timedOut = AX.classifyWebAncestry(maxDepth: 40, deadline: 0.15, now: { clock }) {
            guard idx < slowChain.count else { return nil }
            clock += 0.06
            defer { idx += 1 }
            return slowChain[idx]
        }
        XCTAssertEqual(timedOut, .unknown)

        // Fast traversal within the deadline succeeds normally.
        clock = 0
        idx = 0
        let fast = AX.classifyWebAncestry(maxDepth: 40, deadline: 0.15, now: { clock }) {
            guard idx < slowChain.count else { return nil }
            clock += 0.02
            defer { idx += 1 }
            return slowChain[idx]
        }
        XCTAssertEqual(fast, .web(domain: "docs.example"))

        // Conflicting AXWebArea editability results: hard error on AXValue settable must fail closed even if AXEditable is true.
        let conflicting = AX.evaluateEligibility(
            roleStatus: .success, role: "AXWebArea",
            subroleStatus: .noValue, subrole: nil,
            valueSettableStatus: .cannotComplete, valueSettable: false,
            editableStatus: .success, isEditable: true,
            allowWebArea: true, bundleID: "com.google.Chrome", appName: "Chrome"
        )
        XCTAssertEqual(conflicting, .ineligible(.protectedField(kind: "unverified field")))

        let unsupportedWithEditable = AX.evaluateEligibility(
            roleStatus: .success, role: "AXWebArea",
            subroleStatus: .noValue, subrole: nil,
            valueSettableStatus: .attributeUnsupported, valueSettable: false,
            editableStatus: .success, isEditable: true,
            allowWebArea: true, bundleID: "com.google.Chrome", appName: "Chrome"
        )
        XCTAssertEqual(unsupportedWithEditable, .eligible)

        let editableHardError = AX.evaluateEligibility(
            roleStatus: .success, role: "AXWebArea",
            subroleStatus: .noValue, subrole: nil,
            valueSettableStatus: .attributeUnsupported, valueSettable: false,
            editableStatus: .cannotComplete, isEditable: false,
            allowWebArea: true, bundleID: "com.google.Chrome", appName: "Chrome"
        )
        XCTAssertEqual(editableHardError, .ineligible(.protectedField(kind: "unverified field")))
    }
}
