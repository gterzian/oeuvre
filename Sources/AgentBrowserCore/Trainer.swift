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
}

/// Watches the trajectories directory and turns rated runs into examples. A
/// session starts when enough new examples exist, trains while no task runs,
/// checkpoints as it goes, and leaves its last checkpoint as a candidate
/// adapter. The trainer yields at the next step boundary when a task starts.
final class Trainer: @unchecked Sendable {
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
            collectComparisons(settings)
            if !settings.trainingEnabled {
                set(state: "off", message: "Trainer is off in settings.")
                try? await Task.sleep(for: .seconds(10))
                continue
            }
            if activity.isRunning {
                set(state: "paused", message: "Paused while an agent task runs.")
                try? await Task.sleep(for: .seconds(2))
                continue
            }
            if let reason = budgetReason(settings) {
                set(state: "stopped", message: reason)
                try? await Task.sleep(for: .seconds(30))
                continue
            }
            // An interrupted session resumes before new examples are collected:
            // the runs it was training on are recorded beside its checkpoint,
            // and the examples before the checkpoint are not offered again.
            if let resumed = resumedSession() {
                await runSession(resumed, settings: settings)
                continue
            }
            let collected = collectExamples(settings)
            if collected.examples.count < settings.trainingSessionExamples {
                set(
                    state: "waiting",
                    message: "\(collected.examples.count)/\(settings.trainingSessionExamples) new examples.")
                try? await Task.sleep(for: .seconds(10))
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
        var runs: [URL]
        var passes: Int
        var checkpointEvery: Int
        var initialStep: Int
    }

    private struct CollectedExamples {
        var examples: [TrainingExample] = []
        var runs: [URL] = []
    }

    /// What a session needs to be resumed after a crash: the runs its examples
    /// came from, in collection order, and the shape of the session.
    private struct SessionRecord: Codable {
        var runs: [String]
        var exampleCount: Int
        var passes: Int
        var checkpointEvery: Int
        var recentCaptures: Int
    }

    private func newSession(_ collected: CollectedExamples, settings: AgentSettings) -> TrainingSession {
        let id = "candidate-\(Int(Date().timeIntervalSince1970))"
        let parent = adapterStore.activeID
        let directory = AppPaths.adapters.appendingPathComponent(id, isDirectory: true)
        let passes = max(1, settings.trainingPasses)
        let learningRate = settings.trainingLearningRate ?? 1e-5
        let manifest = AdapterManifest(
            id: id,
            baseModel: runtime.modelName,
            parentAdapter: parent,
            experienceHash: hash(of: collected.examples),
            hyperparameters: [
                "rank": "8",
                "scale": "2",
                "learning_rate": "\(learningRate)",
                "batch_size": "\(settings.trainingBatchSize)",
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
            runs: collected.runs,
            passes: passes,
            checkpointEvery: settings.checkpointEverySteps,
            initialStep: 0
        )
    }

    private func runSession(_ session: TrainingSession, settings: AgentSettings) async {
        let id = session.id
        let directory = session.directory
        sessionStartedAt = Date()
        let scope =
            session.passes > 1
            ? "\(session.examples.count) examples \(session.passes) times each"
            : "\(session.examples.count) examples"
        let resume = session.initialStep > 0
        set(
            state: "training",
            step: session.initialStep,
            adapter: id,
            message: resume
                ? "Resuming \(scope) from \(session.manifest.parentAdapter ?? "base") at step \(session.initialStep)."
                : "Training \(scope) from \(session.manifest.parentAdapter ?? "base")."
        )
        adapterStore.write(session.manifest)
        writeSession(session)
        let sessionExamples = (0 ..< max(1, session.passes)).flatMap { _ in session.examples }
        do {
            let result = try await runtime.train(
                examples: sessionExamples,
                adapterDirectory: directory,
                parentAdapterDirectory: session.manifest.parentAdapter.flatMap { adapterStore.directory(for: $0) },
                configuration: TrainingConfiguration(
                    checkpointEvery: session.checkpointEvery,
                    learningRate: Float(settings.trainingLearningRate ?? 1e-5),
                    tools: BrowserPrompt.tools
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
                        peakMemory: update.peakMemory
                    )
                }
            )
            adapterStore.addSteps(result.finalStep - result.initialStep)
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
            // crash, so the session is closed rather than left to be resumed.
            var failed = session.manifest
            failed.status = "stopped"
            adapterStore.write(failed)
            removeSession(in: directory)
            set(state: "stopped", message: "Training failed: \(error.localizedDescription)")
        }
    }

    /// A manifest still marked `training` names a session that did not finish.
    /// Its record rebuilds the examples from the same runs in the same order;
    /// if the record or the runs are gone, the session cannot be continued and
    /// is marked stopped so it does not hold the trainer up.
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
            let examples = record.map(examples(from:)) ?? []
            guard initialStep > 0, !examples.isEmpty, let record else {
                var abandoned = manifest
                abandoned.status = "stopped"
                adapterStore.write(abandoned)
                removeSession(in: directory)
                continue
            }
            return TrainingSession(
                id: id,
                directory: directory,
                manifest: manifest,
                examples: examples,
                runs: record.runs.map { URL(fileURLWithPath: $0) },
                passes: record.passes,
                checkpointEvery: record.checkpointEvery,
                initialStep: initialStep
            )
        }
        return nil
    }

    private func examples(from record: SessionRecord) -> [TrainingExample] {
        var sessionSettings = settings.settings
        sessionSettings.recentCaptures = record.recentCaptures
        var examples: [TrainingExample] = []
        for path in record.runs {
            let run = URL(fileURLWithPath: path)
            guard let loaded = ConversationStore.load(from: run) else {
                return []
            }
            examples.append(contentsOf: trainingExamples(
                from: loaded.1,
                settings: sessionSettings,
                stepReviews: stepReviews(in: run)))
        }
        guard examples.count == record.exampleCount else { return [] }
        return examples
    }

    private func writeSession(_ session: TrainingSession) {
        let record = SessionRecord(
            runs: session.runs.map(\.path),
            exampleCount: session.examples.count,
            passes: session.passes,
            checkpointEvery: session.checkpointEvery,
            recentCaptures: session.manifest.recentCaptures
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(record) {
            try? FS.atomicWrite(data, to: session.directory.appendingPathComponent("session.json"))
        }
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
    }

    private func collectExamples(_ settings: AgentSettings) -> CollectedExamples {
        let experienceURL = AppPaths.adapters.appendingPathComponent("experience.json")
        var processed = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: experienceURL))) ?? []
        let processedSet = Set(processed)
        let runs = (try? FileManager.default.contentsOfDirectory(
            at: AppPaths.trajectories,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ))?.sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
        var collected = CollectedExamples()
        for run in runs {
            guard !processedSet.contains(run.path) else { continue }
            let ratingURL = run.appendingPathComponent("rating.json")
            guard let ratingData = try? Data(contentsOf: ratingURL),
                  let rating = try? JSONSerialization.jsonObject(with: ratingData) as? [String: Any],
                  let score = (rating["score"] as? NSNumber)?.doubleValue
            else { continue }
            processed.append(run.path)
            // A run whose required checks failed cannot be evidence, whatever
            // the judged score says: verify has the page log and the
            // trajectory, and a required failure (an ungrounded batch, a
            // missing confirmation) contradicts the rating.
            if let verifyData = try? Data(contentsOf: run.appendingPathComponent("verify.json")),
               let verify = try? JSONSerialization.jsonObject(with: verifyData) as? [String: Any],
               (verify["requiredFailed"] as? Bool) == true
            {
                continue
            }
            // A synthetic or teacher run supplies training examples; its
            // rating must not move the baseline a real candidate run is
            // compared against. The record carries the teacher flag, so the
            // rating file does not have to.
            let loaded = ConversationStore.load(from: run)
            let record = loaded?.1
            let isSynthetic = (rating["synthetic"] as? Bool) ?? false
            let isTeacher = record?.teacher ?? false
            if !isSynthetic, !isTeacher, let record {
                adapterStore.noteRating(run: run, record: record, score: score, settings: settings)
            }
            guard score >= 50 else { continue }
            guard let record else { continue }
            let reviews = stepReviews(in: run)
            let examples = trainingExamples(from: record, settings: settings, stepReviews: reviews)
            guard !examples.isEmpty else { continue }
            collected.examples.append(contentsOf: examples)
            collected.runs.append(run)
        }
        if let data = try? JSONEncoder().encode(processed) {
            try? FS.atomicWrite(data, to: experienceURL)
        }
        return collected
    }

    private func trainingExamples(
        from record: ConversationRecord,
        settings: AgentSettings,
        stepReviews: [Int: Bool]? = nil
    ) -> [TrainingExample] {
        var result: [TrainingExample] = []
        for (index, message) in record.messages.enumerated() where message.role == "assistant" {
            guard let calls = message.toolCalls, !calls.isEmpty else { continue }
            if let stepReviews, stepReviews[message.step] == false { continue }
            var prefix = record
            prefix.messages = Array(record.messages[..<index])
            let window = ConversationWindow.build(
                record: prefix,
                recentCaptures: settings.recentCaptures,
                characterBudget: 32_000
            )
            let callText = calls.map { call in
                "<tool_call>{\"name\": \"\(call.name)\", \"arguments\": \(call.argumentsJSON)}</tool_call>"
            }.joined(separator: "\n")
            let signature = [message.thinking, message.content, callText]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            guard !signature.isEmpty else { continue }
            let images = prefix.messages.last(where: { $0.isCapture })?.imagePaths ?? []
            result.append(
                TrainingExample(
                    systemPrompt: record.systemPrompt,
                    messages: window,
                    target: message.chatMessage(),
                    targetSignature: signature,
                    imagePaths: images,
                    step: message.step,
                    gridColumns: record.grid.columns,
                    gridRows: record.grid.rows,
                    viewportWidth: record.viewport.width,
                    viewportHeight: record.viewport.height
                )
            )
        }
        return result
    }

    /// A step review marks each assistant batch as worth learning or not. A
    /// batch that pressed on nothing is context for the correction that
    /// follows, not a target: the next turn's window still carries its result
    /// line, while the failed action itself supplies no example.
    private func stepReviews(in run: URL) -> [Int: Bool]? {
        let url = run.appendingPathComponent("step-reviews.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let steps = object["steps"] as? [[String: Any]]
        else { return nil }
        var reviews: [Int: Bool] = [:]
        for step in steps {
            guard let index = (step["step"] as? NSNumber)?.intValue,
                  let train = step["train"] as? Bool
            else { continue }
            reviews[index] = train
        }
        return reviews.isEmpty ? nil : reviews
    }

    private func budgetReason(_ settings: AgentSettings) -> String? {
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

    private func hash(of examples: [TrainingExample]) -> String {
        var hasher = Hasher()
        for example in examples {
            hasher.combine(example.targetSignature)
            hasher.combine(example.imagePaths)
        }
        return String(hasher.finalize())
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
        peakMemory: Int = 0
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
            peakMemory: peakMemory
        )
        lock.unlock()
        onUpdate?(update)
    }
}
