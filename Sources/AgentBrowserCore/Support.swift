import Foundation

/// The one directory the app and the test skill share. It lives outside the
/// repository: environments, trajectories, adapters and the journal survive
/// restarts and are never committed.
enum AppPaths {
    /// The root named at launch, or the one a client switched to. A class with
    /// its own lock rather than a global, because the log writer reads the
    /// root from its own queue.
    private final class RootBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: URL?

        var url: URL? {
            get {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
            set {
                lock.lock()
                value = newValue
                lock.unlock()
            }
        }
    }

    private static let switched = RootBox()

    /// The directory the app is working in. It moves when a CDP client asks
    /// the app to use another one, so every path below is read where it is
    /// used rather than captured at startup.
    static var root: URL {
        switched.url ?? launchRoot
    }

    /// Re-points the app at another data directory. The caller stops the task
    /// and the trainer first: a run's evidence and an adapter belong to the
    /// root that produced them.
    static func use(_ url: URL) {
        switched.url = url.standardizedFileURL
    }

    private static var launchRoot: URL {
        if let path = LaunchOptions.shared.dataDirectory, !path.isEmpty {
            return URL(
                fileURLWithPath: NSString(string: path).expandingTildeInPath,
                isDirectory: true
            )
        }
        if let override = ProcessInfo.processInfo.environment["AGENT_BROWSER_DATA_DIR"],
           !override.isEmpty
        {
            return URL(
                fileURLWithPath: NSString(string: override).expandingTildeInPath,
                isDirectory: true
            )
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("agent-browser", isDirectory: true)
    }

    static var environments: URL { root.appendingPathComponent("environments", isDirectory: true) }
    static var trajectories: URL { root.appendingPathComponent("trajectories", isDirectory: true) }
    static var adapters: URL { root.appendingPathComponent("adapters", isDirectory: true) }
    static var journal: URL { root.appendingPathComponent("journal.md") }
    static var settingsFile: URL { root.appendingPathComponent("settings.json") }
    static var cdpMetadataFile: URL { root.appendingPathComponent("cdp-auth.json") }

    /// Where the app announces its endpoint whatever data root it started in.
    /// A client reads this file to find the app, then asks it to move to the
    /// root the client needs, so no launch flag has to carry the root. A stale
    /// file from a crashed launch is harmless: the client checks the endpoint
    /// answers before trusting it.
    /// The data tree of the repository the app was built in, when it runs from
    /// there. Every root a client switches to lives under it, so the engine's
    /// file policy covers the tree rather than the one root named at launch.
    static var repositoryDataRoot: URL? {
        let repository = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = repository.appendingPathComponent(".data", isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: data.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return nil }
        return data.standardizedFileURL
    }

    static var cdpRendezvousFile: URL {
        URL(fileURLWithPath: "/tmp/agent-browser-cdp.json", isDirectory: false)
    }

    static func prepare() throws {
        for directory in [root, environments, trajectories, adapters] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    static func newRunDirectory(label: String) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let safe = label.isEmpty ? "run" : label.replacingOccurrences(of: "/", with: "-")
        let url = trajectories.appendingPathComponent("\(formatter.string(from: Date()))-\(safe)-\(UUID().uuidString.prefix(6))")
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let probe = url.appendingPathComponent(".writable")
            try Data("ready".utf8).write(to: probe, options: .atomic)
            try FileManager.default.removeItem(at: probe)
        } catch {
            AgentLog.write("run directory creation failed path=\(url.path): \(error.localizedDescription)")
            throw StorageError.operation(
                "create run directory",
                path: url.path,
                reason: error.localizedDescription
            )
        }
        return url
    }
}

/// Settings the person changes in the settings window. The trainer's budget is
/// stored as whole units so a JSON file stays readable.
struct AgentSettings: Codable, Sendable {
    var adapterID: String? = nil
    var modelDirectory: String? = nil
    /// The generation ceiling of one turn, thinking block included. Optional so
    /// a settings file written before the field existed still loads; absent
    /// means `ModelRuntime.Configuration.defaultMaxTokens`.
    var maxTokens: Int? = nil
    var recentCaptures: Int = 1
    /// Whether a turn primes the model's reasoning block. A reasoning model that
    /// spends the turn restating its own result lines answers nothing, and every
    /// token it spends there is prefilled again on the next turn. Off by default;
    /// the reasoning block still shows in the transcript when one is produced.
    var thinkingEnabled: Bool = false
    /// Total prepared prompt tokens, including the system prompt, chat template
    /// and resized media tokens.
    var maxPromptTokens: Int = 32_000
    /// Hard limits for a single model task. The teacher path remains resumable
    /// but is bounded by the same persisted counters.
    var maxTaskTurns: Int = 40
    var maxTaskActions: Int = 256
    var maxActionsPerBatch: Int = 24
    var maxTaskSeconds: Int = 1_800
    var maxRepeatedStates: Int = 3
    var cellSizePoints: Int = 64
    var keepLowScoreCapturesDays: Int = 7
    var trainingEnabled: Bool = false
    var maxTrainingSteps: Int = 20_000
    var maxDataDirectoryMegabytes: Int = 4_096
    var maxConsecutiveDiscards: Int = 3
    var trainingSessionExamples: Int = 128
    /// How many times a session goes over the examples it collected. One pass
    /// is one optimizer update per example, which is very little at LoRA's
    /// learning rates; a session over the same set again is how the policy gets
    /// more than forty updates out of forty verified examples.
    var trainingPasses: Int = 1
    /// The optimizer step size. It is optional so a settings file written
    /// before the field existed still loads, and a session records the value
    /// it actually used in its manifest.
    var trainingLearningRate: Double? = nil
    /// The LoRA rank a new session trains at. A resumed session keeps the rank
    /// its checkpoint was written with, so the weights load.
    var trainingRank: Int = 8
    /// How many times a critique turn appears in one pass. The critique is one
    /// turn among many action turns, and a loss over the whole mixture hides
    /// it; the fit experiment raises its share here rather than by deleting
    /// action examples.
    var trainingCritiqueOversample: Int = 1
    /// A frozen dataset to train from instead of collecting new runs. The fit
    /// experiment uses it: the dataset carries the examples and their images,
    /// so a root can be trained on a mixture it did not extract.
    var trainingDataset: String? = nil
    var trainingBatchSize: Int = 1
    var checkpointEverySteps: Int = 20
    var candidateEvaluationRuns: Int = 8
    /// The share of the 0-100 rating scale the candidate's mean has to beat the
    /// active adapter's by. A fraction, not rating points: 0.05 is five points.
    var candidateMargin: Double = 0.05
    var candidateAssignmentProbability: Double = 0.2

    static let defaults = AgentSettings()

    private enum CodingKeys: String, CodingKey {
        case adapterID, modelDirectory, maxTokens, recentCaptures, thinkingEnabled
        case maxPromptTokens
        case maxTaskTurns, maxTaskActions, maxActionsPerBatch, maxTaskSeconds
        case maxRepeatedStates, cellSizePoints, keepLowScoreCapturesDays
        case trainingEnabled, maxTrainingSteps, maxDataDirectoryMegabytes
        case maxConsecutiveDiscards, trainingSessionExamples, trainingPasses
        case trainingLearningRate, trainingRank, trainingCritiqueOversample
        case trainingDataset
        case trainingBatchSize, checkpointEverySteps
        case candidateEvaluationRuns, candidateMargin, candidateAssignmentProbability
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        adapterID = try container.decodeIfPresent(String.self, forKey: .adapterID)
        modelDirectory = try container.decodeIfPresent(String.self, forKey: .modelDirectory)
        maxTokens = try container.decodeIfPresent(Int.self, forKey: .maxTokens)
        recentCaptures = try container.decodeIfPresent(Int.self, forKey: .recentCaptures) ?? 1
        thinkingEnabled =
            try container.decodeIfPresent(Bool.self, forKey: .thinkingEnabled) ?? false
        maxPromptTokens = try container.decodeIfPresent(Int.self, forKey: .maxPromptTokens) ?? 32_000
        maxTaskTurns = try container.decodeIfPresent(Int.self, forKey: .maxTaskTurns) ?? 40
        maxTaskActions = try container.decodeIfPresent(Int.self, forKey: .maxTaskActions) ?? 256
        maxActionsPerBatch = try container.decodeIfPresent(Int.self, forKey: .maxActionsPerBatch) ?? 24
        maxTaskSeconds = try container.decodeIfPresent(Int.self, forKey: .maxTaskSeconds) ?? 1_800
        maxRepeatedStates = try container.decodeIfPresent(Int.self, forKey: .maxRepeatedStates) ?? 3
        cellSizePoints = try container.decodeIfPresent(Int.self, forKey: .cellSizePoints) ?? 64
        keepLowScoreCapturesDays =
            try container.decodeIfPresent(Int.self, forKey: .keepLowScoreCapturesDays) ?? 7
        trainingEnabled =
            try container.decodeIfPresent(Bool.self, forKey: .trainingEnabled) ?? false
        maxTrainingSteps =
            try container.decodeIfPresent(Int.self, forKey: .maxTrainingSteps) ?? 20_000
        maxDataDirectoryMegabytes =
            try container.decodeIfPresent(Int.self, forKey: .maxDataDirectoryMegabytes) ?? 4_096
        maxConsecutiveDiscards =
            try container.decodeIfPresent(Int.self, forKey: .maxConsecutiveDiscards) ?? 3
        trainingSessionExamples =
            try container.decodeIfPresent(Int.self, forKey: .trainingSessionExamples) ?? 128
        trainingPasses = try container.decodeIfPresent(Int.self, forKey: .trainingPasses) ?? 1
        trainingLearningRate =
            try container.decodeIfPresent(Double.self, forKey: .trainingLearningRate)
        trainingRank = try container.decodeIfPresent(Int.self, forKey: .trainingRank) ?? 8
        trainingCritiqueOversample =
            try container.decodeIfPresent(Int.self, forKey: .trainingCritiqueOversample) ?? 1
        trainingDataset =
            try container.decodeIfPresent(String.self, forKey: .trainingDataset)
        trainingBatchSize =
            try container.decodeIfPresent(Int.self, forKey: .trainingBatchSize) ?? 1
        checkpointEverySteps =
            try container.decodeIfPresent(Int.self, forKey: .checkpointEverySteps) ?? 20
        candidateEvaluationRuns =
            try container.decodeIfPresent(Int.self, forKey: .candidateEvaluationRuns) ?? 8
        candidateMargin =
            try container.decodeIfPresent(Double.self, forKey: .candidateMargin) ?? 0.05
        candidateAssignmentProbability =
            try container.decodeIfPresent(Double.self, forKey: .candidateAssignmentProbability) ?? 0.2
        try validate()
    }

    init() {}

    static func load() throws -> AgentSettings {
        let url = AppPaths.settingsFile
        guard FileManager.default.fileExists(atPath: url.path) else { return .defaults }
        do {
            let data = try Data(contentsOf: url)
            let settings = try JSONDecoder().decode(AgentSettings.self, from: data)
            try settings.validate()
            return settings
        } catch {
            AgentLog.write("settings load failed path=\(url.path): \(error.localizedDescription)")
            throw ConfigurationError.settings(
                path: url.path,
                reason: error.localizedDescription
            )
        }
    }

    func save() throws {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(self)
            try FS.atomicWrite(data, to: AppPaths.settingsFile)
        } catch {
            AgentLog.write(
                "settings save failed path=\(AppPaths.settingsFile.path): \(error.localizedDescription)"
            )
            throw StorageError.operation(
                "save settings",
                path: AppPaths.settingsFile.path,
                reason: error.localizedDescription
            )
        }
    }

    func validate() throws {
        let positive: [(String, Int, Int)] = [
            ("maxPromptTokens", maxPromptTokens, 1_024),
            ("maxTaskTurns", maxTaskTurns, 1),
            ("maxTaskActions", maxTaskActions, 1),
            ("maxActionsPerBatch", maxActionsPerBatch, 1),
            ("maxTaskSeconds", maxTaskSeconds, 1),
            ("maxRepeatedStates", maxRepeatedStates, 1),
            ("recentCaptures", recentCaptures, 1),
            ("cellSizePoints", cellSizePoints, 24),
            ("maxTrainingSteps", maxTrainingSteps, 1),
            ("maxDataDirectoryMegabytes", maxDataDirectoryMegabytes, 1),
            ("maxConsecutiveDiscards", maxConsecutiveDiscards, 1),
            ("trainingSessionExamples", trainingSessionExamples, 1),
            ("trainingPasses", trainingPasses, 1),
            ("trainingRank", trainingRank, 1),
            ("trainingCritiqueOversample", trainingCritiqueOversample, 1),
            ("trainingBatchSize", trainingBatchSize, 1),
            ("checkpointEverySteps", checkpointEverySteps, 1),
            ("candidateEvaluationRuns", candidateEvaluationRuns, 1),
        ]
        for (name, value, minimum) in positive where value < minimum {
            throw ConfigurationError.value(name, "must be at least \(minimum), got \(value)")
        }
        if let maxTokens, maxTokens < 1 {
            throw ConfigurationError.value("maxTokens", "must be positive, got \(maxTokens)")
        }
        if maxActionsPerBatch > maxTaskActions {
            throw ConfigurationError.value(
                "maxActionsPerBatch",
                "cannot exceed maxTaskActions"
            )
        }
        guard (0...1).contains(candidateMargin) else {
            throw ConfigurationError.value("candidateMargin", "must be between 0 and 1")
        }
        guard (0...1).contains(candidateAssignmentProbability) else {
            throw ConfigurationError.value(
                "candidateAssignmentProbability",
                "must be between 0 and 1"
            )
        }
        if let trainingLearningRate, !trainingLearningRate.isFinite || trainingLearningRate <= 0 {
            throw ConfigurationError.value(
                "trainingLearningRate",
                "must be a finite positive number"
            )
        }
    }
}

enum ConfigurationError: Error, LocalizedError {
    case settings(path: String, reason: String)
    case value(String, String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .settings(let path, let reason):
            "Invalid settings at \(path): \(reason)"
        case .value(let name, let message):
            "Invalid \(name): \(message)."
        case .unsupported(let message):
            message
        }
    }
}

enum StorageError: Error, LocalizedError {
    case operation(String, path: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .operation(let operation, let path, let reason):
            "\(operation) failed at \(path): \(reason)"
        }
    }
}

struct BrowserNavigationScope: Codable, Sendable, Equatable {
    var startURL: String
    var fileDirectory: String?
    var allowedFileRoots: [String]
    var allowedOrigins: [String]

    init(startURL: String, allowedOrigins: [String]) throws {
        self.startURL = startURL
        self.allowedFileRoots = Self.configuredFileRoots
        self.allowedOrigins = Self.normalizeOrigins(allowedOrigins)
        if let url = URL(string: startURL), url.isFileURL {
            let root = url.deletingLastPathComponent().standardizedFileURL.path
            fileDirectory = root
        } else {
            fileDirectory = nil
        }
        guard allows(startURL) else {
            throw ConfigurationError.unsupported(
                "Navigation to \(startURL) is outside the task's allowed browser scope."
            )
        }
    }

    static func configuredOrigins() throws -> [String] {
        guard let configured =
            ProcessInfo.processInfo.environment["AGENT_BROWSER_ALLOWED_ORIGINS"]
        else { return [] }
        let values = configured
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var normalized: [String] = []
        for value in values {
            guard let url = URL(string: value),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.host != nil,
                  (url.path.isEmpty || url.path == "/"),
                  url.query == nil,
                  url.fragment == nil,
                  let parsedOrigin = origin(of: url)
            else {
                throw ConfigurationError.unsupported(
                    "AGENT_BROWSER_ALLOWED_ORIGINS contains invalid origin \(value)."
                )
            }
            normalized.append(parsedOrigin)
        }
        return normalized
    }

    static var configuredFileRoots: [String] {
        let configured = ProcessInfo.processInfo.environment["AGENT_BROWSER_ALLOWED_FILE_ROOTS"]?
            .split(separator: ",")
            .map {
                URL(
                    fileURLWithPath: $0.trimmingCharacters(in: .whitespacesAndNewlines)
                ).standardizedFileURL.path
            } ?? []
        return ([AppPaths.environments.standardizedFileURL.path] + configured)
            .map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
    }

    func allows(_ candidate: String) -> Bool {
        guard let url = URL(string: candidate), let scheme = url.scheme?.lowercased() else {
            return false
        }
        switch scheme {
        case "about":
            return candidate == "about:blank"
        case "file":
            let path = url.standardizedFileURL.path
            let inApprovedRoot = allowedFileRoots.contains { root in
                path.hasPrefix(root + "/") || path == root
            }
            let inSiteDirectory: Bool
            if let fileDirectory {
                let directory = url.deletingLastPathComponent().standardizedFileURL.path
                inSiteDirectory =
                    directory.hasPrefix(fileDirectory + "/") || directory == fileDirectory
            } else {
                inSiteDirectory = false
            }
            return inApprovedRoot && inSiteDirectory
        case "http", "https":
            guard let origin = Self.origin(of: url) else { return false }
            return allowedOrigins.contains(origin)
        default:
            return false
        }
    }

    func authorizes(_ consequence: ActionConsequence) -> Bool {
        switch consequence {
        case .readOnly, .reversible:
            return true
        case .stateChanging:
            return fileDirectory != nil || !allowedOrigins.isEmpty
        case .external:
            return false
        }
    }

    private static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else {
            return nil
        }
        if let port = url.port { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }

    private static func normalizeOrigins(_ origins: [String]) -> [String] {
        origins.compactMap { string in
            guard let url = URL(string: string) else { return nil }
            return origin(of: url)
        }
    }
}

enum JSON {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    static func string(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8)
        else {
            AgentLog.write("JSON serialization failed operation=string")
            return "{}"
        }
        return string
    }

    static func object(_ text: String) -> [String: Any] {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            AgentLog.write(
                "JSON deserialization failed operation=object bytes=\(text.utf8.count)"
            )
            return [:]
        }
        return object
    }

    static func encode<T: Encodable>(_ value: T) -> String {
        guard let data = try? encoder.encode(value) else {
            AgentLog.write(
                "JSON serialization failed operation=encode type=\(T.self)"
            )
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}

enum FS {
    static func atomicWrite(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: temporary, options: .atomic)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
    }

    static func atomicWrite(_ text: String, to url: URL) throws {
        try atomicWrite(Data(text.utf8), to: url)
    }
}

enum AgentLog {
    private static let queue = DispatchQueue(label: "agent-browser.log")

    /// Write to stderr and to the data directory's app.log. The file matters
    /// when the app is started through `open`: LaunchServices does not keep
    /// the parent's stderr, and the test skill reads app.log.
    static func write(_ message: String) {
        let line = "[agent-browser] \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
        queue.async {
            let root = AppPaths.root
            let url = root.appendingPathComponent("app.log")
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                if let handle = try? FileHandle(forWritingTo: url) {
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: Data(line.utf8))
                } else {
                    try Data(line.utf8).write(to: url, options: .atomic)
                }
            } catch {
                let failure =
                    "[agent-browser] app log I/O failed operation=append path=\(url.path): \(error.localizedDescription)\n"
                FileHandle.standardError.write(Data(failure.utf8))
            }
        }
    }
}
