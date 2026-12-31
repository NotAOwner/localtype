import AppKit

protocol SuggestionSource {
    func complete(for field: FieldContext, screen: String?, preview: ((String) -> Void)?, completion: @escaping (String?) -> Void)
    func cancel()
    func list(system: String, user: String, count: Int, completion: @escaping ([String]) -> Void)
    func cancelList()
}

/// Autocomplete and word choices share the on-device text model.
final class LLM: SuggestionSource {
    static let debug = ProcessInfo.processInfo.environment["LT_DEBUG"] != nil

    func cancel() { CoreAIEngine.shared.cancel(.completion) }
    func cancelList() { CoreAIEngine.shared.cancel(.list) }

    func list(system: String, user: String, count: Int, completion: @escaping ([String]) -> Void) {
        guard let url = ModelStore.inferenceURL else { return completion([]) }
        let messages = [["role": "system", "content": system], ["role": "user", "content": user]]
        CoreAIEngine.shared.generate(url: url, messages: messages, maxTokens: 64, request: .list) { result in
            completion((try? result?.get()).map { LLM.parseList($0, count: count) } ?? [])
        }
    }

    private static let listPrefixRegex = try? NSRegularExpression(pattern: #"^(\d{1,2}[.)]|[-*•])\s+"#)

    /// One option per line; drops numbering, bullets, quotes, blanks and duplicates.
    static func parseList(_ text: String, count: Int) -> [String] {
        guard count > 0 else { return [] }
        var seen = Set<String>(), out: [String] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if let m = listPrefixRegex?.firstMatch(in: line, range: NSRange(location: 0, length: line.utf16.count)),
               let r = Range(m.range, in: line) {
                line.removeSubrange(r)
            }
            line = line.trimmingCharacters(in: CharacterSet(charactersIn: " \"'“”‘’`‸"))
            guard !line.isEmpty, line.count <= 40, seen.insert(line.lowercased()).inserted else { continue }
            out.append(line)
            if out.count == count { break }
        }
        return out
    }

    func complete(for field: FieldContext, screen: String?, preview: ((String) -> Void)?, completion: @escaping (String?) -> Void) {
        complete(prefix: field.prefix, suffix: field.suffix, appName: field.place, bundleID: field.bundleID,
                 domain: field.domain, screen: screen, preview: preview, completion: completion)
    }

    func complete(prefix: String, suffix: String = "", appName: String?, bundleID: String? = nil, domain: String? = nil,
                  screen: String? = nil, preview: ((String) -> Void)? = nil,
                  completion: @escaping (String?) -> Void) {
        let generation = CoreAIEngine.shared.advance(.completion)
        guard !SensitiveText.containsCredential(before: prefix, after: suffix) else { return completion("") }
        let appRule = Settings.instruction(for: bundleID, domain: domain)
        let profile = [appRule, Settings.instructions].compactMap { $0 }.joined(separator: "\n")
        if let known = ChatCompletion.signature(after: prefix, suffix: suffix, profile: profile)
            ?? ChatCompletion.amount(after: prefix, suffix: suffix)
            ?? ChatCompletion.profileDetail(after: prefix, suffix: suffix, profile: profile) {
            return completion(known)
        }
        guard let url = ModelStore.inferenceURL else { return completion(nil) }
        let maxTokens = Settings.effectiveMaxTokens(bundleID: bundleID, domain: domain)
        // Read the pasteboard and the writer's preferences before leaving the main thread.
        var clipboard = ""
        if Settings.useClipboard {
            let board = NSPasteboard.general
            if let clip = Self.safeClipboardText(types: board.types, text: board.string(forType: .string),
                                                 changeCount: { board.changeCount }) {
                clipboard = "[Clipboard: \(clip)]\n"
            }
        }
        var dynamic = ""
        if Settings.recordWriting {
            let n = Int((Settings.personalization * 4).rounded())
            let ex = History.shared.relevant(to: prefix, app: bundleID, domain: domain, limit: n)
            if !ex.isEmpty { dynamic += "[The user's own phrasing: " + ex.map { "\"\($0)\"" }.joined(separator: " ") + "]\n" }
        }
        let vocabulary = Settings.knownVocabulary(bundleID: bundleID, domain: domain)
        var recorded: [String] = []
        if Settings.recordWriting, let tail = ChatCompletion.wordTail(in: prefix) {
            recorded = History.shared.completions(of: tail, limit: 6)
        }
        dynamic += ChatCompletion.unfinishedWordHint(prefix, extraWords: vocabulary, recordedWords: recorded) ?? ""
        let extraWords = vocabulary + recorded
        // Snapshot the screen-cache generation before leaving the main thread so an invalidated capture
        // cannot be processed or restored into `ScreenContext`'s cache by a queued background task.
        let screenGen = screen == nil ? nil : ScreenContext.currentMessageCacheGeneration
        // Loading a language tagger for the first screen can take longer than the interval between keystrokes.
        // The reserved generation prevents this work from superseding a newer request.
        let submit = { [clipboard, dynamic, appRule, extraWords, screenGen] in
            var stable = appName.map { "[Writing in \($0)]\n" } ?? ""
            if let appRule {
                stable += "[Instructions for this app: \(appRule)]\n"
            }
            var cue = ""
            if let screen, let background = ScreenContext.background(screen, for: prefix, expectedGeneration: screenGen) {
                stable += "[On screen:\n\(background.text)]\n[Latest message on screen: \(background.latest)]\n"
                cue = ScreenContext.replyCue(for: prefix, latest: background.latest, screen: background.text)
            }
            // The active chat may have changed while the language tagger was loading.
            if let screenGen, screenGen != ScreenContext.currentMessageCacheGeneration { return completion("") }
            stable += clipboard
            if let known = ChatCompletion.timeRestriction(after: prefix, context: stable) {
                return completion(known)
            }
            let header = stable + dynamic + cue
            Self.complete(url: url, context: header.isEmpty ? "" : header + "\n", stableContext: stable.isEmpty ? nil : stable,
                          prefix: prefix, suffix: suffix, maxTokens: maxTokens, generation: generation, retryText: nil,
                          extraWords: extraWords, preview: preview, completion: completion)
        }
        if screen == nil { submit() }
        else { DispatchQueue.global(qos: .userInitiated).async { submit() } }
    }

    static func complete(url: URL, context: String, stableContext: String? = nil, prefix: String, suffix: String = "",
                         maxTokens: Int, preview: ((String) -> Void)? = nil, completion: @escaping (String?) -> Void) {
        let generation = CoreAIEngine.shared.advance(.completion)
        guard !SensitiveText.containsCredential(before: prefix, after: suffix) else { return completion("") }
        if let known = ChatCompletion.signature(after: prefix, suffix: suffix, profile: Settings.instructions)
            ?? ChatCompletion.amount(after: prefix, suffix: suffix)
            ?? ChatCompletion.personalDetail(after: prefix, suffix: suffix, profile: Settings.instructions, context: context) {
            return completion(known)
        }
        complete(url: url, context: context, stableContext: stableContext, prefix: prefix, suffix: suffix,
                 maxTokens: maxTokens, generation: generation, retryText: nil, extraWords: [],
                 preview: preview, completion: completion)
    }

    private static let concealedPasteboardTypes: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword",
    ]

    /// Returns clipboard text safe to include as prompt context, skipping password-manager markers and secret tokens.
    static func safeClipboardText(types: @autoclosure () -> [NSPasteboard.PasteboardType]?,
                                  text: @autoclosure () -> String?, changeCount: () -> Int = { 0 }) -> String? {
        // Check the markers before asking a pasteboard owner for its text. A new copy can arrive at either read.
        let version = changeCount()
        guard let types = types(), types.contains(.string),
              !types.contains(where: { concealedPasteboardTypes.contains($0.rawValue) }),
              changeCount() == version, let text = text(), changeCount() == version else { return nil }
        // Screen the whole note for secrets, but skip large documents on the typing thread.
        guard text.utf8.count <= 64 * 1024 else { return nil }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        guard !clean.isEmpty, !looksLikeSecret(clean) else { return nil }
        return String(clean.prefix(400))
    }

    static func looksLikeSecret(_ text: String) -> Bool {
        if SensitiveText.containsCredential(text) { return true }
        if !text.contains(where: \.isWhitespace), text.count >= 12, text.count <= 128,
           !text.contains("://"), !text.hasPrefix("/"), !text.hasPrefix("~"),
           !(text.contains("@") && text.contains(".")) {
            let hasPasswordSymbol = text.contains(where: { "!#$%^&*+=?~|;".contains($0) })
            let classes = [
                text.contains(where: \.isLowercase),
                text.contains(where: \.isUppercase),
                text.contains(where: \.isNumber),
                hasPasswordSymbol,
            ].filter { $0 }.count
            if hasPasswordSymbol && classes >= 3 { return true }
            if text.count >= 20, !text.contains(where: { "-_./:".contains($0) }),
               text.contains(where: \.isLowercase), text.contains(where: \.isUppercase),
               text.filter(\.isNumber).count >= 2 { return true }
        }
        return false
    }

    private static let uncertainPreviewWords: Set<String> = [
        "i", "im", "id", "ill", "sure", "certainly", "sorry", "yes", "no", "youre",
        "you", "glad", "happy", "could", "as", "afraid", "claro", "sí", "lo", "entiendo",
    ]

    private static let previewSingleWordHoldbacks: Set<String> = [
        "a", "an", "of", "how", "is", "can", "about", "around", "approximately", "roughly", "nearly", "almost",
        "de", "con", "por", "aproximadamente", "oui", "non", "avec", "en", "comme", "je",
        "ja", "nein", "gern", "gerne", "kein", "als", "ich", "sì", "prego", "come", "sono",
        "sim", "não", "nao", "como", "estou", "estoy",
        "عفوا", "على", "نعم", "لا", "بكل", "يسعدني",
        "אין", "אני", "כן", "לא", "בטח", "כמובן", "בשמחה", "שמח",
    ]

    private static let previewQuantityWords: Set<String> = [
        "zero", "one",
        "hundred", "hundreds", "thousand", "thousands", "million", "millions", "billion", "billions",
        "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
        "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
        "few", "several", "many",
        "cero", "uno", "una",
        "cien", "ciento", "cientos", "mil", "miles", "millón", "millon", "millones",
        "dos", "tres", "cuatro", "cinco", "seis", "siete", "ocho", "nueve", "diez", "once", "doce",
        "veinte", "treinta", "cuarenta", "cincuenta", "sesenta", "setenta", "ochenta", "noventa",
        "unos", "unas", "varios", "varias", "algunos", "algunas",
    ]

    private static let previewBlockedOpening = #"^("# + [
        #"you('re| are) (very|so)\b"#,
        #"you('re| are) (very |so )?welcome(?! to\b)"#,
        #"i('m| am) sorry (to|for( the( inconvenience)?)?|about( that)?)\b"#,
        #"sorry (to|for( the( inconvenience)?)?|about( that)?)\b"#,
        #"i apologize\b"#,
        #"no problem\b"#,
        #"no worries\b"#,
        #"happy to\b"#,
        #"glad (to|i)\b"#,
        #"as an? (ai|language|assistant)\b"#,
        #"how can i\b"#,
        #"is there anything\b"#,
        #"of course\b"#,
        #"de nada\b"#,
        #"con (mucho )?gusto\b"#,
        #"lo siento\b"#,
        #"no entiendo\b"#,
        #"de rien\b"#,
        #"avec plaisir\b"#,
        #"je vous en prie\b"#,
        #"pas de problème\b"#,
        #"gern geschehen\b"#,
        #"kein problem\b"#,
        #"bitte sehr\b"#,
        #"por nada\b"#,
        #"di niente\b"#,
        #"عفوا(?:\s|$|[.!?؟,،])"#,
        #"على الرحب(?:\s|$|[.!?؟,،])"#,
        #"لا شكر(?:\s|$|[.!?؟,،])"#,
        #"אין בעד(?:\s|$|[.!?؟,،])"#,
        #"אני שמח(?:ה)?(?:\s|$|[.!?؟,،])"#,
        #"שמח לעזור(?:\s|$|[.!?؟,،])"#,
    ].joined(separator: "|") + #")"#

    private static let previewIncompleteOpening = #"^("# + [
        #"you('re| are)"#,
        #"i('m| am)( (sorry|glad|happy|afraid|here( to)?|not( sure( what)?)?|doing|sure))?"#,
        #"i understand( (that|this|it|your|you('re| are)?|how|why))?( (is|can|must|may|was|will|can be|must be|still|waiting|frustrat\w*))?"#,
        #"i (don't|do not)( understand)?"#,
        #"as an?( (ai|language|assistant|model))?"#,
        #"how can"#,
        #"is there"#,
        #"(can|could) you( please)?"#,
        #"con mucho"#,
        #"no estoy( segur[oa])?"#,
        #"en tant( qu'ia)?"#,
        #"comme modèle"#,
        #"je suis( là)?"#,
        #"als (ki|sprachmodell)"#,
        #"ich bin( hier)?"#,
        #"come (una? )?(ia|modello)"#,
        #"como (u[nm]a? )?(ia|modelo)"#,
        #"sono qui"#,
        #"estoy aqu[ií]( para)?"#,
        #"estou aqui( para)?"#,
    ].joined(separator: "|") + #")$"#

    private static let previewBlockedOpeningRegex = try? NSRegularExpression(pattern: previewBlockedOpening)
    private static let previewIncompleteOpeningRegex = try? NSRegularExpression(pattern: previewIncompleteOpening)

    private static func matches(_ regex: NSRegularExpression?, _ text: String) -> Bool {
        guard let regex else { return false }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    private static func stripRTLMarks(_ text: String) -> String {
        String(text.unicodeScalars.filter { s in
            !((0x0591...0x05C7).contains(s.value) || (0x064B...0x065F).contains(s.value) || s.value == 0x0670)
        })
    }

    private static func isUnsafePreviewPhrase(_ raw: String) -> Bool {
        let clean = stripRTLMarks(raw)
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "¡¿\"“«'‘"))
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !clean.isEmpty else { return false }
        let unpunctuated = clean.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?؟،"))
        return matches(previewBlockedOpeningRegex, clean)
            || matches(previewBlockedOpeningRegex, unpunctuated)
            || matches(previewIncompleteOpeningRegex, unpunctuated)
    }

    private static func isPartialPrefixEcho(_ partial: String, prefix: String) -> Bool {
        func norm(_ w: Substring) -> String {
            stripRTLMarks(String(w)).lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let pw = prefix.split(whereSeparator: \.isWhitespace).map(norm).filter { !$0.isEmpty }
        let rw = partial.split(whereSeparator: \.isWhitespace).map(norm).filter { !$0.isEmpty }
        guard !rw.isEmpty, rw.count <= pw.count, let last = rw.last else { return false }
        for i in 0...(pw.count - rw.count)
        where pw[i...].starts(with: rw.dropLast()) && pw[i + rw.count - 1].hasPrefix(last) {
            return true
        }
        return false
    }

    private static func hasUnresolvedTrailingAmount(_ partial: String, context: String) -> Bool {
        let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rawLast = trimmed.split(whereSeparator: \.isWhitespace).last else { return false }
        let cleanLast = rawLast.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?\"'“”‘’()[]"))
            .lowercased()
        guard !cleanLast.isEmpty else { return false }
        let parts = cleanLast.split(separator: "-").map(String.init)
        let endsInAmount = cleanLast.last?.isNumber == true
            || previewQuantityWords.contains(cleanLast)
            || (parts.count > 1 && parts.contains(where: { previewQuantityWords.contains($0) }))
        guard endsInAmount else { return false }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard words.count >= 2 else { return true }
        let pattern = #"(?i)(?<![\p{L}\d:$€£¥])"#
            + words.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s+"#)
            + #"(?![\p{L}\d])"#
        return context.range(of: pattern, options: .regularExpression) == nil
    }

    /// Wait for the full text when the first token might be a reply to the writer or an echo of the draft.
    static func previewWord(_ reply: String, context: String, prefix: String, extraWords: [String] = []) -> String? {
        guard prefix.contains(where: { !$0.isWhitespace }), !ChatCompletion.endsSentence(prefix),
              !reply.contains("[") else { return nil }
        func normalized(_ word: some StringProtocol) -> String {
            word.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let word = normalized(reply)
        guard !word.isEmpty, !uncertainPreviewWords.contains(word),
              !prefix.split(whereSeparator: \.isWhitespace).contains(where: { normalized($0) == word })
        else { return nil }
        let candidate = ChatCompletion.finish(reply, cut: false, context: context, prefix: prefix, extraWords: extraWords)
        let wordOnly = candidate.reversed().drop(while: \.isPunctuation).reversed()
        return wordOnly.contains(where: \.isLetter) ? String(wordOnly) : nil
    }

    /// Progressive streaming preview for word-bounded partial output. Single-word chunks stay conservative;
    /// multi-word chunks run through `ChatCompletion.finish` so echoes, replies, figures, and language switches never flash.
    static func previewChunk(_ partial: String, context: String, prefix: String, suffix: String = "",
                             extraWords: [String] = []) -> String? {
        let groundedContext = context + "\n" + prefix
        guard prefix.contains(where: { !$0.isWhitespace }),
              suffix.allSatisfy(\.isWhitespace),
              !ChatCompletion.endsInQuestion(prefix),
              !partial.contains("["),
              ChatCompletion.dropInventedFigures(partial, context: context + prefix + suffix) == partial,
              !isUnsafePreviewPhrase(partial),
              !isPartialPrefixEcho(partial, prefix: prefix),
              !hasUnresolvedTrailingAmount(partial, context: groundedContext) else { return nil }
        let words = partial.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return nil }
        if words.count == 1 {
            let singleNorm = stripRTLMarks(String(words[0])).lowercased().filter { $0.isLetter || $0.isNumber }
            if previewSingleWordHoldbacks.contains(singleNorm) { return nil }
            return previewWord(partial, context: context, prefix: prefix, extraWords: extraWords)
        }
        let candidate = ChatCompletion.finish(partial, cut: false, context: context, prefix: prefix,
                                              suffix: suffix, extraWords: extraWords)
        guard candidate.contains(where: \.isLetter),
              !isUnsafePreviewPhrase(candidate),
              !hasUnresolvedTrailingAmount(candidate, context: groundedContext) else { return nil }
        let candWords = candidate.split(whereSeparator: \.isWhitespace)
        if candWords.count == 1 {
            if ChatCompletion.endsSentence(prefix) { return nil }
            let norm = stripRTLMarks(String(candWords[0])).lowercased().filter { $0.isLetter || $0.isNumber }
            if uncertainPreviewWords.contains(norm) || previewSingleWordHoldbacks.contains(norm) { return nil }
        }
        return candidate
    }

    /// Stateful streaming preview filter: emits new safe chunks and sends `""` to explicitly withdraw
    /// an earlier preview whenever a subsequent token invalidates it.
    static func previewStream(context: String, prefix: String, suffix: String = "",
                              extraWords: [String] = [],
                              emit: @escaping (String) -> Void) -> (String) -> Void {
        var lastEmitted = ""
        var hadPreview = false
        return { reply in
            if suffix.contains(where: { !$0.isWhitespace }) { return }
            if let chunk = previewChunk(reply, context: context, prefix: prefix, suffix: suffix, extraWords: extraWords) {
                if chunk != lastEmitted {
                    lastEmitted = chunk
                    hadPreview = true
                    emit(chunk)
                }
            } else if hadPreview {
                hadPreview = false
                lastEmitted = ""
                emit("")
            }
        }
    }

    private static func complete(url: URL, context: String, stableContext: String?, prefix: String, suffix: String,
                                 maxTokens: Int, generation: UInt64, retryText: String?, extraWords: [String],
                                 preview: ((String) -> Void)?, completion: @escaping (String?) -> Void) {
        let messages = ChatCompletion.messages(context: context, text: retryText ?? prefix, suffix: suffix)
        let streamPreview: ((String) -> Void)? = preview.map { preview in
            previewStream(context: context, prefix: prefix, suffix: suffix, extraWords: extraWords, emit: preview)
        }
        CoreAIEngine.shared.generate(url: url, messages: messages, maxTokens: maxTokens,
                                     request: .completion, generation: generation, stableContext: stableContext, preview: streamPreview) { result in
            guard let result else { return completion(nil) }
            switch result {
            case .success(let reply):
                let out = ChatCompletion.finish(reply, cut: true, context: context, prefix: prefix, suffix: suffix, extraWords: extraWords)
                // A guessed amount or email was the entire continuation. Give the model one chance to use words instead.
                if retryText == nil, out.isEmpty, maxTokens > 5,
                   ChatCompletion.dropInventedFigures(reply, context: context + prefix + suffix) != reply {
                    preview?("")
                    let cue = "The figure is unknown. Use a short grammatical phrase without making claims about the value. Omit numbers, estimates, emails and currencies.\n"
                    return Self.complete(url: url, context: context + cue, stableContext: stableContext, prefix: prefix,
                                         suffix: suffix, maxTokens: max(24, maxTokens), generation: generation,
                                         retryText: prefix, extraWords: extraWords, preview: nil, completion: completion)
                }
                if retryText == nil, out.isEmpty, maxTokens > 5 {
                    let joined = ChatCompletion.join(reply, after: prefix, cut: true, extraWords: extraWords)
                    if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if ChatCompletion.dropInvalidPreposition(joined, prefix: prefix).isEmpty {
                            preview?("")
                            let cue = "Continue with a place or event after 'at', not a day of the week or 'tomorrow'.\n"
                            return Self.complete(url: url, context: context + cue, stableContext: stableContext, prefix: prefix,
                                                 suffix: suffix, maxTokens: max(24, maxTokens), generation: generation,
                                                 retryText: prefix, extraWords: extraWords, preview: nil, completion: completion)
                        }
                        if ChatCompletion.dropAssistantReply(joined, prefix: prefix).isEmpty {
                            preview?("")
                            let cue = "The draft is the start of a phrase, not a message to you. Continue the writer's text directly with 2 to 4 ordinary words.\n"
                            return Self.complete(url: url, context: context + cue, stableContext: stableContext, prefix: prefix,
                                                 suffix: suffix, maxTokens: max(24, maxTokens), generation: generation,
                                                 retryText: prefix, extraWords: extraWords, preview: nil, completion: completion)
                        }
                    }
                }
                // A copied draft can leave room for only a pronoun, a dangling preposition, or the beginning of a question.
                let newWord = prefix.last?.isWhitespace == true || out.first?.isWhitespace == true
                let lastOutWord = out.split(whereSeparator: \.isWhitespace).last?.lowercased() ?? ""
                let danglingEnd = maxTokens <= Settings.mediumGenerationLimit && out.last?.isLetter == true
                    && Controller.phraseStarts.contains(lastOutWord)
                let shortStart = maxTokens <= Settings.mediumGenerationLimit && newWord && out.count <= 4 && out.last?.isLetter == true
                if retryText == nil, out.isEmpty || shortStart || danglingEnd,
                   let rest = ChatCompletion.stripEcho(reply, prefix: prefix),
                   shortStart || danglingEnd || rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // More tokens alone won't help when the model chose to stop after copying the entire draft.
                    // Move the marker past the word in the prompt. Always join against the real, unmodified text.
                    let repeatedQuestion = ChatCompletion.endsInQuestion(prefix) && rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let exact = prefix.last?.isLetter == true && reply.trimmingCharacters(in: .whitespacesAndNewlines) == prefix
                        && ChatCompletion.fragment(prefix) == nil
                    guard maxTokens < 48 || exact || repeatedQuestion else { return completion(out) }
                    preview?("")
                    let room = exact ? max(32, maxTokens) : min(64, max(maxTokens * 2, maxTokens + 24))
                    let lastWord = String(prefix.reversed().prefix { $0.isLetter }.reversed())
                    let canExtendWord = exact && lastWord.count >= 2
                        && Spelling.completions(of: lastWord, in: prefix).first.map { $0.count > lastWord.count } == true
                    var cue = exact
                        ? (canExtendWord
                            ? "Do not repeat the draft. Either finish the partial word at ‸ or add 2 to 4 new words directly after ‸.\n"
                            : "Do not repeat any words from the draft. Write ONLY the next 2 to 5 new words directly after ‸.\n")
                        : ""
                    if repeatedQuestion {
                        cue = "The question is complete. Write only a new sentence in the first person giving the reason for asking.\n"
                    }
                    if debug { print("Core AI echo cut short \(reply.debugDescription), retrying with \(room) tokens") }
                    return Self.complete(url: url, context: context + cue, stableContext: stableContext, prefix: prefix,
                                         suffix: suffix, maxTokens: room, generation: generation,
                                         retryText: (exact && !canExtendWord) ? prefix + " " : prefix,
                                         extraWords: extraWords, preview: nil, completion: completion)
                }
                if debug { print("Core AI reply \(reply.debugDescription) → \(out.debugDescription)") }
                completion(out)
            case .failure(let error):
                if debug { print("Core AI: \(error.localizedDescription)") }
                completion(nil)
            }
        }
    }
}
