import CryptoKit
import Darwin
import Foundation

extension Notification.Name {
    static let localModelChanged = Notification.Name("LocalTypeLocalModelChanged")
}

struct InstalledModel {
    let name: String
    let size: Int64
}

/// Downloads and imports Core AI models into LocalType's own application support directory.
final class ModelStore: NSObject, URLSessionDownloadDelegate {
    static let shared = ModelStore(directory: directory)
    private let folder: URL

    init(directory: URL) {
        folder = directory
        super.init()
    }

    struct Entry {
        let file: String
        let title: String
        let url: URL
        let sha256: String
    }

    static let catalog = [
        Entry(file: "gemma-4-E2B-skyfall_coreai_4k.litertlm", title: "Gemma 4 E2B Skyfall · 3.2 GB",
              url: URL(string: "https://huggingface.co/KamilPyc/gemma-4-E2B-skyfall-coreai/resolve/3b011f7cc4efee7ea2b7d17cc629ec04f8060104/gemma-4-E2B-skyfall_coreai_4k.litertlm")!,
              sha256: "205e18aeb786ebbc435af080a42545948f90e974969baae90482993c3fc57278"),
        Entry(file: "gemma-4-E2B-it_coreai_4k.litertlm", title: "Gemma 4 E2B Instruct · 3.2 GB",
              url: URL(string: "https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm/resolve/b195f9cce7ee203dba06292ca739576276371861/gemma-4-E2B-it_coreai_4k.litertlm")!,
              sha256: "b2fd0e7f8e1c13ff99b4046b1d6184595e8ad607c71ad8dba1b46f08c858293e"),
    ]

    static var directory: URL {
        let dir = AppPaths.support.appendingPathComponent("Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func url(for name: String) -> URL? {
        guard name.lowercased().hasSuffix(".litertlm"), !name.contains("/"), !name.contains("\0") else { return nil }
        return folder.appendingPathComponent(name)
    }

    // A folder can also have the model extension. Only follow links to regular files.
    private func file(named name: String) -> (url: URL, size: Int64)? {
        guard let url = url(for: name) else { return nil }
        var attributes = stat()
        guard stat(url.path, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG else { return nil }
        return (url, attributes.st_size)
    }

    static func installedURL(for name: String) -> URL? {
        shared.file(named: name)?.url
    }

    static var inferenceURL: URL? {
        Settings.batteryModelNow.flatMap(installedURL) ?? installedURL(for: Settings.coreAIModel)
    }

    var activeName: String {
        get { Settings.coreAIModel }
        set {
            guard newValue != activeName else { return }
            CoreAIEngine.shared.unload()
            Settings.coreAIModel = newValue
            NotificationCenter.default.post(name: .localModelChanged, object: nil)
        }
    }

    func list() -> [InstalledModel] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.sorted().compactMap { name in
            file(named: name).map { InstalledModel(name: name, size: $0.size) }
        }
    }

    func delete(_ file: String) throws {
        guard let url = self.file(named: file)?.url else { return }
        // Never remove a directory tree, even if the file changed after it was listed.
        guard unlink(url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if activeName == file { activeName = "" }
        else { CoreAIEngine.shared.unload() }
        if Settings.batteryModel == file { Settings.batteryModel = "" }
    }

    private static func verify(_ url: URL, entry: Entry?) -> String? {
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard try file.read(upToCount: 8) == Data("LITERTLM".utf8) else {
                return "This isn’t a LiteRT-LM model."
            }
            if let entry {
                try file.seek(toOffset: 0)
                var hash = SHA256()
                while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty { hash.update(data: data) }
                let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
                guard actual == entry.sha256 else { return "The model checksum didn’t match. Download it again." }
            }
            try CoreAIEngine.shared.validateModel(url)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Imports keep their source. A downloaded temporary file can move straight to staging.
    /// Stage beside the destination so the final rename is atomic even for imports from other volumes.
    static func install(_ source: URL, at destination: URL, moving: Bool = false, validate: (URL) -> String?) -> String? {
        let fm = FileManager.default
        let source = source.resolvingSymlinksInPath()
        var src = stat(), dest = stat()
        guard stat(source.path, &src) == 0, src.st_mode & S_IFMT == S_IFREG else { return "Couldn’t read the model file." }
        if stat(destination.path, &dest) == 0, src.st_dev == dest.st_dev, src.st_ino == dest.st_ino {
            return validate(source)
        }

        let directory = destination.deletingLastPathComponent()
        let staged = directory.appendingPathComponent(".\(UUID().uuidString).staging")
        defer { try? fm.removeItem(at: staged) }
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            if moving { try fm.moveItem(at: source, to: staged) }
            else { try fm.copyItem(at: source, to: staged) }
            if let problem = validate(staged) { return problem }
            guard rename(staged.path, destination.path) == 0 else { return String(cString: strerror(errno)) }
            return nil
        } catch { return error.localizedDescription }
    }

    func importFile(_ source: URL) -> String? {
        let name = source.lastPathComponent
        guard let dest = url(for: name) else { return "Choose a Core AI .litertlm model." }
        let entry = Self.catalog.first { $0.file == name }
        let problem = Self.install(source, at: dest) { Self.verify($0, entry: entry) }
        if problem == nil { CoreAIEngine.shared.unload() }
        return problem
    }

    private var task: URLSessionDownloadTask?
    private var installing = false
    private var entry: Entry?
    private var onProgress: ((String, Double?) -> Void)?
    private var onDone: ((String?) -> Void)?
    var isInstalling: Bool { installing }
    var isBusy: Bool { task != nil || installing }

    func download(_ entry: Entry, progress: @escaping (String, Double?) -> Void, done: @escaping (String?) -> Void) {
        guard !isBusy else { return done("A model is already downloading or installing.") }
        guard url(for: entry.file) != nil else { return done("Invalid model filename.") }
        self.entry = entry
        onProgress = progress
        onDone = done
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: .main)
        task = session.downloadTask(with: entry.url)
        task?.resume()
        session.finishTasksAndInvalidate()
    }

    func cancelDownload() {
        guard let task else { return }
        task.cancel()
        // Clear this task now. A queued completion for it must not start an install or reset the next download.
        finish("Download cancelled.")
    }

    private func finish(_ error: String?) {
        let done = onDone
        task = nil
        installing = false
        entry = nil
        onProgress = nil
        onDone = nil
        done?(error)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData written: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite total: Int64) {
        guard downloadTask === task else { return }
        let bytes = ByteCountFormatter.string(fromByteCount: totalBytesWritten, countStyle: .file)
        onProgress?("Downloaded \(bytes)", total > 0 ? Double(totalBytesWritten) / Double(total) : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard downloadTask === task, let entry else { return }
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            return finish("Model download returned HTTP \(http.statusCode).")
        }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: location, to: temporary)
        } catch {
            return finish(error.localizedDescription)
        }
        task = nil
        installing = true
        onProgress?("Verifying model…", 1)
        let dest = folder.appendingPathComponent(entry.file)
        DispatchQueue.global(qos: .utility).async {
            defer { try? FileManager.default.removeItem(at: temporary) }
            let problem = Self.install(temporary, at: dest, moving: true) { Self.verify($0, entry: entry) }
            DispatchQueue.main.async {
                if problem == nil { CoreAIEngine.shared.unload() }
                self.finish(problem)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task === self.task else { return }
        guard let error = error as NSError? else { return finish("The download did not contain a model file.") }
        finish(error.code == NSURLErrorCancelled ? "Download cancelled." : error.localizedDescription)
    }
}
