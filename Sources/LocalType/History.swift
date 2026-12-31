import CryptoKit
import Foundation

/// Local-only record of sentences you wrote, used to bias suggestions toward your own phrasing.
/// Stored encrypted (AES-GCM, key in the Keychain) in Application Support, file mode 600.
extension Notification.Name {
    static let historyChanged = Notification.Name("LocalTypeHistoryChanged")
    static let historySynced = Notification.Name("LocalTypeHistorySynced")
}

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
    private(set) var entries: [Entry] = []
    private(set) var deleted: [String: Date] = [:]
    var store: Store { Store(entries: entries, deleted: deleted) }
    /// False while the history file exists but couldn't be read (key unavailable, unreadable or damaged). Nothing is
    /// written or merged until a later retry loads it, so the saved file can't be replaced by an empty store.
    private var isLoaded = false
    private var searchIndex: SearchIndex?

    /// Short stable fingerprint of a text (tombstones never store the text itself).
    static func fingerprint(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Fingerprints across canonical Unicode forms so composed and decomposed accents match in sync tombstones.
    private static func fingerprints(_ text: String) -> [String] {
        let raw = fingerprint(text)
        guard !text.utf8.allSatisfy({ $0 < 0x80 }) else { return [raw] }
        var result = [raw]
        for form in [text.precomposedStringWithCanonicalMapping, text.decomposedStringWithCanonicalMapping] {
            let fp = fingerprint(form)
            if !result.contains(fp) { result.append(fp) }
        }
        return result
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
            if let old = byText[e.text] {
                if old.date > e.date { continue }
                // Two devices can record the same timestamp. Break ties consistently, preferring known origins.
                if old.date == e.date {
                    let oldOrigin = (old.app ?? "", old.domain ?? "")
                    let newOrigin = (e.app ?? "", e.domain ?? "")
                    if oldOrigin > newOrigin { continue }
                    if oldOrigin == newOrigin, !old.text.utf8.lexicographicallyPrecedes(e.text.utf8) { continue }
                }
            }
            byText[e.text] = e
        }
        // Deletions are applied after picking the newest copy, so a text written again after a deletion survives.
        let merged = byText.values.filter { e in
            guard !tomb.isEmpty else { return true }
            let fps = History.fingerprints(e.text)
            guard let deletedAt = fps.compactMap({ tomb[$0] }).max() else { return true }
            for fp in fps { tomb[fp] = max(tomb[fp] ?? .distantPast, deletedAt) }
            return e.date > deletedAt
        }.sorted { ($0.date, $0.text) < ($1.date, $1.text) }.suffix(History.cap)
        let changed = Set(merged.map(\.text)).symmetricDifference(entries.map(\.text)).count
        // Keep deletion tombstones permanently so an offline Mac can never restore deleted sentences.
        let next = Store(entries: Array(merged), deleted: tomb)
        guard write(next) else { return nil }   // a merge must not schedule another sync
        deleted = next.deleted
        if entries != next.entries {
            entries = next.entries
            searchIndex = nil
            NotificationCenter.default.post(name: .historySynced, object: self)
        }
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
            let deletedAt = max(now, entry.date)
            for fp in History.fingerprints(entry.text) {
                next.deleted[fp] = max(next.deleted[fp] ?? .distantPast, deletedAt)
            }
            return true
        }
        return next.entries.count == entries.count || save(next)
    }

    // Publish changes only after the encrypted file is on disk. A failed deletion must remain visible.
    private func save(_ next: Store, appending entry: Entry? = nil) -> Bool {
        guard isLoaded, write(next) else { return false }
        // Appends can only evict the oldest sentences. Arbitrary deletions require a fresh index.
        if let entry, let searchIndex {
            for old in entries.prefix(entries.count + 1 - next.entries.count) { searchIndex.removeOldest(old.text) }
            searchIndex.append(entry.text)
        } else {
            searchIndex = nil
        }
        entries = next.entries
        deleted = next.deleted
        NotificationCenter.default.post(name: .historyChanged, object: self)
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
        guard t.count >= 15, t.count <= 300, !SensitiveText.containsCredential(t) else { return }
        guard ensureLoaded() else { return }
        guard !entries.contains(where: { $0.text == t }) else { return }
        var next = store
        let entry = Entry(text: t, date: Date(), app: app, domain: domain.map(Settings.canonicalHost))
        next.entries.append(entry)
        if next.entries.count > History.cap { next.entries.removeFirst(next.entries.count - History.cap) }
        _ = save(next, appending: entry)
    }

    /// The end of a completed sentence, including any closing quotation marks.
    static func sentenceEnd(in text: String, at mark: String.Index) -> String.Index? {
        let c = text[mark]
        guard ".!?؟。！？".contains(c) else { return nil }
        var end = text.index(after: mark)
        while end < text.endIndex, "\"'”’»)]}」』".contains(text[end]) { end = text.index(after: end) }
        // A decimal, address, URL or the first mark in "?!" does not end a sentence.
        if end < text.endIndex, !text[end].isWhitespace {
            guard "。！？".contains(c), !".!?؟。！？".contains(text[end]) else { return nil }
        }
        if c == ".", ChatCompletion.isAbbreviation(before: mark, in: text) { return nil }
        return end
    }

    /// Walk back only as far as the preceding sentence or line break.
    static func sentence(in text: String, before mark: String.Index, through end: String.Index) -> String? {
        var start = text.startIndex
        for i in text[..<mark].indices.reversed() {
            if text[i].isNewline { start = text.index(after: i); break }
            if let boundary = sentenceEnd(in: text, at: i) { start = boundary; break }
        }
        while start < mark, text[start].isWhitespace { start = text.index(after: start) }
        return start < mark ? String(text[start..<end]) : nil
    }

    static func lastCompletedSentence(_ text: String) -> String? {
        for i in text.indices.reversed() {
            if let end = sentenceEnd(in: text, at: i) { return sentence(in: text, before: i, through: end) }
        }
        return nil
    }

    private static let stopwords: Set<String> = [
        "that", "this", "with", "have", "from", "your", "they", "them", "what", "when", "where", "which",
        "will", "would", "could", "should", "there", "their", "about", "just", "into", "some", "more", "very",
        "been", "were", "also", "then", "than", "here", "make", "like", "time", "only", "over", "after",
        "para", "como", "pero", "esta", "este", "esto", "todo", "todos", "toda", "todas", "algo", "sobre",
        "tiene", "tengo", "puede", "puedo", "donde", "cuando", "porque", "desde", "hasta", "entre", "muy",
    ]

    /// Assign consecutive IDs so evicting the oldest sentence does not renumber every phrase match.
    private final class SearchIndex {
        private(set) var firstID = 0
        private var nextID = 0
        private(set) var phrases: [String: [Int]] = [:]
        private struct Word {
            let key: String
            let display: String
            let count: Int
            let length: Int
        }
        private var words: [String: Word] = [:]
        private var recurring: [String: Set<String>] = [:]
        private var ranked: [String: [Word]] = [:]
        private static let punctuation = CharacterSet(charactersIn: "'’-")

        func append(_ text: String) {
            update(text, removing: false)
            nextID += 1
        }

        func removeOldest(_ text: String) {
            update(text, removing: true)
            firstID += 1
        }

        private func update(_ text: String, removing: Bool) {
            // Older saved data may contain entries that the current filter would reject.
            guard !SensitiveText.containsCredential(text) else { return }
            var seen = Set<String>()
            for raw in text.split(whereSeparator: { !($0.isLetter || $0 == "'" || $0 == "’" || $0 == "-") }) {
                let word = raw.first?.isLetter == true && raw.last?.isLetter == true
                    ? String(raw) : raw.trimmingCharacters(in: Self.punctuation)
                guard word.count >= 2 else { continue }
                let key = word.lowercased()
                guard seen.insert(key).inserted else { continue }
                let old = words[key]
                let count = (old?.count ?? 0) + (removing ? -1 : 1)
                // The latest spelling stays current when we remove the oldest occurrence.
                let display = removing ? (old?.display ?? word) : word
                words[key] = count > 0 ? Word(key: key, display: display, count: count, length: key.count) : nil
                guard key.count > 2, max(count, old?.count ?? 0) >= 2 else { continue }
                let bucket = String(key.prefix(2))
                ranked[bucket] = nil
                if count >= 2 {
                    recurring[bucket, default: []].insert(key)
                } else {
                    recurring[bucket]?.remove(key)
                    if recurring[bucket]?.isEmpty == true { recurring[bucket] = nil }
                }
            }

            let tokens = text.lowercased().split { !$0.isLetter }.map(String.init)
            var keys = Set(tokens.filter { $0.count > 3 && !History.stopwords.contains($0) })
            for (a, b) in zip(tokens, tokens.dropFirst()) { keys.insert(a + " " + b) }
            for key in keys {
                if !removing {
                    phrases[key, default: []].append(nextID)
                } else if phrases[key]?.count == 1 {
                    phrases[key] = nil
                } else {
                    phrases[key]?.removeFirst()
                }
            }
        }

        func knowsWord(_ key: String) -> Bool { (words[key]?.count ?? 0) >= 2 }

        func completions(of partial: String, limit: Int) -> [String] {
            let lower = partial.lowercased(), typed = partial.count
            let bucket = String(lower.prefix(2))
            guard let keys = recurring[bucket] else { return [] }
            if ranked[bucket] == nil {
                ranked[bucket] = keys.compactMap { words[$0] }.sorted {
                    (-$0.count, $0.length, $0.key) < (-$1.count, $1.length, $1.key)
                }
            }
            var matches: [String] = []
            let length = lower.count
            for word in ranked[bucket] ?? [] where word.length > length && word.key.hasPrefix(lower) {
                matches.append(partial + word.display.dropFirst(typed))
                if matches.count == limit { break }
            }
            return matches
        }
    }

    private func index() -> SearchIndex {
        if let searchIndex { return searchIndex }
        let result = SearchIndex()
        for entry in entries { result.append(entry.text) }
        searchIndex = result
        return result
    }

    /// True if the writer has used this word in at least two recorded sentences.
    func knowsWord(_ word: String) -> Bool {
        guard !entries.isEmpty, word.count >= 2 else { return false }
        return index().knowsWord(word.lowercased())
    }

    /// Recurring words from the writer's own history that finish `partial`, most frequent first.
    func completions(of partial: String, limit: Int = 3) -> [String] {
        guard limit > 0, !entries.isEmpty, partial.count >= 2 else { return [] }
        return index().completions(of: partial, limit: limit)
    }

    /// Past sentences sharing phrases or meaningful words with what's being typed, boosted for the same site or app.
    func relevant(to prefix: String, app: String? = nil, domain: String? = nil, limit: Int) -> [String] {
        guard limit > 0, !entries.isEmpty else { return [] }
        let recent = prefix.lowercased().split { !$0.isLetter }.suffix(10).map(String.init)
        let contentWords = Set(recent.filter { $0.count > 3 && !Self.stopwords.contains($0) })
        let recentTail = recent.suffix(8)
        let bigrams = Set(zip(recentTail, recentTail.dropFirst()).map { $0 + " " + $1 })
        guard !contentWords.isEmpty || !bigrams.isEmpty else { return [] }
        let index = index()
        var scores = Array(repeating: 0, count: entries.count)
        for word in contentWords {
            for id in index.phrases[word] ?? [] { scores[id - index.firstID] += 3 }
        }
        for pair in bigrams {
            for id in index.phrases[pair] ?? [] { scores[id - index.firstID] += 5 }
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
