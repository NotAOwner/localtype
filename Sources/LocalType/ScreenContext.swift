import AppKit
import NaturalLanguage
import ScreenCaptureKit
import Vision

/// Text recognized (on-device, Vision OCR) in the window you're typing in, used as extra context.
/// Captures run off the main thread and are cached per window. A suggestion uses the cached text while it's still
/// good; after anything that may have changed what the window shows (a click, another app, Return, a shortcut), or in
/// another window or tab, it waits briefly for a new capture instead of using text from the old one.
final class ScreenContext {
    static let shared = ScreenContext()

    /// A piece of recognized text and its box, in global top-left coordinates.
    struct Line { let text: String; let rect: CGRect }

    struct Capture {
        let pid: pid_t, frame: CGRect, title: String?, date: Date, lines: [Line]
        let changes: Int   // `ScreenContext.changes` when the capture started

        func matches(pid: pid_t, caret: CGPoint, title: String?, changes: Int, now: Date) -> Bool {
            self.pid == pid && frame.contains(caret) && self.title == title && self.changes == changes
                && (0..<ScreenContext.maxAge).contains(now.timeIntervalSince(date))
        }
    }

    // Main-thread confined.
    typealias Snapshot = (frame: CGRect, lines: [Line])
    private let readWindow: (pid_t, CGPoint?, String?) async -> Snapshot?
    private let hasPermission: () -> Bool
    private let now: () -> Date

    init(readWindow: @escaping (pid_t, CGPoint?, String?) async -> Snapshot? = ScreenContext.capture,
         hasPermission: @escaping () -> Bool = { !SecureInput.isEnabled && ScreenContext.permitted },
         now: @escaping () -> Date = Date.init) {
        self.readWindow = readWindow
        self.hasPermission = hasPermission
        self.now = now
    }

    private var cache: Capture?
    private var inFlight = false
    private var changes = 0
    private var waiting: [(id: UUID, finish: () -> Void)] = []
    /// The last finished capture, usable or not: one that didn't cover the caret (a sheet, a floating panel) isn't
    /// waited for again until something changes.
    private var attempt: (pid: pid_t, title: String?, changes: Int, date: Date, caret: CGPoint?)?
    /// Tracks failed proactive refreshes so repeated keystrokes back off instead of spamming captures.
    private var lastRefreshFailure: (pid: pid_t, title: String?, changes: Int, date: Date)?
    /// Internal test hook called on main after each capture finishes updating cache state.
    var onCaptureFinished: (() -> Void)?
    /// A new message may arrive without a click or a change of window.
    private static let maxAge: TimeInterval = 4
    /// Refresh proactively in the background once a still-fresh capture reaches this age so active typing never stalls.
    private static let refreshAge: TimeInterval = 2.8
    private static let refreshBackoff: TimeInterval = 1.5
    private static let maxPixelWidth: CGFloat = 2400

    /// Limit expensive permission checks while still noticing a change during the session.
    private static let permissionLock = NSLock()
    private static var granted = false
    private static var checkedAt = Date.distantPast
    /// LT_SCREEN_BOXES=1 prints the picked lines with their boxes (development).
    private static let debugBoxes = ProcessInfo.processInfo.environment["LT_SCREEN_BOXES"] != nil

    static var permitted: Bool {
        permissionLock.lock(); defer { permissionLock.unlock() }
        if (0..<3).contains(Date().timeIntervalSince(checkedAt)) { return granted }
        checkedAt = Date()
        granted = CGPreflightScreenCaptureAccess()
        return granted
    }
    @discardableResult static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    /// Something may have changed what's on screen (a click, another app in front, a sent message, a shortcut that
    /// switches tab or chat): the cached text isn't used again until a new capture.
    func screenMayHaveChanged() {
        dispatchPrecondition(condition: .onQueue(.main))
        changes += 1
        cache = nil
        lastRefreshFailure = nil
        Self.clearMessageCache()
        CoreAIEngine.shared.clearContextCache()
    }

    /// Center of the window in the cache (for the self-test, which has no caret).
    var lastFrameCenter: CGPoint? { cache.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) } }

    /// Distinguish a blocked test capture from an unreadable or empty window without printing its contents.
    var lastCaptureContainsCredential: Bool {
        cache?.lines.contains { SensitiveText.containsCredential($0.text) } == true
    }

    /// The cache is from this window (and tab: same `title`) and nothing has changed since it was taken.
    private func usable(pid: pid_t, caret: CGPoint, title: String?) -> Capture? {
        guard let c = cache, c.matches(pid: pid, caret: caret, title: title, changes: changes, now: now()) else { return nil }
        return c
    }

    /// Calls `done` once the text for this window can be read with `text(…)`: at once while the cached capture is
    /// fresh, otherwise after a new capture or `timeout`, whichever is first.
    /// Only the command-line screen check omits the caret to capture the app's front window.
    func prepare(pid: pid_t, caret: CGPoint?, title: String?, timeout: TimeInterval, _ done: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard hasPermission() else { screenMayHaveChanged(); return done() }
        if let caret, let current = usable(pid: pid, caret: caret, title: title) {
            let currentTime = now()
            if currentTime.timeIntervalSince(current.date) >= Self.refreshAge {
                let backedOff = lastRefreshFailure.map { f in
                    f.pid == pid && f.title == title && f.changes == changes
                        && (0..<Self.refreshBackoff).contains(currentTime.timeIntervalSince(f.date))
                } ?? false
                if !backedOff {
                    capture(pid: pid, caret: caret, title: title)
                }
            }
            return done()
        }
        if !inFlight, let a = attempt, a.pid == pid, a.title == title, a.changes == changes,
           a.caret == caret, (0..<Self.maxAge).contains(now().timeIntervalSince(a.date)) { return done() }
        let stamp = changes
        capture(pid: pid, caret: caret, title: title)
        let id = UUID()
        var completion: (() -> Void)? = done
        let once = { [weak self] in
            guard let callback = completion else { return }
            // Release the captured draft even if recognition stalls or the timeout is still queued.
            completion = nil
            self?.waiting.removeAll { $0.id == id }
            callback()
        }
        // The first OCR load can outlive the screenshot. Another window may also have been in flight.
        // Request one fresh image in either case, within the original timeout. Never relabel an old image as new.
        waiting.append((id, { [weak self] in
            guard completion != nil, let self, self.changes == stamp, let a = self.attempt,
                  a.changes != stamp || a.pid != pid || a.title != title
                    || (a.caret != caret && caret.map { self.cache?.frame.contains($0) != true } == true)
                    || !(0..<Self.maxAge).contains(self.now().timeIntervalSince(a.date)),
                  self.hasPermission() else { return once() }
            self.capture(pid: pid, caret: caret, title: title)
            self.waiting.append((id, once))
        }))
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: once)
    }

    private func capture(pid: pid_t, caret: CGPoint?, title: String?) {
        guard !inFlight else { return }
        inFlight = true
        let stamp = changes, start = now()
        Task.detached(priority: .userInitiated) {
            let result = await self.readWindow(pid, caret, title)
            await MainActor.run {
                self.inFlight = false
                self.attempt = (pid, title, stamp, start, caret)
                if !self.hasPermission() {
                    // This attempt cannot satisfy another request after permission returns.
                    self.screenMayHaveChanged()
                } else if let result {
                    self.lastRefreshFailure = nil
                    if stamp == self.changes {
                        self.cache = Capture(pid: pid, frame: result.frame, title: title, date: start, lines: result.lines, changes: stamp)
                    }
                } else if stamp == self.changes {
                    self.lastRefreshFailure = (pid, title, stamp, self.now())
                }
                let w = self.waiting
                self.waiting = []
                w.forEach { $0.finish() }
                self.onCaptureFinished?()
            }
        }
    }

    /// Text of the window under the caret, if the cached capture is good for it (see `prepare`).
    func text(pid: pid_t, caret: CGPoint, title: String?, field: CGRect?, excluding prefix: String, limit: Int = 1200) -> String? {
        dispatchPrecondition(condition: .onQueue(.main))
        guard hasPermission() else { screenMayHaveChanged(); return nil }
        guard let c = usable(pid: pid, caret: caret, title: title) else { return nil }
        return ScreenContext.select(c.lines, window: c.frame, caret: caret, field: field, typed: prefix, limit: limit)
    }

    /// The recognized lines worth sending, as text: one line per row or paragraph, top to bottom, at most `limit`
    /// characters, nearest the caret first.
    /// - Only the column of the field being typed in, when the field is narrower than the window: a chat app's list
    ///   of other conversations (or a mail app's message list) beside the conversation is a different subject.
    /// - Not the field's own text up to the caret, which is already in the prompt (OCR may misread it, so this goes by
    ///   position, not by comparing text). What follows the caret, such as the message quoted in a reply, stays.
    /// - Lines below the field count as twice as far: under a reply box come other replies, above it what it answers.
    static func select(_ lines: [Line], window: CGRect, caret: CGPoint, field: CGRect?, typed prefix: String, limit: Int) -> String? {
        guard limit > 0 else { return nil }
        let typed = normalize(prefix)
        var candidates = lines.filter { line in
            guard !line.rect.isEmpty, window.intersects(line.rect) else { return false }
            if let f = field, f.contains(CGPoint(x: line.rect.midX, y: line.rect.midY)),
               line.rect.midY < caret.y + line.rect.height / 2 { return false }
            return true
        }
        if let f = field, !f.isEmpty {
            // Keep only the field's column even when it holds little or no text: a reply box beside a chat list
            // shouldn't pick up other conversations, and without enough text the context is simply left out.
            let lo = f.minX - 24, hi = f.maxX + 24
            candidates = candidates.filter { line in
                // Vision can merge text from two columns into one box. Drop those ambiguous rows.
                (lo <= window.minX || line.rect.minX >= lo) && (hi >= window.maxX || line.rect.maxX <= hi)
            }
        }
        // Check the whole column (including boxes split horizontally on one visual row) before pruning or truncation.
        var scanRows: [[Line]] = []
        for l in candidates.sorted(by: { $0.rect.midY < $1.rect.midY }) {
            if let first = scanRows.last?.first, abs(l.rect.midY - first.rect.midY) < min(l.rect.height, first.rect.height) / 2 {
                scanRows[scanRows.count - 1].append(l)
            } else {
                scanRows.append([l])
            }
        }
        for row in scanRows {
            if row.contains(where: { SensitiveText.containsCredential($0.text) }) { return nil }
            if row.count > 1 {
                let rowText = row.sorted { $0.rect.minX < $1.rect.minX }.map(\.text).joined(separator: " ")
                if SensitiveText.containsCredential(rowText) { return nil }
            }
        }
        candidates.removeAll {
            let n = normalize($0.text)
            return n.count < 3 || typed.contains(n)
        }
        let bottom = max(field?.maxY ?? caret.y, caret.y)
        func distance(_ l: Line) -> CGFloat {
            l.rect.midY > bottom ? (l.rect.midY - caret.y) * 2 : abs(l.rect.midY - caret.y)
        }
        var picked: [Line] = []
        var total = 0
        for line in candidates.sorted(by: { distance($0) < distance($1) }) {
            let size = line.text.count + (picked.isEmpty ? 0 : 1)
            if total + size > limit { continue }
            picked.append(line); total += size
        }
        guard !picked.isEmpty else { return nil }
        if debugBoxes {
            for l in picked.sorted(by: { $0.rect.minY < $1.rect.minY }) {
                print(String(format: "  box x %.0f–%.0f y %.1f–%.1f h %.1f  ", l.rect.minX, l.rect.maxX, l.rect.minY, l.rect.maxY, l.rect.height) + l.text.prefix(40))
            }
        }

        // Rows: pieces whose centers are within half a line of each other, left to right.
        var rows: [[Line]] = []
        for l in picked.sorted(by: { $0.rect.midY < $1.rect.midY }) {
            if let first = rows.last?.first, abs(l.rect.midY - first.rect.midY) < min(l.rect.height, first.rect.height) / 2 {
                rows[rows.count - 1].append(l)
            } else {
                rows.append([l])
            }
        }
        // A wrapped line joins the one above it: both single pieces, the same left edge and height, almost touching
        // (measured: ~0 pt between wrapped lines, 11 pt or more between messages), and the line above at least about
        // as wide (it was full; a name or time above a message is narrower).
        var out: [(text: String, rect: CGRect, last: CGRect?)] = []   // last: the block's bottom line, if a single piece
        for row in rows {
            let r = row.sorted { $0.rect.minX < $1.rect.minX }
            let rect = r.dropFirst().reduce(r[0].rect) { $0.union($1.rect) }
            let text = r.map(\.text).joined(separator: " · ")
            if r.count == 1, let prev = out.last, let above = prev.last, abs(rect.minX - above.minX) < 8,
               abs(rect.height - above.height) < rect.height * 0.3, rect.minY - above.maxY < rect.height * 0.35,
               above.width >= rect.width * 0.9 {
                out[out.count - 1] = (prev.text + " " + text, prev.rect.union(rect), rect)
            } else {
                out.append((text, rect, r.count == 1 ? rect : nil))
            }
        }
        let joined = out.map(\.text).joined(separator: "\n")
        guard !SensitiveText.containsCredential(joined) else { return nil }
        return String(joined.suffix(limit))
    }

    private static let interfaceTextRegex = try? NSRegularExpression(pattern: #"^("# + [
        #"message [#@]|reply in thread|add a comment|write a (message|reply)|type a message|send a message$"#,
        #"sent from my |enviado desde mi |thanks in advance|show previous conversations|search in |sign in to "#,
        #"start a conversation|open pull request$|all changes saved$|\d+\s+comments?\b|conversation \d+ commits "#,
        #"(read|seen|delivered|visto|leído|today|yesterday|hoy|ayer) (at |a las )?\d"#,
    ].joined(separator: "|") + ")")
    private static let senderHeadingRegex = try? NSRegularExpression(
        pattern: #"^\p{Lu}\p{L}+(\s+\p{Lu}\p{L}+)?\s+(·\s+)?\d{1,2}:\d\d$"#
    )
    private static let agreeingRegex = try? NSRegularExpression(
        pattern: #"(?i)^\s*(?:yes|yep|yeah|sure|ok(?:ay)?|of course|absolutely)[,!. ]*$"#
    )
    private static let requestRegex = try? NSRegularExpression(
        pattern: #"(?i)\b(?:can|could|will|would) you (?:please )?(?:review|check|send|share|file|open|post|update|forward|bring|upload|confirm|take a look)\b"#
    )

    private static func matches(_ regex: NSRegularExpression?, _ text: String) -> Bool {
        guard let regex else { return false }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    private static let messageCacheLock = NSLock()
    private static var messageCache: (screen: String, lines: [String])?
    private static var messageCacheGeneration: UInt64 = 0

    static func clearMessageCache() {
        messageCacheLock.lock()
        messageCacheGeneration &+= 1
        messageCache = nil
        messageCacheLock.unlock()
    }

    static var currentMessageCacheGeneration: UInt64 {
        messageCacheLock.lock()
        defer { messageCacheLock.unlock() }
        return messageCacheGeneration
    }

    static var hasCachedMessageLines: Bool {
        messageCacheLock.lock()
        defer { messageCacheLock.unlock() }
        return messageCache != nil
    }

    /// Keep the latest occurrence of a message when a chat preview duplicates the conversation.
    /// When `expectedGeneration` is supplied, rejects invalidated screen text before parsing or caching.
    private static func messageLines(_ screen: String, expectedGeneration: UInt64? = nil) -> [String] {
        messageCacheLock.lock()
        if let expectedGeneration, messageCacheGeneration != expectedGeneration {
            messageCacheLock.unlock()
            return []
        }
        if let cached = messageCache, cached.screen == screen {
            let lines = cached.lines
            messageCacheLock.unlock()
            return lines
        }
        let gen = expectedGeneration ?? messageCacheGeneration
        messageCacheLock.unlock()
        // A label and its value can occupy separate OCR lines. Omit the whole block in that case.
        guard !SensitiveText.containsCredential(screen) else { return [] }
        var seen = Set<String>(), lines: [String] = []
        for raw in screen.split(whereSeparator: \.isNewline).reversed() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            guard line.contains(where: \.isLetter), seen.insert(lower).inserted else { continue }
            if !line.contains("?") && !line.contains("؟") {
                // A short sentence can be the latest message. Two bare words are usually a name or label.
                let count = line.split(whereSeparator: \.isWhitespace).count
                guard count >= 3 || (count == 2 && (line.hasSuffix(".") || line.hasSuffix("!"))) else { continue }
                guard !matches(interfaceTextRegex, lower) else { continue }
                // A sender heading such as "Marta Ruiz 10:42" can follow the last actual message.
                if matches(senderHeadingRegex, line) { continue }
            }
            lines.append(line)
            if lines.count == 6 { break }
        }
        let result = Array(lines.reversed())
        messageCacheLock.lock()
        defer { messageCacheLock.unlock() }
        guard messageCacheGeneration == gen else { return [] }
        messageCache = (screen, result)
        return result
    }

    static func latestMessage(in screen: String) -> String? {
        guard let line = messageLines(screen).last else { return nil }
        return latestSentence(in: line)
    }

    private static func latestSentence(in line: String) -> String {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = line
        let sentences = tokenizer.tokens(for: line.startIndex..<line.endIndex)
        guard let last = sentences.last(where: { line[$0].contains(where: \.isLetter) }) else { return line }
        return line[last.lowerBound...].trimmingCharacters(in: .whitespaces)
    }

    /// Filter once so the most recent sentence and the rest of the background always refer to the same lines.
    static func background(_ screen: String, for prefix: String, expectedGeneration: UInt64? = nil) -> (text: String, latest: String)? {
        let messages = messageLines(screen, expectedGeneration: expectedGeneration)
        guard !messages.isEmpty else { return nil }
        let lines = relevantLines(messages, for: prefix)
        guard let last = lines.last else { return nil }
        let latest = latestSentence(in: last)
        if let expectedGeneration, expectedGeneration != currentMessageCacheGeneration { return nil }
        return (lines.joined(separator: "\n"), latest)
    }

    /// A short acknowledgment, deictic reference, or trailing article can leave the subject implicit.
    static func replyCue(for prefix: String, latest: String, screen: String? = nil) -> String {
        let words = prefix.split(whereSeparator: \.isWhitespace)
        let endsClause = ChatCompletion.endsSentence(prefix) || prefix.trimmingCharacters(in: .whitespaces).hasSuffix(",")
        let acknowledgment = (latest.contains("?") || latest.contains("؟")) && endsClause
            && !ChatCompletion.endsInQuestion(prefix) && words.count <= 2
        let trailingLink = words.count >= 2
            && ["is", "was", "es"].contains(words.last!.lowercased())
            && ["issue", "problem", "blocker", "problema", "question", "reason"].contains(words[words.count - 2].lowercased())
        let needsNoun = words.last.map { ["a", "an", "the"].contains($0.lowercased()) } == true || trailingLink
        let deictics: Set<String> = ["this", "that", "these", "those", "it", "esto", "eso", "esa", "ese"]
        let refersBack = latest.contains("?") && !ChatCompletion.endsInQuestion(prefix)
            && words.count <= 4 && words.contains { deictics.contains($0.lowercased()) }
        guard acknowledgment || needsNoun || refersBack else { return "" }
        // For trailing articles ("I had a look at the"), an intermediate reply ("I'll look at them after lunch")
        // may only carry a pronoun; check the full relevant screen text so the original subject stays visible.
        let source = (needsNoun || refersBack) ? (screen ?? latest) : latest
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = source
        var seen = Set<String>(), topics: [String] = []
        for (tag, range) in tagger.tags(in: source.startIndex..<source.endIndex, unit: .word, scheme: .lexicalClass) {
            let word = String(source[range])
            guard (tag == .noun || tag == .organizationName || tag == .placeName), word.count >= 3,
                  seen.insert(word.lowercased()).inserted else { continue }
            topics.append(word)
        }
        guard !topics.isEmpty else { return "" }
        if acknowledgment {
            let topic = topics.suffix(3).joined(separator: " or ")
            if matches(agreeingRegex, prefix), matches(requestRegex, latest) {
                return "The writer accepts the request. Start with \"I'll\", then the action and its object. Mention \(topic). Use at most five words.\n"
            }
            return "Write only three or four words. Mention \(topic) immediately. Use an action verb. Do not start with 'I am' or repeat the question.\n"
        }
        let picked = topics.count <= 6 ? topics : Array(topics.prefix(3) + topics.suffix(3))
        let topic = picked.joined(separator: ", ")
        if needsNoun {
            return "Start with a short noun phrase reusing an exact term from [On screen] (such as \(topic)) when it fits. Mention it in the first three words.\n"
        }
        return "Directly address the question on screen reusing its exact terms (such as \(topic)).\n"
    }

    /// Short replies often refer to the conversation. When the draft names its own subject, prefer that topic.
    private static func relevantLines(_ lines: [String], for prefix: String) -> [String] {
        let tail = prefix.suffix(240).split { $0.isNewline || ".!?".contains($0) }
            .last(where: { $0.contains(where: \.isLetter) }) ?? ""
        // A greeting or acknowledgment ("Hi Laura,", "Of course,") is not a new topic.
        var draft = tail.trimmingCharacters(in: .whitespaces)
        if let comma = draft.firstIndex(of: ","), draft[..<comma].split(whereSeparator: \.isWhitespace).count <= 2 {
            draft = draft[draft.index(after: comma)...].trimmingCharacters(in: .whitespaces)
        }
        let words = draft.lowercased().split { !$0.isLetter }
        let references: Set<Substring> = ["this", "that", "these", "those", "it", "them", "esto", "eso", "esa", "ese"]
        // A complete outgoing question is especially prone to being answered by the model.
        // Use the conversation only when it shares a subject with that question.
        let question = ChatCompletion.endsInQuestion(prefix)
        if !question {
            guard words.count >= 3, references.isDisjoint(with: words),
                  let last = words.last, !["the", "a", "an", "el", "la", "un", "una"].contains(last) else { return lines }
        }

        let genericNouns: Set<String> = [
            "issue", "issues", "problem", "problems", "blocker", "question", "point", "thing", "things",
            "detail", "details", "update", "status", "reason", "part",
            "problema", "problemas", "tema", "asunto", "punto", "duda", "detalle", "detalles", "estado", "motivo",
        ]
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = draft
        let nouns = Set(tagger.tags(in: draft.startIndex..<draft.endIndex, unit: .word, scheme: .lexicalClass)
            .compactMap { tag, range -> String? in
                guard tag == .noun, draft[range].count >= 3 else { return nil }
                let w = draft[range].lowercased()
                return genericNouns.contains(w) ? nil : w
            })
        guard !nouns.isEmpty else { return question ? [] : lines }
        // A match in one message does not make the other messages relevant.
        // Compare whole words so that "training" cannot match "train".
        return lines.filter { line in
            line.lowercased().split { !$0.isLetter }.contains { nouns.contains(String($0)) }
        }
    }

    /// Accurate recognition in the user's preferred languages. Explicit languages matter: automatic language
    /// detection costs ~14 s per image, versus ~130 ms (after a one-time model load) with a fixed list.
    private static func makeRequest() -> VNRecognizeTextRequest {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        req.recognitionLanguages = languages(supported: (try? req.supportedRecognitionLanguages()) ?? [])
        return req
    }

    static func languages(supported: [String]) -> [String] {
        var out: [String] = []
        for pref in Locale.preferredLanguages {
            let base = pref.split(separator: "-").first.map(String.init) ?? pref
            if let m = supported.first(where: { $0 == pref }) ?? supported.first(where: { $0.hasPrefix(base + "-") || $0 == base }),
               !out.contains(m) { out.append(m) }
        }
        return out.isEmpty ? ["en-US"] : out
    }

    /// Loads the text-recognition model in the background (the first recognition in a process takes ~25 s),
    /// so the first real capture is fast.
    func prewarm() {
        guard Settings.useScreen else { return }
        Task.detached(priority: .background) {
            let size = 64
            guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
                  let img = ctx.makeImage() else { return }
            try? VNImageRequestHandler(cgImage: img).perform([ScreenContext.makeRequest()])
        }
    }

    private static func normalize(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    // MARK: Capture + OCR (background)

    /// A process can own several overlapping windows. Never take a different window's text on a guess.
    static func windowIndex(in windows: [(frame: CGRect, title: String?)], caret: CGPoint?, title: String?) -> Int? {
        guard let caret else { return windows.indices.first }
        let underCaret = windows.indices.filter { windows[$0].frame.contains(caret) }
        if let title, !title.isEmpty {
            let matches = underCaret.filter { windows[$0].title == title }
            if matches.count == 1 { return matches.first }
            if underCaret.contains(where: { windows[$0].title?.isEmpty == false }) { return nil }
        }
        return underCaret.count == 1 ? underCaret.first : nil
    }

    static func window(in content: SCShareableContent, pid: pid_t, caret: CGPoint?, title: String?) -> SCWindow? {
        let mine = content.windows.filter {
            $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width > 60 && $0.frame.height > 40
        }
        let windows = mine.map { (frame: $0.frame, title: $0.title) }
        return windowIndex(in: windows, caret: caret, title: title).map { mine[$0] }
    }

    private static func capture(pid: pid_t, caret: CGPoint?, title: String?) async -> Snapshot? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let window = window(in: content, pid: pid, caret: caret, title: title) else { return nil }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let cfg = SCStreamConfiguration()
        let scale = min(CGFloat(filter.pointPixelScale), maxPixelWidth / max(window.frame.width, 1))
        cfg.width = max(1, Int(window.frame.width * scale))
        cfg.height = max(1, Int(window.frame.height * scale))
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        guard !SecureInput.isEnabled,
              let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg),
              !SecureInput.isEnabled else { return nil }

        let req = makeRequest()
        do { try VNImageRequestHandler(cgImage: image).perform([req]) } catch { return nil }

        let f = window.frame
        let lines: [Line] = (req.results ?? []).compactMap { obs in
            guard let top = obs.topCandidates(1).first, top.confidence >= 0.3 else { return nil }
            let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            // Vision boxes are normalized with a bottom-left origin.
            let b = obs.boundingBox
            return Line(text: text, rect: CGRect(x: f.minX + b.minX * f.width, y: f.minY + (1 - b.maxY) * f.height,
                                                 width: b.width * f.width, height: b.height * f.height))
        }
        return (f, lines)
    }
}
