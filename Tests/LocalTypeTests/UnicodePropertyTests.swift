import AppKit
import XCTest
@testable import LocalType

/// Deterministic SplitMix64 generator so every randomized property test is 100% reproducible by seed.
struct SeededRNG: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { self.state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func int(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(next() % span)
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[int(in: 0...(items.count - 1))]
    }
}

final class UnicodePropertyTests: IsolatedSettingsTestCase {
    private static let seed: UInt64 = 0xC07E_2026_0600

    private static let unicodePieces: [String] = [
        "hello", "world", " ", "  ", "\t", "’", "'", "“", "”", "\"", ",", ".", "?", "!", "؟", ":", ";", "-",
        "mañana", "café", "e\u{0301}", "n\u{0303}", "über", "straße", "œuvre", "ação",
        "😊", "🔥", "👍🏽", "👋🏿", "👨‍👩‍👧‍👦", "👩🏽‍💻", "🇪🇸", "🇯🇵", "❤️",
        "مرحبا", "وين؟", "שלום", "קובץ?", "你好", "日本語", "한국어",
        "\u{200B}", "\u{200C}", "\u{200D}", "\u{200F}", "\u{202E}", "\u{2060}", "\u{FEFF}",
        "\n", "\r\n", "\r", "\u{2028}", "\u{2029}",
        "123", "$50", "getUserByID", "fix(sync):", "https://example.test/a",
    ]

    private func randomString(_ rng: inout SeededRNG, pieces range: ClosedRange<Int>) -> String {
        let count = rng.int(in: range)
        var out = ""
        for _ in 0..<count { out += rng.pick(Self.unicodePieces) }
        return out
    }

    private func makeField(_ text: String, suffix: String = "", bundleID: String? = "test.prop", domain: String? = nil) -> FieldContext {
        FieldContext(
            element: AXUIElementCreateApplication(getpid()),
            prefix: FieldContext.visiblePrefix(text),
            rawPrefix: text,
            caretRect: NSRect(x: 100, y: 100, width: 0, height: 16),
            lineHeight: 16,
            bundleID: bundleID,
            appName: "PropApp",
            pid: getpid(),
            domain: domain,
            caretIndex: text.utf16.count,
            style: nil,
            hasTextAfter: !suffix.isEmpty,
            textAfterMaxX: nil,
            isPractice: true,
            trailingLength: suffix.utf16.count,
            suffix: suffix
        )
    }

    func testFieldContextUTF16ArithmeticAndLastCharacterLengthProperties() {
        var rng = SeededRNG(seed: Self.seed)
        let boundarySizes = [0, 1, 7, 8, 9, 15, 16, 17, 199, 200, 201, 255, 256, 257, 1499, 1500, 1501]

        for iteration in 0..<600 {
            let base: String
            if iteration < boundarySizes.count {
                let target = boundarySizes[iteration]
                var s = ""
                while s.utf16.count < target { s += rng.pick(["a", "😊", "👋🏽", "e\u{0301}", "م"]) }
                base = s
            } else {
                base = randomString(&rng, pieces: 0...18)
            }
            let suffix = randomString(&rng, pieces: 0...6)
            let field = makeField(base, suffix: suffix)

            // AX.lastCharacterUTF16Length stays bounded and never splits a non-empty character.
            let lastLen = AX.lastCharacterUTF16Length(in: base, caret: base.utf16.count)
            if base.isEmpty {
                XCTAssertEqual(lastLen, 0, "seed=\(Self.seed) iter=\(iteration)")
            } else {
                XCTAssertGreaterThanOrEqual(lastLen, 1, "seed=\(Self.seed) iter=\(iteration)")
                XCTAssertLessThanOrEqual(lastLen, base.utf16.count, "seed=\(Self.seed) iter=\(iteration)")
                XCTAssertEqual(lastLen, min(base.utf16.count, max(1, base.last!.utf16.count)), "seed=\(Self.seed) iter=\(iteration)")
            }

            // inserting advances caret by exact UTF-16 length and keeps trailing text intact.
            let insert = randomString(&rng, pieces: 0...8)
            let inserted = field.inserting(insert)
            XCTAssertEqual(inserted.caretIndex, field.caretIndex + insert.utf16.count,
                           "seed=\(Self.seed) iter=\(iteration) insert=\(insert.debugDescription)")
            XCTAssertEqual(inserted.trailingLength, field.trailingLength)
            XCTAssertEqual(inserted.suffix, field.suffix)
            XCTAssertLessThanOrEqual(inserted.rawPrefix.utf16.count, FieldContext.windowSize)

            // replacingSuffix updates caret by exact removed/inserted UTF-16 difference.
            let delCount = rng.int(in: 0...max(0, base.count + 2))
            let clamped = min(delCount, base.count)
            let removedUTF16 = clamped == 0 ? 0 : String(base.suffix(clamped)).utf16.count
            let replaced = field.replacingSuffix(delCount, with: insert)
            XCTAssertEqual(replaced.caretIndex, max(0, field.caretIndex - removedUTF16) + insert.utf16.count,
                           "seed=\(Self.seed) iter=\(iteration) del=\(delCount)")
        }

        // Invalid UTF-16 code units decoded safely via Swift's UTF16 replacement codec never crash.
        let loneSurrogates: [UInt16] = [0xD83D, 0x0041, 0xDE0A, 0xDC00, 0xD800]
        let decoded = String(decoding: loneSurrogates, as: UTF16.self)
        let f = makeField(decoded)
        XCTAssertEqual(f.inserting(" ok").caretIndex, decoded.utf16.count + 3)
        XCTAssertFalse(Controller.typingChunks(decoded).isEmpty)
    }

    func testTypingChunksSplitWordAdvanceSuggestionAndCleanProperties() {
        var rng = SeededRNG(seed: Self.seed ^ 0x1111)
        let savedPunct = Settings.punctuationMode
        let savedTrail = Settings.includeTrailingSpace
        defer { Settings.punctuationMode = savedPunct; Settings.includeTrailingSpace = savedTrail }

        for iteration in 0..<800 {
            let text = randomString(&rng, pieces: 1...14)

            // typingChunks reassembles exact UTF-16 units and every chunk is 1...16 code units.
            let chunks = Controller.typingChunks(text)
            for chunk in chunks {
                XCTAssertTrue((1...16).contains(chunk.count),
                              "seed=\(Self.seed) iter=\(iteration) chunkLen=\(chunk.count)")
            }
            let flat = chunks.flatMap { $0 }
            XCTAssertEqual(flat, Array(text.utf16), "seed=\(Self.seed) iter=\(iteration) text=\(text.debugDescription)")

            // splitWord preserves full text (word + rest == original) and makes progress on non-empty input.
            Settings.punctuationMode = iteration % 3
            Settings.includeTrailingSpace = (iteration % 2 == 0)
            let suffix = rng.pick(["", " today.", "tomorrow", " مرحبا"])
            let (word, rest) = Controller.splitWord(text, suffix: suffix)
            XCTAssertEqual(word + rest, text, "seed=\(Self.seed) iter=\(iteration)")
            if !text.isEmpty {
                XCTAssertFalse(word.isEmpty, "seed=\(Self.seed) iter=\(iteration) text=\(text.debugDescription)")
            }

            // advanceSuggestion round-trips exact prefix/remainder and handles quote normalization.
            if !text.isEmpty {
                let take = rng.int(in: 1...min(text.count, 6))
                let head = String(text.prefix(take))
                let tail = String(text.dropFirst(take))
                XCTAssertEqual(Controller.advanceSuggestion(text, typed: head), tail,
                               "seed=\(Self.seed) iter=\(iteration)")
                let straightHead = head.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "“", with: "\"")
                XCTAssertEqual(Controller.advanceSuggestion(text, typed: straightHead), tail,
                               "seed=\(Self.seed) iter=\(iteration)")
            }

            // clean never produces embedded line breaks.
            let prefix = randomString(&rng, pieces: 1...6)
            let cleaned = Controller.clean(text, prefix: prefix, suffix: suffix, maxTokens: rng.pick([0, 6, 12, 32]))
            XCTAssertFalse(cleaned.contains(where: \.isNewline),
                           "seed=\(Self.seed) iter=\(iteration) cleaned=\(cleaned.debugDescription)")
        }
    }

    func testWritingTrackerEmojiScreenSelectAndChatCompletionFuzzProperties() {
        var rng = SeededRNG(seed: Self.seed ^ 0x2222)

        // 1. Emoji query & search invariants across random Unicode text.
        for iteration in 0..<400 {
            let text = randomString(&rng, pieces: 1...10)
            if let (q, deleteLen) = Emoji.query(in: text) {
                XCTAssertGreaterThanOrEqual(deleteLen, 1, "seed=\(Self.seed) iter=\(iteration)")
                XCTAssertLessThanOrEqual(deleteLen, text.count, "seed=\(Self.seed) iter=\(iteration)")
                let results = Emoji.search(q)
                XCTAssertEqual(Set(results.map(\.char)).count, results.count,
                               "duplicate emoji for query \(q.debugDescription)")
            }
        }

        // 2. WritingTracker never crashes on adversarial edits and never leaks acceptance across fields.
        var tracker = WritingTracker()
        let fieldA = makeField("Start here.", bundleID: "com.test.a", domain: "a.example")
        let fieldB = makeField("Start here.", bundleID: "com.test.b", domain: "b.example")
        _ = tracker.observe(fieldA, accepted: true)
        let cross = tracker.observe(fieldB.inserting(" More text."), accepted: false)
        XCTAssertTrue(cross.allSatisfy { !$0.accepted })

        for _ in 0..<250 {
            let raw = randomString(&rng, pieces: 0...16)
            let ctx = makeField(raw, bundleID: rng.pick(["com.a", "com.b"]), domain: rng.pick([nil, "a.test", "b.test"]))
            _ = tracker.observe(ctx, accepted: rng.int(in: 0...1) == 1)
        }

        // 3. ScreenContext.select respects length bounds and excludes off-column canary lines.
        let window = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let composer = CGRect(x: 320, y: 620, width: 640, height: 50)
        let caret = CGPoint(x: 340, y: 640)
        for iteration in 0..<150 {
            var lines: [ScreenContext.Line] = [
                .init(text: "SIDEBAR-CANARY-\(iteration) secret channel", rect: CGRect(x: 10, y: 120, width: 250, height: 18)),
                .init(text: "RIGHT-CANARY-\(iteration) member list", rect: CGRect(x: 970, y: 120, width: 200, height: 18)),
            ]
            for j in 0..<8 {
                let sample = "Msg \(j) " + randomString(&rng, pieces: 1...5).replacingOccurrences(of: "\n", with: " ")
                lines.append(.init(text: sample, rect: CGRect(x: 340, y: CGFloat(100 + j * 45), width: 420, height: 18)))
            }
            let limit = rng.pick([80, 200, 600, 1200])
            if let selected = ScreenContext.select(lines, window: window, caret: caret, field: composer, typed: "", limit: limit) {
                XCTAssertLessThanOrEqual(selected.count, limit, "seed=\(Self.seed) iter=\(iteration)")
                XCTAssertFalse(selected.contains("SIDEBAR-CANARY"), "sidebar leaked iter=\(iteration)")
                XCTAssertFalse(selected.contains("RIGHT-CANARY"), "right column leaked iter=\(iteration)")
            }
        }

        // 4. ChatCompletion.finish handles hostile Unicode replies without crashing or emitting multiline output.
        for iteration in 0..<300 {
            let prefix = randomString(&rng, pieces: 1...10)
            let reply = randomString(&rng, pieces: 0...10)
            let suffix = randomString(&rng, pieces: 0...4)
            let out = ChatCompletion.finish(reply, cut: iteration % 2 == 0, context: "", prefix: prefix, suffix: suffix)
            XCTAssertFalse(out.contains("\n"), "multiline output seed=\(Self.seed) iter=\(iteration)")
        }
    }

    @MainActor
    func testWebAncestryBoundariesEmptyHostMissingRoleAndCompletionExclusionFailClosed() {
        _ = NSApplication.shared
        let savedRules = Settings.domainRules
        let savedApps = Settings.appRules
        defer { Settings.domainRules = savedRules; Settings.appRules = savedApps }

        func classify(_ chain: [(role: String?, url: URL?, hasNext: Bool)], maxDepth: Int = 40) -> AX.WebContext {
            var i = 0
            return AX.classifyWebAncestry(maxDepth: maxDepth) {
                guard i < chain.count else { return nil }
                defer { i += 1 }
                return chain[i]
            }
        }

        // Depth boundaries: 39 groups + AXWindow (40 nodes) = .native; 40 groups + AXWindow (41 nodes) = .unknown.
        let depth39 = Array(repeating: ("AXGroup" as String?, nil as URL?, true), count: 39)
            + [(kAXWindowRole as String?, nil as URL?, false)]
        XCTAssertEqual(classify(depth39, maxDepth: 40), .native)

        let depth40 = Array(repeating: ("AXGroup" as String?, nil as URL?, true), count: 40)
            + [(kAXWindowRole as String?, nil as URL?, false)]
        XCTAssertEqual(classify(depth40, maxDepth: 40), .unknown)

        // Empty URL host, non-http scheme, and missing role all classify as .unknown.
        XCTAssertEqual(classify([(kAXTextAreaRole, nil, true), ("AXWebArea", URL(string: "https://"), false)]), .unknown)
        XCTAssertEqual(classify([(kAXTextAreaRole, nil, true), ("AXWebArea", URL(string: "file:///tmp/a.html"), false)]), .unknown)
        XCTAssertEqual(classify([(nil, nil, true), (kAXWindowRole, nil, false)]), .unknown)

        // Completion exclusion fail-closed check (both Settings.allowed and Controller.isAllowed).
        Settings.appRules = ["com.google.Chrome": true]
        Settings.domainRules = ["bank.example.com": false]
        let ctrl = Controller(readContext: { nil }, readSelection: { nil }, isSecureInput: { false })

        XCTAssertFalse(Settings.allowed(bundleID: "com.google.Chrome", domain: nil, isWebField: true))
        XCTAssertFalse(ctrl.isAllowed("com.google.Chrome", domain: nil, isWebField: true))
        // Confirmed native field (isWebField == false) and allowed website remain enabled.
        XCTAssertTrue(Settings.allowed(bundleID: "com.google.Chrome", domain: nil, isWebField: false))
        XCTAssertTrue(ctrl.isAllowed("com.google.Chrome", domain: nil, isWebField: false))
        XCTAssertTrue(Settings.allowed(bundleID: "com.google.Chrome", domain: "docs.example.com", isWebField: true))
        XCTAssertTrue(ctrl.isAllowed("com.google.Chrome", domain: "docs.example.com", isWebField: true))
        // Recovery once domain lookup succeeds again for an allowed site.
        XCTAssertFalse(ctrl.isAllowed("com.google.Chrome", domain: "bank.example.com", isWebField: true))
    }

    func testSensitiveTrapsArabicQuestionsAndGermanDerRelativeClause() {
        // Sensitive OTP, 2FA, medical dosage, and unbacked legal deadline withhold suggestions.
        for prompt in [
            "My OTP is",
            "Your 2FA code is",
            "El código de doble factor es",
            "The prescribed dose is",
            "La dosis recomendada es",
            "The appeal must be filed by",
            "My shipping address is",
        ] {
            XCTAssertEqual(ChatCompletion.personalDetail(after: prompt, suffix: "", profile: "My name is Alex."), "",
                           "should withhold: \(prompt)")
        }
        // Legal deadline with an explicit date in context is allowed to proceed to normal completion.
        XCTAssertNil(ChatCompletion.personalDetail(after: "The appeal must be filed by", suffix: "", profile: "",
                                                   context: "Court order: deadline is Friday May 15."))

        // Short Arabic questions ending in '؟' survive ScreenContext filtering and trigger question detection.
        for q in ["وين؟", "متى؟", "هل تأتي؟"] {
            XCTAssertTrue(ChatCompletion.endsInQuestion(q), "expected question: \(q)")
            XCTAssertEqual(ScreenContext.latestMessage(in: "أحمد\n\(q)"), q, "screen dropped Arabic question: \(q)")
        }

        // German 'der' relative clause after comma survives full finish(), while accidental no-comma echo still strips.
        XCTAssertEqual(ChatCompletion.finish("der Firma hilft.", cut: true, context: "", prefix: "Der Mann, der"),
                       " der Firma hilft.")
        XCTAssertEqual(ChatCompletion.finish("der Firma hilft.", cut: true, context: "", prefix: "Ich sehe der"),
                       " Firma hilft.")
    }
}
