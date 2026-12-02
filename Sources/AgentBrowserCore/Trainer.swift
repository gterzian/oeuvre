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
    var loss: Float?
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
            let examples = collectExamples(settings)
            if examples.count < settings.trainingSessionExamples {
                set(state: "waiting", message: "\(examples.count)/\(settings.trainingSessionExamples) new examples.")
                try? await Task.sleep(for: .seconds(10))
                continue
            }
            await runSession(examples: examples, settings: settings)
        }
    }

    private func runSession(examples: [TrainingExample], settings: AgentSettings) async {
        let id = "candidate-\(Int(Date().timeIntervalSince1970))"
        let parent = adapterStore.activeID
        let directory = AppPaths.adapters.appendingPathComponent(id, isDirectory: true)
        sessionStartedAt = Date()
        let passes = max(1, settings.trainingPasses)
        let sessionExamples = (0 ..< passes).flatMap { _ in examples }
        let scope =
            passes > 1
            ? "\(examples.count) examples \(passes) times each"
            : "\(examples.count) examples"
        set(state: "training", message: "Training \(scope) from \(parent ?? "base").")
        let manifest = AdapterManifest(
            id: id,
            baseModel: runtime.modelName,
            parentAdapter: parent,
            experienceHash: hash(of: examples),
            hyperparameters: [
                "rank": "8",
                "scale": "2",
                "learning_rate": "1e-5",
                "batch_size": "\(settings.trainingBatchSize)",
                "passes": "\(passes)",
            ],
            systemPrompt: examples.first?.systemPrompt ?? "",
            gridColumns: examples.first?.gridColumns ?? 0,
            gridRows: examples.first?.gridRows ?? 0,
            viewportWidth: examples.first?.viewportWidth ?? 0,
            viewportHeight: examples.first?.viewportHeight ?? 0,
            recentCaptures: settings.recentCaptures,
            createdAt: Date(),
            status: "training"
        )
        adapterStore.write(manifest)
        do {
            try await runtime.train(
                examples: sessionExamples,
                adapterDirectory: directory,
                parentAdapterDirectory: parent.flatMap { adapterStore.directory(for: $0) },
                configuration: TrainingConfiguration(
                    checkpointEvery: settings.checkpointEverySteps,
                    tools: BrowserPrompt.tools
                ),
                shouldStop: { [activity] in activity.isRunning || Task.isCancelled },
                progress: { [weak self] update in
                    self?.set(
                        state: "training",
                        step: update.step,
                        loss: update.loss,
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
            if activity.isRunning {
                set(state: "paused", adapter: id, message: "Checkpoint saved; resumes when idle.")
                return
            }
            adapterStore.addSteps(latestStep)
            // A cancelled session is not a finished one: its adapter holds the
            // steps it got through, and the store must not offer it.
            if Task.isCancelled {
                var stopped = manifest
                stopped.status = "stopped"
                adapterStore.write(stopped)
                set(state: "stopped", adapter: id, message: "Stopped at a step boundary; checkpoint saved.")
                return
            }
            adapterStore.promoteCandidate(id: id)
            var finished = manifest
            finished.status = "candidate"
            adapterStore.write(finished)
            set(state: "candidate", adapter: id, message: "Candidate adapter ready for evaluation.")
        } catch {
            set(state: "stopped", message: "Training failed: \(error.localizedDescription)")
        }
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

    private func collectExamples(_ settings: AgentSettings) -> [TrainingExample] {
        let experienceURL = AppPaths.adapters.appendingPathComponent("experience.json")
        var processed = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: experienceURL))) ?? []
        let processedSet = Set(processed)
        let runs = (try? FileManager.default.contentsOfDirectory(
            at: AppPaths.trajectories,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ))?.sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
        var examples: [TrainingExample] = []
        for run in runs {
            guard !processedSet.contains(run.path) else { continue }
            let ratingURL = run.appendingPathComponent("rating.json")
            guard let ratingData = try? Data(contentsOf: ratingURL),
                  let rating = try? JSONSerialization.jsonObject(with: ratingData) as? [String: Any],
                  let score = (rating["score"] as? NSNumber)?.doubleValue
            else { continue }
            processed.append(run.path)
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
            guard let record, !hasMissedClick(record) else { continue }
            examples.append(contentsOf: trainingExamples(from: record, settings: settings))
        }
        if let data = try? JSONEncoder().encode(processed) {
            try? FS.atomicWrite(data, to: experienceURL)
        }
        return examples
    }

    private func trainingExamples(from record: ConversationRecord, settings: AgentSettings) -> [TrainingExample] {
        var result: [TrainingExample] = []
        for (index, message) in record.messages.enumerated() where message.role == "assistant" {
            guard let calls = message.toolCalls, !calls.isEmpty else { continue }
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

    private func hasMissedClick(_ record: ConversationRecord) -> Bool {
        for step in record.steps {
            let pressed = step.actionSummaries.contains { line in
                let lower = line.lowercased()
                return lower.contains("click") || lower.contains("drag")
            }
            let hitNothing = step.resultLines.contains { $0.hasPrefix("press none") }
            if pressed && hitNothing { return true }
        }
        return false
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
        if let adapter { latestAdapter = adapter }
        latestMessage = message
        let update = TrainerUpdate(
            state: state,
            step: latestStep,
            loss: latestLoss,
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
