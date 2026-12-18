import Foundation

/// In-process entry points used by the handheld UI. Keep the desktop implementations
/// of conversion, model dispatch, metering, streaming and sound processing in one place.
public final class MobileReaderCore: @unchecked Sendable {
    public let app: CoreApp
    public let backend: LocalBackend
    private let work = DispatchQueue(label: "app.reader.common.work", qos: .userInitiated, attributes: .concurrent)
    public struct Failure: LocalizedError, Sendable {
        public let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }
    public init(directory: URL, development: Bool = false) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        app = try CoreApp(dataDir: directory, dev: development)
        backend = LocalBackend()
        CoreRoutes.registerAll(backend, app)
    }
    public struct Model: Sendable {
        public let id: String, name: String, model: String, limit: Int
    }
    public struct Voice: Codable, Sendable {
        public let id: String, name: String
    }
    public struct Speech: Codable, Sendable {
        public let provider: String, name: String, tag: String, preferred: String
        public let voices: [Voice]
    }
    public var speech: Speech {
        let s = SpeechCatalog.service(app)
        return Speech(provider: s.provider.id, name: s.name, tag: s.modelTag, preferred: s.defaultVoice,
                      voices: s.spec.voices.map { .init(id: $0.id, name: $0.name) })
    }
    public func model(for operation: String) -> Model {
        let task = LLMTask(rawValue: operation) ?? .chat
        let provider = LLMRegistry.shared(app).provider(for: task.isChat ? task : .chat)
        return Model(id: provider.id, name: provider.name, model: provider.modelText, limit: provider.maxTokens)
    }

    public struct Reply: Sendable {
        public let text: String, finish: String, service: String
        public let input: Int, cached: Int, output: Int
        fileprivate init(_ p: LLMProvider, _ text: String, _ finish: String?, _ usage: PJ) {
            let n = LLMClient.counts(p, usage)
            self.text = text; self.finish = finish ?? ""; service = p.id
            input = max(0, n.prompt); cached = max(0, min(n.prompt, n.cached)); output = max(0, n.completion)
        }
    }
    private final class Cancel: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        private var action: (() -> Void)?
        func onCancel(_ f: @escaping () -> Void) {
            lock.lock()
            let already = stopped
            if !already { action = f }
            lock.unlock()
            if already { f() }
        }
        func stop() {
            lock.lock(); stopped = true; let f = action; action = nil; lock.unlock(); f?()
        }
        func check() throws {
            lock.lock(); let cancelled = stopped; lock.unlock()
            if cancelled { throw CancellationError() }
        }
    }
    private func run<T: Sendable>(_ body: @escaping @Sendable (Cancel) throws -> T) async throws -> T {
        let token = Cancel()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cc in
                work.async {
                    do {
                        try token.check()
                        let value = try body(token)
                        try token.check()
                        cc.resume(returning: value)
                    } catch let error as ApiError { cc.resume(throwing: Failure(error.message)) }
                    catch let error as LLMError { cc.resume(throwing: Failure(error.text)) }
                    catch let error as SynthCloudError { cc.resume(throwing: Failure(error.message)) }
                    catch { cc.resume(throwing: error) }
                }
            }
        } onCancel: { token.stop() }
    }
    public func complete(_ messages: [[String:String]], task: String, tokens: Int, json: Bool = false,
                         delta: (@Sendable (String) -> Void)? = nil) async throws -> Reply {
        try await run { [self] token in
            guard let kind = LLMTask(rawValue: task), kind.isChat, tokens > 0, !messages.isEmpty else {
                throw Failure("未提供有效的模型任务或文字。")
            }
            let client = LLMClient(app)
            let p = client.registry.provider(for: kind)
            var call = LLMChatCall(messages: messages.map { PJ.from($0) }, maxTokens: min(tokens, p.maxTokens))
            call.jsonMode = json
            call.timeout = delta == nil ? 300 : 600
            let result: Reply
            if let delta {
                let stream = try client.open(call, task: kind, what: "问 AI")
                token.onCancel { stream.close() }
                defer { stream.close() }
                var text = "", finish = "", usage: PJ = .obj([])
                while let event = try stream.next() {
                    try token.check()
                    switch event {
                    case .delta(let piece): text += piece; delta(piece)
                    case .finish(let reason): finish = reason
                    case .usage(let u): usage = u
                    case .tool: break
                    }
                }
                result = Reply(stream.provider, text, finish, usage)
            } else {
                call.layout = LLMBodyField.chat
                let r = try client.complete(call, task: kind, what: p.name)
                result = Reply(p, r.text, r.finish, r.usage)
            }
            LLMUsage.add(app.db, provider: result.service, prompt: result.input, cached: result.cached, completion: result.output)
            return result
        }
    }

    public func synthesize(text: String, voice: String, expectedTag: String) async throws -> Data {
        try await run { [self] token in
            let synthesizer = CoreSynth.shared(app)
            let target = synthesizer.engine.target()
            guard expectedTag == target.service.modelTag, target.service.voices.contains(voice) else {
                throw Failure("语音服务已更改，请重新选择声音。")
            }
            let audio = try synthesizer.engine.synth(text, voice, target) { task in token.onCancel { task.cancel() } }
            return audio.wav
        }
    }
    public struct Converted: Sendable {
        public let blocks: Data, pages: Int, warnings: [String], translations: [String: String], markdown: String
        public let images: [Int: String]
    }

    public typealias PDFProgress = @Sendable (String, Int, Int) -> Void
    public typealias PDFUsageHandler = @Sendable (ReaderPDFUsage) async throws -> Void
    private let pdfLock = NSLock()
    private var activePDFs = Set<String>()

    // Receipts are job-specific. Draining the stream before returning also
    // records requests whose output failed validation or was cancelled later.
    private func processPDF<T: Sendable>(_ file: URL, expectedHash: String?, usage: PDFUsageHandler?,
                                          progress: @escaping PDFProgress,
                                          body: @escaping @Sendable (NativePDF, Cancel) throws -> T) async throws -> T {
        try await ReaderPDFUsage.recording(to: usage) { receive in
            try await run { [self] token in
                let engine = try NativePDF(app, file.path) { stage, index, total, _ in
                    try token.check()
                    progress(stage, index, total)
                }
                if let expectedHash, expectedHash != engine.digest { throw Failure("原始文件已经变化，请重新打开。") }
                guard pdfLock.withLock({ activePDFs.insert(engine.digest).inserted }) else {
                    throw Failure("这篇文献正在处理，请等当前任务结束后再试。")
                }
                defer { _ = pdfLock.withLock { activePDFs.remove(engine.digest) } }
                engine.onUsage = receive
                return try body(engine, token)
            }
        }
    }

    /// Preserve the phone's portable OCR envelope and include paragraph IDs
    /// from the same checked, column-ordered lines the desktop consumes.
    public func recognize(_ file: URL, expectedHash: String? = nil, usage: PDFUsageHandler? = nil,
                          progress: @escaping PDFProgress) async throws -> Data {
        try await processPDF(file, expectedHash: expectedHash, usage: usage, progress: progress) { engine, token in
            let result = try engine.recognize()
            try token.check()
            let count = result.pages.count
            let layout = try NativePDF.ocrResult(lines: result.lines, pages: count, scanned: Set(1...count))
            guard layout.coverage == 1, !layout.blocks.isEmpty else { throw Failure("识别结果没有覆盖全部正文。") }
            let pages = result.pages.map { page in
                ["page": page.get("page").pyStr, "text": page.get("text").string ?? ""]
            }
            let record = ReadingDocument.CheckedOCR(sourceHash: engine.digest, pageCount: count, pages: pages,
                blocks: NativePDF.contextualize(layout.blocks, pages: count), warnings: result.warnings + layout.warnings)
            return try JSONEncoder().encode(record)
        }
    }

    /// Only read the source. An existing hash-matched OCR result, including a
    /// completed earlier mobile run, must not incur another OCR request.
    public func convert(_ file: URL, workFolder: URL, translate: Bool, expectedHash: String? = nil,
                        recognizedFile: URL? = nil, usage: PDFUsageHandler? = nil,
                        progress: @escaping PDFProgress) async throws -> Converted {
        try await processPDF(file, expectedHash: expectedHash, usage: usage, progress: progress) { engine, token in
            var checked: NativePDF.Source?
            if let recognizedFile, let old = try ReadingDocument.recognizedInput(from: recognizedFile, sourceHash: engine.digest) {
                guard try engine.document().pageCount == old.pageCount else { throw Failure("识别记录与 PDF 页数不符。") }
                engine.scan = true
                checked = .init(blocks: old.blocks, pages: old.pageCount, warnings: old.warnings)
            }
            if translate { try NativePDF.preflight(engine.app, .translate, "生成阅读稿") }
            let source = try engine.prepare(in: workFolder, recognized: checked)
            try token.check()
            let zh = translate ? try engine.translate(source) : [:]
            try engine.verifySource()
            return Converted(blocks: try JSONEncoder().encode(source.blocks), pages: source.pages,
                             warnings: source.warnings, translations: zh, markdown: engine.markdown(source, zh),
                             images: source.images)
        }
    }
}
