import AppKit
import CryptoKit
import Security

/// New versions come from the GitHub releases of the repository. LocalType checks for them, shows what's new and,
/// when you say so, downloads, verifies and installs the update, then relaunches.
enum Updates {
    static let repo = "NotAOwner/localtype"
    static var repoURL: URL { URL(string: "https://github.com/\(repo)")! }
    static var current: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }
    static var build: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?" }

    struct Release {
        let version: String
        let url: URL            // release page
        let notes: String       // release notes (Markdown)
        let zip: URL?           // the app download
        var sha256: String?     // expected SHA-256 of the zip

        var installProblem: String? {
            guard let zip, zip.scheme?.lowercased() == "https", zip.host?.isEmpty == false else {
                return "This release has no valid app download attached."
            }
            guard let sha256, Updates.validDigest(sha256) else {
                return "This release has no valid checksum. LocalType cannot verify the download."
            }
            return nil
        }

        mutating func applyChecksumFile(_ file: String) {
            guard let zip, let digest = Updates.checksum(in: file, for: zip.lastPathComponent),
                  sha256 == nil || sha256?.lowercased() == digest else {
                sha256 = nil
                return
            }
            sha256 = digest
        }
    }
    enum Outcome { case upToDate, available(Release), failed(String) }

    /// Set when a check found a newer release (the menu-bar menu shows it).
    private(set) static var available: Release?

    private static func validDigest(_ text: String) -> Bool {
        text.utf8.count == 64 && text.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    static func checksum(in file: String, for archive: String) -> String? {
        for line in file.split(whereSeparator: \.isNewline) {
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let first = parts.first, validDigest(String(first)) else { continue }
            if parts.count == 2 {
                let name = parts[1].trimmingCharacters(in: .whitespaces)
                guard name == archive || name == "*" + archive else { continue }
            }
            return first.lowercased()
        }
        return nil
    }

    /// Pair the app archive with its own checksum, even if a release has other downloads.
    static func metadata(from data: Data) -> (release: Release, checksumURL: URL?)? {
        func webURL(_ raw: Any?) -> URL? {
            guard let text = raw as? String, let url = URL(string: text), url.scheme?.lowercased() == "https",
                  url.host?.isEmpty == false else { return nil }
            return url
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = obj["tag_name"] as? String, let page = webURL(obj["html_url"]) else { return nil }
        let version = tag.first?.lowercased() == "v" ? String(tag.dropFirst()) : tag
        guard version.range(of: #"^[0-9]+(?:\.[0-9]+)*$"#, options: .regularExpression) != nil else { return nil }
        let notes = obj["body"] as? String ?? ""
        let assets = obj["assets"] as? [[String: Any]] ?? []
        func asset(_ name: String) -> URL? {
            assets.first { ($0["name"] as? String) == name }.flatMap { webURL($0["browser_download_url"]) }
        }
        let archive = "LocalType-\(version).zip"
        let name = asset(archive) == nil ? "LocalType.zip" : archive
        let zip = asset(name)
        let checksumURL = zip == nil ? nil : asset(name + ".sha256")
        let labeled = notes.split(whereSeparator: \.isNewline).filter {
            $0.range(of: #"(?i)\bsha-?256(?: of the zip)?\s*:"#, options: .regularExpression) != nil
        }
        let hashes = Set(labeled.compactMap { line in
            line.range(of: #"(?i)\b[0-9a-f]{64}\b"#, options: .regularExpression).map { line[$0].lowercased() }
        })
        let release = Release(version: version, url: page, notes: notes, zip: zip, sha256: hashes.count == 1 ? hashes.first : nil)
        return (release, checksumURL)
    }

    static func check(recordDate: Bool = true, session: URLSession = .shared, _ done: @escaping (Outcome) -> Void) {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("LocalType/\(current)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 15
        session.dataTask(with: req) { data, resp, err in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let finish = { (o: Outcome) in
                DispatchQueue.main.async {
                    switch o {
                    case .available(let r):
                        if recordDate { Settings.lastUpdateCheck = Date() }
                        available = r
                    case .upToDate:
                        if recordDate { Settings.lastUpdateCheck = Date() }
                        available = nil
                    case .failed:
                        break
                    }
                    done(o)
                }
            }
            if let err { return finish(.failed(err.localizedDescription)) }
            if status == 404 { return finish(.failed("No public releases found (the repository may be private or have no releases yet).")) }
            guard status == 200, let data, let manifest = metadata(from: data) else {
                return finish(.failed(status == 200 ? "Couldn't read GitHub's answer." : "GitHub answered with status \(status)."))
            }
            guard isNewer(manifest.release.version, than: current) else { return finish(.upToDate) }
            if let shaURL = manifest.checksumURL {
                var shaReq = URLRequest(url: shaURL)
                shaReq.setValue("LocalType/\(current)", forHTTPHeaderField: "User-Agent")
                shaReq.timeoutInterval = 15
                session.dataTask(with: shaReq) { data, response, error in
                    if let error {
                        return finish(.failed("Couldn't download the update checksum: \(error.localizedDescription)"))
                    }
                    let shaStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard shaStatus == 200, let data, let file = String(data: data, encoding: .utf8) else {
                        return finish(.failed("Couldn't read the update checksum (status \(shaStatus))."))
                    }
                    var release = manifest.release
                    release.applyChecksumFile(file)
                    finish(.available(release))
                }.resume()
            } else {
                finish(.available(manifest.release))
            }
        }.resume()
    }

    /// At launch, at most once a day, if automatic checks are on.
    static func checkInBackgroundIfDue(_ found: @escaping () -> Void) {
        guard Settings.autoCheckUpdates, Date().timeIntervalSince(Settings.lastUpdateCheck) > 24 * 3600 else { return }
        check { if case .available = $0 { found() } }
    }

    /// Numeric comparison of dotted versions ("0.10.0" > "0.9.2").
    static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}

/// Downloads a verified release and installs it without changing a certificate-backed app identity.
final class Updater: NSObject, URLSessionDownloadDelegate {
    enum Step { case downloading(Double?), verifying, installing, relaunching, failed(String) }

    private var session: URLSession?
    private var onStep: ((Step) -> Void)?
    private var release: Updates.Release?
    private var task: URLSessionDownloadTask?
    private let stateLock = NSLock()
    private var activeAttempt: UInt64 = 0
    private var _cancelled = false

    private func beginAttempt() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        activeAttempt &+= 1
        _cancelled = false
        return activeAttempt
    }

    private func invalidateAttempt() {
        stateLock.lock()
        activeAttempt &+= 1
        _cancelled = true
        stateLock.unlock()
    }

    private func isActive(_ attempt: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return !_cancelled && activeAttempt == attempt
    }

    private var currentAttempt: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeAttempt
    }

    private var isCancelled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _cancelled
    }

    func install(_ release: Updates.Release, configuration: URLSessionConfiguration = .ephemeral, onStep: @escaping (Step) -> Void) {
        session?.invalidateAndCancel()
        session = nil
        task = nil
        let attempt = beginAttempt()
        self.release = release
        self.onStep = onStep
        if let problem = release.installProblem { return fail(problem, attempt: attempt) }
        guard let zip = release.zip else { return }
        let s = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        session = s
        task = s.downloadTask(with: zip)
        task?.resume()
        onStep(.downloading(nil))
    }

    func cancel() {
        invalidateAttempt()
        task?.cancel()
        task = nil
        release = nil
        onStep = nil
        session?.invalidateAndCancel()
        session = nil
    }

    private func fail(_ why: String, attempt: UInt64) {
        DispatchQueue.main.async {
            guard self.isActive(attempt) else { return }
            self.onStep?(.failed(why))
        }
    }
    private func step(_ s: Step, attempt: UInt64) {
        DispatchQueue.main.async {
            guard self.isActive(attempt) else { return }
            self.onStep?(s)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard downloadTask === task, !isCancelled else { return }
        onStep?(.downloading(totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : nil))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        guard task === self.task, !isCancelled else { return }
        let attempt = currentAttempt
        self.task = nil
        if let error {
            fail("Download failed: \(error.localizedDescription)", attempt: attempt)
        } else {
            fail("The server did not return an app archive.", attempt: attempt)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard downloadTask === task, !isCancelled else { return }
        let attempt = currentAttempt
        self.task = nil
        guard let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200 else {
            return fail("The server did not return an app archive.", attempt: attempt)
        }
        guard let checksum = release?.sha256, let version = release?.version else {
            return fail("Missing update information.", attempt: attempt)
        }
        // The temporary file is deleted when this returns: move it somewhere of our own first.
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("LocalType-update-\(UUID().uuidString)")
        let zip = work.appendingPathComponent("update.zip")
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: location, to: zip)
        } catch {
            try? FileManager.default.removeItem(at: work)
            return fail("Couldn't save the download: \(error.localizedDescription)", attempt: attempt)
        }
        onStep?(.verifying)
        DispatchQueue.global(qos: .userInitiated).async {
            self.finish(zip: zip, work: work, checksum: checksum, version: version, attempt: attempt)
        }
    }

    // MARK: Verify and install (background queue)

    enum ArchiveError: LocalizedError {
        case checksum, contents, identifier, version, signature
        var errorDescription: String? {
            switch self {
            case .checksum: return "The download does not match the published checksum."
            case .contents: return "The download must contain one app."
            case .identifier: return "The download is not LocalType."
            case .version: return "The download has an unexpected version."
            case .signature: return "The app signature is invalid."
            }
        }
    }

    /// Validate the staged app before changing anything in the installed copy.
    static func verifiedApp(zip: URL, unpacked: URL, checksum: String, version: String) throws -> URL {
        let data = try Data(contentsOf: zip, options: .mappedIfSafe)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == checksum.lowercased() else { throw ArchiveError.checksum }
        guard run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path]) == 0 else { throw ArchiveError.contents }
        let apps = try FileManager.default.contentsOfDirectory(at: unpacked, includingPropertiesForKeys: [.isSymbolicLinkKey])
            .filter { $0.pathExtension == "app" }
        guard apps.count == 1, let app = apps.first,
              try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              let info = Bundle(url: app)?.infoDictionary else { throw ArchiveError.contents }
        guard let id = Bundle.main.bundleIdentifier, info["CFBundleIdentifier"] as? String == id else { throw ArchiveError.identifier }
        guard info["CFBundleShortVersionString"] as? String == version else { throw ArchiveError.version }
        guard run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]) == 0 else { throw ArchiveError.signature }
        return app
    }

    private func finish(zip: URL, work: URL, checksum: String, version: String, attempt: UInt64) {
        defer { try? FileManager.default.removeItem(at: work) }
        guard isActive(attempt) else { return }
        let target = Bundle.main.bundleURL
        let app: URL
        do {
            app = try Self.verifiedApp(zip: zip, unpacked: work.appendingPathComponent("unpacked"),
                                       checksum: checksum, version: version)
            try Self.prepareSigningIdentity(of: app, replacing: target)
        } catch {
            return fail(error.localizedDescription, attempt: attempt)
        }

        guard isActive(attempt) else { return }
        step(.installing, attempt: attempt)
        do {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: app, backupItemName: nil, options: [])
        } catch {
            return fail("Couldn't replace \(target.path): \(error.localizedDescription)", attempt: attempt)
        }
        guard isActive(attempt) else { return }
        step(.relaunching, attempt: attempt)
        DispatchQueue.main.async {
            guard self.isActive(attempt) else { return }
            Updater.relaunch(target)
        }
    }

    private struct SigningFailure: LocalizedError {
        var errorDescription: String?
    }

    private static func staticCode(_ app: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else {
            throw SigningFailure(errorDescription: "Couldn’t read the app’s code signature.")
        }
        return code
    }

    private static func signingInformation(_ code: SecStaticCode) throws -> [String: Any] {
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, flags, &info) == errSecSuccess, let dict = info as? [String: Any] else {
            throw SigningFailure(errorDescription: "Couldn’t identify the app’s signing certificate.")
        }
        return dict
    }

    private static func certificate(in info: [String: Any]) -> SecCertificate? {
        (info[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first
    }

    static var runningAppHasSigningCertificate: Bool {
        guard let info = try? signingInformation(staticCode(Bundle.main.bundleURL)) else { return false }
        return certificate(in: info) != nil
    }

    /// Keep a signed release intact if it satisfies the running app’s designated requirement.
    /// A locally signed app can also install an ad hoc release if its own signing key is available.
    static func prepareSigningIdentity(of update: URL, replacing installed: URL) throws {
        let current = try staticCode(installed)
        let currentInfo = try signingInformation(current)
        guard let leaf = certificate(in: currentInfo) else { return }  // Ad hoc privacy grants are specific to the installed build.
        var designated: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(current, [], &designated) == errSecSuccess, let designated else {
            throw SigningFailure(errorDescription: "Couldn’t verify the installed app’s signing identity.")
        }

        let candidate = try staticCode(update)
        let flags = SecCSFlags(rawValue: UInt32(kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate))
        if SecStaticCodeCheckValidity(candidate, flags, designated) == errSecSuccess { return }

        guard let currentFlags = currentInfo[kSecCodeInfoFlags as String] as? UInt32,
              !SecCodeSignatureFlags(rawValue: currentFlags).contains(.runtime),
              certificate(in: try signingInformation(candidate)) == nil else {
            throw SigningFailure(errorDescription: "The update needs a signature that matches your installed copy.")
        }
        let fingerprint = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data)
            .map { String(format: "%02X", $0) }.joined()
        let identities = Process()
        let out = Pipe()
        identities.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        identities.arguments = ["find-identity", "-v", "-p", "codesigning"]
        identities.standardOutput = out
        identities.standardError = FileHandle.nullDevice
        try identities.run()
        let list = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        identities.waitUntilExit()
        guard identities.terminationStatus == 0,
              list.split(whereSeparator: \.isNewline).contains(where: {
                  let words = $0.split(whereSeparator: \.isWhitespace)
                  return words.count > 1 && words[1] == fingerprint
              }) else {
            throw SigningFailure(errorDescription: "The update needs a signature that matches your installed copy.")
        }

        // Re-sign only the staged copy. Verify it against the original identity before replacing the app.
        guard run("/usr/bin/codesign", ["--force", "--deep", "--sign", fingerprint, update.path]) == 0,
              SecStaticCodeCheckValidity(try staticCode(update), flags, designated) == errSecSuccess else {
            throw SigningFailure(errorDescription: "Couldn’t preserve the installed app’s signing identity.")
        }
    }

    /// Waits for this process to exit, then opens the (new) app.
    static func relaunch(_ app: URL) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"", app.path]
        try? p.run()
        NSApp.terminate(nil)
    }

    @discardableResult
    private static func run(_ tool: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
