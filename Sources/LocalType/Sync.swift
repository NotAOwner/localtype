import CommonCrypto
import CryptoKit
import Foundation

/// Syncs the typing history between your Macs through iCloud Drive, end-to-end encrypted.
///
/// Each Mac writes its own encrypted file (iCloud Drive/LocalType/history-<device>.lthist) and merges the others'.
/// The key is derived from a sync passphrase you enter on each Mac (PBKDF2-SHA256); the passphrase is never stored
/// and the key stays in this Mac's Keychain, so Apple only ever sees encrypted files.
enum Sync {
    static var iCloudDrive: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
    }
    static var available: Bool { FileManager.default.fileExists(atPath: iCloudDrive.path) }

    static var deviceID: String {
        if let id = Settings.preferences.string(forKey: "syncDeviceID") { return id }
        let id = UUID().uuidString.prefix(8).lowercased()
        Settings.preferences.set(id, forKey: "syncDeviceID")
        return String(id)
    }

    /// PBKDF2-SHA256, 210 000 rounds, fixed app salt (the same passphrase must give the same key on every Mac).
    static func deriveKey(_ passphrase: String) -> SymmetricKey? {
        let salt = Array("LocalType typing-history sync v1".utf8)
        var out = [UInt8](repeating: 0, count: 32)
        let rc = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), passphrase, passphrase.utf8.count, salt, salt.count,
                                      CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 210_000, &out, out.count)
        return rc == kCCSuccess ? SymmetricKey(data: out) : nil
    }

    enum PassphraseError: LocalizedError {
        case tooShort, derivation, keychain
        var errorDescription: String? {
            switch self {
            case .tooShort: return "Use at least 8 characters."
            case .derivation: return "LocalType could not create the sync key."
            case .keychain: return "Keychain could not save the sync key. Check Keychain access and try again."
            }
        }
    }

    static func setPassphrase(_ passphrase: String, save: (SymmetricKey) -> Bool = Vault.setSyncKey) throws {
        guard passphrase.count >= 8 else { throw PassphraseError.tooShort }
        guard let key = deriveKey(passphrase) else { throw PassphraseError.derivation }
        guard save(key) else { throw PassphraseError.keychain }
    }

    enum Result { case ok(added: Int, macs: Int), failed(String) }

    /// Writes this Mac's history and merges the other Macs' files.
    static func run() -> Result {
        guard available else { return .failed("iCloud Drive isn't turned on for this Mac.") }
        guard let key = Vault.syncKey else { return .failed("Set a sync passphrase first.") }
        let folder = iCloudDrive.appendingPathComponent("LocalType", isDirectory: true)
        let result = run(key: key, history: .shared, folder: folder, deviceID: deviceID)
        if case .ok = result { Settings.preferences.set(Date(), forKey: "lastSync") }
        return result
    }

    static func run(key: SymmetricKey, history: History, folder: URL, deviceID: String) -> Result {
        // Never merge into or write from a history that couldn't be read: its saved entries would be lost.
        guard history.ensureLoaded() else {
            return .failed("This Mac's history couldn't be read, so nothing was synced.")
        }
        let fm = FileManager.default
        // Merge first, so this Mac's file also carries what it just learned.
        var others: [History.Store] = [], unreadable = 0
        let files: [URL]
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        } catch { return .failed("Couldn't read iCloud Drive: \(error.localizedDescription)") }
        let ownFile = "history-\(deviceID).lthist"
        for f in files {
            let name = f.lastPathComponent
            if (name.hasPrefix(".history-") || name.hasPrefix("history-")) && name.hasSuffix(".lthist.icloud") {
                try? fm.startDownloadingUbiquitousItem(at: f)
                continue
            }
            guard name.hasPrefix("history-"), name != ownFile, f.pathExtension == "lthist" else { continue }
            guard let sealed = try? Data(contentsOf: f) else {
                return .failed("Could not read \(name). Check that iCloud Drive has downloaded the file.")
            }
            guard let d = Vault.open(sealed, with: key), let store = try? JSONDecoder().decode(History.Store.self, from: d) else {
                unreadable += 1; continue
            }
            others.append(store)
        }
        guard let changed = history.merge(others) else {
            return .failed("Couldn't save this Mac's history. The iCloud copy was left unchanged.")
        }
        guard let d = try? JSONEncoder().encode(history.store), let sealed = Vault.seal(d, with: key) else {
            return .failed("Couldn't encrypt the history.")
        }
        do { try sealed.write(to: folder.appendingPathComponent(ownFile), options: .atomic) }
        catch { return .failed("Couldn't write to iCloud Drive: \(error.localizedDescription)") }
        if unreadable > 0 { return .failed("\(unreadable) Mac(s) use a different sync passphrase; their history was skipped.") }
        return .ok(added: changed, macs: others.count + 1)
    }

    static var lastSync: Date? { Settings.preferences.object(forKey: "lastSync") as? Date }

    // MARK: Schedule

    private static let schedule = Schedule(enabled: { Settings.syncHistory && Settings.recordWriting },
                                           sync: { _ = run() })

    /// Reconcile at launch and whenever the recording, sync or passphrase setting changes.
    static func update() { schedule.update() }

    final class Schedule {
        private let enabled: () -> Bool
        private let sync: () -> Void
        private var timer: Timer?
        private var observer: NSObjectProtocol?
        private(set) var pending: DispatchWorkItem?

        init(enabled: @escaping () -> Bool, sync: @escaping () -> Void) {
            self.enabled = enabled
            self.sync = sync
        }

        deinit { stop() }

        func update() {
            guard enabled() else { return stop() }
            if timer == nil {
                timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in self?.runIfEnabled() }
                observer = NotificationCenter.default.addObserver(forName: .historyChanged, object: nil, queue: .main) { [weak self] _ in
                    self?.scheduleChange()
                }
            }
            pending?.cancel()
            pending = nil
            sync()
        }

        private func scheduleChange() {
            pending?.cancel()
            let job = DispatchWorkItem { [weak self] in
                self?.pending = nil
                self?.runIfEnabled()
            }
            pending = job
            DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: job)
        }

        private func runIfEnabled() {
            guard enabled() else { return stop() }
            sync()
        }

        private func stop() {
            timer?.invalidate()
            timer = nil
            pending?.cancel()
            pending = nil
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
        }
    }

    /// History is main-thread confined; the work is small (a few hundred KB at most), so it runs right here.
    static func runInBackground(_ done: ((Result) -> Void)? = nil) {
        let r = run()
        done?(r)
    }
}
