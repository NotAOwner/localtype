import Darwin
import Foundation

/// Fixed-capacity LRU cache of system-prompt sessions keyed by `maxTokens`.
/// Changing `system` clears all entries; a failed creation leaves existing entries intact.
struct SystemSessionCache<Session> {
    let capacity: Int
    private(set) var systemPrompt: String?
    private var entries: [Int: Session] = [:]
    private(set) var order: [Int] = []

    init(capacity: Int = 3) { self.capacity = max(1, capacity) }

    var count: Int { entries.count }

    mutating func get(system: String, maxTokens: Int,
                      create: () throws -> Session,
                      delete: (Session) -> Void,
                      onEvict: ((Int) -> Void)? = nil,
                      onPromptChange: (() -> Void)? = nil) throws -> Session {
        if systemPrompt != system {
            clear(delete: delete)
            onPromptChange?()
            systemPrompt = system
        }
        if let cached = entries[maxTokens] {
            order.removeAll { $0 == maxTokens }
            order.append(maxTokens)
            return cached
        }
        let created = try create()
        if order.count >= capacity {
            let evicted = order.removeFirst()
            if let old = entries.removeValue(forKey: evicted) { delete(old) }
            onEvict?(evicted)
        }
        entries[maxTokens] = created
        order.append(maxTokens)
        return created
    }

    mutating func clear(delete: (Session) -> Void) {
        for key in order {
            if let session = entries.removeValue(forKey: key) { delete(session) }
        }
        entries.removeAll()
        order.removeAll()
        systemPrompt = nil
    }
}

/// Owns the LiteRT-LM engine on a serial queue. Only the text executor is enabled.
final class CoreAIEngine {
    /// Serializes a request's C cancellation callback against session teardown without blocking `CoreAIEngine.lock`.
    private final class CancelGate {
        private let lock = NSLock()
        private var cancelFn: (() -> Void)?
        private var cancelled = false

        func arm(_ cancel: @escaping () -> Void) -> Bool {
            lock.lock()
            if cancelled {
                lock.unlock()
                cancel()
                return false
            }
            cancelFn = cancel
            lock.unlock()
            return true
        }

        func trigger() {
            lock.lock()
            cancelled = true
            let fn = cancelFn
            cancelFn = nil
            fn?()
            lock.unlock()
        }

        func disarm() {
            lock.lock()
            cancelFn = nil
            lock.unlock()
        }
    }

    static let shared = CoreAIEngine()
    private let queue = DispatchQueue(label: "localtype.coreai", qos: .userInitiated)
    private let cancelQueue = DispatchQueue(label: "localtype.coreai.cancel", qos: .userInitiated)
    private let lock = NSLock()
    private var generations: [Request: UInt64] = [:]
    private var active: (request: Request, generation: UInt64, gate: CancelGate)?
    private var runtime: Runtime?
    private var engine: OpaquePointer?
    private var loadedURL: URL?
    private var sessionCache = SystemSessionCache<Runtime.CachedSystemSession>(capacity: 3)
    private var cachedContextSession: Runtime.CachedContextSession?
    private var lastStableContext: String?
    private var idleWork: DispatchWorkItem?
    private static let idleTimeout: TimeInterval = 10 * 60
    private static let minCachedContextChars = 120

    enum Request { case completion, list }

    /// Reserve one generation for the original request and any retry. A retry must never cancel newer typing.
    func advance(_ request: Request) -> UInt64 {
        let gateToCancel: CancelGate?
        let next: UInt64
        lock.lock()
        next = generations[request, default: 0] + 1
        generations[request] = next
        if let active, active.request == request {
            self.active = nil
            gateToCancel = active.gate
        } else {
            gateToCancel = nil
        }
        lock.unlock()
        if let gateToCancel {
            cancelQueue.async { gateToCancel.trigger() }
        }
        return next
    }

    /// Drops cached screen/clipboard KV context immediately on focus, privacy, or settings changes.
    func clearContextCache() {
        queue.async { self.dropContextSession() }
    }

    private func dropContextSession() {
        lastStableContext = nil
        if let cachedContextSession { runtime?.deleteSession(cachedContextSession.session) }
        cachedContextSession = nil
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
        idleWork?.cancel()
        idleWork = nil
        dropContextSession()
        sessionCache.clear { self.runtime?.deleteSession($0.session) }
        if let engine { runtime?.deleteEngine(engine) }
        engine = nil
        loadedURL = nil
    }

    private func scheduleIdleUnload() {
        idleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let busy = self.active != nil
            self.lock.unlock()
            if !busy { self.close() }
        }
        idleWork = work
        queue.asyncAfter(deadline: .now() + Self.idleTimeout, execute: work)
    }

    private func makeLifecycle(request: Request, expectedGeneration: UInt64?)
        -> (begin: (() throws -> Void, @escaping () -> Void) throws -> Bool, finished: () -> Void) {
        let gate = CancelGate()
        let activeGen = expectedGeneration ?? 0
        let begin: (() throws -> Void, @escaping () -> Void) throws -> Bool = { start, cancel in
            self.lock.lock()
            guard self.generations[request] == expectedGeneration else {
                self.lock.unlock()
                return false
            }
            self.active = (request, activeGen, gate)
            self.lock.unlock()
            try start()
            return gate.arm(cancel)
        }
        let finished: () -> Void = {
            self.lock.lock()
            if self.active?.request == request, self.active?.gate === gate { self.active = nil }
            self.lock.unlock()
            gate.disarm()
        }
        return (begin, finished)
    }

    func preload(_ url: URL, completion: @escaping (Error?) -> Void) {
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
                    // Warm the completion system-prompt KV cache and decoder while remaining immediately cancellable.
                    let system = ChatCompletion.systemPrompt()
                    let maxTokens = Settings.effectiveMaxTokens
                    let lifecycle = self.makeLifecycle(request: .completion, expectedGeneration: previous)
                    if let cached = try? self.systemSession(runtime: runtime, engine: engine, system: system, maxTokens: maxTokens) {
                        _ = try? runtime.generateCached(cached, userText: "Continue the writer's text at ‸:\nThank you for‸",
                                                        preview: nil, start: lifecycle.begin, finished: lifecycle.finished)
                    } else {
                        let messages = [["role": "user", "content": "Finish this sentence in a few words: Thank you for"]]
                        _ = try? runtime.generate(engine, messages: messages, maxTokens: 1, preview: nil,
                                                  start: lifecycle.begin, finished: lifecycle.finished)
                    }
                }
                self.scheduleIdleUnload()
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    private func systemSession(runtime: Runtime, engine: OpaquePointer, system: String, maxTokens: Int) throws -> Runtime.CachedSystemSession {
        try sessionCache.get(
            system: system,
            maxTokens: maxTokens,
            create: { try runtime.createSystemSession(engine, system: system, maxTokens: maxTokens) },
            delete: { runtime.deleteSession($0.session) },
            onEvict: { evicted in
                if let oldCtx = self.cachedContextSession, oldCtx.maxTokens == evicted {
                    runtime.deleteSession(oldCtx.session)
                    self.cachedContextSession = nil
                }
            },
            onPromptChange: {
                if let oldCtx = self.cachedContextSession {
                    runtime.deleteSession(oldCtx.session)
                    self.cachedContextSession = nil
                }
            }
        )
    }

    private func contextSession(runtime: Runtime, base: Runtime.CachedSystemSession,
                                stableContext: String) throws -> Runtime.CachedContextSession {
        if let cached = cachedContextSession,
           cached.system == base.system, cached.maxTokens == base.maxTokens, cached.stableContext == stableContext {
            return cached
        }
        if let old = cachedContextSession {
            runtime.deleteSession(old.session)
            cachedContextSession = nil
        }
        let created = try runtime.createContextSession(from: base, stableContext: stableContext)
        cachedContextSession = created
        return created
    }

    func generate(url: URL, messages: [[String: String]], maxTokens: Int, request: Request, generation: UInt64? = nil,
                  stableContext: String? = nil, preview: ((String) -> Void)? = nil,
                  completion: @escaping (Result<String, Error>?) -> Void) {
        let generation = generation ?? advance(request)
        queue.async {
            guard self.isCurrent(generation, for: request) else { return completion(nil) }
            let result = Result {
                let (runtime, engine) = try self.load(url)
                guard self.isCurrent(generation, for: request) else { return "" }
                let (begin, end) = self.makeLifecycle(request: request, expectedGeneration: generation)
                // Reuse the prefilled system-prompt KV cache (and stable screen/app context when present) via session cloning.
                if request == .completion, messages.count == 2,
                   messages[0]["role"] == "system", messages[1]["role"] == "user",
                   let system = messages[0]["content"], let userText = messages[1]["content"],
                   let base = try? self.systemSession(runtime: runtime, engine: engine, system: system, maxTokens: maxTokens) {
                    guard self.isCurrent(generation, for: request) else { return "" }
                    // Only cache large stable context (e.g. screen OCR) after seeing it repeat, so single-shot
                    // requests and tiny headers never pay for a second NPU prefill chunk.
                    if let stableContext, stableContext.count >= Self.minCachedContextChars, stableContext.count <= 1500,
                       userText.hasPrefix(stableContext) {
                        if let existing = self.cachedContextSession, existing.stableContext != stableContext {
                            runtime.deleteSession(existing.session)
                            self.cachedContextSession = nil
                        }
                        let repeated = self.lastStableContext == stableContext
                        self.lastStableContext = stableContext
                        if repeated,
                           let ctx = try? self.contextSession(runtime: runtime, base: base, stableContext: stableContext) {
                            guard self.isCurrent(generation, for: request) else { return "" }
                            let tail = String(userText.dropFirst(stableContext.count))
                            return try runtime.generateFromContext(ctx, tailText: tail, preview: preview,
                                                                   start: begin, finished: end)
                        }
                    } else {
                        self.dropContextSession()
                    }
                    return try runtime.generateCached(base, userText: userText, preview: preview, start: begin, finished: end)
                }
                if request == .completion { self.dropContextSession() }
                return try runtime.generate(engine, messages: messages, maxTokens: maxTokens, preview: preview,
                                            start: begin, finished: end)
            }
            self.scheduleIdleUnload()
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
        idleWork?.cancel()
        idleWork = nil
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

        struct CachedSystemSession {
            let system: String
            let maxTokens: Int
            let session: OpaquePointer
            let userPrefix: String
            let userSuffix: String
        }

        struct CachedContextSession {
            let system: String
            let maxTokens: Int
            let stableContext: String
            let session: OpaquePointer
            let userSuffix: String
        }

        private let library: UnsafeMutableRawPointer
        private let directory: URL
        private let lastError: @convention(c) () -> CString
        private let openModel: @convention(c) (CString, Out) -> Int32
        private let closeModel: Destroy
        private let textBackends: @convention(c) (Handle, Int32, UnsafeMutablePointer<Int32>?, Int, UnsafeMutablePointer<Int>?) -> Int32
        private let hasSpeculative: @convention(c) (Handle, UnsafeMutablePointer<Bool>?) -> Int32
        private let makeSettings: @convention(c) (CString, CString, CString, CString, Out) -> Int32
        private let deleteSettings: Destroy
        private let setDispatch: SetString
        private let setCache: SetString
        private let setContext: SetInt
        private let makeSpeculative: Make
        private let deleteSpeculative: Destroy
        private let setSpeculativeMode: SetInt
        private let setEngineSpeculative: SetHandle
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
        private let renderPreface: @convention(c) (Handle, UnsafeMutablePointer<CString>?) -> Int32
        private let renderMessage: @convention(c) (Handle, CString, UnsafeMutablePointer<CString>?) -> Int32
        private let makeOptions: Make
        private let deleteOptions: Destroy
        private let setOutputLimit: SetInt
        private let sendStream: @convention(c) (Handle, CString, CString, Handle, StreamCallback, UnsafeMutableRawPointer?) -> Int32
        private let cancelStream: @convention(c) (Handle) -> Int32
        private let makeSessionConfig: Make
        private let deleteSessionConfig: Destroy
        private let setApplyTemplate: @convention(c) (Handle, Bool) -> Int32
        private let setSessionMaxTokens: SetInt
        private let makeSession: @convention(c) (Handle, Handle, Out) -> Int32
        private let cloneSession: @convention(c) (Handle, Out) -> Int32
        let deleteSession: Destroy
        private let cancelSession: @convention(c) (Handle) -> Int32
        private let makeInputData: @convention(c) (Int32, UnsafeRawPointer?, Int, Out) -> Int32
        private let deleteInputData: Destroy
        private let runPrefill: @convention(c) (Handle, UnsafePointer<Handle>?, Int) -> Int32
        private let runDecodeAsync: @convention(c) (Handle, StreamCallback, UnsafeMutableRawPointer?) -> Int32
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
                hasSpeculative = try bind("loaded_file_has_speculative_decoding_support")
                makeSettings = try bind("engine_settings_create")
                deleteSettings = try bind("engine_settings_delete")
                setDispatch = try bind("engine_settings_set_litert_dispatch_lib_dir")
                setCache = try bind("engine_settings_set_cache_dir")
                setContext = try bind("engine_settings_set_max_num_tokens")
                makeSpeculative = try bind("speculative_decoding_config_create")
                deleteSpeculative = try bind("speculative_decoding_config_delete")
                setSpeculativeMode = try bind("speculative_decoding_config_set_mode")
                setEngineSpeculative = try bind("engine_settings_set_speculative_decoding_config")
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
                renderPreface = try bind("conversation_render_preface_to_string")
                renderMessage = try bind("conversation_render_message_to_string")
                makeOptions = try bind("conversation_optional_args_create")
                deleteOptions = try bind("conversation_optional_args_delete")
                setOutputLimit = try bind("conversation_optional_args_set_max_output_tokens")
                sendStream = try bind("conversation_send_message_stream")
                cancelStream = try bind("conversation_cancel_process")
                makeSessionConfig = try bind("session_config_create")
                deleteSessionConfig = try bind("session_config_delete")
                setApplyTemplate = try bind("session_config_set_apply_prompt_template")
                setSessionMaxTokens = try bind("session_config_set_max_output_tokens")
                makeSession = try bind("engine_create_session")
                cloneSession = try bind("session_clone")
                deleteSession = try bind("session_delete")
                cancelSession = try bind("session_cancel_process")
                makeInputData = try bind("input_data_create")
                deleteInputData = try bind("input_data_delete")
                runPrefill = try bind("session_run_prefill")
                runDecodeAsync = try bind("session_run_decode_async")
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
            _ = try inspectModel(url)
        }

        private func inspectModel(_ url: URL) throws -> Bool {
            let model = try make("Read model metadata") { openModel(url.path, $0) }
            defer { closeModel(model) }
            // LiteRT-LM C API enums: text modality = 0, NPU backend = 3.
            var backends = [Int32](repeating: 0, count: 8)
            var count = 0
            let status = backends.withUnsafeMutableBufferPointer { textBackends(model, 0, $0.baseAddress, $0.count, &count) }
            try check(status, "Read text backends")
            guard backends.prefix(count).contains(3) else {
                throw Failure("Choose a model compiled for Apple Core AI.")
            }
            var speculative = false
            _ = hasSpeculative(model, &speculative)
            return speculative
        }

        func open(_ url: URL, cache: URL) throws -> OpaquePointer {
            let supportsSpeculative = try inspectModel(url)
            let settings = try make("Configure Neural Engine") { makeSettings(url.path, "npu", nil, nil, $0) }
            defer { deleteSettings(settings) }
            try check(setDispatch(settings, directory.path), "Set Core AI dispatch")
            try check(setCache(settings, cache.path), "Set Core AI cache")
            try check(setContext(settings, 4096), "Set context length")
            if supportsSpeculative {
                let spec = try make("Configure speculative decoding", makeSpeculative)
                defer { deleteSpeculative(spec) }
                // kLiteRtLmSpeculativeDecodingModeAdaptive = 2.
                try check(setSpeculativeMode(spec, 2), "Set speculative decoding mode")
                try check(setEngineSpeculative(settings, spec), "Enable speculative decoding")
            }
            return try make("Load model on the Neural Engine") { makeEngine(settings, $0) }
        }

        private func prefillText(_ session: OpaquePointer, _ text: String) throws {
            let bytes = Array(text.utf8)
            var input: Handle = nil
            try bytes.withUnsafeBytes { raw in
                try check(makeInputData(0, raw.baseAddress, raw.count, &input), "Create text input")
            }
            guard let input else { throw Failure("Create text input returned no handle.") }
            defer { deleteInputData(input) }
            let inputs: [Handle] = [input]
            try check(inputs.withUnsafeBufferPointer { runPrefill(session, $0.baseAddress, $0.count) }, "Prefill prompt")
        }

        func createSystemSession(_ engine: OpaquePointer, system: String, maxTokens: Int) throws -> CachedSystemSession {
            func json<T: Encodable>(_ value: T) throws -> String {
                String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
            }
            // Render the system preface and a sentinel user turn with the model's own Jinja template.
            let config = try make("Create conversation settings", makeConfig)
            defer { deleteConfig(config) }
            let thinking = try make("Create thinking settings", makeThinking)
            defer { deleteThinking(thinking) }
            try check(enableThinking(thinking, false), "Disable thinking")
            try check(setThinking(config, thinking), "Set thinking options")
            let systemParts = [Message.Part(text: system)]
            try check(setSystem(config, try json(systemParts)), "Set system instructions")
            let conversation = try make("Create template renderer") { makeConversation(engine, config, $0) }
            defer { deleteConversation(conversation) }

            var prefacePtr: CString = nil
            try check(renderPreface(conversation, &prefacePtr), "Render system preface")
            guard let prefacePtr else { throw Failure("Render system preface returned no text.") }
            let preface = String(cString: prefacePtr)

            let sentinel = "__LOCALTYPE_USER_SENTINEL__"
            let sampleUser = try json(Message(["role": "user", "content": sentinel]))
            var renderedPtr: CString = nil
            try check(renderMessage(conversation, sampleUser, &renderedPtr), "Render user turn template")
            guard let renderedPtr else { throw Failure("Render user turn template returned no text.") }
            let rendered = String(cString: renderedPtr)
            guard rendered.hasPrefix(preface) else { throw Failure("Unexpected rendered template prefix.") }
            let userTurn = String(rendered.dropFirst(preface.count))
            guard let range = userTurn.range(of: sentinel) else { throw Failure("Template missing user text placeholder.") }
            let userPrefix = String(userTurn[..<range.lowerBound])
            let userSuffix = String(userTurn[range.upperBound...])

            let sessionConfig = try make("Create session settings", makeSessionConfig)
            defer { deleteSessionConfig(sessionConfig) }
            try check(setApplyTemplate(sessionConfig, false), "Disable session prompt template")
            try check(setSessionMaxTokens(sessionConfig, Int32(maxTokens)), "Set session output length")
            let session = try make("Create cached session") { makeSession(engine, sessionConfig, $0) }
            do {
                try prefillText(session, preface)
                return CachedSystemSession(system: system, maxTokens: maxTokens, session: session,
                                           userPrefix: userPrefix, userSuffix: userSuffix)
            } catch {
                deleteSession(session)
                throw error
            }
        }

        func createContextSession(from base: CachedSystemSession, stableContext: String) throws -> CachedContextSession {
            let session = try make("Clone system session for context") { cloneSession(base.session, $0) }
            do {
                try prefillText(session, base.userPrefix + stableContext)
                return CachedContextSession(system: base.system, maxTokens: base.maxTokens,
                                            stableContext: stableContext, session: session, userSuffix: base.userSuffix)
            } catch {
                deleteSession(session)
                throw error
            }
        }

        func generateFromContext(_ cached: CachedContextSession, tailText: String, preview: ((String) -> Void)?,
                                 start: (() throws -> Void, @escaping () -> Void) throws -> Bool,
                                 finished: () -> Void) throws -> String {
            let session = try make("Clone context session") { cloneSession(cached.session, $0) }
            let stream = Stream(runtime: self, preview: preview, parseJSON: false)
            let context = Unmanaged.passRetained(stream)
            var started = false
            defer {
                finished()
                if started && !stream.sawFinalChunk { _ = cancelSession(session) }
                deleteSession(session)
                context.release()
            }
            try prefillText(session, tailText + cached.userSuffix)
            started = try start({
                let status = runDecodeAsync(session, { context, chunk in
                    guard let context else { return }
                    Unmanaged<Stream>.fromOpaque(context).takeUnretainedValue().receive(chunk)
                }, context.toOpaque())
                try check(status, "Decode text")
            }, { [self] in _ = cancelSession(session) })
            return started ? try stream.wait() : ""
        }

        func generateCached(_ cached: CachedSystemSession, userText: String, preview: ((String) -> Void)?,
                            start: (() throws -> Void, @escaping () -> Void) throws -> Bool,
                            finished: () -> Void) throws -> String {
            let session = try make("Clone cached session") { cloneSession(cached.session, $0) }
            let stream = Stream(runtime: self, preview: preview, parseJSON: false)
            let context = Unmanaged.passRetained(stream)
            var started = false
            defer {
                finished()
                if started && !stream.sawFinalChunk { _ = cancelSession(session) }
                deleteSession(session)
                context.release()
            }
            try prefillText(session, cached.userPrefix + userText + cached.userSuffix)
            started = try start({
                let status = runDecodeAsync(session, { context, chunk in
                    guard let context else { return }
                    Unmanaged<Stream>.fromOpaque(context).takeUnretainedValue().receive(chunk)
                }, context.toOpaque())
                try check(status, "Decode text")
            }, { [self] in _ = cancelSession(session) })
            return started ? try stream.wait() : ""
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

        func generate(_ engine: OpaquePointer, messages: [[String: String]], maxTokens: Int,
                      preview: ((String) -> Void)?, start: (() throws -> Void, @escaping () -> Void) throws -> Bool,
                      finished: () -> Void) throws -> String {
            func json<T: Encodable>(_ value: T) throws -> String {
                String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
            }
            let messages = messages.map(Message.init)
            guard let user = messages.last else { return "" }
            let config = try make("Create conversation settings", makeConfig)
            defer { deleteConfig(config) }
            let thinking = try make("Create thinking settings", makeThinking)
            defer { deleteThinking(thinking) }
            try check(enableThinking(thinking, false), "Disable thinking")
            try check(setThinking(config, thinking), "Set thinking options")
            if let system = messages.first, system.role == "system" {
                try check(setSystem(config, try json(system.content)), "Set system instructions")
            }
            let history = messages.dropLast().filter { $0.role != "system" }
            if !history.isEmpty {
                try check(setHistory(config, try json(history)), "Set conversation examples")
            }
            let conversation = try make("Create conversation") { makeConversation(engine, config, $0) }
            let stream = Stream(runtime: self, preview: preview)
            let context = Unmanaged.passRetained(stream)
            var started = false
            defer {
                finished()
                if started && !stream.sawFinalChunk { _ = cancelStream(conversation) }
                deleteConversation(conversation)
                context.release()
            }
            let options = try make("Create output options", makeOptions)
            defer { deleteOptions(options) }
            try check(setOutputLimit(options, Int32(maxTokens)), "Set output length")
            let input = try json(user)
            started = try start({
                let status = sendStream(conversation, input, nil, options, { context, chunk in
                    guard let context else { return }
                    Unmanaged<Stream>.fromOpaque(context).takeUnretainedValue().receive(chunk)
                }, context.toOpaque())
                try check(status, "Generate text")
            }, { [self] in _ = cancelStream(conversation) })
            return started ? try stream.wait() : ""
        }

        private final class Stream {
            private let runtime: Runtime
            private let buffer: StreamBuffer

            init(runtime: Runtime, preview: ((String) -> Void)?, parseJSON: Bool = true) {
                self.runtime = runtime
                self.buffer = StreamBuffer(preview: preview, parseJSON: parseJSON)
            }

            func receive(_ chunk: Handle) {
                var chunkError: CString = nil
                var chunkText: CString = nil
                var last = false
                _ = runtime.chunkError(chunk, &chunkError)
                _ = runtime.chunkText(chunk, &chunkText)
                _ = runtime.chunkFinal(chunk, &last)
                buffer.append(text: chunkText.map { String(cString: $0) },
                              error: chunkError.map { String(cString: $0) },
                              isFinal: last)
            }

            var sawFinalChunk: Bool { buffer.sawFinalChunk }

            func wait() throws -> String {
                try buffer.wait()
            }
        }
    }

    /// Thread-safe stream accumulator used by the LiteRT-LM runtime; exposed internally for unit testing.
    final class StreamBuffer {
        private let condition = NSCondition()
        private let parseJSON: Bool
        private var preview: ((String) -> Void)?
        private var text = ""
        private var final = false
        private var sawFinal = false
        private var error: Failure?

        var sawFinalChunk: Bool {
            condition.lock()
            defer { condition.unlock() }
            return sawFinal
        }

        init(preview: ((String) -> Void)?, parseJSON: Bool = true) {
            self.preview = preview
            self.parseJSON = parseJSON
        }

        func append(text raw: String?, error errorMessage: String? = nil, isFinal: Bool = false) {
            condition.lock()
            defer { condition.unlock() }
            if let errorMessage, error == nil { error = Failure(errorMessage) }
            if let raw {
                if parseJSON {
                    let data = Data(raw.utf8)
                    let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    let parts = message?["content"] as? [[String: Any]]
                    text += parts?.filter { ($0["type"] as? String) == "text" }
                        .compactMap { $0["text"] as? String }.joined() ?? ""
                } else {
                    text += raw
                }
            }
            if isFinal { sawFinal = true }
            if isFinal || error != nil { final = true }
            condition.signal()
        }

        func wait() throws -> String {
            condition.lock()
            defer { condition.unlock() }
            var emittedLength = 0
            while !final {
                if let preview {
                    let trimmedLead = text.drop(while: \.isWhitespace)
                    if let nl = trimmedLead.firstIndex(where: \.isNewline) {
                        let line = String(text[..<nl])
                        self.preview = nil
                        if line.count > emittedLength {
                            emittedLength = line.count
                            condition.unlock()
                            preview(line)
                            condition.lock()
                            continue
                        }
                    } else if let lastSpace = trimmedLead.lastIndex(where: \.isWhitespace) {
                        let completed = String(text[..<lastSpace])
                        if completed.count > emittedLength {
                            emittedLength = completed.count
                            condition.unlock()
                            preview(completed)
                            condition.lock()
                            continue
                        }
                    }
                }
                if !final { condition.wait() }
            }
            if let error { throw error }
            return text
        }
    }

    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
