import CryptoKit
import Foundation

/// Local-only record of sentences you wrote, used to bias suggestions toward your own phrasing.
/// Stored encrypted (AES-GCM, key in the Keychain) in Application Support, file mode 600.
extension Notification.Name { static let historyChanged = Notification.Name("LocalTypeHistoryChanged") }

final class History {
    static let shared = History()

    struct Entry: Codable, Hashable {
        let text: String
        let date: Date
        let app: String?      // bundle ID it was written in (nil in data from older builds)
        let domain: String?   // website host when written in a browser (nil for native apps or older builds)

        init(text: String, date: Date, app: String?, domain: String? = nil) {
            self.text = text
            self.date = date
            self.app = app
            self.domain = domain
        }
    }
    /// What's stored (and synced): the entries, plus when each deleted text was deleted, so a deletion on one Mac
    /// also removes the text on the others instead of being re-added by the next merge.
    struct Store: Codable {
        var entries: [Entry]
        var deleted: [String: Date]
    }
    private(set) var entries: [Entry] = [] {
        didSet {
            vocabCache = nil
            phraseIndex = nil
        }
    }
    private(set) var deleted: [String: Date] = [:]
    var store: Store { Store(entries: entries, deleted: deleted) }
    /// False while the history file exists but couldn't be read (key unavailable, unreadable or damaged). Nothing is
    /// written or merged until a later retry loads it, so the saved file can't be replaced by an empty store.
    private var isLoaded = false
    private var vocabCache: [String: (count: Int, display: String)]?
    private var phraseIndex: [String: [Int]]?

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
        // Keep deletion tombstones permanently so an offline Mac can never restore deleted sentences.
        let next = Store(entries: Array(merged), deleted: tomb)
        guard write(next) else { return nil }   // a merge must not schedule another sync
        deleted = next.deleted
        entries = next.entries
        return changed
    }

    var count: Int { entries.count }
    func count(app: String) -> Int { entries.filter { $0.app == app }.count }
    func count(domain: String) -> Int {
        let host = Settings.canonicalHost(domain)
        return entries.filter { $0.domain == host }.count
    }

    @discardableResult
    func deleteAll() -> Bool { remove { _ in true } }

    @discardableResult
    func delete(app: String) -> Bool { remove { $0.app == app } }

    @discardableResult
    func delete(domain: String) -> Bool {
        let host = Settings.canonicalHost(domain)
        return remove { $0.domain == host }
    }

    @discardableResult
    func delete(_ selection: [Entry]) -> Bool {
        let selected = Set(selection)
        return remove { selected.contains($0) }
    }

    @discardableResult
    func delete(_ entry: Entry) -> Bool { delete([entry]) }

    private func remove(where matches: (Entry) -> Bool) -> Bool {
        guard ensureLoaded() else { return false }
        let now = Date()
        var next = store
        next.entries.removeAll { entry in
            guard matches(entry) else { return false }
            next.deleted[History.fingerprint(entry.text)] = max(now, entry.date)
            return true
        }
        return next.entries.count == entries.count || save(next)
    }

    // Publish changes only after the encrypted file is on disk. A failed deletion must remain visible.
    private func save(_ next: Store) -> Bool {
        guard isLoaded, write(next) else { return false }
        entries = next.entries
        deleted = next.deleted
        NotificationCenter.default.post(name: .historyChanged, object: nil)
        return true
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

    func add(_ text: String, app: String?, domain: String? = nil) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 15, t.count <= 300 else { return }
        guard ensureLoaded() else { return }
        guard !entries.contains(where: { $0.text == t }) else { return }
        var next = store
        next.entries.append(Entry(text: t, date: Date(), app: app, domain: domain.map(Settings.canonicalHost)))
        if next.entries.count > History.cap { next.entries.removeFirst(next.entries.count - History.cap) }
        _ = save(next)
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

    private static let stopwords: Set<String> = [
        "that", "this", "with", "have", "from", "your", "they", "them", "what", "when", "where", "which",
        "will", "would", "could", "should", "there", "their", "about", "just", "into", "some", "more", "very",
        "been", "were", "also", "then", "than", "here", "make", "like", "time", "only", "over", "after",
        "para", "como", "pero", "esta", "este", "esto", "todo", "todos", "toda", "todas", "algo", "sobre",
        "tiene", "tengo", "puede", "puedo", "donde", "cuando", "porque", "desde", "hasta", "entre", "muy",
    ]

    private func vocabulary() -> [String: (count: Int, display: String)] {
        if let vocabCache { return vocabCache }
        var counts: [String: (count: Int, display: String)] = [:]
        for e in entries {
            var seenInEntry = Set<String>()
            for raw in e.text.split(whereSeparator: { !($0.isLetter || $0 == "'" || $0 == "’" || $0 == "-") }) {
                let word = raw.trimmingCharacters(in: CharacterSet(charactersIn: "'’-"))
                guard word.count >= 2, word.contains(where: \.isLetter) else { continue }
                let key = word.lowercased()
                guard seenInEntry.insert(key).inserted else { continue }
                let prev = counts[key]?.count ?? 0
                counts[key] = (prev + 1, word)
            }
        }
        vocabCache = counts
        return counts
    }

    /// True if the writer has used this word in at least two recorded sentences.
    func knowsWord(_ word: String) -> Bool {
        guard !entries.isEmpty, word.count >= 2 else { return false }
        return (vocabulary()[word.lowercased()]?.count ?? 0) >= 2
    }

    /// Recurring words from the writer's own history that finish `partial`, most frequent first.
    func completions(of partial: String, limit: Int = 3) -> [String] {
        guard limit > 0, !entries.isEmpty, partial.count >= 2 else { return [] }
        let lower = partial.lowercased()
        let matches = vocabulary().compactMap { key, info -> (Int, Int, String)? in
            guard info.count >= 2, key.count > lower.count, key.hasPrefix(lower) else { return nil }
            let completed = partial + info.display.dropFirst(partial.count)
            return (info.count, key.count, completed)
        }
        return matches.sorted { (-$0.0, $0.1, $0.2) < (-$1.0, $1.1, $1.2) }.prefix(limit).map(\.2)
    }

    /// Index a word or adjacent pair once per entry. Reuse it across keystrokes until the history changes.
    private func phrases() -> [String: [Int]] {
        if let phraseIndex { return phraseIndex }
        var index: [String: [Int]] = [:]
        for (i, entry) in entries.enumerated() {
            let words = entry.text.lowercased().split { !$0.isLetter }.map(String.init)
            var keys = Set(words.filter { $0.count > 3 && !Self.stopwords.contains($0) })
            for (a, b) in zip(words, words.dropFirst()) { keys.insert(a + " " + b) }
            for key in keys { index[key, default: []].append(i) }
        }
        phraseIndex = index
        return index
    }

    /// Past sentences sharing phrases or meaningful words with what's being typed, boosted for the same site or app.
    func relevant(to prefix: String, app: String? = nil, domain: String? = nil, limit: Int) -> [String] {
        guard limit > 0, !entries.isEmpty else { return [] }
        let recent = prefix.lowercased().split { !$0.isLetter }.suffix(10).map(String.init)
        let contentWords = Set(recent.filter { $0.count > 3 && !Self.stopwords.contains($0) })
        let recentTail = recent.suffix(8)
        let bigrams = Set(zip(recentTail, recentTail.dropFirst()).map { $0 + " " + $1 })
        guard !contentWords.isEmpty || !bigrams.isEmpty else { return [] }
        let index = phrases()
        var scores = Array(repeating: 0, count: entries.count)
        for word in contentWords {
            for i in index[word] ?? [] { scores[i] += 3 }
        }
        for pair in bigrams {
            for i in index[pair] ?? [] { scores[i] += 5 }
        }
        let matches = scores.indices.filter { scores[$0] > 0 }
        let canonicalDomain = domain.map(Settings.canonicalHost)
        if let canonicalDomain {
            for i in matches where entries[i].domain == canonicalDomain { scores[i] += 3 }
        } else if let app {
            for i in matches where entries[i].app == app && entries[i].domain == nil { scores[i] += 2 }
        }
        return matches.sorted { (scores[$0], $0) > (scores[$1], $1) }.prefix(limit).map { entries[$0].text }
    }
}
