import CryptoKit
import XCTest
@testable import LocalType

final class UpdateTests: XCTestCase {
    private let expected = String(repeating: "Ab21", count: 16)
    private let other = String(repeating: "e", count: 64)
    private let archive = "LocalType-1.2.3.zip"

    private func data(_ assets: [String], tag: String = "v1.2.3", notes: String = "",
                      base: String = "https://example.invalid/") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "tag_name": tag,
            "html_url": "https://example.invalid/release",
            "body": notes,
            "assets": assets.map { ["name": $0, "browser_download_url": base + $0] }
        ])
    }

    func testReleaseMatchesTheAppAndItsOwnChecksumRegardlessOfOrder() throws {
        let files = ["debug.zip", "debug.zip.sha256", "LocalType.zip", archive + ".sha256", archive]
        for assets in [files, Array(files.reversed())] {
            let result = try XCTUnwrap(Updates.metadata(from: data(assets)))
            XCTAssertEqual(result.release.version, "1.2.3")
            XCTAssertEqual(result.release.zip?.lastPathComponent, archive)
            XCTAssertEqual(result.checksumURL?.lastPathComponent, archive + ".sha256")
            XCTAssertNotNil(result.release.installProblem)
            var release = result.release
            release.applyChecksumFile("\(other)  debug.zip\n\(expected)  \(archive)\n")
            XCTAssertEqual(release.sha256, expected.lowercased())
            XCTAssertNil(release.installProblem)
        }
    }

    func testReleaseNotesMustIdentifyTheArchiveChecksum() throws {
        let assets = [archive, "other.zip.sha256"]
        let notes = "Source revision \(other)\nSHA-256 of the zip: `\(expected)`"
        let result = try XCTUnwrap(Updates.metadata(from: data(assets, notes: notes)))
        XCTAssertNil(result.checksumURL)
        XCTAssertNil(result.release.installProblem)
        XCTAssertEqual(result.release.sha256, expected.lowercased())
        var release = result.release
        release.applyChecksumFile(other + "  " + archive)
        XCTAssertNil(release.sha256)
        XCTAssertNotNil(release.installProblem)
        for ambiguous in ["Other revision \(expected)", notes + "\nSHA256: \(other)", "SHA256: \(expected)0"] {
            let metadata = try XCTUnwrap(Updates.metadata(from: data(assets, notes: ambiguous)))
            XCTAssertNil(metadata.release.sha256)
            XCTAssertNotNil(metadata.release.installProblem)
        }
    }

    func testChecksumReaderAcceptsOnlyAWholeDigestForThisFile() {
        for line in [expected, "  \(expected)  \(archive)\r\n", "\(expected) *\(archive)"] {
            XCTAssertEqual(Updates.checksum(in: line, for: archive), expected.lowercased())
        }
        for line in [expected + "7", String(expected.dropLast()), expected + "  other.zip", "error \(expected)", ""] {
            XCTAssertNil(Updates.checksum(in: line, for: archive))
        }
    }

    func testInvalidVersionsIncompleteMetadataAndNonWebDownloadsCannotInstall() throws {
        for tag in ["v", "v..", "nightly", "v1.2.3v", "1.2/3"] {
            XCTAssertNil(try Updates.metadata(from: data([archive], tag: tag)))
        }
        XCTAssertNil(Updates.metadata(from: Data("{}".utf8)))
        XCTAssertNil(Updates.metadata(from: Data("not JSON".utf8)))
        for base in ["file:///tmp/", "http://example.invalid/", "/relative/"] {
            let manifest = try XCTUnwrap(Updates.metadata(from: data([archive, archive + ".sha256"], base: base)))
            XCTAssertNil(manifest.release.zip)
            XCTAssertNil(manifest.checksumURL)
            XCTAssertNotNil(manifest.release.installProblem)
        }
        let manifest = try XCTUnwrap(Updates.metadata(from: data(["other.zip", "other.zip.sha256"])))
        XCTAssertNil(manifest.release.zip)
        XCTAssertNil(manifest.checksumURL)
    }

    func testBadChecksumStopsBeforeExtractionAndInvalidArchiveCannotInstall() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let zip = dir.appendingPathComponent("file.zip")
        let unpacked = dir.appendingPathComponent("staged")
        let data = Data("invalid archive".utf8)
        try data.write(to: zip)
        XCTAssertThrowsError(try Updater.verifiedApp(zip: zip, unpacked: unpacked, checksum: other, version: "1.0")) {
            XCTAssertEqual($0 as? Updater.ArchiveError, .checksum)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: unpacked.path))
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        XCTAssertThrowsError(try Updater.verifiedApp(zip: zip, unpacked: unpacked, checksum: digest, version: "1.0")) {
            XCTAssertEqual($0 as? Updater.ArchiveError, .contents)
        }
    }

    @MainActor
    func testCancellingUpdaterSuppressesLateCallbacks() async {
        let updater = Updater()
        var stepsAfterCancel = 0
        var cancelled = false
        let release = Updates.Release(version: "1.2.3", url: Updates.repoURL, notes: "",
                                      zip: URL(string: "https://example.invalid/\(archive)"), sha256: expected)
        updater.install(release) { _ in
            if cancelled { stepsAfterCancel += 1 }
        }
        cancelled = true
        updater.cancel()
        await withCheckedContinuation { resume in DispatchQueue.main.async { resume.resume() } }
        XCTAssertEqual(stepsAfterCancel, 0)
    }

    func testUpdateCheckFailsClosedOnChecksumErrorAndPreservesLastCheckDate() throws {
        final class StubProtocol: URLProtocol {
            static var handler: ((URLRequest) -> (Int, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let url = request.url, let (code, data) = Self.handler?(request) else { return }
                let resp = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let savedPrefs = Settings.preferences
        let prefs = SessionPreferences()
        Settings.preferences = prefs
        defer { Settings.preferences = savedPrefs; StubProtocol.handler = nil }

        let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
        Settings.lastUpdateCheck = oldDate
        let newerArchive = "LocalType-99.0.0.zip"
        let manifest = try data([newerArchive, newerArchive + ".sha256"], tag: "v99.0.0",
                                notes: "SHA-256 of the zip: `\(expected)`")
        StubProtocol.handler = { req in
            if req.url?.lastPathComponent.hasSuffix(".sha256") == true { return (503, Data()) }
            return (200, manifest)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: config)
        let done = expectation(description: "Checksum fetch failure reported")
        Updates.check(recordDate: true, session: session) { outcome in
            if case .failed = outcome { } else { XCTFail("Expected checksum download failure") }
            XCTAssertEqual(Settings.lastUpdateCheck, oldDate)
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
    }

    @MainActor
    func testUpdaterFailsOnExternalCancelAndUpdateWindowScalesAndCancelsDownload() throws {
        final class CancelProtocol: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            }
            override func stopLoading() {}
        }

        _ = NSApplication.shared
        let updater = Updater()
        let release = Updates.Release(version: "1.2.3", url: Updates.repoURL, notes: "",
                                      zip: URL(string: "https://example.invalid/\(archive)"), sha256: expected)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CancelProtocol.self]
        let failed = expectation(description: "External cancellation reports failure instead of wedging UI")
        var sawFailed = false
        updater.install(release, configuration: config) { step in
            if case .failed = step, !sawFailed {
                sawFailed = true
                failed.fulfill()
            }
        }
        wait(for: [failed], timeout: 3)

        let windowController = UpdateWindow()
        let window = try XCTUnwrap(windowController.prepare(release))
        XCTAssertEqual(windowController.progressBarMaxValue, 1.0)
        windowController.applyStep(.downloading(0.5))
        XCTAssertEqual(windowController.progressBarValue, 0.5)
        XCTAssertTrue(windowController.windowShouldClose(window))
    }
}
