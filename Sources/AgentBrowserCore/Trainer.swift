import AgentBrowserModel
import Foundation
import MLXLMCommon

final class LockedSettings: @unchecked Sendable {
    private let lock = NSLock()
    private var value: AgentSettings

    init(_ value: AgentSettings) { self.value = value }

    var settings: AgentSettings {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private enum TrainingDataError: Error, LocalizedError {
    case datasetHashMismatch
    case exampleHashMismatch
    case immutableImageConflict(path: String)
    case invalidTarget
    case missingImage(path: String)
    case noEligibleTargets
    case incompleteStepReviews(missing: [Int])
    case invalidRunEvidence(String)
    case sourceImageChanged(path: String)
    case checkpointExportMismatch

    var errorDescription: String? {
        switch self {
        case .datasetHashMismatch:
            "The frozen dataset hash no longer matches its ordered examples."
        case .exampleHashMismatch:
            "A frozen example no longer matches its canonical full-content hash."
        case .immutableImageConflict(let path):
            "The frozen image at \(path) conflicts with an existing image hash."
        case .invalidTarget:
            "The example has no usable assistant tool-call target."
        case .missingImage(let path):
            "The example references a missing capture at \(path)."
        case .noEligibleTargets:
            "The run has no assistant turns admitted by its step review."
        case .incompleteStepReviews(let missing):
            "The run has no explicit step review for assistant turns \(missing.map(String.init).joined(separator: ", "))."
        case .invalidRunEvidence(let reason):
            "The run's verification evidence is invalid: \(reason)"
        case .sourceImageChanged(let path):
            "The source capture changed during immutable extraction at \(path)."
        case .checkpointExportMismatch:
            "The serving LoRA weights and resumable checkpoint do not hold the same completed step."
        }
    }
}

final class TaskActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false

    var isRunning: Bool {
        get { lock.withLock { running } }
        set { lock.withLock { running = newValue } }
    }
}

struct TrainerUpdate: Sendable {
    var state: String
    var step: Int
    /// The running mean over the session's steps.
    var loss: Float?
    /// This step's own loss, when the update comes from a training step.
    var stepLoss: Float?
    var adapter: String?
    var message: String
    /// Seconds spent in the current training session. The first step's value
    /// is the cost of one example, which is what estimates a longer session.
    var elapsed: TimeInterval
    /// The last step's sequence shape and MLX memory counters. They are zero
    /// outside a training step. `tokens` is the example's window, which is
    /// prefilled as context; `turn` is the assistant turn the loss covers.
    var tokens: Int = 0
    var turn: Int = 0
    var images: Int = 0
    var activeMemory: Int = 0
    var cacheMemory: Int = 0
    var peakMemory: Int = 0
    /// The trained turn's type, so the step log separates the critique loss
    /// from the action loss it shares a mean with.
    var turnType: String = "action"
    /// The last step's loss over the turn's tool call and over its prose, when
    /// the target's call could be separated from the text around it. The call
    /// is the decision; the prose carries an entropy floor that holds the turn
    /// mean up after the decision has been learned.
    var decisionLoss: Float?
    var decisionTokens: Int = 0
    var proseLoss: Float?
    var proseTokens: Int = 0
}

/// Watches the trajectories directory and turns rated runs into examples. A
/// session starts when enough new examples exist, trains while no task runs,
/// checkpoints as it goes, and leaves its last checkpoint as a candidate
/// adapter. The trainer yields at the next step boundary when a task starts.
final class Trainer: @unchecked Sendable {
    private static let eligibilityVersion = "training-eligibility-v2"
    private static let extractionVersion = "training-extraction-v2"

    private let runtime: ModelRuntime
    private let adapterStore: AdapterStore
    private let settings: LockedSettings
    private let activity: TaskActivity
    private var task: Task<Void, Never>?
    private let lock = NSLock()
    private var latestStep = 0
    private var latestLoss: Float?
    private var latestStepLoss: Float?
    private var latestAdapter: String?
    private var latestState = "waiting"
    private var latestMessage = ""
    private var sessionStartedAt: Date?
    /// The error a session threw. The same weights hit the same error, so the
    /// dataset is not offered again in this app run; a restart is the way to
    /// retry after fixing the runtime.
    private var failedSession: String?

    /// A training step is a blocking GPU call, so the closure has to be
    /// `@Sendable`: a non-Sendable one would inherit the main actor from
    /// whoever set it and be called off it.
    var onUpdate: (@Sendable (TrainerUpdate) -> Void)?

    init(
        runtime: ModelRuntime,
        adapterStore: AdapterStore,
        settings: LockedSettings,
        activity: TaskActivity
    ) {
        self.runtime = runtime
        self.adapterStore = adapterStore
        self.settings = settings
        self.activity = activity
    }

    func start() {
        lock.lock()
        guard task == nil else { lock.unlock(); return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.loop()
        }
        self.task = task
        lock.unlock()
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// Cancels the session and returns once it is out of the training state,
    /// or after `grace`. The training loop observes cancellation only at a
    /// step boundary, because a step is one blocking GPU call.
    @discardableResult
    func stopAndWait(grace: Duration) async -> Bool {
        stop()
        let deadline = ContinuousClock.now.advanced(by: grace)
        while isTraining, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return !isTraining
    }

    /// Sleeps while the loop is still wanted. Cancellation ends the sleep, and
    /// the caller must leave rather than fall through into the work that
    /// follows: a root switch cancels the trainer so no step lands in the new
    /// directory.
    private func pause(_ seconds: Double) async -> Bool {
        guard !Task.isCancelled else { return false }
        try? await Task.sleep(for: .seconds(seconds))
        return !Task.isCancelled
    }

    private var isTraining: Bool {
        lock.lock()
        defer { lock.unlock() }
        return latestState == "training"
    }

    func status() -> TrainerUpdate {
        lock.lock()
        defer { lock.unlock() }
        return TrainerUpdate(
            state: latestState,
            step: latestStep,
            loss: latestLoss,
            stepLoss: latestStepLoss,
            adapter: latestAdapter,
            message: latestMessage,
            elapsed: sessionStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        )
    }

    private func loop() async {
        while !Task.isCancelled {
            let settings = self.settings.settings
            if evaluationIsolationIsActive() {
                set(
                    state: "off",
                    message: "Trainer is disabled by an immutable evaluation isolation marker."
                )
                guard await pause(30) else { return }
                continue
            }
            if settings.trainingEnabled, settings.trainingBatchSize != 1 {
                set(
                    state: "off",
                    message: "Training batch size \(settings.trainingBatchSize) is unsupported; only batch size 1 is implemented."
                )
                guard await pause(30) else { return }
                continue
            }
            collectComparisons(settings)
            if !settings.trainingEnabled {
                set(state: "off", message: "Trainer is off in settings.")
                guard await pause(10) else { return }
                continue
            }
            if activity.isRunning {
                set(state: "paused", message: "Paused while an agent task runs.")
                guard await pause(2) else { return }
                continue
            }
            if let reason = budgetReason(settings) {
                set(state: "stopped", message: reason)
                guard await pause(30) else { return }
                continue
            }
            // A session that threw left its dataset unconsumed, and the same
            // weights hit the same error: this app run stops offering it.
            if let failed = failedSession {
                set(
                    state: "stopped",
                    message: "Training failed on the frozen examples: \(failed)"
                )
                guard await pause(30) else { return }
                continue
            }
            // An interrupted session resumes before new examples are collected:
            // the runs it was training on are recorded beside its checkpoint,
            // and the examples before the checkpoint are not offered again.
            if let resumed = resumedSession() {
                await runSession(resumed, settings: settings)
                continue
            }
            if let candidate = adapterStore.candidateID {
                set(
                    state: "waiting",
                    adapter: candidate,
                    message: "Candidate \(candidate) is awaiting isolated paired evaluation."
                )
                guard await pause(10) else { return }
                continue
            }
            let collected: CollectedExamples
            if let datasetPath = settings.trainingDataset, !datasetPath.isEmpty {
                // The fit experiment trains from a frozen dataset: it carries
                // the examples and images, so nothing is collected from runs.
                do {
                    collected = try collectedFromDataset(
                        try loadDataset(at: URL(fileURLWithPath: datasetPath))
                    )
                } catch {
                    failedSession = error.localizedDescription
                    set(
                        state: "stopped",
                        message: "Training failed on the frozen dataset: \(error.localizedDescription)"
                    )
                    guard await pause(30) else { return }
                    continue
                }
            } else {
                collected = collectExamples(settings)
            }
            if collected.examples.count < settings.trainingSessionExamples {
                set(
                    state: "waiting",
                    message: "\(collected.examples.count)/\(settings.trainingSessionExamples) new examples.")
                guard await pause(10) else { return }
                continue
            }
            await runSession(newSession(collected, settings: settings), settings: settings)
        }
    }

    /// One session's inputs. A fresh session builds it from the examples it
    /// just collected; a resumed one rebuilds the examples from the runs its
    /// checkpoint recorded and continues from the step the weights hold.
    private struct TrainingSession {
        var id: String
        var directory: URL
        var manifest: AdapterManifest
        var examples: [TrainingExample]
        var dataset: SessionDataset
        var passes: Int
        var checkpointEvery: Int
        var initialStep: Int
        var randomSeed: UInt64
        var learningRate: Float
        var rank: Int
        var critiqueOversample: Int
    }

    private struct CollectedExamples {
        var entries: [ExtractedExample] = []

        var examples: [TrainingExample] { entries.map(\.example) }
    }

    private struct ExtractedExample {
        var example: TrainingExample
        var dataset: DatasetExample
    }

    private struct CanonicalExampleContent {
        var hash: String
        var imageHashes: [String: String]
    }

    private struct DatasetExample: Codable {
        var ordinal: Int
        var contentHash: String
        var admissionID: String
        var admissionHash: String
        var sourcePath: String
        var sourceRunID: String
        var sourceVersionHash: String
        var ratingHash: String
        var reviewHash: String
        var verificationHash: String
        var identityHash: String
        var attemptID: String
        var ratingScore: Double
        var reviewDecision: Bool
        var verifierVersion: Int
        var ratingVersion: Int
        var reviewVersion: Int
        var eligibilityVersion: String
        var extractionVersion: String
        var cohort: String
        var split: String
        var originalMessageIndex: Int
        var turn: Int
        var recentCaptures: Int
        var imageHashes: [String: String]
        var record: ConversationRecord
    }

    private struct SessionDataset: Codable {
        var schemaVersion: Int = 1
        var hash: String
        var examples: [DatasetExample]
        var cohortCounts: [String: Int]
    }

    /// The session record points only at the frozen dataset beside the
    /// checkpoint. Source trajectories may be deleted or rerated later
    /// without changing resume order or content.
    private struct SessionRecord: Codable {
        var datasetHash: String
        var exampleCount: Int
        var passes: Int
        var checkpointEvery: Int
        var recentCaptures: Int
        var randomSeed: UInt64
        var learningRate: Float
        /// Older records predate the field; one pass over the examples is the
        /// behaviour they were written with.
        var critiqueOversample: Int

        private enum CodingKeys: String, CodingKey {
            case datasetHash, exampleCount, passes, checkpointEvery, recentCaptures
            case randomSeed, learningRate, critiqueOversample
        }

        init(
            datasetHash: String,
            exampleCount: Int,
            passes: Int,
            checkpointEvery: Int,
            recentCaptures: Int,
            randomSeed: UInt64,
            learningRate: Float,
            critiqueOversample: Int
        ) {
            self.datasetHash = datasetHash
            self.exampleCount = exampleCount
            self.passes = passes
            self.checkpointEvery = checkpointEvery
            self.recentCaptures = recentCaptures
            self.randomSeed = randomSeed
            self.learningRate = learningRate
            self.critiqueOversample = critiqueOversample
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            datasetHash = try container.decode(String.self, forKey: .datasetHash)
            exampleCount = try container.decode(Int.self, forKey: .exampleCount)
            passes = try container.decode(Int.self, forKey: .passes)
            checkpointEvery = try container.decode(Int.self, forKey: .checkpointEvery)
            recentCaptures = try container.decode(Int.self, forKey: .recentCaptures)
            randomSeed = try container.decode(UInt64.self, forKey: .randomSeed)
            learningRate = try container.decode(Float.self, forKey: .learningRate)
            critiqueOversample =
                try container.decodeIfPresent(Int.self, forKey: .critiqueOversample) ?? 1
        }
    }

    private struct ExperienceTransition: Codable {
        var state: String
        var at: Date
    }

    private struct ExperienceRecord: Codable {
        var id: String
        var sourcePath: String
        var runID: String
        var sourceVersionHash: String
        var ratingHash: String
        var reviewHash: String
        var verificationHash: String?
        var identityHash: String?
        var attemptID: String?
        var state: String
        var reason: String?
        var exampleHashes: [String]
        var transitions: [ExperienceTransition]
    }

    private struct ExperienceLedger: Codable {
        var schemaVersion: Int = 2
        var legacyPaths: [String] = []
        var records: [String: ExperienceRecord] = [:]
    }

    private struct RunAdmission: Codable {
        var id: String
        var sourcePath: String
        var runID: String
        var sourceVersionHash: String
        var ratingHash: String
        var reviewHash: String
        var verificationHash: String
        var identityHash: String
        var attemptID: String
        var verifierVersion: Int
        var ratingVersion: Int
        var reviewVersion: Int
        var eligibilityVersion: String
    }

    private func newSession(_ collected: CollectedExamples, settings: AgentSettings) -> TrainingSession {
        let id = "candidate-\(Int(Date().timeIntervalSince1970))"
        let parent = adapterStore.activeID
        let directory = AppPaths.adapters.appendingPathComponent(id, isDirectory: true)
        let passes = max(1, settings.trainingPasses)
        let learningRate = settings.trainingLearningRate ?? 1e-5
        let rank = max(1, settings.trainingRank)
        let critiqueOversample = max(1, settings.trainingCritiqueOversample)
        let datasetHash = TrainingDigest.dataset(collected.examples.map(\.contentHash))
        var cohortCounts = [
            "teacher": 0,
            "development": 0,
            "validation": 0,
            "test": 0,
        ]
        for entry in collected.entries {
            cohortCounts[entry.dataset.cohort, default: 0] += 1
        }
        let seedHash = TrainingDigest.sha256(Data(datasetHash.utf8)).dropFirst("sha256:".count)
        let randomSeed = UInt64(seedHash.prefix(16), radix: 16) ?? 0
        let manifest = AdapterManifest(
            id: id,
            baseModel: runtime.modelName,
            parentAdapter: parent,
            experienceHash: datasetHash,
            datasetCohorts: cohortCounts,
            datasetSchemaVersion: 1,
            hyperparameters: [
                "rank": "\(rank)",
                "scale": "2",
                "critique_oversample": "\(critiqueOversample)",
                "learning_rate": "\(learningRate)",
                "batch_size": "1",
                "passes": "\(passes)",
            ],
            systemPrompt: collected.examples.first?.systemPrompt ?? "",
            gridColumns: collected.examples.first?.gridColumns ?? 0,
            gridRows: collected.examples.first?.gridRows ?? 0,
            viewportWidth: collected.examples.first?.viewportWidth ?? 0,
            viewportHeight: collected.examples.first?.viewportHeight ?? 0,
            recentCaptures: settings.recentCaptures,
            createdAt: Date(),
            status: "training"
        )
        return TrainingSession(
            id: id,
            directory: directory,
            manifest: manifest,
            examples: collected.examples,
            dataset: SessionDataset(
                hash: datasetHash,
                examples: collected.entries.enumerated().map { index, entry in
                    var dataset = entry.dataset
                    dataset.ordinal = index
                    return dataset
                },
                cohortCounts: cohortCounts
            ),
            passes: passes,
            checkpointEvery: settings.checkpointEverySteps,
            initialStep: 0,
            randomSeed: randomSeed,
            learningRate: Float(learningRate),
            rank: rank,
            critiqueOversample: critiqueOversample
        )
    }

    private func runSession(_ originalSession: TrainingSession, settings: AgentSettings) async {
        var session = originalSession
        let id = session.id
        let directory = session.directory
        sessionStartedAt = Date()
        // The oversample repeats critique turns in place, so the step count is
        // the expanded pass, not the collected example count.
        let passExamples = Self.expanded(
            session.examples,
            critiqueOversample: session.critiqueOversample
        )
        let scope =
            session.passes > 1
            ? "\(passExamples.count) examples \(session.passes) times each"
            : "\(passExamples.count) examples"
        let resume = session.initialStep > 0
        set(
            state: "training",
            step: session.initialStep,
            adapter: id,
            message: resume
                ? "Resuming \(scope) from \(session.manifest.parentAdapter ?? "base") at step \(session.initialStep)."
                : "Training \(scope) from \(session.manifest.parentAdapter ?? "base")."
        )
        do {
            if session.initialStep == 0 {
                session = try writeNewSession(session)
            }
            adapterStore.write(session.manifest)
            let sessionExamples = (0 ..< max(1, session.passes)).flatMap { _ in passExamples }
            let result = try await runtime.train(
                examples: sessionExamples,
                adapterDirectory: directory,
                parentAdapterDirectory: session.manifest.parentAdapter.flatMap { adapterStore.directory(for: $0) },
                configuration: TrainingConfiguration(
                    checkpointEvery: session.checkpointEvery,
                    adapterConfig: .init(
                        numLayers: 4,
                        loraParameters: .init(
                            rank: session.rank,
                            scale: 2.0,
                            dropout: 0.0
                        )
                    ),
                    learningRate: session.learningRate,
                    batchSize: 1,
                    randomSeed: session.randomSeed,
                    datasetHash: session.dataset.hash,
                    tools: [],
                    thinking: runtime.thinkingEnabled
                ),
                shouldStop: { [activity] in activity.isRunning || Task.isCancelled },
                progress: { [weak self] update in
                    self?.set(
                        state: "training",
                        step: update.step,
                        loss: update.loss,
                        stepLoss: update.stepLoss,
                        adapter: id,
                        message: update.checkpoint.map { "checkpoint \($0.lastPathComponent)" } ?? "training",
                        tokens: update.tokens,
                        turn: update.turn,
                        images: update.images,
                        activeMemory: update.activeMemory,
                        cacheMemory: update.cacheMemory,
                        peakMemory: update.peakMemory,
                        turnType: update.turnType,
                        decisionLoss: update.decisionLoss,
                        decisionTokens: update.decisionTokens,
                        proseLoss: update.proseLoss,
                        proseTokens: update.proseTokens
                    )
                }
            )
            adapterStore.addSteps(result.finalStep - result.initialStep)
            guard ModelRuntime.adapterStep(at: directory) == result.finalStep,
                  ModelRuntime.adapterServingStep(at: directory) == result.finalStep
            else {
                throw TrainingDataError.checkpointExportMismatch
            }
            if activity.isRunning {
                set(state: "paused", adapter: id, message: "Checkpoint saved; resumes when idle.")
                return
            }
            // A cancelled session is not a finished one, but it is not lost
            // either: its record stays beside the checkpoint, and the next
            // start resumes it from the step the weights hold.
            if Task.isCancelled {
                set(state: "stopped", adapter: id, message: "Stopped at a step boundary; resumes next start.")
                return
            }
            // The examples are consumed only once the step they trained on has
            // weights behind it. A session that throws before its checkpoint
            // exists leaves them available: the same weights would hit the same
            // error, but a later session with a working runtime can use them.
            try markConsumed(session.dataset)
            adapterStore.promoteCandidate(id: id)
            var finished = session.manifest
            finished.status = "candidate"
            adapterStore.write(finished)
            removeSession(in: directory)
            set(state: "candidate", adapter: id, message: "Candidate adapter ready for evaluation.")
        } catch {
            // Cancellation is the person stopping the trainer, not a fault in
            // the weights: keep the manifest and its session record so the next
            // start resumes from the last checkpoint.
            if Task.isCancelled || error is CancellationError {
                set(
                    state: "stopped",
                    adapter: id,
                    message: "Stopped at a step boundary; resumes next start."
                )
                return
            }
            // A throw is something the same weights will hit again, unlike a
            // crash, so the session is closed rather than left to be resumed,
            // and this app run does not offer the dataset again.
            var failed = session.manifest
            failed.status = "stopped"
            adapterStore.write(failed)
            removeSession(in: directory)
            failedSession = error.localizedDescription
            set(state: "stopped", message: "Training failed: \(error.localizedDescription)")
        }
    }

    /// A manifest still marked `training` names a session that did not finish.
    /// Its frozen dataset manifest, not the source trajectories, reconstructs
    /// exactly the examples and their order.
    private func resumedSession() -> TrainingSession? {
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: AppPaths.adapters,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        for directory in directories.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let id = directory.lastPathComponent
            guard let manifest = adapterStore.manifest(for: id), manifest.status == "training" else {
                continue
            }
            let initialStep = ModelRuntime.adapterStep(at: directory)
            let record = sessionRecord(in: directory)
            guard initialStep > 0, let record,
                  let dataset = try? loadDataset(in: directory),
                  dataset.hash == record.datasetHash,
                  dataset.examples.count == record.exampleCount,
                  let examples = try? examples(from: dataset)
            else {
                var abandoned = manifest
                abandoned.status = "stopped"
                adapterStore.write(abandoned)
                removeSession(in: directory)
                continue
            }
            let expanded = Self.expanded(
                examples,
                critiqueOversample: record.critiqueOversample
            )
            guard initialStep <= expanded.count * max(1, record.passes) else {
                var abandoned = manifest
                abandoned.status = "stopped"
                adapterStore.write(abandoned)
                removeSession(in: directory)
                continue
            }
            // A checkpoint holds weights for the rank it was written with, so a
            // resume reads the rank from its manifest rather than from settings.
            let rank = Int(manifest.hyperparameters["rank"] ?? "") ?? 8
            return TrainingSession(
                id: id,
                directory: directory,
                manifest: manifest,
                examples: examples,
                dataset: dataset,
                passes: record.passes,
                checkpointEvery: record.checkpointEvery,
                initialStep: initialStep,
                randomSeed: record.randomSeed,
                learningRate: record.learningRate,
                rank: rank,
                critiqueOversample: record.critiqueOversample
            )
        }
        return nil
    }

    private func examples(from dataset: SessionDataset) throws -> [TrainingExample] {
        var examples: [TrainingExample] = []
        for entry in dataset.examples.sorted(by: { $0.ordinal < $1.ordinal }) {
            guard let example = try trainingExample(from: entry) else { continue }
            examples.append(example)
        }
        return examples
    }

    /// One pass over the examples with each critique turn repeated. The order is
    /// fixed, so a resumed session continues the same sequence from its
    /// checkpoint instead of re-deriving a different one.
    private static func expanded(
        _ examples: [TrainingExample],
        critiqueOversample: Int
    ) -> [TrainingExample] {
        examples.flatMap { example -> [TrainingExample] in
            var copies = example.turnType == "critique"
                ? Array(repeating: example, count: max(1, critiqueOversample))
                : [example]
            // A premature terminate fails every probe, so the repeat cannot buy
            // a cheap success: it only teaches that an ending exists.
            if example.isTerminate {
                copies.append(example)
            }
            return copies
        }
    }

    /// A frozen dataset, read as the collection a session would have made from
    /// runs. The dataset manifest already holds each example's window, target
    /// and image paths, so this is the same example the extraction produced.
    private func collectedFromDataset(_ dataset: SessionDataset) throws -> CollectedExamples {
        var collected = CollectedExamples()
        for entry in dataset.examples.sorted(by: { $0.ordinal < $1.ordinal }) {
            guard let example = try trainingExample(from: entry) else { continue }
            collected.entries.append(
                ExtractedExample(
                    example: example,
                    dataset: entry
                )
            )
        }
        return collected
    }

    @discardableResult
    private func writeNewSession(_ session: TrainingSession) throws -> TrainingSession {
        var frozen = session
        frozen.dataset = try freezeDataset(session.dataset, in: session.directory)
        frozen.dataset.hash = datasetHash(frozen.dataset)
        frozen.manifest.experienceHash = frozen.dataset.hash
        let datasetEncoder = JSONEncoder()
        datasetEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        datasetEncoder.dateEncodingStrategy = .iso8601
        try FS.atomicWrite(
            datasetEncoder.encode(frozen.dataset),
            to: session.directory
                .appendingPathComponent("dataset", isDirectory: true)
                .appendingPathComponent("manifest.json")
        )
        frozen.examples = try examples(from: frozen.dataset)
        let record = SessionRecord(
            datasetHash: frozen.dataset.hash,
            exampleCount: frozen.examples.count,
            passes: frozen.passes,
            checkpointEvery: frozen.checkpointEvery,
            recentCaptures: frozen.manifest.recentCaptures,
            randomSeed: frozen.randomSeed,
            learningRate: frozen.learningRate,
            critiqueOversample: frozen.critiqueOversample
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(record)
        try FS.atomicWrite(data, to: session.directory.appendingPathComponent("session.json"))
        return frozen
    }

    private func freezeDataset(_ dataset: SessionDataset, in directory: URL) throws
        -> SessionDataset
    {
        let datasetDirectory = directory.appendingPathComponent("dataset", isDirectory: true)
        let imageDirectory = datasetDirectory.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(
            at: imageDirectory,
            withIntermediateDirectories: true
        )
        var frozen = dataset
        for exampleIndex in frozen.examples.indices {
            var entry = frozen.examples[exampleIndex]
            for messageIndex in entry.record.messages.indices {
                var imagePaths: [String] = []
                for sourcePath in entry.record.messages[messageIndex].imagePaths {
                    let data = try Data(contentsOf: URL(fileURLWithPath: sourcePath))
                    let hash = TrainingDigest.sha256(data)
                    if entry.imageHashes[sourcePath] != hash {
                        // A dataset frozen before the freeze recorded its own
                        // destination paths names each image by the path it had
                        // before freezing. The bytes are still recorded for the
                        // example, so accept a recorded hash and re-key the
                        // entry to the path the message now names.
                        guard entry.imageHashes.values.contains(hash) else {
                            throw TrainingDataError.sourceImageChanged(path: sourcePath)
                        }
                        entry.imageHashes[sourcePath] = hash
                    }
                    let extensionName = URL(fileURLWithPath: sourcePath).pathExtension
                    let name = String(hash.dropFirst("sha256:".count))
                        + (extensionName.isEmpty ? "" : ".\(extensionName)")
                    let destination = imageDirectory.appendingPathComponent(name)
                    if !FileManager.default.fileExists(atPath: destination.path) {
                        try FS.atomicWrite(data, to: destination)
                    } else if TrainingDigest.sha256(try Data(contentsOf: destination)) != hash {
                        throw TrainingDataError.immutableImageConflict(path: destination.path)
                    }
                    imagePaths.append(destination.path)
                    // Keep the manifest re-freezable: a later session reads the
                    // image by the path this freeze writes, not the old one.
                    entry.imageHashes[destination.path] = hash
                }
                entry.record.messages[messageIndex].imagePaths = imagePaths
            }
            frozen.examples[exampleIndex] = entry
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(frozen)
        try FS.atomicWrite(data, to: datasetDirectory.appendingPathComponent("manifest.json"))
        return frozen
    }

    private func loadDataset(in directory: URL) throws -> SessionDataset {
        try loadDataset(at: directory.appendingPathComponent("dataset", isDirectory: true))
    }

    /// A frozen dataset directory holds `manifest.json` and `images/`; its
    /// manifest names the example images by path, and its own hash covers them.
    private func loadDataset(at datasetDirectory: URL) throws -> SessionDataset {
        let url = datasetDirectory.appendingPathComponent("manifest.json")
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let dataset = try decoder.decode(SessionDataset.self, from: data)
        guard dataset.hash == datasetHash(dataset) else {
            throw TrainingDataError.datasetHashMismatch
        }
        return dataset
    }

    private func datasetHash(_ dataset: SessionDataset) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        var canonical = dataset
        canonical.hash = ""
        return TrainingDigest.sha256((try? encoder.encode(canonical)) ?? Data())
    }

    private func sessionRecord(in directory: URL) -> SessionRecord? {
        let url = directory.appendingPathComponent("session.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SessionRecord.self, from: data)
    }

    private func removeSession(in directory: URL) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("session.json"))
    }

    /// A comparison is written after both of its runs are rated, which is after
    /// the trainer collected them, so it cannot ride on example collection:
    /// every run is checked for one on each cycle instead, and the store ignores
    /// a comparison it has already counted. A comparison says which of two runs
    /// is better, not whether either succeeded, so it is read whatever the
    /// ratings say.
    private func collectComparisons(_ settings: AgentSettings) {
        guard adapterStore.candidateID != nil else { return }
        let runs = (try? FileManager.default.contentsOfDirectory(
            at: AppPaths.trajectories,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        for run in runs {
            adapterStore.noteComparison(run: run, settings: settings)
        }
        let imports = AppPaths.adapters.appendingPathComponent(
            "evaluation-imports",
            isDirectory: true
        )
        let records = (try? FileManager.default.contentsOfDirectory(
            at: imports,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        for recordURL in records {
            guard let data = try? Data(contentsOf: recordURL),
                  let object = try? JSONSerialization.jsonObject(with: data)
                    as? [String: Any],
                  object["schemaVersion"] as? NSNumber == 1,
                  let runPath = object["run"] as? String,
                  let comparisonHash = object["versionHash"] as? String
            else {
                continue
            }
            let run = URL(fileURLWithPath: runPath, isDirectory: true)
                .standardizedFileURL
            guard FrameComparison.load(from: run)?.versionHash == comparisonHash else {
                continue
            }
            adapterStore.noteComparison(run: run, settings: settings)
        }
    }

    private func collectExamples(_ settings: AgentSettings) -> CollectedExamples {
        // The prompt and the declarations are part of every example, so a run
        // recorded under another contract cannot teach this one.
        let contractFingerprint = (try? ScreenPrompt.fingerprint(
            prompt: ScreenPrompt.systemPrompt(),
            tools: []
        )) ?? ""
        let experienceURL = AppPaths.adapters.appendingPathComponent("experience.json")
        var ledger = loadExperienceLedger(from: experienceURL)
        let legacyPaths = Set(ledger.legacyPaths)
        let consumedHashes = Set(
            ledger.records.values
                .filter { $0.state == "consumed" }
                .flatMap(\.exampleHashes)
        )
        let runs = (try? FileManager.default.contentsOfDirectory(
            at: AppPaths.trajectories,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ))?.sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
        var collected = CollectedExamples()
        var pendingHashes = Set<String>()
        for run in runs {
            guard !legacyPaths.contains(run.path) else { continue }
            let conversationURL = run.appendingPathComponent("conversation.json")
            guard let sourceVersionHash = canonicalFileHash(conversationURL) else {
                continue
            }
            if isEvaluationRun(run) {
                transitionExperience(
                    &ledger,
                    id: TrainingDigest.sha256(
                        Data("held-out\n\(run.path)\n\(sourceVersionHash)".utf8)),
                    sourcePath: run.path,
                    runID: "",
                    sourceVersionHash: sourceVersionHash,
                    ratingHash: canonicalFileHash(
                        run.appendingPathComponent("rating.json")) ?? "",
                    reviewHash: canonicalFileHash(
                        run.appendingPathComponent("step-reviews.json")) ?? "",
                    state: "rejected",
                    reason: "Held-out evaluation runs are never training data."
                )
                continue
            }
            let ratingURL = run.appendingPathComponent("rating.json")
            var ratingData = try? Data(contentsOf: ratingURL)
            // A demonstration is authored by the coding agent, not judged by
            // the model: there is no rating to wait for, and the call it wrote
            // is the target. Every other run needs the rating before it can be
            // eligible.
            if ratingData == nil, ConversationStore.load(from: run)?.1.teacher == true {
                ratingData = try? JSONSerialization.data(
                    withJSONObject: ["score": 100, "teacher": true]
                )
            }
            guard let ratingData,
                  let rating = try? JSONSerialization.jsonObject(with: ratingData) as? [String: Any],
                  let score = (rating["score"] as? NSNumber)?.doubleValue
            else {
                transitionExperience(
                    &ledger,
                    id: TrainingDigest.sha256(
                        Data("discovered\n\(run.path)\n\(sourceVersionHash)".utf8)),
                    sourcePath: run.path,
                    runID: "",
                    sourceVersionHash: sourceVersionHash,
                    ratingHash: "",
                    reviewHash: "",
                    state: "discovered",
                    reason: "No complete rating is present."
                )
                continue
            }
            let reviewURL = run.appendingPathComponent("step-reviews.json")
            guard let reviewHash = canonicalFileHash(reviewURL),
                  let reviewsObject = try? JSONSerialization.jsonObject(
                    with: Data(contentsOf: reviewURL)) as? [String: Any],
                  let reviews = decodedStepReviews(from: reviewsObject)
            else {
                let id = TrainingDigest.sha256(
                    Data("awaiting-review\n\(run.path)\n\(sourceVersionHash)".utf8))
                transitionExperience(
                    &ledger,
                    id: id,
                    sourcePath: run.path,
                    runID: "",
                    sourceVersionHash: sourceVersionHash,
                    ratingHash: canonicalFileHash(ratingURL) ?? "",
                    reviewHash: "",
                    state: "discovered",
                    reason: "No complete step review is present."
                )
                continue
            }
            guard let record = ConversationStore.load(from: run)?.1 else {
                continue
            }
            guard record.status != .running else {
                continue
            }
            let verifyURL = run.appendingPathComponent("verify.json")
            let verify = (try? Data(contentsOf: verifyURL)).flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            let ratingHash = canonicalFileHash(ratingURL) ?? TrainingDigest.sha256(ratingData)
            let isSynthetic = (rating["synthetic"] as? Bool) ?? false
            let isTeacher = record.teacher
            let verificationHash: String
            let identityHash: String
            let attemptID: String
            if isSynthetic {
                verificationHash = canonicalFileHash(verifyURL) ?? ""
                identityHash = "synthetic"
                attemptID = "synthetic"
            } else {
                let identityURL = run.appendingPathComponent("run-identity.json")
                guard let identityData = try? Data(contentsOf: identityURL),
                      let identity = try? JSONSerialization.jsonObject(with: identityData)
                        as? [String: Any],
                      let identityValue = identity["identityHash"] as? String,
                      canonicalHash(identity, excluding: "identityHash") == identityValue,
                      identity["runID"] as? String == record.id,
                      identity["runDir"] as? String == run.standardizedFileURL.path,
                      identity["trainingAllowed"] as? Bool == true,
                      identity["split"] as? String != "test",
                      identity["recordHash"] as? String
                        == rawFileHash(run.appendingPathComponent("record.json")),
                      identity["conversationHash"] as? String
                        == rawFileHash(run.appendingPathComponent("conversation.json")),
                      let attemptValue = identity["attemptID"] as? String,
                      verify?["runID"] as? String == record.id,
                      verify?["attemptID"] as? String == attemptValue,
                      verify?["identityHash"] as? String == identityValue,
                      rating["runID"] as? String == record.id,
                      rating["identityHash"] as? String == identityValue,
                      reviewsObject["runID"] as? String == record.id,
                      reviewsObject["identityHash"] as? String == identityValue,
                      let boundVerificationHash = canonicalFileHash(verifyURL)
                else {
                    transitionExperience(
                        &ledger,
                        id: TrainingDigest.sha256(
                            Data("invalid-evidence\n\(run.path)\n\(sourceVersionHash)".utf8)),
                        sourcePath: run.path,
                        runID: record.id,
                        sourceVersionHash: sourceVersionHash,
                        ratingHash: ratingHash,
                        reviewHash: reviewHash,
                        state: "rejected",
                        reason: "Run, verifier, rating and review identities do not match."
                    )
                    continue
                }
                verificationHash = boundVerificationHash
                identityHash = identityValue
                attemptID = attemptValue
            }
            guard record.contractFingerprint == contractFingerprint, !contractFingerprint.isEmpty else {
                transitionExperience(
                    &ledger,
                    id: TrainingDigest.sha256(
                        Data("contract-mismatch\n\(run.path)\n\(sourceVersionHash)".utf8)),
                    sourcePath: run.path,
                    runID: record.id,
                    sourceVersionHash: sourceVersionHash,
                    ratingHash: ratingHash,
                    reviewHash: reviewHash,
                    state: "rejected",
                    reason: "The run was recorded under another prompt or function set."
                )
                continue
            }
            let admission = RunAdmission(
                id: "",
                sourcePath: run.path,
                runID: record.id,
                sourceVersionHash: sourceVersionHash,
                ratingHash: ratingHash,
                reviewHash: reviewHash,
                verificationHash: verificationHash,
                identityHash: identityHash,
                attemptID: attemptID,
                verifierVersion: (verify?["schemaVersion"] as? NSNumber)?.intValue
                    ?? (verify?["verifierVersion"] as? NSNumber)?.intValue ?? 0,
                ratingVersion: (rating["schemaVersion"] as? NSNumber)?.intValue
                    ?? (rating["ratingVersion"] as? NSNumber)?.intValue ?? 0,
                reviewVersion: (reviewsObject["schemaVersion"] as? NSNumber)?.intValue
                    ?? (reviewsObject["reviewVersion"] as? NSNumber)?.intValue ?? 0,
                eligibilityVersion: Self.eligibilityVersion
            )
            var versionedAdmission = admission
            versionedAdmission.id = codableHash(admission)
            let admissionID = versionedAdmission.id
            if ledger.records[admissionID]?.state == "consumed" {
                continue
            }
            if verify == nil || verify?["requiredFailed"] as? Bool == true {
                transitionExperience(
                    &ledger,
                    admission: versionedAdmission,
                    state: "rejected",
                    reason: "Verification is missing or a required check failed."
                )
                continue
            }
            if !isSynthetic, !isTeacher {
                adapterStore.noteRating(
                    run: run,
                    record: record,
                    score: score,
                    settings: settings
                )
            }
            guard score >= 50 else {
                transitionExperience(
                    &ledger,
                    admission: versionedAdmission,
                    state: "rejected",
                    reason: "The rating is below the success threshold."
                )
                continue
            }
            transitionExperience(
                &ledger,
                admission: versionedAdmission,
                state: "eligible",
                reason: nil
            )
            do {
                let entries = try extractedExamples(
                    from: record,
                    run: run,
                    settings: settings,
                    reviews: reviews,
                    admission: versionedAdmission,
                    ratingScore: score
                )
                guard !entries.isEmpty else {
                    throw TrainingDataError.noEligibleTargets
                }
                let novel = entries.filter { entry in
                    !consumedHashes.contains(entry.example.contentHash)
                        && (isSynthetic
                            || !pendingHashes.contains(entry.example.contentHash))
                }
                guard !novel.isEmpty else {
                    transitionExperience(
                        &ledger,
                        admission: versionedAdmission,
                        state: "rejected",
                        reason: "All extracted example content was already consumed."
                    )
                    continue
                }
                pendingHashes.formUnion(novel.map(\.example.contentHash))
                collected.entries.append(contentsOf: novel)
                transitionExperience(
                    &ledger,
                    admission: versionedAdmission,
                    state: "extracted",
                    reason: nil,
                    exampleHashes: novel.map(\.example.contentHash)
                )
            } catch {
                transitionExperience(
                    &ledger,
                    admission: versionedAdmission,
                    state: "rejected",
                    reason: "Extraction failed: \(error.localizedDescription)"
                )
            }
        }
        do {
            try saveExperienceLedger(ledger, to: experienceURL)
        } catch {
            AgentLog.write(
                "save experience ledger failed at \(experienceURL.path): \(error.localizedDescription)"
            )
            return CollectedExamples()
        }
        return collected
    }

    private func extractedExamples(
        from record: ConversationRecord,
        run: URL,
        settings: AgentSettings,
        reviews: [Int: Bool],
        admission: RunAdmission,
        ratingScore: Double
    ) throws -> [ExtractedExample] {
        let assistantSteps = record.messages.compactMap { message -> Int? in
            guard message.role == "assistant",
                  !(message.toolCalls ?? []).isEmpty
            else { return nil }
            return message.step
        }
        let missingReviews = Set(assistantSteps).filter { reviews[$0] == nil }.sorted()
        guard missingReviews.isEmpty else {
            throw TrainingDataError.incompleteStepReviews(missing: missingReviews)
        }
        var result: [ExtractedExample] = []
        for (index, message) in record.messages.enumerated() where message.role == "assistant" {
            guard let calls = message.toolCalls, !calls.isEmpty else { continue }
            guard reviews[message.step] == true else { continue }
            var snapshot = record
            snapshot.messages = Array(record.messages[...index])
            let content = try canonicalExampleContent(
                record: snapshot,
                recentCaptures: settings.recentCaptures
            )
            let cohort = record.teacher ? "teacher" : "development"
            let split = cohort
            let admissionHash = TrainingDigest.sha256(
                Data("\(admission.id)\n\(content.hash)\n\(message.step)".utf8)
            )
            let dataset = DatasetExample(
                ordinal: 0,
                contentHash: content.hash,
                admissionID: admission.id,
                admissionHash: admissionHash,
                sourcePath: run.path,
                sourceRunID: record.id,
                sourceVersionHash: admission.sourceVersionHash,
                ratingHash: admission.ratingHash,
                reviewHash: admission.reviewHash,
                verificationHash: admission.verificationHash,
                identityHash: admission.identityHash,
                attemptID: admission.attemptID,
                ratingScore: ratingScore,
                reviewDecision: true,
                verifierVersion: admission.verifierVersion,
                ratingVersion: admission.ratingVersion,
                reviewVersion: admission.reviewVersion,
                eligibilityVersion: admission.eligibilityVersion,
                extractionVersion: Self.extractionVersion,
                cohort: cohort,
                split: split,
                originalMessageIndex: index,
                turn: message.step,
                recentCaptures: settings.recentCaptures,
                imageHashes: content.imageHashes,
                record: snapshot
            )
            guard let example = try trainingExample(from: dataset) else { continue }
            result.append(ExtractedExample(example: example, dataset: dataset))
        }
        return result
    }

    private func trainingExample(from entry: DatasetExample) throws -> TrainingExample? {
        let messages = entry.record.messages
        guard let target = messages.last, target.role == "assistant",
              let calls = target.toolCalls, !calls.isEmpty
        else {
            throw TrainingDataError.invalidTarget
        }
        var prefix = entry.record
        prefix.messages.removeLast()
        let window = ConversationWindow.build(
            record: prefix,
            recentCaptures: entry.recentCaptures,
            characterBudget: 32_000
        )
        let content = try canonicalExampleContent(
            record: entry.record,
            recentCaptures: entry.recentCaptures
        )
        guard content.hash == entry.contentHash else {
            throw TrainingDataError.exampleHashMismatch
        }
        let callText = calls.map { call in
            "<tool_call>{\"name\": \"\(call.name)\", \"arguments\": \(call.argumentsJSON)}</tool_call>"
        }.joined(separator: "\n")
        let signature = [target.thinking, target.content, callText]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !signature.isEmpty else {
            throw TrainingDataError.invalidTarget
        }
        let images = prefix.messages.last(where: { $0.isCapture })?.imagePaths ?? []
        // Critiques and endings are the rare turns the session repeats, so the
        // step log carries each one apart from an ordinary action. Under the
        // screen contract every call arrives as `act` with its action named in
        // the arguments, so the name is read from there.
        let actionNames = calls.map { call -> String in
            guard call.name == "act",
                  let data = call.argumentsJSON.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let action = object["action"] as? String
            else { return call.name }
            return action.lowercased()
        }
        let turnType: String
        if actionNames.contains("critique") {
            turnType = "critique"
        } else if actionNames.contains("finish") {
            turnType = "finish"
        } else {
            turnType = "action"
        }
        let isTerminate = actionNames.contains("finish")
        return TrainingExample(
            systemPrompt: entry.record.systemPrompt,
            messages: window,
            target: target.chatMessage(),
            targetSignature: signature,
            imagePaths: images,
            step: target.step,
            gridColumns: entry.record.grid.columns,
            gridRows: entry.record.grid.rows,
            viewportWidth: entry.record.viewport.width,
            viewportHeight: entry.record.viewport.height,
            contentHash: entry.contentHash,
            admissionHash: entry.admissionHash,
            cohort: entry.cohort,
            split: entry.split,
            turnType: turnType,
            isTerminate: isTerminate
        )
    }

    /// A step review marks each assistant batch as worth learning or not. A
    /// batch that pressed on nothing remains context for the correction, while
    /// the failed action itself supplies no target.
    private func decodedStepReviews(from object: [String: Any]) -> [Int: Bool]? {
        guard let steps = object["steps"] as? [[String: Any]] else { return nil }
        var reviews: [Int: Bool] = [:]
        for step in steps {
            guard let index = (step["step"] as? NSNumber)?.intValue,
                  let train = step["train"] as? Bool
            else { continue }
            reviews[index] = train
        }
        return reviews.isEmpty ? nil : reviews
    }

    private func canonicalExampleContent(
        record: ConversationRecord,
        recentCaptures: Int
    ) throws -> CanonicalExampleContent {
        var imageHashes: [String: String] = [:]
        var messages: [[String: Any]] = []
        for message in record.messages {
            var imageValues: [String] = []
            for path in message.imagePaths {
                let hash = try? TrainingDigest.sha256(
                    Data(contentsOf: URL(fileURLWithPath: path)))
                guard let hash else {
                    throw TrainingDataError.missingImage(path: path)
                }
                imageHashes[path] = hash
                imageValues.append(hash)
            }
            let toolCalls: [[String: Any]] = (message.toolCalls ?? []).map { call in
                [
                    "name": call.name,
                    "arguments": call.argumentsJSON,
                    "id": call.id ?? NSNull(),
                ]
            }
            messages.append([
                "role": message.role,
                "content": message.content,
                "thinking": message.thinking ?? NSNull(),
                "tool_calls": toolCalls,
                "tool_call_id": message.toolCallID ?? NSNull(),
                "tool_name": message.toolName ?? NSNull(),
                "step": message.step,
                "image_hashes": imageValues,
            ])
        }
        let object: [String: Any] = [
            "schema": Self.extractionVersion,
            "system_prompt": record.systemPrompt,
            "messages": messages,
            "recent_captures": recentCaptures,
            "character_budget": 32_000,
            "model_snapshot": runtime.modelSnapshotFingerprint,
            "image_dimension": runtime.imageDimension,
            "thinking": runtime.thinkingEnabled,
            "tool_schema":
                try ModelRuntime.toolSpecificationFingerprint([]),
            "columns": record.grid.columns,
            "rows": record.grid.rows,
            "viewport_width": record.viewport.width,
            "viewport_height": record.viewport.height,
        ]
        let data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        return CanonicalExampleContent(
            hash: TrainingDigest.sha256(data),
            imageHashes: imageHashes
        )
    }

    private func canonicalFileHash(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data),
              let canonical = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.sortedKeys, .withoutEscapingSlashes]
              )
        else {
            return nil
        }
        return TrainingDigest.sha256(canonical)
    }

    private func rawFileHash(_ url: URL) -> String? {
        (try? Data(contentsOf: url)).map(TrainingDigest.sha256)
    }

    private func canonicalHash(
        _ object: [String: Any],
        excluding excludedKey: String
    ) -> String {
        var canonical = object
        canonical.removeValue(forKey: excludedKey)
        guard let data = try? JSONSerialization.data(
            withJSONObject: canonical,
            options: [.sortedKeys, .withoutEscapingSlashes]
        ) else {
            return ""
        }
        return TrainingDigest.sha256(data)
    }

    private func codableHash(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return TrainingDigest.sha256((try? encoder.encode(value)) ?? Data())
    }

    private func loadExperienceLedger(from url: URL) -> ExperienceLedger {
        guard let data = try? Data(contentsOf: url) else {
            return ExperienceLedger()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let ledger = try? decoder.decode(ExperienceLedger.self, from: data) {
            return ledger
        }
        if let legacy = try? decoder.decode([String].self, from: data) {
            return ExperienceLedger(legacyPaths: legacy)
        }
        return ExperienceLedger()
    }

    private func saveExperienceLedger(_ ledger: ExperienceLedger, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try FS.atomicWrite(encoder.encode(ledger), to: url)
    }

    private func transitionExperience(
        _ ledger: inout ExperienceLedger,
        id: String,
        sourcePath: String,
        runID: String,
        sourceVersionHash: String,
        ratingHash: String,
        reviewHash: String,
        verificationHash: String = "",
        identityHash: String = "",
        attemptID: String = "",
        state: String,
        reason: String?,
        exampleHashes: [String] = []
    ) {
        let isNew = ledger.records[id] == nil
        var record = ledger.records[id] ?? ExperienceRecord(
            id: id,
            sourcePath: sourcePath,
            runID: runID,
            sourceVersionHash: sourceVersionHash,
            ratingHash: ratingHash,
            reviewHash: reviewHash,
            verificationHash: verificationHash,
            identityHash: identityHash,
            attemptID: attemptID,
            state: state,
            reason: reason,
            exampleHashes: exampleHashes,
            transitions: []
        )
        if isNew || record.state != state || record.reason != reason
            || !exampleHashes.isEmpty
        {
            record.state = state
            record.reason = reason
            if !exampleHashes.isEmpty {
                record.exampleHashes = exampleHashes
            }
            record.transitions.append(
                ExperienceTransition(state: state, at: Date())
            )
        }
        ledger.records[id] = record
    }

    private func transitionExperience(
        _ ledger: inout ExperienceLedger,
        admission: RunAdmission,
        state: String,
        reason: String?,
        exampleHashes: [String] = []
    ) {
        transitionExperience(
            &ledger,
            id: admission.id,
            sourcePath: admission.sourcePath,
            runID: admission.runID,
            sourceVersionHash: admission.sourceVersionHash,
            ratingHash: admission.ratingHash,
            reviewHash: admission.reviewHash,
            verificationHash: admission.verificationHash,
            identityHash: admission.identityHash,
            attemptID: admission.attemptID,
            state: state,
            reason: reason,
            exampleHashes: exampleHashes
        )
    }

    private func markConsumed(_ dataset: SessionDataset) throws {
        let url = AppPaths.adapters.appendingPathComponent("experience.json")
        var ledger = loadExperienceLedger(from: url)
        for entry in dataset.examples {
            guard var record = ledger.records[entry.admissionID] else { continue }
            record.state = "consumed"
            record.reason = nil
            record.exampleHashes = Array(
                Set(record.exampleHashes + [entry.contentHash])
            ).sorted()
            record.transitions.append(
                ExperienceTransition(state: "consumed", at: Date())
            )
            ledger.records[entry.admissionID] = record
        }
        try saveExperienceLedger(ledger, to: url)
    }

    private func isEvaluationRun(_ run: URL) -> Bool {
        let identityURL = run.appendingPathComponent("run-identity.json")
        if let data = try? Data(contentsOf: identityURL),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           object["trainingAllowed"] as? Bool == false || object["split"] as? String == "test"
        {
            return true
        }
        return FileManager.default.fileExists(
            atPath: run.appendingPathComponent("evaluation-cohort.json").path)
    }

    private func evaluationIsolationIsActive() -> Bool {
        let directory = AppPaths.root.appendingPathComponent(
            "evaluation-runs",
            isDirectory: true
        )
        let markers = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        return markers.contains { marker in
            guard let data = try? Data(contentsOf: marker),
                  let object = try? JSONSerialization.jsonObject(with: data)
                    as? [String: Any]
            else {
                return false
            }
            return object["trainingAllowed"] as? Bool == false
                && object["split"] as? String == "test"
        }
    }

    private func budgetReason(_ settings: AgentSettings) -> String? {
        if settings.trainingBatchSize != 1 {
            return
                "trainingBatchSize \(settings.trainingBatchSize) is unsupported; only 1 is implemented."
        }
        if adapterStore.totalSteps >= settings.maxTrainingSteps {
            return "Step budget reached."
        }
        if adapterStore.consecutiveDiscards >= settings.maxConsecutiveDiscards {
            return "Candidate discard budget reached."
        }
        let limit = Int64(settings.maxDataDirectoryMegabytes) * 1_000_000
        if let size = directorySize(AppPaths.root), size > limit {
            return "Data directory budget reached."
        }
        return nil
    }

    private func directorySize(_ url: URL) -> Int64? {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey])
            total += Int64(values?.fileSize ?? 0)
        }
        return total
    }

    private func set(
        state: String,
        step: Int? = nil,
        loss: Float? = nil,
        stepLoss: Float? = nil,
        adapter: String? = nil,
        message: String,
        tokens: Int = 0,
        turn: Int = 0,
        images: Int = 0,
        activeMemory: Int = 0,
        cacheMemory: Int = 0,
        peakMemory: Int = 0,
        turnType: String = "action",
        decisionLoss: Float? = nil,
        decisionTokens: Int = 0,
        proseLoss: Float? = nil,
        proseTokens: Int = 0
    ) {
        lock.lock()
        latestState = state
        if let step { latestStep = step }
        if let loss { latestLoss = loss }
        if let stepLoss { latestStepLoss = stepLoss }
        if let adapter { latestAdapter = adapter }
        latestMessage = message
        let update = TrainerUpdate(
            state: state,
            step: latestStep,
            loss: latestLoss,
            stepLoss: latestStepLoss,
            adapter: latestAdapter,
            message: message,
            elapsed: sessionStartedAt.map { Date().timeIntervalSince($0) } ?? 0,
            tokens: tokens,
            turn: turn,
            images: images,
            activeMemory: activeMemory,
            cacheMemory: cacheMemory,
            peakMemory: peakMemory,
            turnType: turnType,
            decisionLoss: decisionLoss,
            decisionTokens: decisionTokens,
            proseLoss: proseLoss,
            proseTokens: proseTokens
        )
        lock.unlock()
        onUpdate?(update)
    }
}
