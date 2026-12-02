import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN
import MLXOptimizers

public struct TrainingExample: @unchecked Sendable {
    public var systemPrompt: String
    public var messages: [Chat.Message]
    /// The assistant turn the model must learn. It keeps the structured tool
    /// call, so the chat template renders it in the same dialect the model is
    /// asked for at inference instead of a hand-written string.
    public var target: Chat.Message
    /// Stable text for the experience hash and progress messages.
    public var targetSignature: String
    public var imagePaths: [String]
    public var step: Int
    public var gridColumns: Int
    public var gridRows: Int
    public var viewportWidth: Double
    public var viewportHeight: Double

    public init(
        systemPrompt: String,
        messages: [Chat.Message],
        target: Chat.Message,
        targetSignature: String,
        imagePaths: [String],
        step: Int,
        gridColumns: Int = 0,
        gridRows: Int = 0,
        viewportWidth: Double = 0,
        viewportHeight: Double = 0
    ) {
        self.systemPrompt = systemPrompt
        self.messages = messages
        self.target = target
        self.targetSignature = targetSignature
        self.imagePaths = imagePaths
        self.step = step
        self.gridColumns = gridColumns
        self.gridRows = gridRows
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
    }
}

public struct TrainingConfiguration: Sendable {
    public var checkpointEvery: Int
    public var adapterConfig: LoRAConfiguration
    public var learningRate: Float
    /// The tool schemas the session declares at inference. Training renders
    /// the same system prompt, so the model learns the format it is asked
    /// for rather than a format that only appears in the targets.
    public var tools: [ToolSpec]

    public init(
        checkpointEvery: Int = 20,
        adapterConfig: LoRAConfiguration = .init(
            numLayers: 4,
            loraParameters: .init(rank: 8, scale: 2.0, dropout: 0.0)
        ),
        learningRate: Float = 1e-5,
        tools: [ToolSpec] = []
    ) {
        self.checkpointEvery = checkpointEvery
        self.adapterConfig = adapterConfig
        self.learningRate = learningRate
        self.tools = tools
    }
}

public struct TrainingUpdate: Sendable {
    public var step: Int
    public var loss: Float
    public var checkpoint: URL?
    /// The prepared sequence's length and image count, and MLX's memory
    /// counters after the step. `tokens` is the whole window the example
    /// presents and `turn` the part of it the loss covers: the window is
    /// prefilled as context, and the turn is the only sequence whose
    /// activations the backward pass holds.
    public var tokens: Int = 0
    public var turn: Int = 0
    public var images: Int = 0
    public var activeMemory: Int = 0
    public var cacheMemory: Int = 0
    public var peakMemory: Int = 0
}

extension ModelRuntime {
    /// Run one LoRA training session over `examples`. The container lock is
    /// held for the session, but the loop stops at the current step boundary
    /// as soon as `shouldStop` returns true, so a task waits at most one
    /// step. The adapter layers are removed before the method returns.
    public func train(
        examples: [TrainingExample],
        adapterDirectory: URL,
        parentAdapterDirectory: URL?,
        configuration: TrainingConfiguration,
        shouldStop: @escaping @Sendable () -> Bool,
        progress: @escaping @Sendable (TrainingUpdate) -> Void
    ) async throws {
        guard !examples.isEmpty else { return }
        let container = try await containerForTraining()
        var prepared = try AdapterFiles.prepare(
            adapterDirectory: adapterDirectory,
            configuration: configuration,
            parentAdapterDirectory: parentAdapterDirectory,
            examples: examples
        )
        let initialStep = prepared.step
        let adaptersURL = prepared.adaptersURL
        let parentWeights = parentAdapterDirectory
            .map { $0.appendingPathComponent("adapters.safetensors") }
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        // The session renders images at `imageDimension`; training must use
        // the same processing, or the model sees full-resolution captures in
        // training and downscaled ones in the session, and the extra image
        // tokens make the forward and backward pass several times larger.
        let imageProcessing = UserInput.Processing(
            resize: CGSize(width: imageDimension, height: imageDimension)
        )
        let finalStep = try await container.perform { (context: ModelContext) async throws -> Int in
            let languageModel = context.model
            let adapter: LoRAContainer
            do {
                adapter = try LoRAContainer.from(
                    model: languageModel,
                    configuration: configuration.adapterConfig
                )
                if initialStep > 0, FileManager.default.fileExists(atPath: adaptersURL.path) {
                    try LoRATrain.loadLoRAWeights(model: context.model, url: adaptersURL)
                } else if let parentWeights {
                    try LoRATrain.loadLoRAWeights(model: context.model, url: parentWeights)
                }
            }
            defer {
                context.model.unload(adapter: adapter)
            }
            let optimizer = Adam(learningRate: configuration.learningRate)
            let model = context.model
            let wasTraining = model.training
            model.train()
            defer { model.train(wasTraining) }
            var totalLoss: Float = 0
            var lossCount = 0
            var step = initialStep
            for example in examples {
                if shouldStop() { break }
                let promptMessages = [Chat.Message.system(example.systemPrompt)]
                    + example.messages
                let fullInput = try await context.processor.prepare(
                    input: UserInput(
                        chat: promptMessages + [example.target],
                        processing: imageProcessing,
                        tools: configuration.tools)
                )
                // Prepare the prompt alone to find where the assistant turn
                // begins. The target is rendered by the same template as the
                // prompt, so the prompt render is a prefix of the full render
                // and its length is the position of the first target token.
                // This repeats the capture work, which a template-aware turn
                // measurement can recover if it becomes the bottleneck.
                let promptInput = try await context.processor.prepare(
                    input: UserInput(
                        chat: promptMessages,
                        processing: imageProcessing,
                        tools: configuration.tools)
                )
                let fullTokens = fullInput.text.tokens
                let promptTokens = promptInput.text.tokens
                let length = fullTokens.dim(-1)
                let promptCount = promptTokens.dim(-1)
                guard promptCount > 1, length > promptCount else { continue }
                let labels = fullTokens[0..., promptCount...]
                // The prefix is everything before the assistant turn. Its last
                // token is held back from the prefill: its logits are the first
                // position that predicts the target, so it is fed with the
                // target tokens and carries a loss.
                let contextInput = LMInput(
                    text: .init(
                        tokens: promptTokens[0..., 0 ..< (promptCount - 1)],
                        mask: promptInput.text.mask?[0..., 0 ..< (promptCount - 1)]),
                    image: promptInput.image,
                    video: promptInput.video
                )
                let lossValue = try Self.trainingStep(
                    model: model,
                    optimizer: optimizer,
                    context: contextInput,
                    inputs: fullTokens[0..., (promptCount - 1) ..< (length - 1)],
                    labels: labels
                )
                guard let lossValue else { continue }
                guard lossValue.isFinite else { throw TrainError.lossIsNotFinite }
                totalLoss += lossValue
                lossCount += 1
                step += 1
                let checkpoint: URL?
                if step % configuration.checkpointEvery == 0 {
                    checkpoint = adaptersURL
                    try LoRATrain.saveLoRAWeights(model: model, url: adaptersURL)
                } else {
                    checkpoint = nil
                }
                progress(TrainingUpdate(
                    step: step,
                    loss: lossCount > 0 ? totalLoss / Float(lossCount) : 0,
                    checkpoint: checkpoint,
                    tokens: length,
                    turn: labels.dim(-1),
                    images: promptMessages.reduce(0) { $0 + $1.images.count },
                    activeMemory: Memory.activeMemory,
                    cacheMemory: Memory.cacheMemory,
                    peakMemory: Memory.peakMemory
                ))
                if shouldStop() { break }
            }
            // The step the session reports must be the step the weights hold,
            // or a resume would start from weights it does not have.
            if step > initialStep, step % configuration.checkpointEvery != 0 {
                try LoRATrain.saveLoRAWeights(model: model, url: adaptersURL)
            }
            return step
        }
        prepared.step = finalStep
        try AdapterFiles.finish(prepared)
    }

    /// One optimizer update over the target turn, with the prompt as cached
    /// context rather than as part of the graph.
    ///
    /// A single forward over the whole window is what a training step cannot
    /// afford here: MLX routes every attention call made while tracing
    /// gradients to its unfused path, so each full-attention layer stores an
    /// `[heads, L, L]` score matrix, and the loss materializes `[L, vocab]`
    /// logits. At the windows these examples present that is roughly 15 GB.
    ///
    /// The prefix therefore goes through in evaluation mode, where the fused
    /// attention and linear-attention kernels apply and no graph is kept, and
    /// the cache it leaves is the context the target attends to. The target is
    /// then fed one token at a time. A one-token query keeps each position's
    /// scores at `[heads, 1, L]` and is also the causal shape the session
    /// decodes with; the cache stays inside this one trace, so the several
    /// positions of a turn share one graph and the update covers them jointly.
    ///
    /// The approximation is the prefix: gradients reach the LoRA layers through
    /// the target positions only, not through the prefix's own hidden states.
    /// That is the same attachment a session's prefill has.
    private nonisolated static func trainingStep(
        model: Module,
        optimizer: Adam,
        context: LMInput,
        inputs: MLXArray,
        labels: MLXArray
    ) throws -> Float? {
        guard let languageModel = model as? any LanguageModel else {
            throw TrainError.modelIsNotLanguageModel
        }
        let positionCount = inputs.dim(-1)
        guard positionCount > 0 else { return nil }
        let cache = try languageModel.newCache(parameters: nil)
        let wasTraining = model.training
        model.train(false)
        // The chunked prefill keeps the full-attention scratch at
        // `[heads, chunk, L]` and materializes logits for the tail chunk only.
        let prepared = try languageModel.prepare(
            context,
            cache: cache,
            state: nil,
            prefill: PrefillParameters(stepSize: 512, chunking: .balanced)
        )
        guard case .logits(let prefill) = prepared else {
            model.train(wasTraining)
            throw TrainError.contextPrefillDidNotComplete
        }
        // Materialize the context now, so the trace below starts from buffers
        // and does not keep the prefill graph alive across the whole turn.
        eval(cache)
        model.train(wasTraining)
        // A warm session continues from the state the prefill returned; without
        // it the model cannot anchor the turn's positions and refuses the call.
        guard let contextState = prefill.state else {
            throw TrainError.contextPrefillLostState
        }
        let lossAndGrad = valueAndGrad(model: model) { model, arguments in
            guard let languageModel = model as? any LanguageModel else {
                return [MLXArray(Float(0))]
            }
            var state: LMOutput.State? = contextState
            var total = MLXArray(Float(0))
            for index in 0 ..< positionCount {
                let output = languageModel(
                    LMInput.Text(tokens: arguments[0][0..., index ..< (index + 1)]),
                    cache: cache,
                    state: state
                )
                state = output.state
                total = total
                    + crossEntropy(
                        logits: output.logits,
                        targets: arguments[1][0..., index ..< (index + 1)],
                        reduction: .sum
                    )
            }
            return [total / MLXArray(Float(positionCount))]
        }
        let (values, gradients) = lossAndGrad(model, [inputs, labels])
        optimizer.update(model: model, gradients: gradients)
        eval(model, optimizer, values[0])
        return values[0].item(Float.self)
    }
}

enum TrainError: Error, LocalizedError {
    case modelIsNotLanguageModel
    case contextPrefillDidNotComplete
    case contextPrefillLostState
    case lossIsNotFinite

    var errorDescription: String? {
        switch self {
        case .modelIsNotLanguageModel: "The loaded model is not a language model."
        case .contextPrefillDidNotComplete: "The prompt prefill left tokens for the caller to evaluate."
        case .contextPrefillLostState: "The prompt prefill returned no position state for the turn."
        case .lossIsNotFinite: "A training step produced a non-finite loss."
        }
    }
}

private struct AdapterFiles {
    var step: Int
    var adaptersURL: URL
}

private extension AdapterFiles {
    static func prepare(
        adapterDirectory: URL,
        configuration: TrainingConfiguration,
        parentAdapterDirectory: URL?,
        examples: [TrainingExample]
    ) throws -> AdapterFiles {
        try FileManager.default.createDirectory(at: adapterDirectory, withIntermediateDirectories: true)
        let config: [String: Any] = [
            "fine_tune_type": "lora",
            "num_layers": configuration.adapterConfig.numLayers,
            "lora_parameters": [
                "rank": configuration.adapterConfig.loraParameters.rank,
                "scale": configuration.adapterConfig.loraParameters.scale,
                "dropout": configuration.adapterConfig.loraParameters.dropout,
            ],
        ]
        let configData = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        try configData.write(to: adapterDirectory.appendingPathComponent("adapter_config.json"), options: .atomic)
        let checkpoint = adapterDirectory.appendingPathComponent("checkpoint.json")
        var step = 0
        if let data = try? Data(contentsOf: checkpoint),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let value = object["step"] as? Int
        {
            step = value
        }
        let parentWeights = parentAdapterDirectory
            .map { $0.appendingPathComponent("adapters.safetensors") }
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        if step > 0 {
            let weights = adapterDirectory.appendingPathComponent("adapters.safetensors")
            if FileManager.default.fileExists(atPath: weights.path) {
                return AdapterFiles(step: step, adaptersURL: weights)
            }
        }
        if let parentWeights {
            try? FileManager.default.removeItem(at: adapterDirectory.appendingPathComponent("adapters.safetensors"))
            _ = parentWeights
        }
        _ = examples
        return AdapterFiles(step: step, adaptersURL: adapterDirectory.appendingPathComponent("adapters.safetensors"))
    }

    static func finish(_ files: AdapterFiles) throws {
        let checkpoint = files.adaptersURL.deletingLastPathComponent().appendingPathComponent("checkpoint.json")
        let data = try JSONSerialization.data(
            withJSONObject: ["step": files.step],
            options: [.prettyPrinted, .sortedKeys]
        )
        try data.write(to: checkpoint, options: .atomic)
    }
}
