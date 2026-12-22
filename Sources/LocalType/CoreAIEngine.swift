import Darwin
import Foundation

/// Owns the LiteRT-LM engine on a serial queue. Only the text executor is enabled.
final class CoreAIEngine {
    static let shared = CoreAIEngine()
    private let queue = DispatchQueue(label: "localtype.coreai", qos: .userInitiated)
    private let lock = NSLock()
    private var generations: [Request: UInt64] = [:]
    private var active: (request: Request, generation: UInt64, cancel: () -> Void)?
    private var runtime: Runtime?
    private var engine: OpaquePointer?
    private var loadedURL: URL?

    enum Request { case completion, list }

    private func advance(_ request: Request) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let next = generations[request, default: 0] + 1
        generations[request] = next
        if let active, active.request == request {
            self.active = nil
            active.cancel()
        }
        return next
    }

    private func isCurrent(_ generation: UInt64, for request: Request) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generations[request] == generation
    }

    func cancel(_ request: Request) { _ = advance(request) }

    func unload() {
        cancel(.completion)
        cancel(.list)
        queue.async { self.close() }
    }

    func shutdown() {
        cancel(.completion)
        cancel(.list)
        queue.sync { close() }
    }

    private func close() {
        runtime?.resetPromptCache()
        if let engine { runtime?.deleteEngine(engine) }
        engine = nil
        loadedURL = nil
    }

    func preload(_ url: URL, autocomplete: [[String: String]]? = nil, maxTokens: Int = 12,
                 completion: @escaping (Error?) -> Void) {
        lock.lock()
        let previous = generations[.completion]
        lock.unlock()
        queue.async {
            do {
                let alreadyLoaded = self.loadedURL == url
                let (runtime, engine) = try self.load(url)
                self.lock.lock()
                let idle = self.generations[.completion] == previous
                self.lock.unlock()
                if !alreadyLoaded && idle {
                    if let autocomplete, Self.canCachePrompt(for: url),
                       runtime.prepareAutocomplete(engine, messages: autocomplete, maxTokens: maxTokens) {
                        return completion(nil)
                    }
                    // Warm other Core AI models without relying on a particular prompt template.
                    let messages = [["role": "user", "content": "Finish this sentence in a few words: Thank you for"]]
                    _ = try? runtime.generate(engine, messages: messages, maxTokens: 1, preview: nil) { start, _ in
                        try start()
                        return true
                    } finished: {}
                }
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    private static func canCachePrompt(for url: URL) -> Bool {
        ModelStore.catalog.contains { $0.file == url.lastPathComponent }
    }

    func generate(url: URL, messages: [[String: String]], maxTokens: Int, request: Request,
                  preview: ((String) -> Void)? = nil, completion: @escaping (Result<String, Error>?) -> Void) {
        let generation = advance(request)
        queue.async {
            guard self.isCurrent(generation, for: request) else { return completion(nil) }
            let result = Result {
                let (runtime, engine) = try self.load(url)
                guard self.isCurrent(generation, for: request) else { return "" }
                return try runtime.generate(engine, messages: messages, maxTokens: maxTokens,
                                            usePromptCache: request == .completion && Self.canCachePrompt(for: url),
                                            preview: preview) { start, cancel in
                    self.lock.lock()
                    defer { self.lock.unlock() }
                    guard self.generations[request] == generation else { return false }
                    try start()
                    self.active = (request, generation, cancel)
                    return true
                } finished: {
                    self.lock.lock()
                    if self.active?.request == request, self.active?.generation == generation { self.active = nil }
                    self.lock.unlock()
                }
            }
            completion(self.isCurrent(generation, for: request) ? result : nil)
        }
    }

    func validateModel(_ url: URL) throws {
        try queue.sync {
            let runtime = try self.runtime ?? Runtime()
            self.runtime = runtime
            try runtime.checkTextBackend(url)
        }
    }

    private func load(_ url: URL) throws -> (Runtime, OpaquePointer) {
        let runtime = try self.runtime ?? Runtime()
        self.runtime = runtime
        if let engine, loadedURL == url { return (runtime, engine) }
        close()
        let cache = AppPaths.support.appendingPathComponent("Core AI Cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let engine = try runtime.open(url, cache: cache)
        self.engine = engine
        loadedURL = url
        return (runtime, engine)
    }

    /// The published LiteRT-LM C API. Swift's wrapper for this runtime does not expose Core AI.
    private final class Runtime {
        typealias Handle = OpaquePointer?
        typealias CString = UnsafePointer<CChar>?
        typealias Out = UnsafeMutablePointer<Handle>?
        typealias Make = @convention(c) (Out) -> Int32
        typealias Destroy = @convention(c) (Handle) -> Void
        typealias SetString = @convention(c) (Handle, CString) -> Int32
        typealias SetInt = @convention(c) (Handle, Int32) -> Int32
        typealias SetHandle = @convention(c) (Handle, Handle) -> Int32
        typealias StreamCallback = @convention(c) (UnsafeMutableRawPointer?, Handle) -> Void
        typealias ChunkString = @convention(c) (Handle, UnsafeMutablePointer<CString>?) -> Int32
        typealias Start = (() throws -> Void, @escaping () -> Void) throws -> Bool
        private struct PromptCache {
            let messages: [[String: String]]
            let maxTokens: Int
            let renderer: OpaquePointer
            let session: OpaquePointer
            let preface: String
        }
        private var cachedPrompt: PromptCache?
        private var canCache = true

        private let library: UnsafeMutableRawPointer
        private let directory: URL
        private let lastError: @convention(c) () -> CString
        private let openModel: @convention(c) (CString, Out) -> Int32
        private let closeModel: Destroy
        private let textBackends: @convention(c) (Handle, Int32, UnsafeMutablePointer<Int32>?, Int, UnsafeMutablePointer<Int>?) -> Int32
        private let makeSettings: @convention(c) (CString, CString, CString, CString, Out) -> Int32
        private let deleteSettings: Destroy
        private let setDispatch: SetString
        private let setCache: SetString
        private let setContext: SetInt
        private let makeEngine: @convention(c) (Handle, Out) -> Int32
        let deleteEngine: Destroy
        private let makeConfig: Make
        private let deleteConfig: Destroy
        private let setSystem: SetString
        private let setHistory: SetString
        private let makeThinking: Make
        private let deleteThinking: Destroy
        private let enableThinking: @convention(c) (Handle, Bool) -> Int32
        private let setThinking: SetHandle
        private let makeConversation: @convention(c) (Handle, Handle, Out) -> Int32
        private let deleteConversation: Destroy
        private let makeOptions: Make
        private let deleteOptions: Destroy
        private let setOutputLimit: SetInt
        private let renderPreface: ChunkString
        private let renderMessage: @convention(c) (Handle, CString, UnsafeMutablePointer<CString>?) -> Int32
        private let makeSessionConfig: Make
        private let deleteSessionConfig: Destroy
        private let applySessionTemplate: @convention(c) (Handle, Bool) -> Int32
        private let setSessionOutput: SetInt
        private let makeSession: @convention(c) (Handle, Handle, Out) -> Int32
        private let deleteSession: Destroy
        private let cloneSession: @convention(c) (Handle, Out) -> Int32
        private let makeInput: @convention(c) (Int32, UnsafeRawPointer?, Int, Out) -> Int32
        private let deleteInput: Destroy
        private let prefillSession: @convention(c) (Handle, UnsafePointer<Handle>?, Int) -> Int32
        private let decodeSession: @convention(c) (Handle, StreamCallback, UnsafeMutableRawPointer?) -> Int32
        private let cancelSession: @convention(c) (Handle) -> Int32
        private let sendStream: @convention(c) (Handle, CString, CString, Handle, StreamCallback, UnsafeMutableRawPointer?) -> Int32
        private let cancelStream: @convention(c) (Handle) -> Int32
        private let chunkText: ChunkString
        private let chunkError: ChunkString
        private let chunkFinal: @convention(c) (Handle, UnsafeMutablePointer<Bool>?) -> Int32

        init() throws {
            #if arch(arm64)
            guard #available(macOS 27, *) else { throw Failure("Core AI requires macOS 27 or later.") }
            #else
            throw Failure("Core AI requires Apple silicon.")
            #endif
            guard let directory = Bundle.main.privateFrameworksURL,
                  FileManager.default.isReadableFile(atPath: directory.appendingPathComponent("libLiteRtDispatch_AppleCoreAI.dylib").path) else {
                throw Failure("The bundled Apple Core AI dispatch library is missing.")
            }
            self.directory = directory
            guard let handle = dlopen(directory.appendingPathComponent("liblitert-lm.dylib").path, RTLD_NOW | RTLD_LOCAL) else {
                throw Failure("Couldn’t load the bundled LiteRT-LM runtime.")
            }
            library = handle
            func bind<T>(_ name: String) throws -> T {
                guard let address = dlsym(handle, "litert_lm_" + name) else {
                    throw Failure("The bundled LiteRT-LM runtime is missing \(name).")
                }
                return unsafeBitCast(address, to: T.self)
            }
            do {
                lastError = try bind("get_last_error_message")
                openModel = try bind("loaded_file_create")
                closeModel = try bind("loaded_file_delete")
                textBackends = try bind("loaded_file_modality_supported_backends")
                makeSettings = try bind("engine_settings_create")
                deleteSettings = try bind("engine_settings_delete")
                setDispatch = try bind("engine_settings_set_litert_dispatch_lib_dir")
                setCache = try bind("engine_settings_set_cache_dir")
                setContext = try bind("engine_settings_set_max_num_tokens")
                makeEngine = try bind("engine_create")
                deleteEngine = try bind("engine_delete")
                makeConfig = try bind("conversation_config_create")
                deleteConfig = try bind("conversation_config_delete")
                setSystem = try bind("conversation_config_set_system_message")
                setHistory = try bind("conversation_config_set_messages")
                makeThinking = try bind("thinking_config_create")
                deleteThinking = try bind("thinking_config_delete")
                enableThinking = try bind("thinking_config_set_enable_thinking")
                setThinking = try bind("conversation_config_set_thinking_config")
                makeConversation = try bind("conversation_create")
                deleteConversation = try bind("conversation_delete")
                makeOptions = try bind("conversation_optional_args_create")
                deleteOptions = try bind("conversation_optional_args_delete")
                setOutputLimit = try bind("conversation_optional_args_set_max_output_tokens")
                renderPreface = try bind("conversation_render_preface_to_string")
                renderMessage = try bind("conversation_render_message_to_string")
                makeSessionConfig = try bind("session_config_create")
                deleteSessionConfig = try bind("session_config_delete")
                applySessionTemplate = try bind("session_config_set_apply_prompt_template")
                setSessionOutput = try bind("session_config_set_max_output_tokens")
                makeSession = try bind("engine_create_session")
                deleteSession = try bind("session_delete")
                cloneSession = try bind("session_clone")
                makeInput = try bind("input_data_create")
                deleteInput = try bind("input_data_delete")
                prefillSession = try bind("session_run_prefill")
                decodeSession = try bind("session_run_decode_async")
                cancelSession = try bind("session_cancel_process")
                sendStream = try bind("conversation_send_message_stream")
                cancelStream = try bind("conversation_cancel_process")
                chunkText = try bind("stream_chunk_get_text")
                chunkError = try bind("stream_chunk_get_error")
                chunkFinal = try bind("stream_chunk_is_final")
            } catch {
                dlclose(handle)
                throw error
            }
        }

        deinit { dlclose(library) }

        private func check(_ status: Int32, _ operation: String) throws {
            guard status == 0 else {
                let message = lastError().map { String(cString: $0) } ?? "status \(status)"
                throw Failure("\(operation): \(message)")
            }
        }

        private func make(_ operation: String, _ factory: (Out) -> Int32) throws -> OpaquePointer {
            var out: Handle = nil
            try check(factory(&out), operation)
            guard let out else { throw Failure("\(operation) returned no handle.") }
            return out
        }

        func checkTextBackend(_ url: URL) throws {
            let model = try make("Read model metadata") { openModel(url.path, $0) }
            defer { closeModel(model) }
            // LiteRT-LM C API enums: text modality = 0, NPU backend = 3.
            var backends = [Int32](repeating: 0, count: 3)
            var count = 0
            let status = backends.withUnsafeMutableBufferPointer { textBackends(model, 0, $0.baseAddress, $0.count, &count) }
            try check(status, "Read text backends")
            guard backends.prefix(count).contains(3) else {
                throw Failure("Choose a model compiled for Apple Core AI.")
            }
        }

        func open(_ url: URL, cache: URL) throws -> OpaquePointer {
            try checkTextBackend(url)
            let settings = try make("Configure Neural Engine") { makeSettings(url.path, "npu", nil, nil, $0) }
            defer { deleteSettings(settings) }
            try check(setDispatch(settings, directory.path), "Set Core AI dispatch")
            try check(setCache(settings, cache.path), "Set Core AI cache")
            try check(setContext(settings, 4096), "Set context length")
            return try make("Load model on the Neural Engine") { makeEngine(settings, $0) }
        }

        private struct Message: Encodable {
            struct Part: Encodable {
                let type = "text"
                let text: String
            }
            let role: String
            let content: [Part]

            init(_ values: [String: String]) {
                role = values["role"] ?? "user"
                content = [Part(text: values["content"] ?? "")]
            }
        }

        private func json<T: Encodable>(_ value: T) throws -> String {
            String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        }

        private func conversation(_ engine: OpaquePointer, messages: [[String: String]]) throws -> OpaquePointer {
            let turns = messages.map(Message.init)
            let config = try make("Create conversation settings", makeConfig)
            defer { deleteConfig(config) }
            let thinking = try make("Create thinking settings", makeThinking)
            defer { deleteThinking(thinking) }
            try check(enableThinking(thinking, false), "Disable thinking")
            try check(setThinking(config, thinking), "Set thinking options")
            if let system = turns.first, system.role == "system" {
                try check(setSystem(config, try json(system.content)), "Set system instructions")
            }
            let history = turns.filter { $0.role != "system" }
            if !history.isEmpty {
                try check(setHistory(config, try json(history)), "Set conversation examples")
            }
            return try make("Create conversation") { makeConversation(engine, config, $0) }
        }

        func resetPromptCache() {
            discardPrompt()
            canCache = true
        }

        private func discardPrompt() {
            if let cachedPrompt {
                deleteSession(cachedPrompt.session)
                deleteConversation(cachedPrompt.renderer)
            }
            cachedPrompt = nil
        }

        private func prefill(_ session: OpaquePointer, text: String) throws {
            // LiteRT-LM C API input type TEXT = 0. Pass the UTF-8 byte length, excluding the terminator.
            let input = try text.withCString { chars in
                try make("Create text input") { makeInput(0, chars, text.utf8.count, $0) }
            }
            defer { deleteInput(input) }
            var value: Handle = input
            try check(prefillSession(session, &value, 1), "Prefill text")
        }

        func prepareAutocomplete(_ engine: OpaquePointer, messages: [[String: String]], maxTokens: Int) -> Bool {
            let prefix = Array(messages.dropLast())
            guard canCache, !prefix.isEmpty else { return false }
            if let cachedPrompt, cachedPrompt.messages == prefix, cachedPrompt.maxTokens == maxTokens { return true }
            discardPrompt()
            do {
                let renderer = try conversation(engine, messages: prefix)
                var session: Handle = nil
                defer {
                    if cachedPrompt == nil {
                        if let session { deleteSession(session) }
                        deleteConversation(renderer)
                    }
                }
                var rendered: CString = nil
                try check(renderPreface(renderer, &rendered), "Render autocomplete examples")
                guard let rendered else { return false }
                let preface = String(cString: rendered)
                // The next Gemma turn starts with a special token. Split only at that token boundary.
                guard preface.hasSuffix("<turn|>\n") else { return false }
                let config = try make("Create autocomplete session settings", makeSessionConfig)
                defer { deleteSessionConfig(config) }
                try check(applySessionTemplate(config, false), "Use rendered prompt")
                try check(setSessionOutput(config, Int32(maxTokens)), "Set autocomplete output length")
                let base = try make("Create autocomplete session") { makeSession(engine, config, $0) }
                session = base
                try prefill(base, text: preface)
                cachedPrompt = PromptCache(messages: prefix, maxTokens: maxTokens, renderer: renderer, session: base, preface: preface)
                return true
            } catch {
                canCache = false
                if LLM.debug { print("Core AI prompt cache: \(error.localizedDescription)") }
                return false
            }
        }

        private func preparedSession(_ cached: PromptCache, input: String) throws -> Handle {
            var rendered: CString = nil
            try check(renderMessage(cached.renderer, input, &rendered), "Render autocomplete input")
            guard let rendered else { return nil }
            let prompt = String(cString: rendered)
            guard prompt.hasPrefix(cached.preface) else { return nil }
            let suffix = String(prompt.dropFirst(cached.preface.count))
            guard suffix.hasPrefix("<|turn>user\n") else { return nil }
            let session = try make("Clone autocomplete session") { cloneSession(cached.session, $0) }
            do {
                try prefill(session, text: suffix)
                return session
            } catch {
                deleteSession(session)
                throw error
            }
        }

        func generate(_ engine: OpaquePointer, messages: [[String: String]], maxTokens: Int,
                      usePromptCache: Bool = false, preview: ((String) -> Void)?, start: Start,
                      finished: () -> Void) throws -> String {
            guard let user = messages.last else { return "" }
            let input = try json(Message(user))
            if usePromptCache, prepareAutocomplete(engine, messages: messages, maxTokens: maxTokens), let cachedPrompt {
                let session: Handle
                do {
                    session = try preparedSession(cachedPrompt, input: input)
                } catch {
                    discardPrompt()
                    canCache = false
                    session = nil
                    if LLM.debug { print("Core AI prompt cache: \(error.localizedDescription)") }
                }
                if let session {
                    return try stream(jsonChunks: false, preview: preview, start: start, finished: finished,
                                      delete: { deleteSession(session) }, cancel: { [self] in _ = cancelSession(session) }) {
                        self.decodeSession(session, $0, $1)
                    }
                }
            }

            let options = try make("Create output options", makeOptions)
            defer { deleteOptions(options) }
            try check(setOutputLimit(options, Int32(maxTokens)), "Set output length")
            let conversation = try conversation(engine, messages: Array(messages.dropLast()))
            return try stream(jsonChunks: true, preview: preview, start: start, finished: finished,
                              delete: { deleteConversation(conversation) }, cancel: { [self] in _ = cancelStream(conversation) }) {
                self.sendStream(conversation, input, nil, options, $0, $1)
            }
        }

        private func stream(jsonChunks: Bool, preview: ((String) -> Void)?, start: Start, finished: () -> Void,
                            delete: () -> Void, cancel: @escaping () -> Void,
                            send: @escaping (StreamCallback, UnsafeMutableRawPointer) -> Int32) throws -> String {
            let stream = Stream(runtime: self, jsonChunks: jsonChunks, preview: preview)
            let context = Unmanaged.passRetained(stream)
            defer {
                finished()
                delete()
                context.release()
            }
            let started = try start({
                let status = send({ context, chunk in
                    guard let context else { return }
                    Unmanaged<Stream>.fromOpaque(context).takeUnretainedValue().receive(chunk)
                }, context.toOpaque())
                try check(status, "Generate text")
            }, cancel)
            return started ? try stream.wait() : ""
        }

        private final class Stream {
            private let runtime: Runtime
            private let jsonChunks: Bool
            private let condition = NSCondition()
            private var preview: ((String) -> Void)?
            private var text = ""
            private var final = false
            private var error: Failure?

            init(runtime: Runtime, jsonChunks: Bool, preview: ((String) -> Void)?) {
                self.runtime = runtime
                self.jsonChunks = jsonChunks
                self.preview = preview
            }

            func receive(_ chunk: Handle) {
                var chunkError: CString = nil
                var chunkText: CString = nil
                var last = false
                _ = runtime.chunkError(chunk, &chunkError)
                _ = runtime.chunkText(chunk, &chunkText)
                _ = runtime.chunkFinal(chunk, &last)

                condition.lock()
                defer { condition.unlock() }
                if let chunkError { error = Failure(String(cString: chunkError)) }
                if let chunkText {
                    let chunk = String(cString: chunkText)
                    if jsonChunks {
                        let message = try? JSONSerialization.jsonObject(with: Data(chunk.utf8)) as? [String: Any]
                        let parts = message?["content"] as? [[String: Any]]
                        text += parts?.filter { ($0["type"] as? String) == "text" }
                            .compactMap { $0["text"] as? String }.joined() ?? ""
                    } else {
                        text += chunk
                    }
                }
                if last || error != nil { final = true }
                condition.signal()
            }

            func wait() throws -> String {
                condition.lock()
                defer { condition.unlock() }
                while !final {
                    if let preview, let boundary = text.drop(while: \.isWhitespace).firstIndex(where: \.isWhitespace) {
                        let word = String(text[..<boundary])
                        self.preview = nil
                        condition.unlock()
                        preview(word)
                        condition.lock()
                    }
                    if !final { condition.wait() }
                }
                if let error { throw error }
                return text
            }
        }
    }

    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
