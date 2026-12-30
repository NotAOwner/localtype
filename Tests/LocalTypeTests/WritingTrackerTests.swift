import XCTest
import ApplicationServices
@testable import LocalType

final class WritingTrackerTests: XCTestCase {
    // Opaque element handles only. These tests never query a running app.
    private let first = AXUIElementCreateApplication(getpid())
    private let second = AXUIElementCreateSystemWide()
    private var tracker = WritingTracker()

    private func field(_ text: String, element: AXUIElement? = nil, domain: String? = nil, trailing: Int = 0) -> FieldContext {
        let ns = text as NSString
        let window = ns.substring(from: max(0, ns.length - 1500))
        return FieldContext(element: element ?? first, prefix: FieldContext.visiblePrefix(window), rawPrefix: window, caretRect: .zero,
                            lineHeight: 16, bundleID: "test", appName: nil, pid: getpid(), domain: domain,
                            caretIndex: text.utf16.count, style: nil, hasTextAfter: trailing > 0, textAfterMaxX: nil,
                            trailingLength: trailing)
    }

    func testFinalPunctuationIsRecordedImmediately() {
        let initial = field("Thanks")
        XCTAssertTrue(tracker.observe(initial).isEmpty)
        let finished = tracker.observe(initial.inserting(" for helping."), accepted: true)
        XCTAssertEqual(finished, [.init(text: "Thanks for helping.", accepted: true)])
    }

    func testOnlyTheSentenceWithAnAcceptanceIsMarked() {
        let initial = field("I")
        _ = tracker.observe(initial)
        _ = tracker.observe(initial.inserting(" think"), accepted: true)
        let text = "I think this works. I think this is separate."
        XCTAssertEqual(tracker.observe(field(text)), [
            .init(text: "I think this works.", accepted: true),
            .init(text: "I think this is separate.", accepted: false),
        ])
        XCTAssertTrue(tracker.observe(field(text)).isEmpty)
    }

    func testIdenticalPrefixesDoNotCarryAcceptanceToAnotherFieldOrWebsite() {
        let initial = field("I")
        for other in [field("I think", element: second), field("I think", domain: "example.com")] {
            _ = tracker.observe(initial)
            _ = tracker.observe(initial.inserting(" think"), accepted: true)
            XCTAssertTrue(tracker.observe(other).isEmpty)
            XCTAssertEqual(tracker.observe(other.inserting(" this is separate.")).first?.accepted, false)
        }
    }

    func testRepeatedTextAtDifferentCaretOffsetsDoesNotMatch() {
        let prefix = String(repeating: "a", count: 1600)
        let origin = field(prefix)
        XCTAssertFalse(origin.matches(field(prefix + "a")))
        XCTAssertFalse(origin.matches(field(prefix, element: second)))
        XCTAssertFalse(origin.matches(field(prefix, domain: "example.com")))
        XCTAssertTrue(origin.inserting(" 😊").matches(field(prefix + " 😊")))
    }

    func testTypingAndTabUseTheSameWindowAsTheField() {
        let prefix = String(repeating: "🌊", count: 800) + "\u{200B}I"
        var draft = prefix
        var expected = field(prefix)
        for part in ["’", "m", " going", " to", " check", " 😊"] {
            draft += part
            expected = expected.inserting(part)
            XCTAssertTrue(expected.matches(field(draft)))
            XCTAssertEqual(expected.rawPrefix.utf16.count, 1500)
            XCTAssertFalse(expected.prefix.contains("\u{200B}"))
        }
    }

    func testSlidingWindowOnlyReportsNewSentencesWithUTF16Offsets() {
        let text = String(repeating: "🌊", count: 1500) + ". Pre-existing sentence in document. Today"
        _ = tracker.observe(field(text))
        XCTAssertTrue(tracker.observe(field(text + " I")).isEmpty)
        let added = tracker.observe(field(text + " I went swimming 🏊."))
        XCTAssertEqual(added, [.init(text: "Today I went swimming 🏊.", accepted: false)])
    }

    func testCaretJumpAndSelectionReplacementEstablishNewBaselines() {
        let text = "An existing sentence."
        _ = tracker.observe(field("An", trailing: text.utf16.count - 2))
        XCTAssertTrue(tracker.observe(field(text)).isEmpty)
        XCTAssertTrue(tracker.observe(field("Some totally different pasted text.")).isEmpty)
        XCTAssertTrue(tracker.observe(field("Some")).isEmpty)
        XCTAssertTrue(tracker.observe(field(String(repeating: "x", count: 1600) + ". Another quote.")).isEmpty)
    }

    func testDifferentFollowingTextOfTheSameLengthResetsAcceptance() {
        var first = field("I", trailing: 5)
        first.suffix = " here"
        _ = tracker.observe(first)
        _ = tracker.observe(first.inserting(" agree"), accepted: true)
        var changed = field("I agree", trailing: 5)
        changed.suffix = " then"
        _ = tracker.observe(changed)
        XCTAssertEqual(tracker.observe(changed.inserting(" with you.")).first?.accepted, false)
    }

    func testNewlineAndNavigationEndTheAcceptance() {
        _ = tracker.observe(field("I"))
        _ = tracker.observe(field("I think"), accepted: true)
        XCTAssertEqual(tracker.observe(field("I think\nI think this starts over.")).first?.accepted, false)
        _ = tracker.observe(field("We"))
        _ = tracker.observe(field("We agree"), accepted: true)
        tracker.reset()
        XCTAssertTrue(tracker.observe(field("We agree completely.")).isEmpty)
    }
}
