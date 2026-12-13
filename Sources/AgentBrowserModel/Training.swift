import CryptoKit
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
    /// SHA-256 of the exact model-facing example, including image bytes and
    /// extraction settings. The trainer uses it for deduplication and replay.
    public var contentHash: String
    public var admissionHash: String
    public var cohort: String
    public var split: String
    /// What the turn teaches: `critique` when the target calls the critique
    /// action, `action` otherwise. The trainer oversamples by this label and
    /// the step log carries it, so the critique loss is readable apart from
    /// the action loss it sits beside.
    public var turnType: String

    /// Whether the turn's call ends the task. The mixture presents these turns
    /// twice: the corpus holds few of them, and a policy that rarely sees an
    /// ending pokes the page after the task is already done.
    public var isTerminate: Bool

    /// The same assistant turn with its tool call removed. A render of it
    /// shares the turn's prose with the full render, so the tokens the call
    /// adds are the decision the loss has to learn; the rest is prose with an
    /// entropy floor.
    public var proseTarget: Chat.Message {
        Chat.Message(
            role: target.role,
            content: target.content,
            images: target.images,
            videos: target.videos,
            audios: target.audios
        )
    }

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
        viewportHeight: Double = 0,
        contentHash: String = "",
        admissionHash: String = "",
        cohort: String = "development",
        split: String = "development",
        turnType: String = "action",
        isTerminate: Bool = false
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
        self.contentHash = contentHash
        self.admissionHash = admissionHash
        self.cohort = cohort
        self.split = split
        self.turnType = turnType
        self.isTerminate = isTerminate
    }
}

public struct TrainingConfiguration: Sendable {
    public var checkpointEvery: Int
    public var adapterConfig: LoRAConfiguration
    public var learningRate: Float
    public var batchSize: Int
    public var randomSeed: UInt64
    public var datasetHash: String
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
        batchSize: Int = 1,
        randomSeed: UInt64 = 0,
        datasetHash: String = "",
        tools: [ToolSpec] = [],
        thinking: Bool = true
    ) {
        self.checkpointEvery = checkpointEvery
        self.adapterConfig = adapterConfig
        self.learningRate = learningRate
        self.batchSize = batchSize
        self.randomSeed = randomSeed
        self.datasetHash = datasetHash
        self.tools = tools
        self.thinking = thinking
    }
}

public enum TrainingDigest {
    public static func sha256(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func dataset(_ exampleHashes: [String]) -> String {
        let body = exampleHashes.enumerated().map { index, hash in
            "\(index):\(hash)"
        }.joined(separator: "\n")
        return sha256(Data(body.utf8))
    }
}

struct TrainingTargetBoundary: Equatable {
    var promptEnd: Int
    var targetEnd: Int

    var labelCount: Int { targetEnd - promptEnd }
    var inputStart: Int { promptEnd - 1 }
    var inputEnd: Int { targetEnd - 1 }

    static func resolve(prompt: [Int32], full: [Int32]) throws -> Self {
        guard prompt.count > 1,
              full.count > prompt.count,
              full.starts(with: prompt)
        else {
            throw TrainError.promptIsNotTargetPrefix
        }
        let suffixLength = commonSuffixLength(prompt, full)
        let targetEnd = full.count - suffixLength
        guard suffixLength > 0,
              targetEnd > prompt.count,
              targetEnd < full.count
        else {
            throw TrainError.targetBoundaryIsNotUnique(
                promptCount: prompt.count,
                fullCount: full.count,
                commonSuffix: suffixLength
            )
        }
        return Self(promptEnd: prompt.count, targetEnd: targetEnd)
    }

    private static func commonSuffixLength(_ first: [Int32], _ second: [Int32]) -> Int {
        for index in 0 ..< min(first.count, second.count) {
            if first[first.count - 1 - index] != second[second.count - 1 - index]
            {
                return index
            }
        }
        return min(first.count, second.count)
    }
}

/// The span of a target turn's tool call, found from the render of the same
/// turn without it. Both renders share the turn's prose on either side of the
/// call, so the first and last differing tokens bracket the decision.
struct TrainingTargetParts: Equatable {
    var decisionStart: Int
    var decisionEnd: Int

    /// A turn whose prose and full renders share no boundary yields nil: the
    /// template separated the call in a way this comparison cannot name, and
    /// the step log reports the whole turn rather than an invented split.
    static func resolve(
        full: [Int32],
        prose: [Int32],
        target: TrainingTargetBoundary
    ) -> Self? {
        let shared = min(full.count, prose.count)
        var prefix = 0
        while prefix < shared, full[prefix] == prose[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < shared - prefix,
              full[full.count - 1 - suffix] == prose[prose.count - 1 - suffix]
        {
            suffix += 1
        }
        let start = max(target.promptEnd, min(prefix, target.targetEnd))
        let end = max(start, min(target.targetEnd, full.count - suffix))
        guard end > start else { return nil }
        return Self(decisionStart: start, decisionEnd: end)
    }

    var tokenCount: Int { decisionEnd - decisionStart }
}

public struct TrainingUpdate: Sendable {
    public var step: Int
    /// The running mean over the session's steps.
    public var loss: Float
    /// This step's own loss, before it joins the running mean.
    public var stepLoss: Float = 0
    /// The turn's loss over the tool call and over the prose around it, each
    /// the mean of its own tokens. A critique's floor is the prose entropy
    /// floor; only the call's number says whether the decision was learned.
    public var decisionLoss: Float?
    public var decisionTokens: Int = 0
    public var proseLoss: Float?
    public var proseTokens: Int = 0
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
    /// The turn type of the step this update reports.
    public var turnType: String = "action"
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
        guard configuration.batchSize == 1 else {
            throw TrainError.batchSizeUnsupported(configuration.batchSize)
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
        let randomState = MLXRandom.RandomState(seed: configuration.randomSeed)
        let result = try await withRandomState(randomState) {
            try await container.perform { (context: ModelContext) async throws -> TrainingResult in
                let languageModel = context.model
                let adapter = try LoRAContainer.from(
                    model: languageModel,
                    configuration: configuration.adapterConfig
                )
                defer {
                    context.model.unload(adapter: adapter)
                }
                let optimizer = Adam(learningRate: configuration.learningRate)
                let model = context.model
                if initialStep > 0 {
                    try Self.restoreCheckpoint(
                        model: model,
                        optimizer: optimizer,
                        randomState: randomState,
                        url: prepared.checkpointURL,
                        datasetHash: configuration.datasetHash,
                        randomSeed: configuration.randomSeed,
                        learningRate: configuration.learningRate
                    )
                    try Self.saveServingWeights(
                        model: model,
                        adaptersURL: adaptersURL,
                        step: initialStep,
                        lossSum: prepared.lossSum,
                        lossCount: prepared.lossCount
                    )
                } else if let parentWeights {
                    try LoRATrain.loadLoRAWeights(model: model, url: parentWeights)
                }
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
                    let promptInput = try await context.processor.prepare(
                        input: UserInput(
                            chat: promptMessages,
                            processing: imageProcessing,
                            tools: configuration.tools,
                            additionalContext: ["enable_thinking": configuration.thinking])
                    )
                    let fullTokens = fullInput.text.tokens
                    let promptTokens = promptInput.text.tokens
                    let renderedTokens: [Int32] = fullTokens.asArray(Int32.self)
                    let promptRendered: [Int32] = promptTokens.asArray(Int32.self)
                    let boundary = try TrainingTargetBoundary.resolve(
                        prompt: promptRendered,
                        full: renderedTokens
                    )
                    let proseInput = try await context.processor.prepare(
                        input: UserInput(
                            chat: promptMessages + [example.proseTarget],
                            processing: imageProcessing,
                            tools: configuration.tools,
                            additionalContext: ["enable_thinking": configuration.thinking])
                    )
                    let proseRendered: [Int32] = proseInput.text.tokens.asArray(Int32.self)
                    let parts = TrainingTargetParts.resolve(
                        full: renderedTokens,
                        prose: proseRendered,
                        target: boundary
                    )
                    let labels = fullTokens[0..., boundary.promptEnd ..< boundary.targetEnd]
                    let contextInput = LMInput(
                        text: .init(
                            tokens: promptTokens[0..., 0 ..< boundary.inputStart],
                            mask: promptInput.text.mask?[0..., 0 ..< boundary.inputStart]),
                        image: promptInput.image,
                        video: promptInput.video
                    )
                    let losses = try Self.trainingStep(
                        model: model,
                        optimizer: optimizer,
                        context: contextInput,
                        inputs: fullTokens[0..., boundary.inputStart ..< boundary.inputEnd],
                        labels: labels,
                        parts: parts,
                        boundary: boundary
                    )
                    guard let losses else { continue }
                    let lossValue = losses.loss
                    guard lossValue.isFinite else { throw TrainError.lossIsNotFinite }
                    totalLoss += lossValue
                    lossCount += 1
                    step += 1
                    let checkpoint: URL?
                    if step % configuration.checkpointEvery == 0 {
                        checkpoint = try Self.saveCheckpoint(
                            model: model,
                            optimizer: optimizer,
                            randomState: randomState,
                            adaptersURL: adaptersURL,
                            checkpointURL: prepared.checkpointURL,
                            datasetHash: configuration.datasetHash,
                            randomSeed: configuration.randomSeed,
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
                        decisionLoss: losses.decisionLoss,
                        decisionTokens: losses.decisionTokens,
                        proseLoss: losses.proseLoss,
                        proseTokens: losses.proseTokens,
                        checkpoint: checkpoint,
                        tokens: renderedTokens.count,
                        turn: labels.dim(-1),
                        images: promptMessages.reduce(0) { $0 + $1.images.count },
                        activeMemory: Memory.activeMemory,
                        cacheMemory: Memory.cacheMemory,
                        peakMemory: Memory.peakMemory,
                        turnType: example.turnType
                    ))
                    if shouldStop() { break }
                }
                // A session that stops between checkpoint boundaries still leaves
                // its last step on disk, so the next one resumes from it.
                if step > initialStep, step % configuration.checkpointEvery != 0 {
                    try Self.saveCheckpoint(
                        model: model,
                        optimizer: optimizer,
                        randomState: randomState,
                        adaptersURL: adaptersURL,
                        checkpointURL: prepared.checkpointURL,
                        datasetHash: configuration.datasetHash,
                        randomSeed: configuration.randomSeed,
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
        }
        return result
    }

    private static let optimizerStatePrefix = "__training_optimizer."
    private static let randomStateKey = "__training_random"

    /// The resumable file contains adapter weights, Adam moments and RNG
    /// state. `adapters.safetensors` is exported from the same step for serving,
    /// but it intentionally contains only weights.
    @discardableResult
    private static func saveCheckpoint(
        model: Module,
        optimizer: Adam,
        randomState: MLXRandom.RandomState,
        adaptersURL: URL,
        checkpointURL: URL,
        datasetHash: String,
        randomSeed: UInt64,
        step: Int,
        lossSum: Float,
        lossCount: Int
    ) throws -> URL {
        let directory = adaptersURL.deletingLastPathComponent()
        eval(model, optimizer, randomState)
        let parameters = Dictionary(uniqueKeysWithValues: model.trainableParameters().flattened())
        let optimizerState = optimizer.innerState()
        let random = randomState.innerState()
        guard random.count == 1 else {
            throw TrainError.randomStateMissing
        }
        var checkpoint = parameters
        for (index, state) in optimizerState.enumerated() {
            checkpoint["\(optimizerStatePrefix)\(String(format: "%06d", index))"] = state
        }
        checkpoint[randomStateKey] = random[0]
        let checkpointTemporary = directory.appendingPathComponent(
            ".training-\(step)-\(UUID().uuidString).safetensors")
        defer { try? FileManager.default.removeItem(at: checkpointTemporary) }
        try save(
            arrays: checkpoint,
            metadata: [
                "step": "\(step)",
                "loss": "\(lossSum)",
                "count": "\(lossCount)",
                "optimizer_count": "\(optimizerState.count)",
                "dataset_hash": datasetHash,
                "random_seed": "\(randomSeed)",
                "learning_rate": "\(optimizer.learningRate)",
                "format": "agent-browser-training-v2",
            ],
            url: checkpointTemporary)
        try replaceFile(checkpointTemporary, with: checkpointURL)

        try saveServingWeights(
            model: model,
            adaptersURL: adaptersURL,
            parameters: parameters,
            step: step,
            lossSum: lossSum,
            lossCount: lossCount
        )
        return adaptersURL
    }

    private static func saveServingWeights(
        model: Module,
        adaptersURL: URL,
        parameters: [String: MLXArray]? = nil,
        step: Int,
        lossSum: Float,
        lossCount: Int
    ) throws {
        let directory = adaptersURL.deletingLastPathComponent()
        eval(model)
        let servingParameters =
            parameters
            ?? Dictionary(uniqueKeysWithValues: model.trainableParameters().flattened())
        let adapterTemporary = directory.appendingPathComponent(
            ".adapters-\(step)-\(UUID().uuidString).safetensors")
        defer { try? FileManager.default.removeItem(at: adapterTemporary) }
        try save(
            arrays: servingParameters,
            metadata: ["step": "\(step)", "loss": "\(lossSum)", "count": "\(lossCount)"],
            url: adapterTemporary)
        try replaceFile(adapterTemporary, with: adaptersURL)
    }

    private static func restoreCheckpoint(
        model: Module,
        optimizer: Adam,
        randomState: MLXRandom.RandomState,
        url: URL,
        datasetHash: String,
        randomSeed: UInt64,
        learningRate: Float
    ) throws {
        let loaded = try loadArraysAndMetadata(url: url)
        guard loaded.1["format"] == "agent-browser-training-v2",
              loaded.1["dataset_hash"] == datasetHash,
              loaded.1["random_seed"] == "\(randomSeed)",
              loaded.1["learning_rate"] == "\(learningRate)",
              let expectedCount = loaded.1["optimizer_count"].flatMap(Int.init)
        else {
            throw TrainError.optimizerStateMissing
        }
        let optimizerArrays = loaded.0
            .filter { $0.key.hasPrefix(optimizerStatePrefix) }
            .sorted { $0.key < $1.key }
            .map(\.value)
        guard optimizerArrays.count == expectedCount,
              let savedRandom = loaded.0[randomStateKey]
        else {
            throw TrainError.optimizerStateMissing
        }
        let parameters = loaded.0.filter {
            !$0.key.hasPrefix(optimizerStatePrefix) && $0.key != randomStateKey
        }
        try model.update(
            parameters: ModuleParameters.unflattened(parameters),
            verify: .noUnusedKeys
        )
        eval(model)
        try restoreOptimizerState(
            model: model,
            optimizer: optimizer,
            arrays: optimizerArrays
        )
        guard let currentRandom = randomState.innerState().first else {
            throw TrainError.randomStateMissing
        }
        currentRandom._updateInternal(savedRandom)
        eval(optimizer, randomState)
    }

    static func restoreOptimizerState(
        model: Module,
        optimizer: Adam,
        arrays: [MLXArray]
    ) throws {
        let zeroGradients = model.trainableParameters().mapValues {
            MLXArray.zeros(like: $0)
        }
        optimizer.update(model: model, gradients: zeroGradients)
        eval(model, optimizer)
        let state = optimizer.innerState()
        guard state.count == arrays.count else {
            throw TrainError.optimizerStateShapeMismatch(
                expected: state.count,
                actual: arrays.count
            )
        }
        for (current, saved) in zip(state, arrays) {
            guard current.shape == saved.shape, current.dtype == saved.dtype else {
                throw TrainError.optimizerStateShapeMismatch(
                    expected: state.count,
                    actual: arrays.count
                )
            }
            current._updateInternal(saved)
        }
        eval(optimizer)
    }

    private static func replaceFile(_ source: URL, with destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            let replaced = try FileManager.default.replaceItemAt(
                destination,
                withItemAt: source
            )
            guard let replaced else {
                throw TrainError.checkpointReplacement(
                    expected: destination.path,
                    actual: "nil"
                )
            }
            guard replaced.standardizedFileURL == destination.standardizedFileURL else {
                throw TrainError.checkpointReplacement(
                    expected: destination.path,
                    actual: replaced.path
                )
            }
        } else {
            try FileManager.default.moveItem(at: source, to: destination)
        }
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
        labels: MLXArray,
        parts: TrainingTargetParts?,
        boundary: TrainingTargetBoundary
    ) throws -> TrainingStepLosses? {
        try withError {
            try trainingStepUnchecked(
                model: model,
                optimizer: optimizer,
                context: context,
                inputs: inputs,
                labels: labels,
                parts: parts,
                boundary: boundary
            )
        }
    }

    private nonisolated static func trainingStepUnchecked(
        model: Module,
        optimizer: Adam,
        context: LMInput,
        inputs: MLXArray,
        labels: MLXArray,
        parts: TrainingTargetParts?,
        boundary: TrainingTargetBoundary
    ) throws -> TrainingStepLosses? {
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
        //
        // The decision and the prose are two means over the same per-token
        // loss, so the split costs no extra pass. `valueAndGrad`
        // differentiates the first output only, so the update stays the whole
        // turn's mean and the two subsets ride along as stopped values. A
        // target that carries no prose leaves the whole turn to the call, so
        // the step reports the decision's mean and no prose mean rather than
        // hiding both.
        var decisionMask: MLXArray?
        let decisionTokenCount = parts?.tokenCount ?? 0
        let proseTokenCount = max(0, boundary.labelCount - decisionTokenCount)
        if let parts, decisionTokenCount > 0 {
            var weights = [Float](repeating: 0, count: boundary.labelCount)
            let start = parts.decisionStart - boundary.promptEnd
            for index in start ..< (start + decisionTokenCount) {
                weights[index] = 1
            }
            decisionMask = MLXArray(weights)
        }
        let lossAndGrad = valueAndGrad(model: model) { model, arguments in
            guard let languageModel = model as? any LanguageModel else {
                return [MLXArray(Float(0))]
            }
            let output = languageModel(
                LMInput.Text(tokens: arguments[0]),
                cache: cache,
                state: contextState
            )
            let perToken = crossEntropy(
                logits: output.logits,
                targets: arguments[1],
                reduction: .none
            )
            let loss = perToken.sum() / MLXArray(Float(positionCount))
            guard let decisionMask else { return [loss] }
            let decisionMean =
                (perToken * decisionMask).sum() / MLXArray(Float(decisionTokenCount))
            guard proseTokenCount > 0 else { return [loss, decisionMean] }
            return [
                loss,
                decisionMean,
                (perToken * (1 - decisionMask)).sum() / MLXArray(Float(proseTokenCount)),
            ]
        }
        let (values, gradients) = lossAndGrad(model, [inputs, labels])
        optimizer.update(model: model, gradients: gradients)
        eval(model, optimizer, values)
        return TrainingStepLosses(
            loss: values[0].item(Float.self),
            decisionLoss: values.count > 1 ? values[1].item(Float.self) : nil,
            decisionTokens: decisionMask == nil ? 0 : decisionTokenCount,
            proseLoss: values.count > 2 ? values[2].item(Float.self) : nil,
            proseTokens: values.count > 2 ? proseTokenCount : 0
        )
    }
}

/// One step's loss and its decision/prose split, when the target's tool call
/// could be separated from the prose around it.
struct TrainingStepLosses {
    var loss: Float
    var decisionLoss: Float?
    var decisionTokens: Int
    var proseLoss: Float?
    var proseTokens: Int
}

enum TrainError: Error, LocalizedError {
    case batchSizeUnsupported(Int)
    case modelIsNotLanguageModel
    case contextPrefillDidNotComplete
    case contextPrefillLostState
    case lossIsNotFinite
    case promptIsNotTargetPrefix
    case targetBoundaryIsNotUnique(
        promptCount: Int,
        fullCount: Int,
        commonSuffix: Int
    )
    case optimizerStateMissing
    case optimizerStateShapeMismatch(expected: Int, actual: Int)
    case randomStateMissing
    case checkpointReplacement(expected: String, actual: String)

    var errorDescription: String? {
        switch self {
        case .batchSizeUnsupported(let size):
            "Training batch size \(size) is unsupported; only batch size 1 is implemented."
        case .modelIsNotLanguageModel: "The loaded model is not a language model."
        case .contextPrefillDidNotComplete: "The prompt prefill left tokens for the caller to evaluate."
        case .contextPrefillLostState: "The prompt prefill returned no position state for the turn."
        case .lossIsNotFinite: "A training step produced a non-finite loss."
        case .promptIsNotTargetPrefix:
            "The prompt render is not a prefix of the example's full render, so the target's first tokens do not follow the prompt."
        case .targetBoundaryIsNotUnique(
            let promptCount, let fullCount, let commonSuffix
        ):
            "The target end could not be separated from the chat template's next-turn generation prompt (prompt=\(promptCount), full=\(fullCount), common-suffix=\(commonSuffix))."
        case .optimizerStateMissing:
            "The training checkpoint has no complete Adam optimizer state."
        case .optimizerStateShapeMismatch(let expected, let actual):
            "The training checkpoint optimizer state has \(actual) arrays; the current model requires \(expected)."
        case .randomStateMissing:
            "The training checkpoint has no RNG state."
        case .checkpointReplacement(let expected, let actual):
            "The checkpoint replacement returned \(actual) instead of \(expected)."
        }
    }
}

private struct AdapterFiles {
    var step: Int
    var lossSum: Float
    var lossCount: Int
    var adaptersURL: URL
    var checkpointURL: URL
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
        let checkpointURL = adapterDirectory.appendingPathComponent(
            "training-checkpoint.safetensors")
        // A save interrupted by a crash leaves its temporary file beside the
        // checkpoint; the checkpoint it was replacing is still the last valid
        // one, and the temporary file is never it.
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: adapterDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        for url in contents
            where url.lastPathComponent.hasPrefix(".adapters-")
                || url.lastPathComponent.hasPrefix(".training-")
        {
            try? FileManager.default.removeItem(at: url)
        }
        let checkpoint = checkpoint(at: checkpointURL)
        if checkpoint.step > 0 {
            return AdapterFiles(
                step: checkpoint.step,
                lossSum: checkpoint.lossSum,
                lossCount: checkpoint.lossCount,
                adaptersURL: weights,
                checkpointURL: checkpointURL
            )
        }
        let parentWeights = parentAdapterDirectory
            .map { $0.appendingPathComponent("adapters.safetensors") }
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        if parentWeights != nil {
            try? FileManager.default.removeItem(at: weights)
        }
        return AdapterFiles(
            step: 0,
            lossSum: 0,
            lossCount: 0,
            adaptersURL: weights,
            checkpointURL: checkpointURL
        )
    }

    static func checkpoint(at checkpointURL: URL) -> (
        step: Int, lossSum: Float, lossCount: Int
    ) {
        guard let loaded = try? loadArraysAndMetadata(url: checkpointURL),
              loaded.1["format"] == "agent-browser-training-v2",
              let step = loaded.1["step"].flatMap(Int.init)
        else {
            return (0, 0, 0)
        }
        return (
            step,
            loaded.1["loss"].flatMap(Float.init) ?? 0,
            loaded.1["count"].flatMap(Int.init) ?? 0
        )
    }

    static func servingStep(at adaptersURL: URL) -> Int {
        guard let loaded = try? loadArraysAndMetadata(url: adaptersURL) else { return 0 }
        return loaded.1["step"].flatMap(Int.init) ?? 0
    }
}

extension ModelRuntime {
    /// The step an adapter directory resumes from, or zero when it holds no
    /// checkpoint. The trainer reads it to decide whether an interrupted
    /// session can continue.
    public static func adapterStep(at directory: URL) -> Int {
        AdapterFiles.checkpoint(
            at: directory.appendingPathComponent("training-checkpoint.safetensors")
        ).step
    }

    public static func adapterServingStep(at directory: URL) -> Int {
        AdapterFiles.servingStep(
            at: directory.appendingPathComponent("adapters.safetensors")
        )
    }
}
