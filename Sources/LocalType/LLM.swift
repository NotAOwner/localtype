import AppKit

/// Autocomplete and word choices share the on-device text model.
final class LLM {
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

    func complete(prefix: String, appName: String?, screen: String? = nil, preview: ((String) -> Void)? = nil,
                  completion: @escaping (String?) -> Void) {
        cancel()
        guard let url = ModelStore.inferenceURL else { return completion(nil) }
        // Context goes in as short bracketed lines before the text. Keep the most stable context first.
        // The person's style is part of the chat instructions (ChatCompletion.messages): as a line before the text,
        // models took "keep your sentences short" as an order to rewrite the text.
        var stable = ""
        if let appName { stable += "[Writing in \(appName)]\n" }
        if let screen, !screen.isEmpty {
            stable += "[On screen:\n\(screen)]\n"
            if let latest = ScreenContext.latestMessage(in: screen) {
                stable += "[Latest message on screen: \(latest)]\n"
            }
        }
        if Settings.useClipboard, let clip = NSPasteboard.general.string(forType: .string) {
            let c = clip.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
            if !c.isEmpty { stable += "[Clipboard: \(c.prefix(400))]\n" }
        }
        var dynamic = ""
        if Settings.recordWriting {
            let n = Int((Settings.personalization * 4).rounded())
            let ex = History.shared.relevant(to: prefix, limit: n)
            if !ex.isEmpty { dynamic += "[The user's own phrasing: " + ex.map { "\"\($0)\"" }.joined(separator: " ") + "]\n" }
        }
        dynamic += ChatCompletion.unfinishedWordHint(prefix) ?? ""
        let header = stable + dynamic
        let context = header.isEmpty ? "" : header + "\n"
        Self.complete(url: url, context: context, stableContext: stable.isEmpty ? nil : stable,
                      prefix: prefix, maxTokens: Settings.effectiveMaxTokens,
                      preview: preview, completion: completion)
    }

    static func complete(url: URL, context: String, stableContext: String? = nil, prefix: String, maxTokens: Int,
                         preview: ((String) -> Void)? = nil, completion: @escaping (String?) -> Void) {
        complete(url: url, context: context, stableContext: stableContext, prefix: prefix, maxTokens: maxTokens,
                 allowEchoRetry: true, preview: preview, completion: completion)
    }

    private static func complete(url: URL, context: String, stableContext: String?, prefix: String, maxTokens: Int,
                                 allowEchoRetry: Bool, preview: ((String) -> Void)?,
                                 completion: @escaping (String?) -> Void) {
        let messages = ChatCompletion.messages(context: context, text: prefix)
        let firstWord: ((String) -> Void)? = preview.map { preview in
            let recent = Set(prefix.split(whereSeparator: \.isWhitespace).suffix(32).map {
                $0.lowercased().filter { $0.isLetter || $0.isNumber }
            })
            return { reply in
                let word = reply.lowercased().filter { $0.isLetter || $0.isNumber }
                // A reply may start by echoing the user's text. Wait for the full reply in that case.
                guard !word.isEmpty, !reply.contains("["), !recent.contains(word) else { return }
                let candidate = ChatCompletion.finish(reply, cut: false, context: context, prefix: prefix)
                let wordOnly = candidate.reversed().drop(while: \.isPunctuation).reversed()
                if wordOnly.contains(where: \.isLetter) { preview(String(wordOnly)) }
            }
        }
        CoreAIEngine.shared.generate(url: url, messages: messages, maxTokens: maxTokens,
                                     request: .completion, stableContext: stableContext, preview: firstWord) { result in
            guard let result else { return completion(nil) }
            switch result {
            case .success(let reply):
                let out = ChatCompletion.finish(reply, cut: true, context: context, prefix: prefix)
                // If an echo used up the token budget and left no continuation, ask once more with more room.
                if allowEchoRetry, maxTokens < 48, out.isEmpty,
                   ChatCompletion.stripEcho(reply, prefix: prefix) != nil {
                    let room = min(64, max(maxTokens * 2, maxTokens + 24))
                    if debug { print("Core AI echo cut short \(reply.debugDescription), retrying with \(room) tokens") }
                    return Self.complete(url: url, context: context, stableContext: stableContext, prefix: prefix,
                                         maxTokens: room, allowEchoRetry: false, preview: nil, completion: completion)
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
