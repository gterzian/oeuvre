import AgentBrowserModel
import Foundation
import MLXLMCommon

struct LoopState: Sendable {
    var status: TaskStatus
    var finalReply: String
    var stepCount: Int
    var turnCount: Int
    var conversationPath: String
    var trajectoryDirectory: String
    var steps: [StepRecord]
}

final class AgentLoop: @unchecked Sendable {
    let conversation: ConversationStore
    let runtime: ModelRuntime
    private let engine: EngineBridge
    private let captureService: CaptureService
    private let settings: AgentSettings
    private let entries: EntryStore
    private let teacher: Bool
    private let lock = NSLock()
    private var runTask: Task<Void, Never>?
    private var stopRequested = false
    private var pendingPersonMessages: [String] = []
    private var pendingTeacherBatches: [TeacherBatch] = []

    private struct TeacherBatch {
        var actions: [[String: Any]]
        var note: String
        var thinking: String
    }
    private var status: TaskStatus
    private var finalReply: String
    private var captureIndex = 0
    private var nextStep = 1

    var onEntry: ((DebugEntry) -> Void)?
    var onCapture: ((Capture) -> Void)?
    var onStepsChanged: (([StepRecord]) -> Void)?
    var onFinished: ((LoopState) -> Void)?
    var onStatusChanged: ((TaskStatus, String) -> Void)?

    init(
        conversation: ConversationStore,
        runtime: ModelRuntime,
        engine: EngineBridge,
        captureService: CaptureService,
        settings: AgentSettings,
        entries: EntryStore,
        teacher: Bool = false
    ) {
        self.conversation = conversation
        self.runtime = runtime
        self.engine = engine
        self.captureService = captureService
        self.settings = settings
        self.entries = entries
        self.teacher = teacher
        let record = conversation.current
        self.status = record.status
        self.finalReply = record.finalReply
        self.nextStep = max(1, record.stepCount + 1)
        self.captureIndex = record.messages.filter { $0.isCapture }.count
    }

    var state: LoopState {
        lock.lock()
        defer { lock.unlock() }
        let record = conversation.current
        return LoopState(
            status: status,
            finalReply: finalReply,
            stepCount: record.stepCount,
            turnCount: record.turnCount ?? 0,
            conversationPath: conversation.conversationURL.path,
            trajectoryDirectory: conversation.directory.path,
            steps: record.steps
        )
    }

    func start(resume: Bool) {
        lock.lock()
        guard runTask == nil else {
            lock.unlock()
            return
        }
        stopRequested = false
        status = .running
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(resume: resume)
        }
        runTask = task
        lock.unlock()
        setStatus(.running, finalReply: "")
    }

    func stop(notify: Bool = true) {
        lock.lock()
        stopRequested = true
        lock.unlock()
        runTask?.cancel()
        finish(status: .stopped, reply: notify ? "Stopped by the person." : "Stopped for a new task.", notify: notify)
    }

    func sendPersonMessage(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        lock.lock()
        pendingPersonMessages.append(text)
        lock.unlock()
    }

    /// One teacher batch. It runs through the same execution path as a model
    /// turn, so the conversation records the real result lines and captures.
    func submitTeacherBatch(actions: [[String: Any]], note: String, thinking: String) {
        guard teacher else { return }
        lock.lock()
        pendingTeacherBatches.append(TeacherBatch(actions: actions, note: note, thinking: thinking))
        lock.unlock()
    }

    /// Closes a teacher run with the assistant's final report. No tool call, so
    /// it is the same shape as the model finishing a task.
    func finishTeacher(reply: String) {
        guard teacher else { return }
        let step = conversation.current.stepCount
        conversation.append(
            StoredMessage(role: "assistant", content: reply, step: step)
        )
        finish(status: .finished, reply: reply)
    }

    // MARK: - Loop

    private func run(resume: Bool) async {
        do {
            await runtime.endSession()
            guard await engine.waitUntilReady() else {
                finish(status: .stopped, reply: "The agent tab did not open.")
                return
            }
            let record = conversation.current
            if !record.lastURL.isEmpty, record.lastURL != engine.url {
                guard record.navigationScope?.allows(record.lastURL) ?? true,
                      engine.navigate(to: record.lastURL)
                else {
                    finish(
                        status: .stopped,
                        reply: "Navigation was rejected by the task's browser scope."
                    )
                    return
                }
            }
            if teacher {
                if !resume || record.messages.last?.isCapture != true {
                    let capture = await captureService.captureAfterActions(step: 0)
                    try appendCapture(capture, step: 0, resultText: "Initial capture.")
                }
                await teacherLoop()
                return
            }
            let adapterID = record.selectedAdapter(configured: settings.adapterID)
            try await runtime.loadAdapter(
                id: adapterID,
                directory: adapterID.flatMap { id in
                    AppPaths.adapters.appendingPathComponent(id, isDirectory: true)
                }
            )
            if agentProtocol == .mobile {
                // The mobile prompt puts the initial screenshot in the first
                // user message, together with the task, rather than in a
                // separate capture turn.
                let hasInitialScreenshot = record.messages.contains {
                    $0.role == "user" && $0.step == 0 && !$0.imagePaths.isEmpty
                }
                if !hasInitialScreenshot {
                    let capture = await captureService.captureAfterActions(step: 0)
                    if let taskMessage = conversation.current.messages.first(where: {
                        $0.role == "user" && $0.step == 0
                    }), attachCapture(capture, to: taskMessage.id, step: 0) == nil {
                        throw StorageError.operation(
                            "attach the initial screenshot",
                            path: conversation.directory.path,
                            reason: "the capture could not be written"
                        )
                    }
                }
            } else if !resume || record.messages.last?.isCapture != true {
                let capture = await captureService.captureAfterActions(step: 0)
                try appendCapture(capture, step: 0, resultText: "Initial capture.")
            }
            await loop()
        } catch {
            finish(status: .stopped, reply: "The task stopped: \(error.localizedDescription)")
        }
    }

    private func loop() async {
        var retriedWithoutThinking = false
        while true {
            if Task.isCancelled || isStopped { return }
            drainPersonMessages()
            if let violation = budgetViolation() {
                finish(status: .stopped, reply: violation)
                return
            }
            do {
                try conversation.checkPersistence()
            } catch {
                finish(status: .stopped, reply: error.localizedDescription)
                return
            }

            let record = conversation.current
            if !engine.url.isEmpty {
                conversation.update { $0.lastURL = engine.url }
            }
            let window: ConversationWindow
            do {
                window = try await ConversationWindow.build(
                    record: record,
                    recentCaptures: settings.recentCaptures,
                    tokenBudget: settings.maxPromptTokens
                ) { messages in
                    try await runtime.promptTokenCount(
                        systemPrompt: record.systemPrompt,
                        history: ModelRuntime.PromptHistory(messages),
                        tools: agentProtocol.tools
                    )
                }
            } catch {
                finish(status: .stopped, reply: error.localizedDescription)
                return
            }
            guard !window.messages.isEmpty else { return }
            let step = max(1, record.stepCount + 1)
            conversation.update { $0.turnCount = ($0.turnCount ?? 0) + 1 }
            let requestEntry = DebugEntry(
                step: step,
                kind: .request,
                summary: "Prompt \(window.messages.count) messages, \(window.messages.reduce(0) { $0 + ($1.images.isEmpty ? 0 : $1.images.count) }) images, \(window.promptTokens) prepared tokens; summarized steps \(window.summarizedSteps.count)",
                promptText: renderPrompt(window.messages)
            )
            recordEntry(requestEntry)

            let reply: ModelReply
            do {
                reply = try await runtime.generate(
                    systemPrompt: record.systemPrompt,
                    history: window.messages,
                    tools: agentProtocol.tools,
                    thinking: retriedWithoutThinking ? false : nil
                )
                // Decode rate is what the snapshot's weights cost per token; the
                // turn's total also carries the prefill, so the two are logged
                // apart.
                let decodeSeconds = max(0.001, reply.generationTime - (reply.timeToFirstToken ?? 0))
                AgentLog.write(
                    "model turn prompt=\(reply.promptTokens) cached=\(reply.cachedPromptTokens) generated=\(reply.generationTokens) reused=\(reply.reusedSession) first=\(String(format: "%.1f", reply.timeToFirstToken ?? 0))s total=\(String(format: "%.1f", reply.generationTime))s rate=\(String(format: "%.0f", Double(reply.generationTokens) / decodeSeconds))/s"
                )
                conversation.update {
                    $0.sessionFingerprint = reply.sessionFingerprint
                }
            } catch {
                finish(status: .stopped, reply: "The model failed: \(error.localizedDescription)")
                return
            }
            if let violation = elapsedBudgetViolation() {
                finish(status: .stopped, reply: violation)
                return
            }

            if let thinking = reply.thinking.nilIfEmpty {
                recordEntry(
                    DebugEntry(
                        step: step,
                        kind: .thinking,
                        summary: "Thinking \(thinking.count) characters",
                        thinking: thinking
                    )
                )
            }
            recordEntry(
                DebugEntry(
                    step: step,
                    kind: .output,
                    summary: reply.output.isEmpty ? "No text output" : reply.output.prefix(120).description,
                    duration: reply.generationTime,
                    promptTokens: reply.promptTokens,
                    replyTokens: reply.generationTokens,
                    output: reply.output,
                    toolCallsJSON: reply.toolCalls.isEmpty ? nil : JSON.string(reply.toolCalls.map { call in
                        ["name": call.function.name, "arguments": call.function.arguments.mapValues { $0.anyValue }]
                    }),
                    timeToFirstToken: reply.timeToFirstToken,
                    generationTime: reply.generationTime
                )
            )

            let toolCalls = reply.toolCalls
            // Reasoned past the token budget without answering or acting. Do
            // not store a half thought as the final reply; ask once more with
            // thinking off so the model produces an action or a short answer.
            if toolCalls.isEmpty, reply.output.isEmpty, !reply.thinkingComplete,
               !retriedWithoutThinking
            {
                recordEntry(
                    DebugEntry(
                        step: step,
                        kind: .thinking,
                        summary: "Reasoning reached the token limit; retrying without thinking"
                    )
                )
                retriedWithoutThinking = true
                continue
            }

            let assistant = StoredMessage(
                role: "assistant",
                content: reply.output,
                toolCalls: toolCalls.map {
                    StoredToolCall(name: $0.function.name, arguments: $0.function.arguments, id: $0.id)
                },
                step: step,
                thinking: reply.thinking.nilIfEmpty
            )
            conversation.append(assistant)
            retriedWithoutThinking = false

            if toolCalls.isEmpty {
                if let rejected = reply.rejectedToolCall {
                    finish(status: .stopped, reply: "The model produced a rejected tool call: \(rejected)")
                } else {
                    finish(status: .finished, reply: reply.output.isEmpty ? "The task finished." : reply.output)
                }
                return
            }

            let outcome = await execute(
                calls: toolCalls,
                step: step,
                duration: reply.generationTime
            )
            drainPersonMessages()
            if isStopped { return }
            if let terminal = outcome.terminal {
                finish(status: terminal.status, reply: terminal.reply)
                return
            }
            if outcome.repeatedStop {
                finishForRepeatedState()
                return
            }
        }
    }

    /// The teacher run waits for batches instead of calling the model. Each
    /// batch is one assistant turn: its `thinking` reads the capture and the
    /// previous result line, and its `act` call carries the same cells the
    /// model would name.
    private func teacherLoop() async {
        while !Task.isCancelled && !isStopped {
            if let violation = budgetViolation() {
                finish(status: .stopped, reply: violation)
                return
            }
            let batches = takePendingTeacherBatches()
            if batches.isEmpty {
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            for batch in batches {
                if Task.isCancelled || isStopped { return }
                let step = max(1, conversation.current.stepCount + 1)
                conversation.update { $0.turnCount = ($0.turnCount ?? 0) + 1 }
                let arguments: [String: JSONValue] = [
                    "actions": JSONValue.from(batch.actions),
                    "note": JSONValue.from(batch.note),
                ]
                let call = ToolCall(
                    function: .init(name: "act", arguments: arguments),
                    id: "teacher-\(step)"
                )
                conversation.append(
                    StoredMessage(
                        role: "assistant",
                        content: "",
                        toolCalls: [
                            StoredToolCall(name: "act", arguments: arguments, id: call.id)
                        ],
                        step: step,
                        thinking: batch.thinking.isEmpty ? nil : batch.thinking
                    )
                )
                if await execute(calls: [call], step: step, duration: 0).repeatedStop {
                    finishForRepeatedState()
                    return
                }
            }
        }
    }

    private func takePendingTeacherBatches() -> [TeacherBatch] {
        lock.lock()
        defer { lock.unlock() }
        let batches = pendingTeacherBatches
        pendingTeacherBatches.removeAll()
        return batches
    }

    /// What one turn's tool calls produced: whether the run hit the
    /// repeated-state budget, and whether a call ended the episode.
    private struct ExecuteOutcome {
        var repeatedStop: Bool
        var terminal: TaskTerminal?
    }

    /// Runs one turn's tool calls and records the results. The model loop and
    /// the teacher path share it, so a teacher example has the same messages,
    /// result lines and captures the model would produce.
    private func execute(
        calls: [ToolCall],
        step: Int,
        duration: TimeInterval
    ) async -> ExecuteOutcome {
        var captures: [Capture] = []
        var mobileCapturePaths: [String] = []
        var lastMobileCapture: Capture?
        var resultLines: [String] = []
        var notes: [String] = []
        var receipts: [ActionReceipt] = []
        var batchIDs: [String] = []
        var actionFingerprints: [String] = []
        var terminal: TaskTerminal?
        for call in calls {
            if isStopped { break }
            recordEntry(
                DebugEntry(
                    step: step,
                    kind: .toolCall,
                    summary: summary(of: call),
                    toolCallsJSON: JSON.string(["name": call.function.name, "arguments": call.function.arguments.mapValues { $0.anyValue }])
                )
            )
            let result = await apply(call: call, step: step)
            if let ended = result.terminal { terminal = ended }
            resultLines.append(contentsOf: result.resultLines)
            receipts.append(contentsOf: result.receipts)
            if let note = result.note { notes.append(note) }
            if let batchID = result.batchID { batchIDs.append(batchID) }
            if let actionFingerprint = result.actionFingerprint {
                actionFingerprints.append(actionFingerprint)
            }
            let message = StoredMessage(
                role: "tool",
                content: result.resultText,
                toolCallID: call.id,
                toolName: call.function.name,
                step: step
            )
            conversation.append(message)
            if agentProtocol == .mobile {
                // The mobile prompt says the environment returns a tool message
                // containing the resulting screenshot, so the image belongs to
                // the result rather than to a following user message.
                if let capture = result.capture,
                   let path = attachCapture(capture, to: message.id, step: step)
                {
                    mobileCapturePaths.append(path)
                    lastMobileCapture = capture
                }
                captures.append(contentsOf: result.additionalCaptures)
            } else {
                captures.append(contentsOf: result.additionalCaptures)
                if let capture = result.capture { captures.append(capture) }
            }
            recordEntry(
                DebugEntry(
                    step: step,
                    kind: .toolResult,
                    summary: result.resultText.prefix(140).description,
                    resultText: result.resultText,
                    capturePath: nil
                )
            )
            if let batchID = result.batchID {
                conversation.updateBatch(id: batchID) {
                    if $0.phase != .recoveryRequired {
                        $0.phase = .resultPersisted
                    }
                }
            }
            if terminal != nil { break }
        }

        var capturePaths = mobileCapturePaths
        if !captures.isEmpty {
            do {
                capturePaths.append(
                    contentsOf: try appendCaptures(
                        captures,
                        step: step,
                        resultText: "A capture follows."
                    )
                )
            } catch {
                AgentLog.write(
                    "capture persistence failed step=\(step) path=\(conversation.directory.path): \(error.localizedDescription)"
                )
                finish(status: .stopped, reply: error.localizedDescription)
                return ExecuteOutcome(repeatedStop: false, terminal: nil)
            }
        }
        let actionFingerprint = actionFingerprints.joined(separator: "\n")
        let stateFingerprint = (lastMobileCapture ?? captures.last).map { ImageSupport.hash($0.image) }
        let previous = conversation.current.steps.last
        let repeatsPrevious =
            !actionFingerprint.isEmpty
            && previous?.actionFingerprint == actionFingerprint
            && previous?.stateFingerprint == stateFingerprint
        let repeatedStateCount =
            repeatsPrevious ? (previous?.repeatedStateCount ?? 0) + 1 : 1
        let stepRecord = StepRecord(
            index: step,
            note: notes.joined(separator: " "),
            actionSummaries: resultLines,
            resultLines: resultLines,
            capturePaths: capturePaths,
            timestamp: Date(),
            duration: duration,
            actionReceipts: receipts,
            batchID: batchIDs.last,
            actionFingerprint: actionFingerprint.nilIfEmpty,
            stateFingerprint: stateFingerprint,
            repeatedStateCount: repeatedStateCount,
            pointerX: Double(captureService.pointer.position.x),
            pointerY: Double(captureService.pointer.position.y)
        )
        conversation.appendStep(stepRecord)
        onStepsChanged?(conversation.current.steps)
        return ExecuteOutcome(
            repeatedStop: repeatedStateCount >= settings.maxRepeatedStates,
            terminal: terminal
        )
    }

    /// Ends the task when a tool call is itself the end of the episode, as
    /// `mobile_use action=terminate` is.
    private struct TaskTerminal {
        var status: TaskStatus
        var reply: String
    }

    private struct ToolOutcome {
        var resultText: String
        var resultLines: [String]
        var capture: Capture?
        var additionalCaptures: [Capture] = []
        var note: String?
        var receipts: [ActionReceipt] = []
        var batchID: String?
        var actionFingerprint: String?
        var terminal: TaskTerminal?
    }

    /// The protocol the current run was started under. It is recorded in the
    /// conversation so a resumed run keeps the vocabulary it began with.
    private var agentProtocol: AgentProtocol {
        conversation.current.agentProtocol ?? .desktop
    }

    private func apply(call: ToolCall, step: Int) async -> ToolOutcome {
        let arguments = call.function.arguments.mapValues { $0.anyValue }
        switch call.function.name {
        case "act":
            observe()
            let note = arguments["note"] as? String ?? ""
            let actions = ActionParser.parse(arguments: arguments)
            let batchID =
                "\(conversation.current.id)-step-\(step)-\(call.id ?? UUID().uuidString)"
            if actions.count > settings.maxActionsPerBatch {
                let capture = await captureService.captureAfterActions(step: step)
                let reason =
                    "batch has \(actions.count) actions; the configured maximum is \(settings.maxActionsPerBatch)"
                conversation.beginBatch(
                    ActionBatchRecord(
                        id: batchID,
                        toolCallID: call.id,
                        step: step,
                        phase: .recoveryRequired,
                        createdAt: Date(),
                        receipts: [],
                        settlement: capture.settlement,
                        recoveryReason: reason
                    )
                )
                return ToolOutcome(
                    resultText: "act: rejected, \(reason). No action in the batch ran.\n\(capture.caption)\nA capture follows.",
                    resultLines: ["act batch rejected: \(reason)"],
                    capture: capture,
                    note: note,
                    batchID: batchID,
                    actionFingerprint: actionFingerprint(arguments)
                )
            }
            if let partialRejection = ActionParser.partialRejection(
                arguments: arguments,
                parsedCount: actions.count
            ) {
                let capture = await captureService.captureAfterActions(step: step)
                conversation.beginBatch(
                    ActionBatchRecord(
                        id: batchID,
                        toolCallID: call.id,
                        step: step,
                        phase: .recoveryRequired,
                        createdAt: Date(),
                        receipts: [],
                        settlement: capture.settlement,
                        recoveryReason: partialRejection
                    )
                )
                return ToolOutcome(
                    resultText: "act: rejected, \(partialRejection).\n\(capture.caption)\nA capture follows.",
                    resultLines: ["act batch rejected: \(partialRejection)"],
                    capture: capture,
                    note: note,
                    batchID: batchID,
                    actionFingerprint: actionFingerprint(arguments)
                )
            }
            if actions.isEmpty {
                // A model that gets the arity wrong repeats the same call until
                // the task stops, so the rejection names what arrived and what
                // was expected instead of only reporting that nothing happened.
                let diagnosis = ActionParser.rejection(arguments: arguments)
                let capture = await captureService.captureAfterActions(step: step)
                let batch = ActionBatchRecord(
                    id: batchID,
                    toolCallID: call.id,
                    step: step,
                    phase: .recoveryRequired,
                    createdAt: Date(),
                    receipts: [],
                    settlement: capture.settlement,
                    recoveryReason: diagnosis
                )
                conversation.beginBatch(batch)
                let lines = [
                    "action grid \(gridDescription(captureService.grid))",
                    "no valid actions: rejected, \(diagnosis)",
                ]
                return ToolOutcome(
                    resultText: "\(lines.joined(separator: "\n"))\n\(capture.caption)\nA capture follows.",
                    resultLines: lines,
                    capture: capture,
                    note: note,
                    batchID: batchID,
                    actionFingerprint: actionFingerprint(arguments)
                )
            }
            return await runBatch(
                actions: actions,
                note: note,
                batchID: batchID,
                step: step,
                toolCallID: call.id,
                fingerprint: actionFingerprint(arguments)
            )

        case "mobile_use":
            return await applyMobile(arguments: arguments, call: call, step: step)

        case "capture":
            guard browserScopeAllowsCurrentURL() else {
                return ToolOutcome(
                resultText: "capture rejected: the current page is outside the task navigation scope.",
                resultLines: ["capture rejected"],
                capture: nil,
                note: nil
                )
            }
            let rawRegion = arguments["region"] as? String
            let region = parseRegion(rawRegion)
            if let rawRegion,
               !rawRegion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               region == nil
            {
                return ToolOutcome(
                resultText: "capture rejected: \(rawRegion) is outside the active action grid \(gridDescription(captureService.grid)). No capture coordinate system changed.",
                resultLines: ["capture region rejected"],
                capture: nil,
                note: nil
                )
            }
            let frames = Int((arguments["frames"] as? NSNumber)?.intValue ?? 1)
            let captures = await captureService.captureNow(step: step, region: region, frames: frames)
            return ToolOutcome(
                resultText: "Capture follows. \(captures.last?.caption ?? "")",
                resultLines: ["capture requested"],
                capture: captures.last,
                additionalCaptures: Array(captures.dropLast()),
                note: nil
            )

        default:
            return ToolOutcome(
                resultText: "Unknown tool \(call.function.name).",
                resultLines: ["unknown tool \(call.function.name)"],
                capture: nil,
                note: nil
            )
        }
    }

    /// Translates one `mobile_use` call into the UI events the engine delivers.
    /// Coordinates are mapped from the model's 999 by 999 screen onto the
    /// viewport; the screenshot is resized to a square before it reaches the
    /// model, so the map is proportional on both axes.
    private func applyMobile(
        arguments: [String: Any],
        call: ToolCall,
        step: Int
    ) async -> ToolOutcome {
        observe()
        let parsed = MobileActionParser.parse(arguments: arguments)
        let batchID =
            "\(conversation.current.id)-step-\(step)-\(call.id ?? UUID().uuidString)"
        guard let action = parsed.action else {
            let capture = await captureService.captureAfterActions(step: step)
            let diagnosis = parsed.rejection ?? "the call held no action this reader accepts"
            return ToolOutcome(
                resultText: "mobile_use: rejected, \(diagnosis)\nA screenshot follows.",
                resultLines: ["mobile_use rejected: \(diagnosis)"],
                capture: capture,
                note: nil,
                batchID: batchID,
                actionFingerprint: actionFingerprint(arguments)
            )
        }
        switch action {
        case .terminate(let success):
            return ToolOutcome(
                resultText: "terminate \(success ? "success" : "failure")",
                resultLines: ["terminate \(success ? "success" : "failure")"],
                capture: nil,
                note: nil,
                terminal: TaskTerminal(
                    status: success ? .finished : .stopped,
                    reply: success ? "Task completed." : "Task reported failure."
                )
            )
        case .answer(let text):
            // An answer is the agent's output, not the end of the episode: the
            // prompt asks for terminate to close the task.
            let capture = await captureService.captureAfterActions(step: step)
            return ToolOutcome(
                resultText: "answer recorded: \(text)",
                resultLines: ["answer \(text.prefix(120))"],
                capture: capture,
                note: nil
            )
        case .wait(let seconds):
            let milliseconds = Int((seconds * 1000).rounded())
            let capture = await captureService.wait(milliseconds: milliseconds, step: step)
            return ToolOutcome(
                resultText: "waited \(String(format: "%.1f", seconds)) s",
                resultLines: ["wait \(String(format: "%.1f", seconds)) s"],
                capture: capture,
                note: nil
            )
        case .type(let text):
            return await runBatch(
                actions: [.type(text)],
                note: "",
                batchID: batchID,
                step: step,
                toolCallID: call.id,
                fingerprint: actionFingerprint(arguments)
            )
        case .click(let point):
            return await runBatch(
                actions: [.click(viewportTarget(point), button: "main")],
                note: "",
                batchID: batchID,
                step: step,
                toolCallID: call.id,
                fingerprint: actionFingerprint(arguments)
            )
        case .longPress(let point, let seconds):
            return await runBatch(
                actions: [.longPress(viewportTarget(point), seconds: seconds)],
                note: "",
                batchID: batchID,
                step: step,
                toolCallID: call.id,
                fingerprint: actionFingerprint(arguments)
            )
        case .swipe(let start, let end):
            return await runBatch(
                actions: [.drag(from: viewportTarget(start), to: viewportTarget(end))],
                note: "",
                batchID: batchID,
                step: step,
                toolCallID: call.id,
                fingerprint: actionFingerprint(arguments)
            )
        case .systemButton(let button):
            let mapped: AgentAction
            switch button {
            case "Back":
                mapped = .browserBack
            case "Home":
                // No home screen exists in a web page; Home scrolls the document
                // to its top, the nearest supported control.
                mapped = .key("Home", modifiers: [])
            case "Menu":
                // Escape dismisses an open menu or dialog.
                mapped = .key("Escape", modifiers: [])
            default:
                mapped = .key("Enter", modifiers: [])
            }
            return await runBatch(
                actions: [mapped],
                note: "",
                batchID: batchID,
                step: step,
                toolCallID: call.id,
                fingerprint: actionFingerprint(arguments)
            )
        }
    }

    private func viewportTarget(_ point: CGPoint) -> PointerTarget {
        .point(
            MobileActionParser.viewportPoint(
                point,
                in: captureService.grid.origin.size
            )
        )
    }

    /// Executes one batch of actions. The desktop `act` call and the mobile
    /// `mobile_use` call both arrive here after their arguments are parsed, so
    /// both paths share the budgets, receipts, settling and result recording.
    private func runBatch(
        actions: [AgentAction],
        note: String,
        batchID: String,
        step: Int,
        toolCallID: String?,
        fingerprint: String
    ) async -> ToolOutcome {
        var receipts = actions.enumerated().map {
            ActionPlayer.receipt(
                for: $0.element,
                index: $0.offset + 1,
                batchID: batchID
            )
        }
        let batch = ActionBatchRecord(
            id: batchID,
            toolCallID: toolCallID,
            step: step,
            phase: .planned,
            createdAt: Date(),
            receipts: receipts,
            settlement: nil,
            recoveryReason: nil
        )
        conversation.beginBatch(batch)
        do {
            try conversation.checkPersistence()
        } catch {
            finish(status: .stopped, reply: error.localizedDescription)
            return ToolOutcome(
                resultText: "act: rejected, the batch receipt could not be persisted. No action ran.",
                resultLines: ["batch receipt persistence failed"],
                capture: nil,
                note: note,
                batchID: batchID,
                actionFingerprint: fingerprint
            )
        }
        conversation.updateBatch(id: batchID) { $0.phase = .delivering }
        do {
            try conversation.checkPersistence()
        } catch {
            finish(status: .stopped, reply: error.localizedDescription)
            return ToolOutcome(
                resultText: "act: rejected, the delivery state could not be persisted. No action ran.",
                resultLines: ["batch delivery state persistence failed"],
                capture: nil,
                note: note,
                batchID: batchID,
                actionFingerprint: fingerprint
            )
        }

        let batchGrid = captureService.grid
        var capture: Capture?
        var terminalFailure = false
        // Whether a press has already been delivered in this batch, which is
        // what lets a `type` reach the field the model meant: see
        // `ActionPlayer.apply`.
        var pressedInBatch = false
        for (index, action) in actions.enumerated() {
            if isStopped {
                cancelRemainingReceipts(
                    &receipts,
                    from: index,
                    batchID: batchID,
                    reason: "task stopped before the action ran"
                )
                terminalFailure = true
                break
            }
            if let violation = elapsedBudgetViolation() {
                var receipt = receipts[index]
                receipt.status = .timedOut
                receipt.detail = violation
                receipt.completedAt = Date()
                receipts[index] = receipt
                persistReceipt(receipt, batchID: batchID)
                cancelRemainingReceipts(
                    &receipts,
                    from: index + 1,
                    batchID: batchID,
                    reason: violation
                )
                terminalFailure = true
                break
            }
            guard browserScopeAllowsCurrentURL(),
                  conversation.current.navigationScope?
                    .authorizes(receipts[index].consequence) ?? false
            else {
                var receipt = receipts[index]
                receipt.status = .rejected
                receipt.detail =
                    "current page or action consequence is outside the task's explicit policy rule"
                receipt.completedAt = Date()
                receipts[index] = receipt
                persistReceipt(receipt, batchID: batchID)
                cancelRemainingReceipts(
                    &receipts,
                    from: index + 1,
                    batchID: batchID,
                    reason: "the action is outside the task policy"
                )
                terminalFailure = true
                break
            }
            if (conversation.current.actionCount ?? 0) >= settings.maxTaskActions {
                var receipt = receipts[index]
                receipt.status = .rejected
                receipt.detail = "task action budget exhausted"
                receipt.completedAt = Date()
                receipts[index] = receipt
                persistReceipt(receipt, batchID: batchID)
                cancelRemainingReceipts(
                    &receipts,
                    from: index + 1,
                    batchID: batchID,
                    reason: "task action budget exhausted"
                )
                terminalFailure = true
                break
            }
            conversation.update {
                $0.actionCount = ($0.actionCount ?? 0) + 1
            }
            var delivering = receipts[index]
            delivering.status = .delivering
            delivering.startedAt = Date()
            receipts[index] = delivering
            guard persistReceipt(delivering, batchID: batchID) else {
                terminalFailure = true
                finish(
                    status: .stopped,
                    reply: "The action delivery receipt could not be persisted; the action was not sent."
                )
                cancelRemainingReceipts(
                    &receipts,
                    from: index + 1,
                    batchID: batchID,
                    reason: "a delivery receipt could not be persisted"
                )
                break
            }

            var completed: ActionReceipt
            switch action {
            case .wait(.milliseconds(let milliseconds)):
                capture = await captureService.wait(
                    milliseconds: milliseconds,
                    step: step
                )
                completed = delivering
                completed.status = .settled
                completed.detail =
                    capture?.settlement.caption ?? "wait completed"
                completed.completedAt = Date()
            case .wait(.change(let maxMilliseconds)):
                let outcome = await captureService.waitUntilChange(
                    maxMilliseconds: maxMilliseconds,
                    step: step
                )
                capture = outcome.0
                completed = delivering
                completed.status = outcome.1 ? .observed : .timedOut
                completed.detail =
                    outcome.1 ? "visible page change" : "no visible page change before max_ms"
                completed.completedAt = Date()
            default:
                completed = await ActionPlayer.apply(
                    action,
                    receipt: delivering,
                    grid: batchGrid,
                    pointer: captureService.pointer,
                    engine: engine,
                    pressedInBatch: pressedInBatch
                )
                switch action {
                case .click, .longPress:
                    if completed.status == .delivered { pressedInBatch = true }
                default:
                    break
                }
            }
            receipts[index] = completed
            if !persistReceipt(completed, batchID: batchID) {
                terminalFailure = true
                finish(
                    status: .stopped,
                    reply: "The action ran, but its completed receipt could not be persisted. It will not be replayed on recovery."
                )
                cancelRemainingReceipts(
                    &receipts,
                    from: index + 1,
                    batchID: batchID,
                    reason: "the completed action receipt could not be persisted"
                )
                break
            }
            let waitObservationTimedOut: Bool
            if case .wait = action {
                waitObservationTimedOut = completed.status == .timedOut
            } else {
                waitObservationTimedOut = false
            }
            if completed.isTerminalFailure && !waitObservationTimedOut {
                terminalFailure = true
                cancelRemainingReceipts(
                    &receipts,
                    from: index + 1,
                    batchID: batchID,
                    reason: "the preceding action terminated the batch"
                )
                break
            }
        }
        if !terminalFailure {
            conversation.updateBatch(id: batchID) {
                $0.phase = .allActionsDelivered
            }
        } else {
            conversation.updateBatch(id: batchID) {
                $0.phase = .recoveryRequired
                $0.recoveryReason = "the batch stopped on a terminal action failure"
            }
        }
        capture = await captureService.captureAfterActions(step: step)
        conversation.updateBatch(id: batchID) {
            if !terminalFailure {
                $0.phase = .settled
            }
            $0.settlement = capture?.settlement
        }
        let typedKeys = actions.contains { action in
            switch action {
            case .type, .key: return true
            default: return false
            }
        }
        var lines: [String]
        let result: String
        if agentProtocol == .mobile {
            // The mobile prompt has no grid, pointer or caption vocabulary:
            // the screenshot in the tool message is the observation.
            lines = receipts.map(\.resultLine)
            lines.append(observationLine(typedKeys: typedKeys))
            result = "\(lines.joined(separator: "\n"))\nA screenshot follows."
        } else {
            lines = ["action grid \(gridDescription(batchGrid))"]
            lines.append(contentsOf: receipts.map(\.resultLine))
            lines.append(captureService.pointer.describe(in: batchGrid))
            lines.append(observationLine(typedKeys: typedKeys))
            result =
                "\(lines.joined(separator: "\n"))\n\(capture?.caption ?? "capture unavailable")\nA capture follows."
        }
        return ToolOutcome(
            resultText: result,
            resultLines: lines,
            capture: capture,
            note: note,
            receipts: receipts,
            batchID: batchID,
            actionFingerprint: fingerprint
        )

    }

    /// Installs the page-side observer that records what a press landed on and
    /// what has focus. The engine implements neither `document.activeElement`
    /// nor `:focus`, so the harness records the events the page receives rather
    /// than asking the page about its state. The press resets each batch; the
    /// focus carries across batches because focus does.
    private func observe() {
        let script = """
        (() => {
          if (!window.__agentBrowserObservation) {
            window.__agentBrowserObservation = {
              press: null,
              focusName: null,
              focusTarget: null,
              focusState: "unknown",
              focusAt: 0
            };
            const name = (target) => {
              let element = target;
              while (element && element.nodeType !== 1) element = element.parentNode;
              if (!element) return null;
              const tag = element.tagName ? element.tagName.toLowerCase() : "element";
              return element.id ? tag + "#" + element.id : tag;
            };
            document.addEventListener("pointerdown", (event) => {
              window.__agentBrowserObservation.press = name(event.target);
            }, true);
            document.addEventListener("focusin", (event) => {
              window.__agentBrowserObservation.focusName = name(event.target);
              window.__agentBrowserObservation.focusTarget = event.target;
              window.__agentBrowserObservation.focusState = "current";
              window.__agentBrowserObservation.focusAt = performance.now();
            }, true);
            document.addEventListener("focusout", (event) => {
              if (window.__agentBrowserObservation.focusTarget === event.target) {
                window.__agentBrowserObservation.focusState = "last-observed";
                window.__agentBrowserObservation.focusAt = performance.now();
              }
            }, true);
            if (typeof MutationObserver !== "undefined") {
              new MutationObserver(() => {
                const observation = window.__agentBrowserObservation;
                if (observation.focusTarget && !document.contains(observation.focusTarget)) {
                  observation.focusState = "unknown";
                  observation.focusTarget = null;
                  observation.focusAt = performance.now();
                }
              }).observe(document, { childList: true, subtree: true });
            }
          }
          window.__agentBrowserObservation.press = null;
          return "ready";
        })()
        """
        _ = engine.evaluate(script)
    }

    /// What the batch's presses hit and what has focus after it — the page's
    /// own account, which is the only one this engine can give.
    private func observationLine(typedKeys: Bool) -> String {
        let script = """
        (() => {
          const observation = window.__agentBrowserObservation || {};
          let text = "press " + (observation.press || "none");
          const state = observation.focusState || "unknown";
          const age = observation.focusAt ? Math.max(0, performance.now() - observation.focusAt) : 0;
          text += ", focus " + state + " " + (observation.focusName || "none");
          text += " age " + Math.round(age) + " ms";
          if (state === "unknown") text += " confidence=low";
          else if (state === "last-observed") text += " confidence=medium";
          else text += " confidence=high";
          if (\(typedKeys ? "true" : "false") && state !== "current") {
            text += " (key outcome unknown because focus changed; inspect the page)";
          }
          const hash = observation.focusName ? observation.focusName.indexOf("#") : -1;
          if (hash > 0) {
            const element = document.getElementById(observation.focusName.slice(hash + 1));
            if (element) {
              const kind = element.type;
              if (kind === "checkbox" || kind === "radio") {
                text += " checked " + (element.checked ? "true" : "false");
              } else if (typeof element.value === "string" && element.value.length > 0) {
                text += " value " + JSON.stringify(element.value.slice(0, 40));
              }
            }
          }
          return text;
        })()
        """
        guard let line = engine.evaluate(script) as? String, !line.isEmpty else {
            AgentLog.write("observation read failed operation=evaluate; focus confidence=unknown")
            return "press unknown, focus unknown none age 0 ms confidence=low (observation unavailable)"
        }
        return line
    }

    @discardableResult
    private func persistReceipt(_ receipt: ActionReceipt, batchID: String) -> Bool {
        conversation.updateBatch(id: batchID) { batch in
            if let index = batch.receipts.firstIndex(where: { $0.id == receipt.id }) {
                batch.receipts[index] = receipt
            }
        }
        do {
            try conversation.checkPersistence()
            return true
        } catch {
            AgentLog.write(error.localizedDescription)
            return false
        }
    }

    private func cancelRemainingReceipts(
        _ receipts: inout [ActionReceipt],
        from index: Int,
        batchID: String,
        reason: String
    ) {
        guard index < receipts.count else { return }
        for remaining in index ..< receipts.count
            where receipts[remaining].status == .planned
        {
            var receipt = receipts[remaining]
            receipt.status = .cancelled
            receipt.detail = reason
            receipt.completedAt = Date()
            receipts[remaining] = receipt
            if !persistReceipt(receipt, batchID: batchID) {
                AgentLog.write(
                    "action cancellation receipt failed batch=\(batchID) action=\(receipt.id)"
                )
            }
        }
    }

    private func gridDescription(_ grid: GridDescriptor) -> String {
        "A-\(CellAddress.columnLabel(grid.columns - 1)) by 1-\(grid.rows), viewport origin=(\(Int(grid.origin.minX)),\(Int(grid.origin.minY))) size=(\(Int(grid.origin.width)),\(Int(grid.origin.height)))"
    }

    private func browserScopeAllowsCurrentURL() -> Bool {
        let url = engine.url
        guard let scope = conversation.current.navigationScope else { return true }
        guard scope.allows(url) else {
            AgentLog.write(
                "browser scope rejected url=\(url) start=\(scope.startURL) operation=action"
            )
            return false
        }
        return true
    }

    private func budgetViolation() -> String? {
        let record = conversation.current
        if (record.turnCount ?? 0) >= settings.maxTaskTurns {
            return "The task reached its \(settings.maxTaskTurns)-turn budget."
        }
        if (record.actionCount ?? 0) >= settings.maxTaskActions {
            return "The task reached its \(settings.maxTaskActions)-action budget."
        }
        return elapsedBudgetViolation()
    }

    private func elapsedBudgetViolation() -> String? {
        let record = conversation.current
        let startedAt = record.taskStartedAt ?? record.createdAt
        let elapsed = Date().timeIntervalSince(startedAt)
        if elapsed >= Double(settings.maxTaskSeconds) {
            return "The task reached its \(settings.maxTaskSeconds)-second time budget."
        }
        return nil
    }

    private func parseRegion(_ text: String?) -> CGRect? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        let grid = captureService.grid
        let parts = text.split(separator: ":", maxSplits: 1).map(String.init)
        if parts.count == 1 {
            return grid.cellRect(label: parts[0])
        }
        guard let start = grid.cellRect(label: parts[0]),
              let end = grid.cellRect(label: parts[1])
        else { return nil }
        return start.union(end)
    }

    // MARK: - Messages and state

    private func drainPersonMessages() {
        lock.lock()
        let messages = pendingPersonMessages
        pendingPersonMessages.removeAll()
        lock.unlock()
        for message in messages {
            let step = conversation.current.stepCount
            conversation.append(
                StoredMessage(role: "user", content: message, step: step)
            )
            recordEntry(
                DebugEntry(step: step, kind: .personMessage, summary: message.prefix(120).description)
            )
        }
    }

    /// Writes a capture and attaches it to the message that reports the
    /// action's result. The mobile protocol's tool message owns its screenshot,
    /// which is where the prompt says the environment puts it.
    @discardableResult
    private func attachCapture(_ capture: Capture, to messageID: String, step: Int) -> String? {
        do {
            let url = try conversation.writeCapture(capture, step: step, index: captureIndex)
            captureIndex += 1
            conversation.update { record in
                guard let index = record.messages.firstIndex(where: { $0.id == messageID })
                else { return }
                record.messages[index].imagePaths = [url.path]
            }
            recordEntry(
                DebugEntry(
                    step: step,
                    kind: .capture,
                    summary: capture.caption,
                    capturePath: url.path
                )
            )
            onCapture?(capture)
            return url.path
        } catch {
            AgentLog.write(
                "capture persistence failed operation=attach-tool-image step=\(step) message=\(messageID): \(error.localizedDescription)"
            )
            return nil
        }
    }

    @discardableResult
    private func appendCapture(
        _ capture: Capture,
        step: Int,
        resultText: String
    ) throws -> [String] {
        try appendCaptures([capture], step: step, resultText: resultText)
    }

    @discardableResult
    private func appendCaptures(
        _ captures: [Capture],
        step: Int,
        resultText: String
    ) throws -> [String] {
        var paths: [String] = []
        for capture in captures {
            let url = try conversation.writeCapture(
                capture,
                step: step,
                index: captureIndex
            )
            captureIndex += 1
            paths.append(url.path)
        }
        let caption = captures.last?.caption ?? ""
        conversation.append(
            StoredMessage(
                role: "user",
                content: resultText + " " + caption,
                imagePaths: paths,
                step: step
            )
        )
        if let path = paths.last {
            recordEntry(
                DebugEntry(
                    step: step,
                    kind: .capture,
                    summary: caption,
                    capturePath: path
                )
            )
            if let last = captures.last { onCapture?(last) }
        }
        return paths
    }

    private func recordEntry(_ entry: DebugEntry) {
        entries.append(entry)
        onEntry?(entry)
    }

    private func finishForRepeatedState() {
        finish(
            status: .stopped,
            reply: "The task repeated the same batch and observation \(settings.maxRepeatedStates) times; the run stopped instead of consuming its remaining budget."
        )
    }

    private func finish(status: TaskStatus, reply: String, notify: Bool = true) {
        lock.lock()
        guard self.status != .finished && self.status != .stopped else {
            lock.unlock()
            return
        }
        self.status = status
        self.finalReply = reply
        let task = runTask
        runTask = nil
        stopRequested = true
        lock.unlock()
        task?.cancel()
        conversation.update { record in
            record.status = status
            record.finalReply = reply
            record.lastURL = engine.url
        }
        let runtime = self.runtime
        Task { await runtime.endSession() }
        let state = self.state
        onFinished?(state)
        if notify {
            onStatusChanged?(status, reply)
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopRequested || Task.isCancelled
    }

    private func setStatus(_ status: TaskStatus, finalReply: String) {
        onStatusChanged?(status, finalReply)
    }

    private func summary(of call: ToolCall) -> String {
        let arguments = call.function.arguments.mapValues { $0.anyValue }
        switch call.function.name {
        case "act":
            let note = arguments["note"] as? String ?? ""
            return "act \(ActionParser.summary(arguments: arguments)) — \(note.prefix(80))"
        case "capture":
            return "capture \(arguments["region"] ?? "")"
        case "mobile_use":
            let action = arguments["action"] as? String ?? "?"
            return "mobile_use \(action)"
        default:
            return call.function.name
        }
    }

    private func actionFingerprint(_ arguments: [String: Any]) -> String {
        // A mobile call has no `actions` array: its action name and arguments
        // are the whole fingerprint. Hashing only `actions` made every mobile
        // call look identical, so a click miss followed by a swipe read as a
        // repeated batch and stopped the run.
        if let actions = arguments["actions"] {
            return JSON.string(["actions": actions])
        }
        return JSON.string(arguments)
    }

    private func renderPrompt(_ window: [Chat.Message]) -> String {
        window.enumerated().map { index, message in
            let images = message.images.isEmpty ? "" : " [\(message.images.count) image(s)]"
            return "[\(index + 1)] \(message.role.rawValue): \(message.content)\(images)"
        }.joined(separator: "\n")
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
