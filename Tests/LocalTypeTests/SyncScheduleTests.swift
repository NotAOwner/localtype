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
}
