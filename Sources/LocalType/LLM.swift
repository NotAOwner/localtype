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

    /// One option per line; drops numbering, bullets, quotes, blanks and duplicates.
    static func parseList(_ text: String, count: Int) -> [String] {
        guard count > 0 else { return [] }
        var seen = Set<String>(), out: [String] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if let r = line.range(of: #"^(\d{1,2}[.)]|[-*•])\s+"#, options: .regularExpression) { line.removeSubrange(r) }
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
        let appRule = Settings.instruction(for: bundleID, domain: domain)
        let profile = [appRule, Settings.instructions].compactMap { $0 }.joined(separator: "\n")
        if let known = ChatCompletion.signature(after: prefix, suffix: suffix, profile: profile)
            ?? ChatCompletion.amount(after: prefix, suffix: suffix) {
            return completion(known)
        }
        guard let url = ModelStore.inferenceURL else { return completion(nil) }
        let maxTokens = Settings.effectiveMaxTokens
        // Read the pasteboard and the writer's preferences before leaving the main thread.
        var clipboard = ""
        if Settings.useClipboard, let clip = NSPasteboard.general.string(forType: .string) {
            let c = clip.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
            if !c.isEmpty { clipboard = "[Clipboard: \(c.prefix(400))]\n" }
        }
        var dynamic = ""
        if Settings.recordWriting {
            let n = Int((Settings.personalization * 4).rounded())
            let ex = History.shared.relevant(to: prefix, app: bundleID, limit: n)
            if !ex.isEmpty { dynamic += "[The user's own phrasing: " + ex.map { "\"\($0)\"" }.joined(separator: " ") + "]\n" }
        }
        dynamic += ChatCompletion.unfinishedWordHint(prefix, extraWords: Settings.knownVocabulary(bundleID: bundleID, domain: domain)) ?? ""
        // Loading a language tagger for the first screen can take longer than the interval between keystrokes.
        // The reserved generation prevents this work from superseding a newer request.
        let submit = { [clipboard, dynamic, appRule, profile] in
            var stable = appName.map { "[Writing in \($0)]\n" } ?? ""
            if let appRule {
                stable += "[Instructions for this app: \(appRule)]\n"
            }
            var cue = ""
            if let screen, let background = ScreenContext.background(screen, for: prefix) {
                stable += "[On screen:\n\(background.text)]\n[Latest message on screen: \(background.latest)]\n"
                cue = ScreenContext.replyCue(for: prefix, latest: background.latest)
            }
            stable += clipboard
            if let known = ChatCompletion.personalDetail(after: prefix, suffix: suffix, profile: profile, context: stable) {
                return completion(known)
            }
            let header = stable + dynamic + cue
            Self.complete(url: url, context: header.isEmpty ? "" : header + "\n", stableContext: stable.isEmpty ? nil : stable,
                          prefix: prefix, suffix: suffix, maxTokens: maxTokens, generation: generation, retryText: nil,
                          preview: preview, completion: completion)
        }
        if screen == nil { submit() }
        else { DispatchQueue.global(qos: .userInitiated).async { submit() } }
    }

    static func complete(url: URL, context: String, stableContext: String? = nil, prefix: String, suffix: String = "",
                         maxTokens: Int, preview: ((String) -> Void)? = nil, completion: @escaping (String?) -> Void) {
        let generation = CoreAIEngine.shared.advance(.completion)
        if let known = ChatCompletion.signature(after: prefix, suffix: suffix, profile: Settings.instructions)
            ?? ChatCompletion.amount(after: prefix, suffix: suffix)
            ?? ChatCompletion.personalDetail(after: prefix, suffix: suffix, profile: Settings.instructions, context: context) {
            return completion(known)
        }
        complete(url: url, context: context, stableContext: stableContext, prefix: prefix, suffix: suffix,
                 maxTokens: maxTokens, generation: generation, retryText: nil,
                 preview: preview, completion: completion)
    }

    /// Wait for the full text when the first token might be a reply to the writer or an echo of the draft.
    static func previewWord(_ reply: String, context: String, prefix: String) -> String? {
        guard prefix.contains(where: { !$0.isWhitespace }), !ChatCompletion.endsSentence(prefix),
              !reply.contains("[") else { return nil }
        func normalized(_ word: some StringProtocol) -> String {
            word.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let word = normalized(reply)
        let uncertain: Set<String> = ["i", "im", "id", "ill", "sure", "certainly", "sorry", "yes", "no", "youre",
                                      "you", "glad", "happy", "could", "as", "afraid", "claro", "sí", "lo", "entiendo"]
        guard !word.isEmpty, !uncertain.contains(word),
              !prefix.split(whereSeparator: \.isWhitespace).contains(where: { normalized($0) == word })
        else { return nil }
        let candidate = ChatCompletion.finish(reply, cut: false, context: context, prefix: prefix)
        let wordOnly = candidate.reversed().drop(while: \.isPunctuation).reversed()
        return wordOnly.contains(where: \.isLetter) ? String(wordOnly) : nil
    }

    private static func complete(url: URL, context: String, stableContext: String?, prefix: String, suffix: String,
                                 maxTokens: Int, generation: UInt64, retryText: String?, preview: ((String) -> Void)?,
                                 completion: @escaping (String?) -> Void) {
        let messages = ChatCompletion.messages(context: context, text: retryText ?? prefix, suffix: suffix)
        let firstWord: ((String) -> Void)? = preview.map { preview in
            return { reply in
                if suffix.contains(where: { !$0.isWhitespace }) { return }
                if let word = previewWord(reply, context: context, prefix: prefix) { preview(word) }
            }
        }
        CoreAIEngine.shared.generate(url: url, messages: messages, maxTokens: maxTokens,
                                     request: .completion, generation: generation, stableContext: stableContext, preview: firstWord) { result in
            guard let result else { return completion(nil) }
            switch result {
            case .success(let reply):
                let out = ChatCompletion.finish(reply, cut: true, context: context, prefix: prefix, suffix: suffix)
                // A guessed amount or email was the entire continuation. Give the model one chance to use words instead.
                if retryText == nil, out.isEmpty, maxTokens > 5,
                   ChatCompletion.dropInventedFigures(reply, context: context + prefix + suffix) != reply {
                    let cue = "The figure is unknown. Use a short grammatical phrase without making claims about the value. Omit numbers, estimates, emails and currencies.\n"
                    return Self.complete(url: url, context: context + cue, stableContext: stableContext, prefix: prefix,
                                         suffix: suffix, maxTokens: max(24, maxTokens), generation: generation,
                                         retryText: prefix, preview: nil, completion: completion)
                }
                if retryText == nil, out.isEmpty, maxTokens > 5 {
                    let joined = ChatCompletion.join(reply, after: prefix, cut: true)
                    if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       ChatCompletion.dropInvalidPreposition(joined, prefix: prefix).isEmpty {
                        let cue = "Continue with a place or event after 'at', not a day of the week or 'tomorrow'.\n"
                        return Self.complete(url: url, context: context + cue, stableContext: stableContext, prefix: prefix,
                                             suffix: suffix, maxTokens: max(24, maxTokens), generation: generation,
                                             retryText: prefix, preview: nil, completion: completion)
                    }
                }
                // A copied draft can leave room for only a pronoun or the beginning of a question.
                let newWord = prefix.last?.isWhitespace == true || out.first?.isWhitespace == true
                let shortStart = maxTokens <= Settings.mediumGenerationLimit && newWord && out.count <= 4 && out.last?.isLetter == true
                if retryText == nil, out.isEmpty || shortStart,
                   let rest = ChatCompletion.stripEcho(reply, prefix: prefix),
                   shortStart || rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // More tokens alone won't help when the model chose to stop after copying the entire draft.
                    // Move the marker past the word in the prompt. Always join against the real, unmodified text.
                    let repeatedQuestion = ChatCompletion.endsInQuestion(prefix) && rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let exact = prefix.last?.isLetter == true && reply.trimmingCharacters(in: .whitespacesAndNewlines) == prefix
                        && ChatCompletion.fragment(prefix) == nil
                    guard maxTokens < 48 || exact || repeatedQuestion else { return completion(out) }
                    let room = exact ? max(32, maxTokens) : min(64, max(maxTokens * 2, maxTokens + 24))
                    var cue = exact ? "Continue the writer's message with one short phrase about the same subject.\n" : ""
                    if repeatedQuestion {
                        cue = "The question is complete. Write only a new sentence in the first person giving the reason for asking.\n"
                    }
                    if debug { print("Core AI echo cut short \(reply.debugDescription), retrying with \(room) tokens") }
                    return Self.complete(url: url, context: context + cue, stableContext: stableContext, prefix: prefix,
                                         suffix: suffix, maxTokens: room, generation: generation,
                                         retryText: exact ? prefix + " " : prefix, preview: nil, completion: completion)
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
