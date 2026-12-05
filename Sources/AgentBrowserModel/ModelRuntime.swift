import Foundation
import CryptoKit
@preconcurrency import MLX
import MLXLMCommon
import MLXVLM

public struct ModelReply: @unchecked Sendable {
    public var thinking: String
    /// False when generation stopped inside a reasoning block. The loop uses
    /// this to retry with thinking off instead of mistaking partial thought
    /// for the model's answer.
    public var thinkingComplete: Bool
    public var output: String
    public var toolCalls: [ToolCall]
    public var rejectedToolCall: String?
    public var promptTokens: Int
    public var cachedPromptTokens: Int
    public var generationTokens: Int
    public var timeToFirstToken: TimeInterval?
    public var generationTime: TimeInterval
    public var stopped: Bool
    /// Whether this turn reused the task's session, and so its KV cache.
    public var reusedSession: Bool
    /// Stable digest of the complete input configuration used by this session.
    public var sessionFingerprint: String

    public var tokensPerSecond: Double {
        guard generationTime > 0 else { return 0 }
        return Double(generationTokens) / generationTime
    }
}

public enum ModelRuntimeError: Error, LocalizedError {
    case noModelDirectory
    case failedToLoad(String)
    case unsupportedLoRAConfiguration(String)

    public var errorDescription: String? {
        switch self {
        case .noModelDirectory: "The model directory is not configured."
        case .failedToLoad(let message): "The model could not load: \(message)"
        case .unsupportedLoRAConfiguration(let message): message
        }
    }
}

/// The MLX model and the chat-template renderer. The loop owns the model
/// weights; the harness asks this actor for one reply at a time.
public actor ModelRuntime {
    public final class PromptHistory: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [Chat.Message]?

        public init(_ messages: [Chat.Message]) {
            self.messages = messages
        }

        fileprivate func consume() -> [Chat.Message] {
            lock.lock()
            defer { lock.unlock() }
            guard let messages else {
                preconditionFailure("prompt history was consumed more than once")
            }
            self.messages = nil
            return messages
        }
    }

    public struct Configuration: Sendable {
        /// What one turn may generate, thinking block included. A turn that
        /// spends the whole budget inside the reason has no room left for the
        /// tool call it was reasoning towards, and a turn that stops there ends
        /// the task, so the budget covers both. The 0.8B snapshots reach it:
        /// one turn spent 14,675 characters of reasoning and had to be
        /// generated again without thinking.
        public static let defaultMaxTokens = 8_192

        public var modelDirectory: URL
        public var maxTokens: Int
        public var temperature: Float
        public var thinking: Bool
        public var imageDimension: Int
        public var tokenizerLoader: any TokenizerLoader

        public init(
            modelDirectory: URL,
            maxTokens: Int = Configuration.defaultMaxTokens,
            temperature: Float = 0.2,
            thinking: Bool = true,
            imageDimension: Int = 768,
            tokenizerLoader: any TokenizerLoader = HuggingFaceBridges.tokenizerLoader()
        ) {
            self.modelDirectory = modelDirectory
            self.maxTokens = maxTokens
            self.temperature = temperature
            self.thinking = thinking
            self.imageDimension = imageDimension
            self.tokenizerLoader = tokenizerLoader
        }
    }

    private let configuration: Configuration
    private var containerTask: Task<ModelContainer, Error>?
    private var loadedAdapterID: String?
    private var loadedAdapterFingerprint: String?
    private var loadedAdapter: (any ModelAdapter)?

    /// The session of the task in flight. A `ChatSession` owns the KV cache, so
    /// reusing one across the turns of a task means each turn prefills only the
    /// messages it adds instead of the whole window again.
    private var taskSession: TaskSession?
    private let sessionLock = NSLock()

    private final class TaskSession {
        let session: ChatSession
        let fingerprint: SessionFingerprint
        /// Fingerprints of the messages the session has been given. The model's
        /// own assistant turns are not part of it: the session appends those
        /// itself, and its rendering of them need not match the transcript.
        var sent: [MessageFingerprint]
        /// Images each of those messages carried when it was sent. The session
        /// keeps its own copy, so a capture the window has since dropped is
        /// still in its rendering.
        var sentImageCounts: [Int]

        init(
            session: ChatSession,
            fingerprint: SessionFingerprint,
            sent: [MessageFingerprint],
            sentImageCounts: [Int]
        ) {
            self.session = session
            self.fingerprint = fingerprint
            self.sent = sent
            self.sentImageCounts = sentImageCounts
        }
    }

    private struct SessionFingerprint: Equatable, Sendable {
        var modelDirectory: String
        var modelConfiguration: String
        var adapterID: String
        var adapterConfiguration: String
        var systemPrompt: String
        var tools: String
        var thinking: Bool
        var maxTokens: Int
        var temperature: Float
        var imageDimension: Int

        var digest: String {
            let fields = [
                modelDirectory,
                modelConfiguration,
                adapterID,
                adapterConfiguration,
                systemPrompt,
                tools,
                thinking.description,
                String(maxTokens),
                String(temperature),
                String(imageDimension),
            ].joined(separator: "\u{0}")
            return ModelRuntime.stableFingerprint(Data(fields.utf8))
        }
    }

    private final class PromptInputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var input: UserInput?

        init(_ input: UserInput) {
            self.input = input
        }

        func consume() -> UserInput {
            lock.lock()
            defer { lock.unlock() }
            guard let input else {
                preconditionFailure("prompt input was consumed more than once")
            }
            self.input = nil
            return input
        }
    }

    /// What makes two messages the same as far as the cache is concerned.
    private struct MessageFingerprint: Equatable {
        var role: String
        var content: String
        var imageCount: Int
    }

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    /// The snapshot's directory name, which is the model id the adapter
    /// manifests record. Reading it from the loaded directory keeps the
    /// manifest truthful when the app is pointed at another snapshot.
    public nonisolated var modelName: String {
        configuration.modelDirectory.lastPathComponent
    }

    /// The size the session resizes a capture to before the model sees it.
    /// Training uses the same size so both paths present the same image
    /// tokens.
    public nonisolated var imageDimension: Int {
        configuration.imageDimension
    }

    public nonisolated var modelSnapshotFingerprint: String {
        Self.modelConfigurationFingerprint(directory: configuration.modelDirectory)
    }

    /// MLX keeps freed GPU buffers in a cache bounded by `Memory.cacheLimit`,
    /// whose default is the device memory limit. A long session then grows to
    /// the largest step's peak and stays there, and the OS starts compressing
    /// memory. A bounded cache keeps the process footprint flat; the live
    /// tensors of a step still allocate above it. A training step holds the
    /// turn's activations once, so the cache only has to absorb the prefill's
    /// image and attention buffers.
    public static func configureMemory(cacheLimitBytes: Int = 1 << 29) {
        Memory.cacheLimit = cacheLimitBytes
    }

    public func prepare() async throws {
        _ = try await container()
    }

    public func loadAdapter(id: String?, directory: URL?) async throws {
        let targetID = directory == nil ? nil : (id ?? directory!.lastPathComponent)
        let targetFingerprint = try directory.map(Self.adapterFingerprint)
        try Self.validateAdapterEnvironment(
            adapterID: targetID,
            modelDirectory: configuration.modelDirectory,
            trainingEnabled: false
        )
        if targetID == loadedAdapterID,
           targetFingerprint == loadedAdapterFingerprint
        {
            return
        }
        // A model session is a cache of one exact set of weights. Invalidate it
        // before the adapter mutation, so a failure leaves no reusable cache
        // that can be mistaken for the new weights.
        invalidateTaskSession()
        let container = try await container()
        let previous = loadedAdapter
        let next: (any ModelAdapter)? = try directory.map { try LoRAContainer.from(directory: $0) }
        try await container.perform { context in
            if let previous {
                context.model.unload(adapter: previous)
            }
            if let next {
                try context.model.load(adapter: next)
            }
        }
        loadedAdapter = next
        loadedAdapterID = targetID
        loadedAdapterFingerprint = targetFingerprint
    }

    /// One model turn over the supplied window. The last message is the turn
    /// that triggers generation; everything before it is history.
    public func generate(
        systemPrompt: String,
        history: [Chat.Message],
        tools: [ToolSpec],
        thinking: Bool? = nil
    ) async throws -> ModelReply {
        let container = try await container()
        let thinkingEnabled = thinking ?? configuration.thinking
        let parameters = GenerateParameters(
            maxTokens: configuration.maxTokens,
            temperature: configuration.temperature
        )
        let fingerprint = try Self.sessionFingerprint(
            configuration: configuration,
            adapterID: loadedAdapterID,
            adapterFingerprint: loadedAdapterFingerprint,
            systemPrompt: systemPrompt,
            tools: tools,
            thinking: thinkingEnabled
        )
        let built = try makeStream(
            container: container,
            systemPrompt: systemPrompt,
            history: history,
            tools: tools,
            parameters: parameters,
            thinking: thinkingEnabled,
            fingerprint: fingerprint
        )
        let reused = built.reused
        let started = Date()
        var firstToken: Date?
        var text = ""
        var reasoning = ""
        var calls: [ToolCall] = []
        var rejected: String?
        var promptTokens = 0
        var cachedTokens = 0
        var generationTokens = 0
        var stopped = false

        var iterator = built.stream.makeAsyncIterator()
        do {
            while let generation = try await iterator.next() {
                switch generation {
                case .chunk(let chunk):
                    if firstToken == nil { firstToken = Date() }
                    text += chunk
                case .toolCall(let call):
                    if firstToken == nil { firstToken = Date() }
                    calls.append(call)
                case .rejectedToolCall(let rejection):
                    rejected = rejection.reason.rawValue
                case .info(let info):
                    promptTokens = info.promptTokenCount
                    cachedTokens = info.cachedPromptTokenCount
                    generationTokens = info.generationTokenCount
                }
            }
        } catch {
            // A failed turn can leave the cache at an unknown position; the
            // next turn of this task starts a fresh session.
            endSession()
            throw error
        }
        if text.contains("<|im_end|>") || text.contains("</s>") {
            stopped = true
        }
        let parsed = Self.splitThinking(text, primed: thinkingEnabled)
        reasoning = parsed.thinking
        let output = parsed.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let end = Date()
        if generationTokens == 0 {
            generationTokens = max(1, (output + reasoning).split(separator: " ").count)
        }
        return ModelReply(
            thinking: reasoning,
            thinkingComplete: parsed.complete,
            output: output,
            toolCalls: calls,
            rejectedToolCall: rejected,
            promptTokens: promptTokens,
            cachedPromptTokens: cachedTokens,
            generationTokens: generationTokens,
            timeToFirstToken: firstToken.map { $0.timeIntervalSince(started) },
            generationTime: end.timeIntervalSince(started),
            stopped: stopped,
            reusedSession: reused,
            sessionFingerprint: fingerprint.digest
        )
    }


    /// Ends the session of the current task and releases its KV cache.
    public func endSession() {
        invalidateTaskSession()
    }

    private func invalidateTaskSession() {
        sessionLock.lock()
        taskSession = nil
        sessionLock.unlock()
    }

    /// Reuses the session of the task when the window only grew, and otherwise
    /// starts one. A session keeps the KV cache, so a turn that adds a tool
    /// result and a capture prefills those two messages rather than the whole
    /// transcript and its images.
    ///
    /// A window that dropped a capture's image forces a new session. The session
    /// renders that message from its own copy, image included, so a reused one
    /// would keep every capture the task has taken in the prompt, however
    /// narrow `recentCaptures` is.
    private func makeStream(
        container: ModelContainer,
        systemPrompt: String,
        history: [Chat.Message],
        tools: [ToolSpec],
        parameters: GenerateParameters,
        thinking: Bool,
        fingerprint: SessionFingerprint
    ) throws -> (stream: AsyncThrowingStream<Generation, Error>, reused: Bool) {
        let messages = history.isEmpty ? [Chat.Message.user("Continue.")] : history
        // The model's own assistant turns are not part of the comparison: the
        // session appends its own rendering of them.
        let sentMessages = messages.filter { $0.role != .assistant }
        let fingerprints = sentMessages.map(Self.fingerprint(of:))
        let imageCounts = sentMessages.map(\.images.count)

        sessionLock.lock()
        defer { sessionLock.unlock() }

        if let existing = taskSession,
           existing.fingerprint == fingerprint,
           fingerprints.count > existing.sent.count,
           Array(fingerprints.prefix(existing.sent.count)) == existing.sent,
           Array(imageCounts.prefix(existing.sentImageCounts.count)) == existing.sentImageCounts
        {
            var seen = 0
            var pending: [Chat.Message] = []
            for message in messages {
                if message.role == .assistant { continue }
                if seen < existing.sent.count {
                    seen += 1
                    continue
                }
                pending.append(message)
            }
            existing.sent = fingerprints
            existing.sentImageCounts = imageCounts
            return (existing.session.streamDetails(to: pending), true)
        }

        let session = ChatSession(
            container,
            instructions: systemPrompt,
            generateParameters: parameters,
            processing: UserInput.Processing(
                resize: CGSize(
                    width: configuration.imageDimension,
                    height: configuration.imageDimension
                )
            ),
            additionalContext: ["enable_thinking": thinking],
            tools: tools,
            toolDispatch: nil
        )
        taskSession = TaskSession(
            session: session,
            fingerprint: fingerprint,
            sent: fingerprints,
            sentImageCounts: imageCounts
        )
        return (session.streamDetails(to: messages), false)
    }

    /// A capture is rewritten when it leaves `recentCaptures`: the window
    /// drops its images and prepends an "omitted" line. The session's cache
    /// still holds the image it was sent with, because a reused session never
    /// re-sends that message. Fingerprinting a capture by the note it carried,
    /// not by its current images or omission prefix, keeps the prefix stable so
    /// the next turn reuses the cache instead of re-prefilling the transcript.
    private static func fingerprint(of message: Chat.Message) -> MessageFingerprint {
        if let note = captureNote(of: message) {
            return MessageFingerprint(role: message.role.rawValue, content: note, imageCount: 0)
        }
        return MessageFingerprint(
            role: message.role.rawValue,
            content: message.content,
            imageCount: message.images.count
        )
    }

    /// The note a capture carried before the window omitted its image, or nil
    /// for a message that is not a capture.
    private static func captureNote(of message: Chat.Message) -> String? {
        if !message.images.isEmpty { return message.content }
        guard message.content.hasPrefix("Capture of step "),
              let omission = message.content.range(of: "omitted. ")
        else { return nil }
        return String(message.content[omission.upperBound...])
    }

    /// Counts the exact prepared model input, including the chat template and
    /// image-pad positions produced by the model's media processor.
    public func promptTokenCount(
        systemPrompt: String,
        history: PromptHistory,
        tools: [ToolSpec],
        thinking: Bool? = nil
    ) async throws -> Int {
        let container = try await container()
        let messages = [Chat.Message.system(systemPrompt)] + history.consume()
        let imageDimension = configuration.imageDimension
        let thinkingEnabled = thinking ?? configuration.thinking
        let tokenInput = UserInput(
            chat: messages,
            processing: UserInput.Processing(
                resize: CGSize(
                    width: imageDimension,
                    height: imageDimension
                )
            ),
            tools: tools,
            additionalContext: ["enable_thinking": thinkingEnabled]
        )
        let inputBox = PromptInputBox(tokenInput)
        return try await container.perform { context async throws -> Int in
            let prepared = try await context.processor.prepare(
                input: inputBox.consume()
            )
            return prepared.text.tokens.dim(-1)
        }
    }

    public nonisolated static func validateAdapterEnvironment(
        adapterID: String?,
        modelDirectory: URL,
        trainingEnabled: Bool
    ) throws {
        guard adapterID != nil || trainingEnabled else { return }
        let configurationURL = modelDirectory.appendingPathComponent("config.json")
        let modelType = (try? Data(contentsOf: configurationURL))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .flatMap { $0["model_type"] as? String }
        let usesQwen35 =
            modelType == "qwen3_5"
            || modelDirectory.lastPathComponent.lowercased().contains("qwen3.5")
        guard usesQwen35 else { return }
        guard ProcessInfo.processInfo.environment["MLX_QWEN_FOUR_GDN"] == "0" else {
            throw ModelRuntimeError.unsupportedLoRAConfiguration(
                "LoRA is unsupported for Qwen3.5 while its fused GDN projections are enabled. Start the process with MLX_QWEN_FOUR_GDN=0 before loading the model."
            )
        }
    }

    private static func sessionFingerprint(
        configuration: Configuration,
        adapterID: String?,
        adapterFingerprint: String?,
        systemPrompt: String,
        tools: [ToolSpec],
        thinking: Bool
    ) throws -> SessionFingerprint {
        let modelConfiguration = modelConfigurationFingerprint(
            directory: configuration.modelDirectory
        )
        return SessionFingerprint(
            modelDirectory: configuration.modelDirectory.standardizedFileURL.path,
            modelConfiguration: modelConfiguration,
            adapterID: adapterID ?? "base",
            adapterConfiguration: adapterFingerprint ?? "base",
            systemPrompt: systemPrompt,
            tools: try toolSpecificationFingerprint(tools),
            thinking: thinking,
            maxTokens: configuration.maxTokens,
            temperature: configuration.temperature,
            imageDimension: configuration.imageDimension
        )
    }

    private static func foundationJSONValue(_ value: Any) -> Any {
        if let dictionary = value as? [String: any Sendable] {
            return dictionary.mapValues { foundationJSONValue($0) }
        }
        if let array = value as? [any Sendable] {
            return array.map { foundationJSONValue($0) }
        }
        return value
    }

    public static func toolSpecificationFingerprint(_ tools: [ToolSpec]) throws -> String {
        let data = try JSONSerialization.data(
            withJSONObject: tools.map(foundationJSONValue),
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        return stableFingerprint(data)
    }

    private static func modelConfigurationFingerprint(directory: URL) -> String {
        let names = [
            "config.json",
            "generation_config.json",
            "preprocessor_config.json",
            "processor_config.json",
            "tokenizer_config.json",
            "tokenizer.json",
            "chat_template.jinja",
        ]
        var aggregate = Data()
        for name in names {
            let path = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: path.path),
                  let data = try? Data(contentsOf: path)
            else { continue }
            aggregate.append(Data(name.utf8))
            aggregate.append(0)
            aggregate.append(data)
            aggregate.append(0)
        }
        return aggregate.isEmpty ? "missing-config" : stableFingerprint(aggregate)
    }

    private static func adapterFingerprint(directory: URL) throws -> String {
        var aggregate = Data()
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }
        for url in urls {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            aggregate.append(Data(url.lastPathComponent.utf8))
            aggregate.append(0)
            aggregate.append(try Data(contentsOf: url))
            aggregate.append(0)
        }
        guard !aggregate.isEmpty else {
            throw ModelRuntimeError.failedToLoad(
                "adapter directory \(directory.path) contains no loadable files"
            )
        }
        return stableFingerprint(aggregate)
    }

    private static func stableFingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func containerForTraining() async throws -> ModelContainer {
        try await container()
    }

    private func container() async throws -> ModelContainer {
        if let containerTask {
            return try await containerTask.value
        }
        let directory = configuration.modelDirectory
        let loader = configuration.tokenizerLoader
        let task = Task {
            try await loadModelContainer(from: directory, using: loader)
        }
        containerTask = task
        do {
            return try await task.value
        } catch {
            containerTask = nil
            throw ModelRuntimeError.failedToLoad(error.localizedDescription)
        }
    }

    /// Split a generated turn into reasoning and answer. Qwen3.5's template
    /// prefills `<think>` into the prompt, so a completion that never emits
    /// `</think>` is reasoning that hit the token limit, not an answer.
    private static func splitThinking(
        _ text: String,
        primed: Bool
    ) -> (thinking: String, output: String, complete: Bool) {
        if let end = text.range(of: "</think>") {
            var thinking = String(text[..<end.lowerBound])
            if let start = thinking.range(of: "<think>") {
                thinking.removeSubrange(thinking.startIndex..<start.upperBound)
            }
            let output = String(text[end.upperBound...])
            return (thinking.trimmingCharacters(in: .whitespacesAndNewlines), output, true)
        }
        if let start = text.range(of: "<think>") {
            let thinking = String(text[start.upperBound...])
            return (thinking.trimmingCharacters(in: .whitespacesAndNewlines), "", false)
        }
        if primed {
            return (text.trimmingCharacters(in: .whitespacesAndNewlines), "", false)
        }
        return ("", text, true)
    }
}
