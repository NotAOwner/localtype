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
        backgroundRunner.invalidate()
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

    private static func isPlaceholder(_ name: String) -> Bool {
        (name.hasPrefix(".history-") || name.hasPrefix("history-")) && name.hasSuffix(".lthist.icloud")
    }

    private static func isOtherDevicePlaceholder(_ name: String, ownFile: String) -> Bool {
        guard isPlaceholder(name) else { return false }
        let stripped = name.hasPrefix(".") ? String(name.dropFirst()) : name
        return String(stripped.dropLast(".icloud".count)) != ownFile
    }

    private static func finishResult(writeError: Error?, unreadable: Int, pendingDownloads: Int, added: Int, macs: Int) -> Result {
        if let writeError {
            return .failed("Couldn't write to iCloud Drive: \(writeError.localizedDescription)")
        }
        if pendingDownloads > 0 && unreadable > 0 {
            return .failed("Waiting for \(pendingDownloads) Mac(s) to download from iCloud Drive; \(unreadable) Mac(s) use a different sync passphrase.")
        }
        if pendingDownloads > 0 {
            let macsText = pendingDownloads == 1 ? "1 Mac's" : "\(pendingDownloads) Macs'"
            return .failed("Waiting for \(macsText) history to download from iCloud Drive. Try again shortly.")
        }
        if unreadable > 0 {
            return .failed("\(unreadable) Mac(s) use a different sync passphrase; their history was skipped.")
        }
        return .ok(added: added, macs: macs)
    }

    static func run(key: SymmetricKey, history: History, folder: URL, deviceID: String) -> Result {
        // Never merge into or write from a history that couldn't be read: its saved entries would be lost.
        guard history.ensureLoaded() else {
            return .failed("This Mac's history couldn't be read, so nothing was synced.")
        }
        let fm = FileManager.default
        // Merge first, so this Mac's file also carries what it just learned.
        var others: [History.Store] = [], unreadable = 0, pendingDownloads = 0
        let files: [URL]
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        } catch { return .failed("Couldn't read iCloud Drive: \(error.localizedDescription)") }
        let ownFile = "history-\(deviceID).lthist"
        for f in files {
            let name = f.lastPathComponent
            if isPlaceholder(name) {
                try? fm.startDownloadingUbiquitousItem(at: f)
                if isOtherDevicePlaceholder(name, ownFile: ownFile) { pendingDownloads += 1 }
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
        var writeErr: Error?
        do { try sealed.write(to: folder.appendingPathComponent(ownFile), options: .atomic) }
        catch { writeErr = error }
        return finishResult(writeError: writeErr, unreadable: unreadable, pendingDownloads: pendingDownloads,
                            added: changed, macs: others.count + 1)
    }

    static var lastSync: Date? { Settings.preferences.object(forKey: "lastSync") as? Date }

    // MARK: Schedule

    /// Coordinates background sync I/O with a generation token and write lock so opt-out or passphrase changes
    /// cannot race the final file replacement, and queued manual callbacks are never dropped.
    final class BackgroundRunner {
        struct Context {
            let key: SymmetricKey
            let folder: URL
            let deviceID: String
            let history: History
        }

        private struct QueuedRun {
            var enqueuedGeneration: UInt64
            var manual: Bool
            var isAllowed: () -> Bool
            var prepare: () -> Swift.Result<Context, SyncError>
            var afterReadHook: (() -> Void)?
            var beforeWriteHook: (() -> Void)?
            var onSuccesses: [() -> Void]
            var onAborts: [() -> Void]
            var callbacks: [(Result) -> Void]
        }

        private let queue = DispatchQueue(label: "localtype.sync", qos: .utility)
        private let lock = NSLock()
        private var generation: UInt64 = 0
        private var running = false
        private var pendingRun: QueuedRun?

        private func currentGeneration() -> UInt64 {
            lock.lock(); defer { lock.unlock() }
            return generation
        }

        private func deliverAbort(_ run: QueuedRun, reason: String = "Sync cancelled.") {
            for abort in run.onAborts { abort() }
            for cb in run.callbacks { cb(.failed(reason)) }
        }

        @discardableResult
        func invalidate() -> UInt64 {
            lock.lock()
            generation &+= 1
            let next = generation
            lock.unlock()
            let cancelQueued = {
                // Only cancel a queued run from before this invalidation; never cancel a newer replacement!
                guard let queued = self.pendingRun, queued.enqueuedGeneration < next else { return }
                self.pendingRun = nil
                self.deliverAbort(queued)
            }
            if Thread.isMainThread { cancelQueued() }
            else { DispatchQueue.main.async(execute: cancelQueued) }
            return next
        }

        func start(manual: Bool = false,
                   isAllowed: @escaping () -> Bool,
                   prepare: @escaping () -> Swift.Result<Context, SyncError>,
                   afterReadHook: (() -> Void)? = nil,
                   beforeWriteHook: (() -> Void)? = nil,
                   onSuccess: @escaping () -> Void = {},
                   onAbort: (() -> Void)? = nil,
                   done: ((Result) -> Void)? = nil) {
            let startGen = currentGeneration()
            let request = QueuedRun(
                enqueuedGeneration: startGen,
                manual: manual,
                isAllowed: isAllowed,
                prepare: prepare,
                afterReadHook: afterReadHook,
                beforeWriteHook: beforeWriteHook,
                onSuccesses: [onSuccess],
                onAborts: onAbort.map { [$0] } ?? [],
                callbacks: done.map { [$0] } ?? []
            )
            let launch: () -> Void = { [weak self] in
                guard let self else { return }
                guard self.currentGeneration() == startGen else {
                    self.deliverAbort(request)
                    return
                }
                if self.running {
                    if var existing = self.pendingRun {
                        if existing.enqueuedGeneration < request.enqueuedGeneration {
                            self.pendingRun = request
                            self.deliverAbort(existing)
                        } else {
                            existing.callbacks.append(contentsOf: request.callbacks)
                            existing.onSuccesses.append(contentsOf: request.onSuccesses)
                            existing.onAborts.append(contentsOf: request.onAborts)
                            if request.manual || !existing.manual {
                                existing.manual = existing.manual || request.manual
                                existing.isAllowed = existing.manual ? { true } : request.isAllowed
                                existing.prepare = request.prepare
                                existing.afterReadHook = request.afterReadHook
                                existing.beforeWriteHook = request.beforeWriteHook
                            }
                            self.pendingRun = existing
                        }
                    } else {
                        self.pendingRun = request
                    }
                    return
                }
                self.running = true
                if !self.execute(request) {
                    self.drainPending()
                }
            }
            if Thread.isMainThread { launch() } else { DispatchQueue.main.async(execute: launch) }
        }

        private func drainPending() {
            while let next = pendingRun {
                pendingRun = nil
                if execute(next) { return }
            }
            running = false
        }

        private func execute(_ run: QueuedRun) -> Bool {
            let gen = currentGeneration()
            guard run.enqueuedGeneration == gen else {
                deliverAbort(run)
                return false
            }
            guard run.isAllowed() else {
                deliverAbort(run, reason: "Sync is disabled.")
                return false
            }
            let ctx: Context
            switch run.prepare() {
            case .success(let value): ctx = value
            case .failure(let err):
                for cb in run.callbacks { cb(.failed(err.message)) }
                return false
            }
            let ownFile = "history-\(ctx.deviceID).lthist"
            let finishOnMain: (Result?, Bool) -> Void = { [weak self] result, aborted in
                guard let self else { return }
                // Keep running == true while delivering callbacks so re-entrant start() calls queue cleanly.
                if aborted {
                    self.deliverAbort(run)
                } else if let result {
                    if case .ok = result {
                        for onSuccess in run.onSuccesses { onSuccess() }
                    }
                    for cb in run.callbacks { cb(result) }
                }
                self.drainPending()
            }

            queue.async {
                let fm = FileManager.default
                var others: [History.Store] = [], unreadable = 0, pendingDownloads = 0
                let files: [URL]
                do {
                    try fm.createDirectory(at: ctx.folder, withIntermediateDirectories: true)
                    files = try fm.contentsOfDirectory(at: ctx.folder, includingPropertiesForKeys: nil)
                } catch {
                    DispatchQueue.main.async {
                        let aborted = self.currentGeneration() != gen || !run.isAllowed()
                        finishOnMain(aborted ? nil : .failed("Couldn't read iCloud Drive: \(error.localizedDescription)"), aborted)
                    }
                    return
                }
                for f in files {
                    if self.currentGeneration() != gen {
                        DispatchQueue.main.async { finishOnMain(nil, true) }
                        return
                    }
                    let name = f.lastPathComponent
                    if Sync.isPlaceholder(name) {
                        try? fm.startDownloadingUbiquitousItem(at: f)
                        if Sync.isOtherDevicePlaceholder(name, ownFile: ownFile) { pendingDownloads += 1 }
                        continue
                    }
                    guard name.hasPrefix("history-"), name != ownFile, f.pathExtension == "lthist" else { continue }
                    guard let sealed = try? Data(contentsOf: f) else {
                        DispatchQueue.main.async {
                            let aborted = self.currentGeneration() != gen || !run.isAllowed()
                            finishOnMain(aborted ? nil : .failed("Could not read \(name). Check that iCloud Drive has downloaded the file."), aborted)
                        }
                        return
                    }
                    guard let d = Vault.open(sealed, with: ctx.key),
                          let store = try? JSONDecoder().decode(History.Store.self, from: d) else {
                        unreadable += 1; continue
                    }
                    others.append(store)
                }
                run.afterReadHook?()
                DispatchQueue.main.async {
                    guard self.currentGeneration() == gen, run.isAllowed() else {
                        finishOnMain(nil, true)
                        return
                    }
                    guard let changed = ctx.history.merge(others) else {
                        finishOnMain(.failed("Couldn't save this Mac's history. The iCloud copy was left unchanged."), false)
                        return
                    }
                    let snapshot = ctx.history.store
                    let macs = others.count + 1
                    self.queue.async {
                        guard self.currentGeneration() == gen else {
                            DispatchQueue.main.async { finishOnMain(nil, true) }
                            return
                        }
                        guard let d = try? JSONEncoder().encode(snapshot), let sealed = Vault.seal(d, with: ctx.key) else {
                            DispatchQueue.main.async {
                                let aborted = self.currentGeneration() != gen || !run.isAllowed()
                                finishOnMain(aborted ? nil : .failed("Couldn't encrypt the history."), aborted)
                            }
                            return
                        }
                        run.beforeWriteHook?()
                        // Hold the generation lock across the final atomic file replacement so invalidate() cannot race it.
                        self.lock.lock()
                        let stale = self.generation != gen
                        var writeErr: Error?
                        if !stale {
                            do { try sealed.write(to: ctx.folder.appendingPathComponent(ownFile), options: .atomic) }
                            catch { writeErr = error }
                        }
                        self.lock.unlock()
                        if stale {
                            DispatchQueue.main.async { finishOnMain(nil, true) }
                            return
                        }
                        let result = Sync.finishResult(writeError: writeErr, unreadable: unreadable,
                                                       pendingDownloads: pendingDownloads, added: changed, macs: macs)
                        DispatchQueue.main.async {
                            let aborted = self.currentGeneration() != gen || !run.isAllowed()
                            finishOnMain(aborted ? nil : result, aborted)
                        }
                    }
                }
            }
            return true
        }
    }

    struct SyncError: Error { let message: String }

    static let backgroundRunner = BackgroundRunner()

    private static let schedule = Schedule(enabled: { Settings.syncHistory && Settings.recordWriting },
                                           sync: { runScheduledInBackground() },
                                           onDisable: { _ = backgroundRunner.invalidate() })

    /// Reconcile at launch and whenever the recording, sync or passphrase setting changes.
    static func update() { schedule.update() }

    final class Schedule {
        private let enabled: () -> Bool
        private let sync: () -> Void
        private let onDisable: () -> Void
        private var timer: Timer?
        private var observer: NSObjectProtocol?
        private(set) var pending: DispatchWorkItem?

        init(enabled: @escaping () -> Bool, sync: @escaping () -> Void, onDisable: @escaping () -> Void = {}) {
            self.enabled = enabled
            self.sync = sync
            self.onDisable = onDisable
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
            onDisable()
        }
    }

    private static func prepareBackgroundContext() -> Swift.Result<BackgroundRunner.Context, SyncError> {
        guard available else { return .failure(SyncError(message: "iCloud Drive isn't turned on for this Mac.")) }
        guard let key = Vault.syncKey else { return .failure(SyncError(message: "Set a sync passphrase first.")) }
        guard History.shared.ensureLoaded() else {
            return .failure(SyncError(message: "This Mac's history couldn't be read, so nothing was synced."))
        }
        return .success(.init(key: key, folder: iCloudDrive.appendingPathComponent("LocalType", isDirectory: true),
                              deviceID: deviceID, history: .shared))
    }

    private static func runScheduledInBackground() {
        backgroundRunner.start(
            manual: false,
            isAllowed: { Settings.syncHistory && Settings.recordWriting },
            prepare: prepareBackgroundContext,
            onSuccess: { Settings.preferences.set(Date(), forKey: "lastSync") }
        )
    }

    /// Manual "Sync Now": runs disk I/O and encryption on a background serial queue while keeping History on the main thread.
    static func runInBackground(_ done: ((Result) -> Void)? = nil) {
        backgroundRunner.start(
            manual: true,
            isAllowed: { true },
            prepare: prepareBackgroundContext,
            onSuccess: { Settings.preferences.set(Date(), forKey: "lastSync") },
            done: done
        )
    }
}
