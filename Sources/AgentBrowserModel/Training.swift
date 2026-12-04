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
    /// Whether the session thinks, and so whether the chat template opens a
    /// think block at the generation prompt. It must equal the session's
    /// setting: a template rendered without it defaults per model family —
    /// off for the 0.8B and 2B snapshots, on for the 4B and 9B — and a target
    /// rendered against the other default does not follow the prompt.
    public var thinking: Bool

    public init(
        checkpointEvery: Int = 20,
        adapterConfig: LoRAConfiguration = .init(
            numLayers: 4,
            loraParameters: .init(rank: 8, scale: 2.0, dropout: 0.0)
        ),
        learningRate: Float = 1e-5,
        tools: [ToolSpec] = [],
        thinking: Bool = true
    ) {
        self.checkpointEvery = checkpointEvery
        self.adapterConfig = adapterConfig
        self.learningRate = learningRate
        self.tools = tools
        self.thinking = thinking
    }
}

public struct TrainingUpdate: Sendable {
    public var step: Int
    /// The running mean over the session's steps.
    public var loss: Float
    /// This step's own loss, before it joins the running mean.
    public var stepLoss: Float = 0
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
    /// A session's step counts and the running loss it reports. Both are
    /// carried across a resume, so the log reads as one session rather than
    /// restarting its mean at the checkpoint.
    public struct TrainingResult: Sendable {
        public var initialStep: Int
        public var finalStep: Int
        public var lossSum: Float
        public var lossCount: Int
    }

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
    ) async throws -> TrainingResult {
        guard !examples.isEmpty else {
            return TrainingResult(initialStep: 0, finalStep: 0, lossSum: 0, lossCount: 0)
        }
        let container = try await containerForTraining()
        let prepared = try AdapterFiles.prepare(
            adapterDirectory: adapterDirectory,
            configuration: configuration,
            parentAdapterDirectory: parentAdapterDirectory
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
        let result = try await container.perform { (context: ModelContext) async throws -> TrainingResult in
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
            var totalLoss = prepared.lossSum
            var lossCount = prepared.lossCount
            var step = initialStep
            // A resumed session continues where its checkpoint left off: the
            // examples before `initialStep` already produced their update.
            for example in examples.dropFirst(min(initialStep, examples.count)) {
                if shouldStop() { break }
                let promptMessages = [Chat.Message.system(example.systemPrompt)]
                    + example.messages
                let fullInput = try await context.processor.prepare(
                    input: UserInput(
                        chat: promptMessages + [example.target],
                        processing: imageProcessing,
                        tools: configuration.tools,
                        additionalContext: ["enable_thinking": configuration.thinking])
                )
                // The prompt alone marks where the assistant turn begins. The
                // target is rendered by the same template, so the prompt
                // render is a prefix of the full render and its length is the
                // position of the first target token. Preparing it costs about
                // a tenth of a step, measured on scripts/training-fixture.mjs,
                // because the step is bound by the forward and backward pass
                // rather than by the vision encoder.
                let promptInput = try await context.processor.prepare(
                    input: UserInput(
                        chat: promptMessages,
                        processing: imageProcessing,
                        tools: configuration.tools,
                        additionalContext: ["enable_thinking": configuration.thinking])
                )
                let fullTokens = fullInput.text.tokens
                let promptTokens = promptInput.text.tokens
                let length = fullTokens.dim(-1)
                let promptCount = promptTokens.dim(-1)
                guard promptCount > 1, length > promptCount else { continue }
                // The prompt render is only a prefix of the full render when
                // both are rendered under the same template context. A family
                // whose default differs from the session's would otherwise
                // shift the labels a few tokens into the target and train the
                // model to answer a prompt it never sees.
                let renderedTokens: [Int32] = fullTokens.asArray(Int32.self)
                let promptRendered: [Int32] = promptTokens.asArray(Int32.self)
                guard renderedTokens.count >= promptCount,
                      Array(renderedTokens[0 ..< promptCount]) == promptRendered
                else { throw TrainError.promptIsNotTargetPrefix }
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
                    checkpoint = try Self.saveCheckpoint(
                        model: model,
                        adaptersURL: adaptersURL,
                        step: step,
                        lossSum: totalLoss,
                        lossCount: lossCount)
                } else {
                    checkpoint = nil
                }
                progress(TrainingUpdate(
                    step: step,
                    loss: lossCount > 0 ? totalLoss / Float(lossCount) : 0,
                    stepLoss: lossValue,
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
            // A session that stops between checkpoint boundaries still leaves
            // its last step on disk, so the next one resumes from it.
            if step > initialStep, step % configuration.checkpointEvery != 0 {
                _ = try Self.saveCheckpoint(
                    model: model,
                    adaptersURL: adaptersURL,
                    step: step,
                    lossSum: totalLoss,
                    lossCount: lossCount)
            }
            return TrainingResult(
                initialStep: initialStep,
                finalStep: step,
                lossSum: totalLoss,
                lossCount: lossCount)
        }
        return result
    }

    /// Write the adapter and the position it resumes from as one file. The
    /// safetensors metadata carries the step, the loss sum and the example
    /// count, so weights and step cannot disagree after a crash. The file is
    /// written beside the checkpoint and moved over it, so a save that stops
    /// partway leaves the previous checkpoint intact.
    private static func saveCheckpoint(
        model: Module,
        adaptersURL: URL,
        step: Int,
        lossSum: Float,
        lossCount: Int
    ) throws -> URL {
        let directory = adaptersURL.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(
            ".adapters-\(step)-\(UUID().uuidString).safetensors")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let parameters = Dictionary(uniqueKeysWithValues: model.trainableParameters().flattened())
        try save(
            arrays: parameters,
            metadata: ["step": "\(step)", "loss": "\(lossSum)", "count": "\(lossCount)"],
            url: temporary)
        if FileManager.default.fileExists(atPath: adaptersURL.path) {
            _ = try FileManager.default.replaceItemAt(adaptersURL, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: adaptersURL)
        }
        // The weights now carry the step, so a marker left by an older format
        // would only contradict them.
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("checkpoint.json"))
        return adaptersURL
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
    /// the cache it leaves is the context the target attends to. The turn then
    /// goes through as one causal query against that cache: its scores are
    /// `[heads, turn, L]`, the shape a prefill chunk already uses, and one
    /// graph covers every position of the turn.
    ///
    /// The approximation is the prefix: gradients reach the LoRA layers through
    /// the target positions only, not through the prefix's own hidden states.
    /// That is the same attachment a session's prefill has.
    ///
    /// The step runs inside `withError` because mlx-swift's default handler
    /// calls `fatalError` when no handler is installed: a Metal or allocation
    /// failure would otherwise take the app down with no message, instead of
    /// letting the trainer log it and stop the session over a checkpoint that
    /// survived.
    private nonisolated static func trainingStep(
        model: Module,
        optimizer: Adam,
        context: LMInput,
        inputs: MLXArray,
        labels: MLXArray
    ) throws -> Float? {
        try withError {
            try trainingStepUnchecked(
                model: model,
                optimizer: optimizer,
                context: context,
                inputs: inputs,
                labels: labels
            )
        }
    }

    private nonisolated static func trainingStepUnchecked(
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
        // The turn is one causal forward, not one forward per token: a
        // token-at-a-time loss builds a decoder graph per position, which for
        // a 181-token turn is thousands of Metal command buffers and a step
        // bound by submission rather than by the GPU. Against the prefilled
        // cache the batched forward computes the same per-position logits,
        // and the loss is the mean over its positions.
        let lossAndGrad = valueAndGrad(model: model) { model, arguments in
            guard let languageModel = model as? any LanguageModel else {
                return [MLXArray(Float(0))]
            }
            let output = languageModel(
                LMInput.Text(tokens: arguments[0]),
                cache: cache,
                state: contextState
            )
            return [
                crossEntropy(
                    logits: output.logits,
                    targets: arguments[1],
                    reduction: .sum
                ) / MLXArray(Float(positionCount))
            ]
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
    case promptIsNotTargetPrefix

    var errorDescription: String? {
        switch self {
        case .modelIsNotLanguageModel: "The loaded model is not a language model."
        case .contextPrefillDidNotComplete: "The prompt prefill left tokens for the caller to evaluate."
        case .contextPrefillLostState: "The prompt prefill returned no position state for the turn."
        case .lossIsNotFinite: "A training step produced a non-finite loss."
        case .promptIsNotTargetPrefix:
            "The prompt render is not a prefix of the example's full render, so the target's first tokens do not follow the prompt."
        }
    }
}

private struct AdapterFiles {
    var step: Int
    var lossSum: Float
    var lossCount: Int
    var adaptersURL: URL
}

private extension AdapterFiles {
    static func prepare(
        adapterDirectory: URL,
        configuration: TrainingConfiguration,
        parentAdapterDirectory: URL?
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
        let weights = adapterDirectory.appendingPathComponent("adapters.safetensors")
        // A save interrupted by a crash leaves its temporary file beside the
        // checkpoint; the checkpoint it was replacing is still the last valid
        // one, and the temporary file is never it.
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: adapterDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        for url in contents where url.lastPathComponent.hasPrefix(".adapters-") {
            try? FileManager.default.removeItem(at: url)
        }
        let checkpoint = checkpoint(at: weights, directory: adapterDirectory)
        if checkpoint.step > 0, FileManager.default.fileExists(atPath: weights.path) {
            return AdapterFiles(
                step: checkpoint.step,
                lossSum: checkpoint.lossSum,
                lossCount: checkpoint.lossCount,
                adaptersURL: weights
            )
        }
        let parentWeights = parentAdapterDirectory
            .map { $0.appendingPathComponent("adapters.safetensors") }
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        if parentWeights != nil {
            try? FileManager.default.removeItem(at: weights)
        }
        return AdapterFiles(step: 0, lossSum: 0, lossCount: 0, adaptersURL: weights)
    }

    /// The step a checkpoint holds lives in its safetensors metadata. An
    /// adapter written before that carried a `checkpoint.json` beside it, so
    /// fall back to the file for those.
    static func checkpoint(at weights: URL, directory: URL) -> (step: Int, lossSum: Float, lossCount: Int) {
        if let loaded = try? loadArraysAndMetadata(url: weights),
           let step = loaded.1["step"].flatMap(Int.init)
        {
            return (
                step,
                loaded.1["loss"].flatMap(Float.init) ?? 0,
                loaded.1["count"].flatMap(Int.init) ?? 0
            )
        }
        let marker = directory.appendingPathComponent("checkpoint.json")
        guard let data = try? Data(contentsOf: marker),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let step = object["step"] as? Int
        else { return (0, 0, 0) }
        return (
            step,
            (object["loss"] as? NSNumber)?.floatValue ?? 0,
            (object["count"] as? NSNumber)?.intValue ?? 0
        )
    }
}

extension ModelRuntime {
    /// The step an adapter directory resumes from, or zero when it holds no
    /// checkpoint. The trainer reads it to decide whether an interrupted
    /// session can continue.
    public static func adapterStep(at directory: URL) -> Int {
        AdapterFiles.checkpoint(
            at: directory.appendingPathComponent("adapters.safetensors"),
            directory: directory
        ).step
    }
}
