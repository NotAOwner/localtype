import CryptoKit
import XCTest
@testable import LocalType

final class SyncScheduleTests: XCTestCase {
    func testOptOutCancelsPendingJobAndReenablingResumesSync() throws {
        var enabled = true
        var writes = 0
        let schedule = Sync.Schedule(enabled: { enabled }, sync: { writes += 1 })
        schedule.update()
        XCTAssertEqual(writes, 1)
        NotificationCenter.default.post(name: .historyChanged, object: nil)
        let queued = try XCTUnwrap(schedule.pending)
        enabled = false
        schedule.update()
        XCTAssertTrue(queued.isCancelled)
        NotificationCenter.default.post(name: .historyChanged, object: nil)
        XCTAssertNil(schedule.pending)
        enabled = true
        schedule.update()
        XCTAssertEqual(writes, 2)
        NotificationCenter.default.post(name: .historyChanged, object: nil)
        XCTAssertNotNil(schedule.pending)
    }

    func testQueuedJobChecksCurrentPreferenceEvenWithoutAnUpdate() throws {
        var enabled = true
        var writes = 0
        let schedule = Sync.Schedule(enabled: { enabled }, sync: { writes += 1 })
        schedule.update()
        NotificationCenter.default.post(name: .historyChanged, object: nil)
        let queued = try XCTUnwrap(schedule.pending)
        enabled = false
        queued.perform()
        XCTAssertEqual(writes, 1)
        XCTAssertNil(schedule.pending)
    }

    func testBackgroundRunnerAbortsMergeAndUploadOnOptOutDuringRead() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let cloud = dir.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = SymmetricKey(size: .bits256)
        let history = History(directory: dir) { key }
        let remote = History.Store(entries: [.init(text: "Remote sentence from another Mac.", date: Date(), app: nil)], deleted: [:])
        try XCTUnwrap(Vault.seal(JSONEncoder().encode(remote), with: key))
            .write(to: cloud.appendingPathComponent("history-mac2.lthist"))

        let runner = Sync.BackgroundRunner()
        var enabled = true
        var successCount = 0
        let aborted = expectation(description: "Invalidated background sync aborted cleanly")
        runner.start(
            isAllowed: { enabled },
            prepare: { .success(.init(key: key, folder: cloud, deviceID: "mac1", history: history)) },
            afterReadHook: {
                DispatchQueue.main.sync {
                    enabled = false
                    _ = runner.invalidate()
                }
            },
            onSuccess: { successCount += 1 },
            onAbort: { aborted.fulfill() },
            done: { result in
                if case .ok = result { XCTFail("Invalidated background sync must not succeed.") }
            }
        )
        wait(for: [aborted], timeout: 2)
        XCTAssertTrue(history.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("history-mac1.lthist").path))
        XCTAssertEqual(successCount, 0)
    }

    func testBackgroundRunnerAbortsFinalAtomicWriteOnInvalidationRightBeforeWrite() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let cloud = dir.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = SymmetricKey(size: .bits256)
        let history = History(directory: dir) { key }
        history.add("Local sentence that must not be written after opt-out.", app: "com.apple.TextEdit")

        let runner = Sync.BackgroundRunner()
        var successCount = 0
        let aborted = expectation(description: "Invalidation before final write aborted file replacement")
        runner.start(
            isAllowed: { true },
            prepare: { .success(.init(key: key, folder: cloud, deviceID: "mac1", history: history)) },
            beforeWriteHook: {
                _ = runner.invalidate()
            },
            onSuccess: { successCount += 1 },
            onAbort: { aborted.fulfill() },
            done: { result in
                if case .ok = result { XCTFail("Invalidated write must not report ok.") }
            }
        )
        wait(for: [aborted], timeout: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("history-mac1.lthist").path))
        XCTAssertEqual(successCount, 0)
    }

    func testQueuedManualSyncCallbackPreservedWhenScheduledSyncArrives() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let cloud = dir.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = SymmetricKey(size: .bits256)
        let history = History(directory: dir) { key }
        history.add("Sentence ensuring queued manual sync delivers its callback.", app: "com.apple.TextEdit")

        let runner = Sync.BackgroundRunner()
        let manualDone = expectation(description: "Manual Sync Now callback delivered despite scheduled sync")
        runner.start(
            manual: false,
            isAllowed: { true },
            prepare: { .success(.init(key: key, folder: cloud, deviceID: "mac1", history: history)) },
            afterReadHook: {
                DispatchQueue.main.sync {
                    runner.start(
                        manual: true,
                        isAllowed: { true },
                        prepare: { .success(.init(key: key, folder: cloud, deviceID: "mac1", history: history)) },
                        done: { result in
                            if case .ok = result { manualDone.fulfill() }
                            else { XCTFail("Expected manual sync to succeed") }
                        }
                    )
                    // A scheduled sync arriving right after must not drop the manual callback.
                    runner.start(
                        manual: false,
                        isAllowed: { true },
                        prepare: { .success(.init(key: key, folder: cloud, deviceID: "mac1", history: history)) }
                    )
                }
            }
        )
        wait(for: [manualDone], timeout: 2)
    }

    func testBackgroundRunnerInvalidatesOldKeyAndQueuesReplacementOnPassphraseChange() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let cloud = dir.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let oldKey = SymmetricKey(size: .bits256)
        let newKey = SymmetricKey(size: .bits256)
        let history = History(directory: dir) { oldKey }
        history.add("Local sentence waiting for passphrase update.", app: "com.apple.TextEdit")

        let runner = Sync.BackgroundRunner()
        let replacementDone = expectation(description: "Replacement sync completed with new key")
        runner.start(
            isAllowed: { true },
            prepare: { .success(.init(key: oldKey, folder: cloud, deviceID: "mac1", history: history)) },
            afterReadHook: {
                DispatchQueue.main.sync {
                    _ = runner.invalidate()
                    runner.start(
                        isAllowed: { true },
                        prepare: { .success(.init(key: newKey, folder: cloud, deviceID: "mac1", history: history)) },
                        done: { result in
                            if case .ok = result { replacementDone.fulfill() }
                            else { XCTFail("Expected replacement sync to succeed") }
                        }
                    )
                }
            },
            done: { result in
                if case .ok = result { XCTFail("Superseded sync using old key must not succeed.") }
            }
        )
        wait(for: [replacementDone], timeout: 2)
        let written = try Data(contentsOf: cloud.appendingPathComponent("history-mac1.lthist"))
        XCTAssertNil(Vault.open(written, with: oldKey))
        XCTAssertNotNil(Vault.open(written, with: newKey))
    }
}
