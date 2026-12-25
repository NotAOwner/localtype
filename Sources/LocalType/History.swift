import CryptoKit
import Foundation

/// Local-only record of sentences you wrote, used to bias suggestions toward your own phrasing.
/// Stored encrypted (AES-GCM, key in the Keychain) in Application Support, file mode 600.
extension Notification.Name { static let historyChanged = Notification.Name("LocalTypeHistoryChanged") }

final class History {
    static let shared = History()

    struct Entry: Codable {
        let text: String
        let date: Date
        let app: String?   // bundle ID it was written in (nil in data from older builds)
    }
    /// What's stored (and synced): the entries, plus when each deleted text was deleted, so a deletion on one Mac
    /// also removes the text on the others instead of being re-added by the next merge.
    struct Store: Codable {
        var entries: [Entry]
        var deleted: [String: Date]
    }
    private(set) var entries: [Entry] = []
    private(set) var deleted: [String: Date] = [:]
    var store: Store { Store(entries: entries, deleted: deleted) }
    /// False while the history file exists but couldn't be read (key unavailable, unreadable or damaged). Nothing is
    /// written or merged until a later retry loads it, so the saved file can't be replaced by an empty store.
    private var isLoaded = false

    /// Short stable fingerprint of a text (tombstones never store the text itself).
    static func fingerprint(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
    private let directory: URL
    private let keyProvider: () -> SymmetricKey?
    private var url: URL { directory.appendingPathComponent("history.enc") }
    private var legacyURL: URL { directory.appendingPathComponent("history.json") }   // plain JSON, older builds
    private static let cap = 2000

    init(directory: URL = AppPaths.support, key: @escaping () -> SymmetricKey? = Vault.key) {
        self.directory = directory
        self.keyProvider = key
        ensureLoaded()
    }

    /// Only a missing file means a fresh store. A permission or I/O error must block writes.
    private func readIfPresent(_ file: URL) throws -> Data? {
        do { return try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    /// Retry after a failed read before permitting a mutation or a sync.
    @discardableResult
    func ensureLoaded() -> Bool {
        if isLoaded { return true }
        do {
            if let sealed = try readIfPresent(url) {
                guard let key = keyProvider(), let data = Vault.open(sealed, with: key) else { return false }
                let decoder = JSONDecoder()
                if let store = try? decoder.decode(Store.self, from: data) {
                    entries = store.entries
                    deleted = store.deleted
                } else {
                    entries = try decoder.decode([Entry].self, from: data)   // before tombstones
                }
            } else if let data = try readIfPresent(legacyURL) {
                let legacy = try JSONDecoder().decode([Entry].self, from: data)
                guard write(Store(entries: legacy, deleted: [:])) else { return false }
                entries = legacy
                try? FileManager.default.removeItem(at: legacyURL)
            }
        } catch { return false }
        isLoaded = true
        return true
    }

    /// Merges other Macs' stores into this one (sync): union of entries, newest copy per text wins, and a newer
    /// deletion wins over older copies. Returns the change count, or nil if the local store couldn't be saved.
    @discardableResult
    func merge(_ others: [Store]) -> Int? {
        guard ensureLoaded() else { return nil }
        var tomb = deleted
        for o in others { tomb.merge(o.deleted) { max($0, $1) } }
        var byText: [String: Entry] = [:]
        for e in entries + others.flatMap(\.entries) {
            if let old = byText[e.text], old.date >= e.date { continue }   // keep the newest copy of each text
            byText[e.text] = e
        }
        // Deletions are applied after picking the newest copy, so a text written again after a deletion survives.
        let merged = byText.values.filter { e in tomb[History.fingerprint(e.text)].map { e.date > $0 } ?? true }
            .sorted { $0.date < $1.date }.suffix(History.cap)
        let changed = Set(merged.map(\.text)).symmetricDifference(entries.map(\.text)).count
        // Old tombstones aren't needed once every copy is gone; keep them 90 days.
        let cutoff = Date().addingTimeInterval(-90 * 24 * 3600)
        let next = Store(entries: Array(merged), deleted: tomb.filter { $0.value > cutoff })
        guard write(next) else { return nil }   // a merge must not schedule another sync
        deleted = next.deleted
        entries = next.entries
        return changed
    }

    var count: Int { entries.count }
    func count(app: String) -> Int { entries.filter { $0.app == app }.count }

    private func tombstone(_ list: [Entry]) { let now = Date(); for e in list { deleted[History.fingerprint(e.text)] = now } }
    func deleteAll() {
        guard ensureLoaded() else { return }
        tombstone(entries)
        entries = []
        save()
    }

    func delete(app: String) {
        guard ensureLoaded() else { return }
        tombstone(entries.filter { $0.app == app })
        entries.removeAll { $0.app == app }
        save()
    }

    func delete(_ entry: Entry) {
        guard ensureLoaded() else { return }
        tombstone([entry])
        entries.removeAll { $0.text == entry.text && $0.date == entry.date }
        save()
    }

    private func save() {
        guard isLoaded, write(store) else { return }
        NotificationCenter.default.post(name: .historyChanged, object: nil)
    }

    private func write(_ store: Store) -> Bool {
        guard let d = try? JSONEncoder().encode(store), let key = keyProvider(), let sealed = Vault.seal(d, with: key) else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try sealed.write(to: url, options: .atomic)
        } catch { return false }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return true
    }

    func add(_ text: String, app: String?) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 15, t.count <= 300 else { return }
        guard ensureLoaded() else { return }
        guard !entries.contains(where: { $0.text == t }) else { return }
        entries.append(Entry(text: t, date: Date(), app: app))
        if entries.count > History.cap { entries.removeFirst(entries.count - History.cap) }
        save()
    }

    /// Last sentence of `text` (text after the final . ! ? or newline).
    static func lastSentence(_ text: String, completed: Bool) -> String? {
        var t = text.trimmingCharacters(in: .whitespaces)
        var end = ""
        if completed {
            guard let l = t.last, ".!?".contains(l) else { return nil }
            end = String(t.removeLast())   // keep "?" and "!" as written
        }
        let start = t.lastIndex(where: { ".!?\n".contains($0) }).map { t.index(after: $0) } ?? t.startIndex
        let s = String(t[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s + end
    }

    /// The last finished sentence in `text` (ending in . ! or ?), even if more text follows it.
    static func lastCompletedSentence(_ text: String) -> String? {
        guard let end = text.lastIndex(where: { ".!?".contains($0) }) else { return nil }
        return lastSentence(String(text[...end]), completed: true)
    }

    /// Past sentences sharing words with what's being typed, most relevant first.
    func relevant(to prefix: String, limit: Int) -> [String] {
        guard limit > 0, !entries.isEmpty else { return [] }
        let words = Set(prefix.lowercased().split { !$0.isLetter }.suffix(8).map(String.init).filter { $0.count > 3 })
        var scored: [(Int, Int, String)] = []
        for (i, e) in entries.enumerated() {
            let ew = Set(e.text.lowercased().split { !$0.isLetter }.map(String.init))
            let score = words.intersection(ew).count
            if score > 0 { scored.append((score, i, e.text)) }
        }
        scored.sort { ($0.0, $0.1) > ($1.0, $1.1) }
        return scored.prefix(limit).map { $0.2 }
    }
}
