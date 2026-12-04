import Foundation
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

    public var tokensPerSecond: Double {
        guard generationTime > 0 else { return 0 }
        return Double(generationTokens) / generationTime
    }
}

public enum ModelRuntimeError: Error, LocalizedError {
    case noModelDirectory
    case failedToLoad(String)

    public var errorDescription: String? {
        switch self {
        case .noModelDirectory: "The model directory is not configured."
        case .failedToLoad(let message): "The model could not load: \(message)"
        }
    }
}

/// The MLX model and the chat-template renderer. The loop owns the model
/// weights; the harness asks this actor for one reply at a time.
public actor ModelRuntime {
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
    private var loadedAdapter: (any ModelAdapter)?

    /// The session of the task in flight. A `ChatSession` owns the KV cache, so
    /// reusing one across the turns of a task means each turn prefills only the
    /// messages it adds instead of the whole window again.
    private var taskSession: TaskSession?
    private let sessionLock = NSLock()

    private final class TaskSession {
        let session: ChatSession
        let systemPrompt: String
        let thinking: Bool
        let toolSignature: Int
        /// Fingerprints of the messages the session has been given. The model's
        /// own assistant turns are not part of it: the session appends those
        /// itself, and its rendering of them need not match the transcript.
        var sent: [MessageFingerprint]

        init(
            session: ChatSession,
            systemPrompt: String,
            thinking: Bool,
            toolSignature: Int,
            sent: [MessageFingerprint]
        ) {
            self.session = session
            self.systemPrompt = systemPrompt
            self.thinking = thinking
            self.toolSignature = toolSignature
            self.sent = sent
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
        if targetID == loadedAdapterID { return }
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
        let signature = Self.toolSignature(tools)
        let built = try makeStream(
            container: container,
            systemPrompt: systemPrompt,
            history: history,
            tools: tools,
            parameters: parameters,
            thinking: thinkingEnabled,
            toolSignature: signature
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
            reusedSession: reused
        )
    }


    /// Ends the session of the current task and releases its KV cache.
    public func endSession() {
        sessionLock.lock()
        taskSession = nil
        sessionLock.unlock()
    }

    /// Reuses the session of the task when the window only grew, and otherwise
    /// starts one. A session keeps the KV cache, so a turn that adds a tool
    /// result and a capture prefills those two messages rather than the whole
    /// transcript and its images.
    private func makeStream(
        container: ModelContainer,
        systemPrompt: String,
        history: [Chat.Message],
        tools: [ToolSpec],
        parameters: GenerateParameters,
        thinking: Bool,
        toolSignature: Int
    ) throws -> (stream: AsyncThrowingStream<Generation, Error>, reused: Bool) {
        let messages = history.isEmpty ? [Chat.Message.user("Continue.")] : history
        // The model's own assistant turns are not part of the comparison: the
        // session appends its own rendering of them.
        let fingerprints = messages
            .filter { $0.role != .assistant }
            .map(Self.fingerprint(of:))

        sessionLock.lock()
        defer { sessionLock.unlock() }

        if let existing = taskSession,
           existing.systemPrompt == systemPrompt,
           existing.thinking == thinking,
           existing.toolSignature == toolSignature,
           fingerprints.count > existing.sent.count,
           Array(fingerprints.prefix(existing.sent.count)) == existing.sent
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
            systemPrompt: systemPrompt,
            thinking: thinking,
            toolSignature: toolSignature,
            sent: fingerprints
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

    private static func toolSignature(_ tools: [ToolSpec]) -> Int {
        var hasher = Hasher()
        for tool in tools {
            let function = tool["function"] as? [String: any Sendable]
            hasher.combine(function?["name"] as? String ?? "")
        }
        return hasher.finalize()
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
