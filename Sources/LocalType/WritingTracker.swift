import Foundation

/// Only an uninterrupted sequence of appends in one field can carry an acceptance forward.
/// A finished sentence, navigation or an ambiguous edit ends that sequence.
struct WritingTracker {
    struct Sentence: Equatable {
        let text: String
        let accepted: Bool
    }

    private var previous: FieldContext?
    private var acceptedInSentence = false

    mutating func reset() { self = WritingTracker() }

    /// The start of the newly typed text, measured in the same UTF-16 units as Accessibility.
    /// When the 1,500-character window slides, its remaining prefix must match the old suffix.
    private func insertionStart(in current: FieldContext) -> String.Index? {
        guard let old = previous, current.sameField(as: old), current.trailingLength == old.trailingLength,
              current.suffix == old.suffix,
              current.caretIndex >= old.caretIndex else { return nil }
        let window = current.rawPrefix
        let overlap = window.utf16.count - (current.caretIndex - old.caretIndex)
        guard overlap > 0, old.rawPrefix.utf16.suffix(overlap).elementsEqual(window.utf16.prefix(overlap)) else { return nil }
        let start = window.utf16.index(window.utf16.startIndex, offsetBy: overlap)
        return String.Index(start, within: window)
    }

    /// An acceptance applies to the sentences touched by this insertion, including final punctuation.
    mutating func observe(_ current: FieldContext, accepted: Bool = false) -> [Sentence] {
        defer { previous = current }
        guard let start = insertionStart(in: current) else {
            acceptedInSentence = false
            return []
        }
        let text = current.rawPrefix
        var finished: [Sentence] = []
        for i in text[start...].indices {
            if text[i].isNewline {
                acceptedInSentence = false
                continue
            }
            if accepted && !text[i].isWhitespace { acceptedInSentence = true }
            guard ".!?".contains(text[i]) else { continue }
            let next = text.index(after: i)
            guard next == text.endIndex || text[next].isWhitespace else { continue }
            if let sentence = History.lastSentence(String(text[...i]), completed: true) {
                finished.append(Sentence(text: sentence, accepted: acceptedInSentence))
            }
            acceptedInSentence = false
        }
        return finished
    }
}
