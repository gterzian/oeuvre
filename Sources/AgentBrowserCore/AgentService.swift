import AgentBrowserModel
import AppKit
import Foundation

/// The app's one coordination point: it owns the engine, the capture service,
/// the model runtime, the current task and the debug entries. The UI and the
/// CDP `Agent` domain both go through it.
@MainActor
final class AgentService {
    static let shared = AgentService()

    let settingsStore = SettingsStore()
    let entries = EntryStore()
    let adapterStore = AdapterStore()
    let activity = TaskActivity()
    private lazy var settingsBox = LockedSettings(settingsStore.settings)
    private(set) var engine: EngineBridge?
    private(set) var captureService: CaptureService?
    private(set) var runtime: ModelRuntime?
    /// The model the current runtime holds, so a root switch can tell whether
    /// the new root's settings name a different one.
    private var runtimeModelDirectory: URL?
    private(set) var currentLoop: AgentLoop?
    private(set) var currentRun: URL?
    private(set) var lastError: String?
    private var trainer: Trainer?
    private var hasAuthorizedCDPClient = false
    private let cdpToken = ProcessInfo.processInfo.environment["AGENT_BROWSER_CDP_TOKEN"]
        ?? UUID().uuidString

    var onCapture: ((Capture) -> Void)?
    var onEntry: ((DebugEntry) -> Void)?
    var onSteps: (([StepRecord]) -> Void)?
    var onStatus: ((TaskStatus, String) -> Void)?
    var onDebugCleared: (() -> Void)?
    var onSettingsChanged: (() -> Void)?
    var onTrainerUpdate: ((TrainerUpdate) -> Void)?

    private init() {
        do {
            try AppPaths.prepare()
        } catch {
            lastError = "Could not create the data directory: \(error.localizedDescription)"
            AgentLog.write("startup data directory failure: \(error.localizedDescription)")
        }
        if let loadError = settingsStore.loadError {
            lastError = loadError.localizedDescription
            AgentLog.write("startup configuration failure: \(loadError.localizedDescription)")
        }
    }

    var settings: AgentSettings {
        get { settingsStore.settings }
        set {
            do {
                try settingsStore.save(newValue)
                settingsBox.settings = newValue
                lastError = nil
                if newValue.trainingEnabled, runtime != nil {
                    startTrainer()
                }
                onSettingsChanged?()
            } catch {
                lastError = error.localizedDescription
                AgentLog.write(error.localizedDescription)
                onStatus?(.stopped, error.localizedDescription)
            }
        }
    }

    func start() async {
        if let parseError = LaunchOptions.shared.parseError {
            lastError = parseError
            AgentLog.write("startup configuration failure: \(parseError)")
            onStatus?(.stopped, parseError)
            return
        }
        guard lastError == nil else {
            onStatus?(.stopped, lastError ?? "Startup configuration failed.")
            return
        }
        do {
            try configureLaunchEnvironment()
            ModelRuntime.configureMemory()
            if LaunchOptions.shared.training, !settings.trainingEnabled {
                settings.trainingEnabled = true
            }
            let model = try resolveModelDirectory()
            let extensions = try resolveExtensionsDirectory()
            if settings.adapterID == nil, let active = adapterStore.activeID {
                settings.adapterID = active
            }
            try ModelRuntime.validateAdapterEnvironment(
                adapterID: settings.adapterID,
                modelDirectory: model,
                trainingEnabled: settings.trainingEnabled
            )
            let viewport = CGSize(width: 1280, height: 720)
            let scale = NSScreen.main?.backingScaleFactor ?? 2
            let grid = GridDescriptor.make(viewport: viewport, cellSize: CGFloat(settings.cellSizePoints))
            try publishCDPMetadata()
            let bridge = try EngineBridge(
                extensionsDirectory: extensions,
                cdpPort: LaunchOptions.shared.cdpPort ?? 0,
                viewport: viewport,
                scale: scale
            )
            let capture = CaptureService(store: bridge.layerStore, engine: bridge, grid: grid)
            bridge.screenshotProvider = { [weak capture] in capture?.screenshotPNG() }
            bridge.onRequestNextFrame = {}
            bridge.onNavigationCompleted = { [weak capture] _ in capture?.noteNavigation() }
            bridge.domainHandler = { [weak self] method, params in
                self?.handleCDP(method: method, params: params) ?? "{}"
            }
            bridge.onTitleChanged = { [weak self] title in
                self?.lastError = nil
                NotificationCenter.default.post(name: .agentTitleChanged, object: title)
            }
            self.engine = bridge
            self.captureService = capture
            let modelRuntime = makeRuntime(modelDirectory: model)
            self.runtime = modelRuntime
            self.runtimeModelDirectory = model.standardizedFileURL
            _ = bridge.start(url: "about:blank")
            Task.detached { [weak self] in
                do {
                    try await modelRuntime.prepare()
                    await MainActor.run {
                        self?.lastError = nil
                        self?.startTrainer()
                        self?.resumeLastRunningTask()
                    }
                } catch {
                    await MainActor.run {
                        self?.lastError = error.localizedDescription
                        self?.onStatus?(.stopped, error.localizedDescription)
                    }
                }
            }
        } catch {
            removeCDPMetadata()
            lastError = error.localizedDescription
            AgentLog.write("startup failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Tasks

    @discardableResult
    func startTask(
        task: String,
        url: String? = nil,
        siteLabel: String? = nil,
        seed: String? = nil,
        teacher: Bool = false,
        review: Bool = false,
        adapter: String? = nil
    ) -> [String: Any] {
        guard let engine, let captureService, let runtime else {
            return ["error": lastError ?? "The engine is not ready."]
        }
        if let lastError {
            return ["error": lastError]
        }
        // A pinned adapter is how a task is run twice, once per adapter, so two
        // runs of it can be compared. An id with no manifest is a typo, not a
        // request to fall back to the assignment.
        if let adapter, adapter != "base", adapterStore.manifest(for: adapter) == nil {
            return ["error": "No adapter named \(adapter)."]
        }
        currentLoop?.stop(notify: false)
        let label = siteLabel ?? "manual"
        let requestedURL = url ?? engine.url
        let navigationScope: BrowserNavigationScope
        do {
            navigationScope = try BrowserNavigationScope(
                startURL: requestedURL,
                allowedOrigins: BrowserNavigationScope.configuredOrigins()
            )
        } catch {
            AgentLog.write(
                "task start rejected operation=navigation-policy url=\(requestedURL): \(error.localizedDescription)"
            )
            return ["error": error.localizedDescription]
        }
        let run: URL
        do {
            run = try AppPaths.newRunDirectory(label: label)
        } catch {
            return ["error": error.localizedDescription]
        }
        currentRun = run
        let viewport = engine.viewport
        let grid = GridDescriptor.make(
            viewport: viewport,
            cellSize: CGFloat(settings.cellSizePoints)
        )
        captureService.updateViewport(viewport, grid: grid)
        captureService.resetPointer()
        captureService.setOverlayEnabled(false)
        // One prompt serves demonstrations, training, evaluation and ordinary
        // runs; review runs judge the same behaviour, so they share it.
        // The declarations travel inside the prompt text, so the function
        // channel is empty here, at generation and in the trainer alike; the
        // three would otherwise fingerprint different contracts.
        let prompt: String
        let contract: String
        do {
            prompt = try ScreenPrompt.systemPrompt()
            contract = try ScreenPrompt.fingerprint(
                prompt: prompt,
                tools: []
            )
        } catch {
            AgentLog.write(
                "system prompt load failed operation=start-task: \(error.localizedDescription)"
            )
            return ["error": error.localizedDescription]
        }
        let chosenAdapter: String?
        if teacher {
            chosenAdapter = nil
        } else if let adapter {
            chosenAdapter = adapter == "base" ? nil : adapter
        } else if settings.trainingEnabled {
            chosenAdapter = adapterStore.choose(
                candidateProbability: settings.candidateAssignmentProbability)
        } else {
            chosenAdapter = settings.adapterID
        }
        var record = ConversationRecord(
            task: task,
            siteLabel: label,
            seed: seed,
            adapterID: chosenAdapter,
            teacher: teacher,
            review: review,
            systemPrompt: prompt,
            grid: grid,
            viewport: viewport
        )
        record.contractFingerprint = contract
        record.adapterExplicit = teacher || adapter != nil
        record.lastURL = url ?? engine.url
        record.taskStartedAt = Date()
        record.navigationScope = navigationScope
        record.messages.append(
            StoredMessage(role: "user", content: task, step: 0, pinned: true)
        )
        let conversation = ConversationStore(directory: run, record: record)
        do {
            try conversation.initialize()
        } catch {
            AgentLog.write(
                "task start rejected operation=conversation-init path=\(run.path): \(error.localizedDescription)"
            )
            return ["error": error.localizedDescription]
        }
        engine.setNavigationScope(navigationScope)
        let loop = AgentLoop(
            conversation: conversation,
            runtime: runtime,
            engine: engine,
            captureService: captureService,
            settings: settings,
            entries: entries,
            teacher: teacher
        )
        configure(loop)
        currentLoop = loop
        activity.isRunning = true
        entries.reset()
        onDebugCleared?()
        let systemEntry = DebugEntry(
            step: 0,
            kind: .systemPrompt,
            summary: "System prompt",
            promptText: prompt
        )
        let taskEntry = DebugEntry(step: 0, kind: .task, summary: task, output: task)
        for entry in [systemEntry, taskEntry] {
            entries.append(entry)
            onEntry?(entry)
        }
        loop.start(resume: false)
        return ["run": run.path, "task": task]
    }

    private func configure(_ loop: AgentLoop) {
        loop.onEntry = { [weak self] entry in
            Task { @MainActor in
                self?.onEntry?(entry)
                self?.emitStep(entry)
            }
        }
        loop.onCapture = { [weak self] capture in
            Task { @MainActor in self?.onCapture?(capture) }
        }
        loop.onStepsChanged = { [weak self] steps in
            Task { @MainActor in self?.onSteps?(steps) }
        }
        loop.onStatusChanged = { [weak self] status, reply in
            Task { @MainActor in
                self?.onStatus?(status, reply)
                if status == .finished || status == .stopped || status == .declined {
                    self?.activity.isRunning = false
                    self?.engine?.setNavigationScope(nil)
                    if self?.hasAuthorizedCDPClient == true {
                        self?.engine?.emitCDPEvent(
                            method: "Agent.taskFinished",
                            params: ["status": status.rawValue, "reply": reply]
                        )
                    }
                }
            }
        }
    }

    /// Pick up a task whose conversation says it was running when the app
    /// stopped. A tool call in flight is reconciled from its persisted batch
    /// receipts and is never replayed automatically.
    private func resumeLastRunningTask() {
        guard currentLoop == nil, let engine, let captureService, let runtime else { return }
        let runs: [URL]
        do {
            runs = try FileManager.default.contentsOfDirectory(
                at: AppPaths.trajectories,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ).sorted { $0.lastPathComponent > $1.lastPathComponent }
        } catch {
            lastError =
                "Could not inspect saved runs at \(AppPaths.trajectories.path): \(error.localizedDescription)"
            AgentLog.write(lastError ?? "resume scan failed")
            onStatus?(.stopped, lastError ?? "resume scan failed")
            return
        }
        for run in runs {
            guard let (store, record) = ConversationStore.load(from: run),
                  record.status == .running
            else { continue }
            var repaired = record
            if let lastAssistant = repaired.messages.lastIndex(where: {
                $0.role == "assistant" && !($0.toolCalls?.isEmpty ?? true)
            }) {
                let calls = repaired.messages[lastAssistant].toolCalls ?? []
                let hasResults = repaired.messages[(lastAssistant + 1)...].contains { $0.role == "tool" }
                if !hasResults {
                    for call in calls {
                        let batch = repaired.actionBatches.last(where: {
                            $0.step == repaired.messages[lastAssistant].step
                                && $0.toolCallID == call.id
                        })
                        let receipts =
                            batch?.receipts.map {
                                "\($0.index):\($0.summary)=\($0.status.rawValue)"
                            }.joined(separator: ", ")
                            ?? "no action receipts"
                        let unknown =
                            batch?.receipts.contains {
                                $0.status == .delivering
                            } ?? true
                        let recovery =
                            unknown
                            ? "At least one action delivery is unknown; it was not retried."
                            : "Delivered actions were not replayed."
                        repaired.messages.append(
                            StoredMessage(
                                role: "tool",
                                content: "The tool call was interrupted. Receipts: \(receipts). \(recovery) Inspect a fresh capture before acting again.",
                                toolCallID: call.id,
                                toolName: call.name,
                                step: repaired.messages[lastAssistant].step
                            )
                        )
                    }
                    repaired.actionBatches = repaired.actionBatches.map { batch in
                        var batch = batch
                        if batch.step == repaired.messages[lastAssistant].step {
                            batch.phase = .recoveryRequired
                            batch.recoveryReason =
                                "process stopped before the tool result was persisted"
                        }
                        return batch
                    }
                    store.update { $0.messages = repaired.messages }
                    store.update { $0.actionBatches = repaired.actionBatches }
                }
            }
            captureService.updateViewport(repaired.viewport, grid: repaired.grid)
            captureService.setOverlayEnabled(false)
            engine.setNavigationScope(repaired.navigationScope)
            if let lastStep = repaired.steps.last,
               let pointerX = lastStep.pointerX,
               let pointerY = lastStep.pointerY
            {
                captureService.pointer.move(
                    to: CGPoint(x: pointerX, y: pointerY),
                    within: repaired.grid.origin
                )
            }
            let loop = AgentLoop(
                conversation: store,
                runtime: runtime,
                engine: engine,
                captureService: captureService,
                settings: settings,
                entries: entries,
                teacher: record.teacher
            )
            configure(loop)
            currentLoop = loop
            currentRun = run
            activity.isRunning = true
            loop.start(resume: true)
            return
        }
    }

    func sendMessage(_ text: String) {
        currentLoop?.sendPersonMessage(text)
    }

    func stopTask() {
        currentLoop?.stop()
        activity.isRunning = false
    }

    private func startTrainer() {
        guard trainer == nil, let runtime else { return }
        let trainer = Trainer(
            runtime: runtime,
            adapterStore: adapterStore,
            settings: settingsBox,
            activity: activity
        )
        trainer.onUpdate = { [weak self] update in
            let mean = update.loss.map { String(format: "%.4f", $0) } ?? "-"
            let stepLoss = update.stepLoss.map { String(format: "%.4f", $0) } ?? "-"
            var line = "trainer \(update.state) step=\(update.step) loss=\(mean) step_loss=\(stepLoss) elapsed=\(String(format: "%.1f", update.elapsed))s"
            if update.state == "training" {
                line += " type=\(update.turnType) tokens=\(update.tokens) turn=\(update.turn) images=\(update.images)"
                if let decisionLoss = update.decisionLoss {
                    let decision = String(format: "%.4f", decisionLoss)
                    line += " decision=\(decision) decision_tokens=\(update.decisionTokens)"
                }
                if let proseLoss = update.proseLoss {
                    let prose = String(format: "%.4f", proseLoss)
                    line += " prose=\(prose) prose_tokens=\(update.proseTokens)"
                }
                line += " active=\(update.activeMemory / 1_048_576)MB"
                line += " cache=\(update.cacheMemory / 1_048_576)MB"
                line += " peak=\(update.peakMemory / 1_048_576)MB"
            }
            AgentLog.write(line + " \(update.message)")
            Task { @MainActor in self?.onTrainerUpdate?(update) }
        }
        trainer.start()
        self.trainer = trainer
    }

    var trainerStatus: TrainerUpdate? {
        trainer?.status()
    }

    func state() -> [String: Any] {
        let loopState = currentLoop?.state
        let record = currentLoop?.conversation.current
        return [
            "status": loopState?.status.rawValue ?? "stopped",
            "dataRoot": AppPaths.root.path,
            "finalReply": loopState?.finalReply ?? "",
            "stepCount": loopState?.stepCount ?? 0,
            "turnCount": loopState?.turnCount ?? 0,
            "steps": (loopState?.steps ?? []).map { step in
                [
                    "index": step.index,
                    "note": step.note,
                    "actions": step.actionSummaries,
                    "results": step.resultLines,
                    "captures": step.capturePaths,
                    "duration": step.duration,
                ] as [String: Any]
            },
            "conversationPath": loopState?.conversationPath ?? "",
            "trajectoryDirectory": loopState?.trajectoryDirectory ?? "",
            "task": record?.task ?? "",
            "siteLabel": record?.siteLabel ?? "",
            "seed": record?.seed ?? "",
            "adapter": record.map {
                $0.selectedAdapter(configured: settings.adapterID) ?? "base"
            } ?? settings.adapterID ?? "base",
            "teacher": record?.teacher ?? false,
            "review": record?.review ?? false,
            "sessionFingerprint": record?.sessionFingerprint ?? "",
            "turnLimit": settings.maxTaskTurns,
            "actionCount": record?.actionCount ?? 0,
            "actionLimit": settings.maxTaskActions,
        ]
    }

    func shutdown() {
        currentLoop?.stop(notify: false)
        trainer?.stop()
        trainer = nil
        engine?.closeWebview()
        engine?.destroy()
        engine = nil
        captureService = nil
        runtime = nil
        engine?.setNavigationScope(nil)
        hasAuthorizedCDPClient = false
        removeCDPMetadata()
        EngineBridge.shutdown()
    }

    /// Stops the trainer and reports whether it reached a step boundary within
    /// `grace`. Metal resources are released after this point, so a caller that
    /// gets `false` must not let the process run its destructors.
    func stopTraining(grace: Duration = .seconds(3)) async -> Bool {
        await trainer?.stopAndWait(grace: grace) ?? true
    }

    // MARK: - CDP Agent domain

    nonisolated func handleCDP(method: String, params: String) -> String {
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                self.handleCDPOnMain(method: method, params: params)
            }
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                self.handleCDPOnMain(method: method, params: params)
            }
        }
    }

    @MainActor
    private func handleCDPOnMain(method: String, params: String) -> String {
        let object = JSON.object(params)
        guard authorizeCDP(object) else {
            return JSON.string(["error": "CDP authentication failed"])
        }
        switch method {
        case "Agent.startTask":
            let task = object["task"] as? String ?? ""
            guard !task.isEmpty else { return JSON.string(["error": "task is required"]) }
            let result = startTask(
                task: task,
                url: object["url"] as? String,
                siteLabel: object["siteLabel"] as? String,
                seed: object["seed"] as? String,
                teacher: object["teacher"] as? Bool ?? false,
                review: object["review"] as? Bool ?? false,
                adapter: object["adapter"] as? String
            )
            return JSON.string(result)
        case "Agent.act":
            var arguments = object
            arguments.removeValue(forKey: "thinking")
            arguments.removeValue(forKey: "authToken")
            guard arguments["action"] is String else {
                return JSON.string(["error": "action is required"])
            }
            let thinking = object["thinking"] as? String ?? ""
            currentLoop?.submitTeacherBatch(arguments: arguments, thinking: thinking)
            return "{}"
        case "Agent.finishTask":
            let reply = object["reply"] as? String ?? ""
            currentLoop?.finishTeacher(reply: reply)
            return "{}"
        case "Agent.sendMessage":
            let text = object["text"] as? String ?? ""
            guard !text.isEmpty else { return JSON.string(["error": "text is required"]) }
            sendMessage(text)
            return "{}"
        case "Agent.stopTask":
            stopTask()
            return "{}"
        case "Agent.getState":
            return JSON.string(state())
        case "Agent.setDataDirectory":
            let path = object["path"] as? String ?? ""
            guard !path.isEmpty else {
                return JSON.string(["error": "path is required"])
            }
            return JSON.string(switchDataDirectory(to: path))
        default:
            return JSON.string(["error": "unknown Agent method \(method)"])
        }
    }

    private func emitStep(_ entry: DebugEntry) {
        guard hasAuthorizedCDPClient else { return }
        guard entry.kind == .toolCall || entry.kind == .toolResult
            || entry.kind == .capture || entry.kind == .personMessage
            || entry.kind == .output || entry.kind == .thinking
        else { return }
        var params: [String: Any] = [
            "step": entry.step,
            "kind": entry.kind.rawValue,
            "summary": entry.summary,
            "time": ISO8601DateFormatter().string(from: entry.time),
        ]
        if let path = entry.capturePath { params["capturePath"] = path }
        if let output = entry.output { params["output"] = output }
        if let thinking = entry.thinking { params["thinking"] = thinking }
        engine?.emitCDPEvent(method: "Agent.stepAdded", params: params)
    }

    // MARK: - Data root

    /// Points the app at another data directory. A run's evidence and an
    /// adapter belong to the root that produced them, so the switch is refused
    /// while a task runs and while a training step is in flight; the CDP
    /// client asks for it instead of relaunching the app.
    @MainActor
    func switchDataDirectory(to path: String) -> [String: Any] {
        let expanded = NSString(string: path).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        guard currentLoop?.state.status != .running else {
            return ["error": "a task is running; stop it before switching the data directory"]
        }
        if let running = trainer {
            guard running.status().state != "training" else {
                return ["error": "a training step is in flight; stop training before switching"]
            }
            running.stop()
            trainer = nil
        }
        let previousRoot = AppPaths.root
        AppPaths.use(url)
        do {
            try AppPaths.prepare()
        } catch {
            AppPaths.use(previousRoot)
            AgentLog.write(
                "data root switch failed path=\(url.path): \(error.localizedDescription)"
            )
            return ["error": "could not prepare \(url.path): \(error.localizedDescription)"]
        }
        settingsStore.reload()
        settingsBox.settings = settingsStore.settings
        adapterStore.reload()
        reloadRuntimeIfModelChanged()
        if let loadError = settingsStore.loadError {
            AgentLog.write(
                "data root switched path=\(url.path) settings unreadable: \(loadError.localizedDescription)"
            )
        }
        do {
            try publishCDPMetadata()
        } catch {
            AgentLog.write(
                "CDP metadata publish failed after root switch path=\(url.path): \(error.localizedDescription)"
            )
        }
        // The old root's metadata would point a client at a directory the app
        // no longer writes to.
        let stale = previousRoot.appendingPathComponent("cdp-auth.json")
        if stale.standardizedFileURL != AppPaths.cdpMetadataFile.standardizedFileURL {
            try? FileManager.default.removeItem(at: stale)
        }
        if settings.trainingEnabled {
            startTrainer()
        }
        AgentLog.write(
            "data root switched path=\(url.path) training=\(settings.trainingEnabled) "
                + "adapter=\(settings.adapterID ?? "base")"
        )
        return [
            "dataRoot": url.path,
            "trainingEnabled": settings.trainingEnabled,
            "trainer": trainer?.status().state ?? "off",
        ]
    }

    // MARK: - Paths

    private func configureLaunchEnvironment() throws {
        let dataDirectory = LaunchOptions.shared.dataDirectory
        if dataDirectory?.isEmpty == true {
            throw ConfigurationError.value("--data-dir", "cannot be empty")
        }
        let expanded =
            dataDirectory.map { NSString(string: $0).expandingTildeInPath }
            ?? AppPaths.root.standardizedFileURL.path
        setenv("AGENT_BROWSER_DATA_DIR", expanded, 1)
        // The engine fixes its allowed file roots when it starts, and a client
        // can move the app to another root afterwards. Allow the repository's
        // whole data tree so the policy covers every root the app may enter:
        // the launch root's own environments directory is added by the engine.
        var fileRoots = [URL(fileURLWithPath: expanded).appendingPathComponent("environments").path]
        if let repositoryData = AppPaths.repositoryDataRoot {
            fileRoots.append(repositoryData.path)
        }
        setenv("AGENT_BROWSER_ALLOWED_FILE_ROOTS", fileRoots.joined(separator: ","), 1)
        setenv(
            "AGENT_BROWSER_CDP_FULL_ACCESS",
            LaunchOptions.shared.cdpFullAccess ? "1" : "0",
            1
        )
        setenv("AGENT_BROWSER_CDP_TOKEN", cdpToken, 1)
        if LaunchOptions.shared.unfusedGDN {
            setenv("MLX_QWEN_FOUR_GDN", "0", 1)
        }
    }

    /// The runtime reads its model, token budget and thinking flag from the
    /// root's settings, so a root that names another model gets another
    /// runtime instead of the previous root's weights.
    private func makeRuntime(modelDirectory: URL) -> ModelRuntime {
        ModelRuntime(
            configuration: .init(
                modelDirectory: modelDirectory,
                maxTokens: LaunchOptions.shared.maxTokens ?? settings.maxTokens
                    ?? ModelRuntime.Configuration.defaultMaxTokens,
                temperature: 0.2,
                thinking: settings.thinkingEnabled,
                imageDimension: ScreenPrompt.captureDimension
            )
        )
    }

    private func reloadRuntimeIfModelChanged() {
        guard runtime != nil, let current = runtimeModelDirectory else { return }
        guard let next = try? resolveModelDirectory(),
              next.standardizedFileURL != current.standardizedFileURL
        else { return }
        do {
            try ModelRuntime.validateAdapterEnvironment(
                adapterID: settings.adapterID,
                modelDirectory: next,
                trainingEnabled: settings.trainingEnabled
            )
        } catch {
            AgentLog.write(
                "model switch refused path=\(next.path): \(error.localizedDescription)"
            )
            return
        }
        runtime = makeRuntime(modelDirectory: next)
        runtimeModelDirectory = next.standardizedFileURL
        AgentLog.write("model switched path=\(next.path)")
    }

    private func publishCDPMetadata() throws {
        guard let port = LaunchOptions.shared.cdpPort, port > 0 else {
            removeCDPMetadata()
            return
        }
        let metadata: [String: Any] = [
            "port": Int(port),
            "token": cdpToken,
            "fullAccess": LaunchOptions.shared.cdpFullAccess,
            "unfusedGDN": LaunchOptions.shared.unfusedGDN,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "dataRoot": AppPaths.root.path,
        ]
        let data = try JSONSerialization.data(
            withJSONObject: metadata,
            options: [.prettyPrinted, .sortedKeys]
        )
        for file in [AppPaths.cdpMetadataFile, AppPaths.cdpRendezvousFile] {
            try FS.atomicWrite(data, to: file)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: file.path
            )
        }
    }

    private func removeCDPMetadata() {
        do {
            for file in [AppPaths.cdpMetadataFile, AppPaths.cdpRendezvousFile]
            where FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
        } catch {
            AgentLog.write(
                "CDP metadata cleanup failed path=\(AppPaths.cdpMetadataFile.path): \(error.localizedDescription)"
            )
        }
    }

    private func authorizeCDP(_ params: [String: Any]) -> Bool {
        let submitted = params["authToken"] as? String
        let authorized = submitted == cdpToken
        if !authorized {
            AgentLog.write("CDP Agent method rejected: invalid or missing authentication token")
        } else {
            hasAuthorizedCDPClient = true
        }
        return authorized
    }

    private func resolveModelDirectory() throws -> URL {
        if let path = LaunchOptions.shared.modelDirectory, !path.isEmpty {
            return URL(fileURLWithPath: NSString(string: path).expandingTildeInPath, isDirectory: true)
        }
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["AGENT_BROWSER_MODEL"], !path.isEmpty {
            return URL(fileURLWithPath: NSString(string: path).expandingTildeInPath, isDirectory: true)
        }
        if let path = settings.modelDirectory, !path.isEmpty {
            let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath, isDirectory: true)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("Models/Qwen3.5-9B-4bit"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("../Models/Qwen3.5-9B-4bit")
                .standardizedFileURL,
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Models/Qwen3.5-9B-4bit")
                .standardizedFileURL,
        ].compactMap { $0 }
        for candidate in candidates where FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        throw NSError(
            domain: "agent-browser",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey:
                "No model snapshot. Set AGENT_BROWSER_MODEL to the Qwen3.5-9B-4bit directory."]
        )
    }

    private func resolveExtensionsDirectory() throws -> URL {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["AGENT_BROWSER_EXTENSIONS"], !path.isEmpty {
            return URL(fileURLWithPath: NSString(string: path).expandingTildeInPath, isDirectory: true)
        }
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("engine"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(".build/formal-web/bin"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(".build/formal-web-target/release"),
        ].compactMap { $0 }
        for candidate in candidates where FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        throw NSError(
            domain: "agent-browser",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey:
                "No engine helpers. Run scripts/setup.sh or set AGENT_BROWSER_EXTENSIONS."]
        )
    }
}

final class SettingsStore {
    var settings: AgentSettings
    var loadError: Error?

    init() {
        settings = .defaults
        reload()
    }

    /// Reads the settings of the root the app is working in. A root switch
    /// calls this again: the configuration belongs to the directory, so two
    /// roots can differ in training, adapter and thinking settings.
    func reload() {
        do {
            settings = try AgentSettings.load()
            loadError = nil
        } catch {
            settings = .defaults
            loadError = error
        }
    }

    func save(_ value: AgentSettings) throws {
        try value.validate()
        try value.save()
        settings = value
        loadError = nil
    }
}

extension Notification.Name {
    static let agentTitleChanged = Notification.Name("AgentTitleChanged")
}

struct LaunchOptions {
    var cdpPort: UInt16?
    var training: Bool = false
    var startupURL: String?
    var dataDirectory: String?
    var modelDirectory: String?
    var maxTokens: Int?
    var cdpFullAccess =
        ProcessInfo.processInfo.environment["AGENT_BROWSER_CDP_FULL_ACCESS"] == "1"
    var unfusedGDN =
        ProcessInfo.processInfo.environment["MLX_QWEN_FOUR_GDN"] == "0"
    var parseError: String?

    static let shared: LaunchOptions = {
        var options = LaunchOptions()
        var arguments = CommandLine.arguments.dropFirst()
        while let argument = arguments.popFirst() {
            switch argument {
            case "--cdp-port":
                guard let value = arguments.popFirst() else {
                    options.parseError = "--cdp-port requires a value."
                    continue
                }
                guard let port = UInt16(value) else {
                    options.parseError = "--cdp-port requires an integer from 0 to 65535."
                    continue
                }
                options.cdpPort = port
            case "--training":
                options.training = true
            case "--cdp-full-access":
                options.cdpFullAccess = true
            case "--unfused-gdn":
                options.unfusedGDN = true
            case "--url":
                options.startupURL = arguments.popFirst()
                if options.startupURL?.isEmpty != false {
                    options.parseError = "--url requires a value."
                }
            case "--data-dir":
                options.dataDirectory = arguments.popFirst()
                if options.dataDirectory?.isEmpty != false {
                    options.parseError = "--data-dir requires a value."
                }
            case "--model":
                options.modelDirectory = arguments.popFirst()
                if options.modelDirectory?.isEmpty != false {
                    options.parseError = "--model requires a value."
                }
            case "--max-tokens":
                guard let value = arguments.popFirst() else {
                    options.parseError = "--max-tokens requires a value."
                    continue
                }
                guard let maximum = Int(value), maximum > 0 else {
                    options.parseError = "--max-tokens requires a positive integer."
                    continue
                }
                options.maxTokens = maximum
            default:
                break
            }
        }
        return options
    }()
}
