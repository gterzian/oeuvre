import Foundation

struct AdapterManifest: Codable, Sendable {
    var id: String
    var baseModel: String
    var parentAdapter: String?
    var experienceHash: String
    var hyperparameters: [String: String]
    var systemPrompt: String
    var gridColumns: Int
    var gridRows: Int
    var viewportWidth: Double
    var viewportHeight: Double
    var recentCaptures: Int
    var createdAt: Date
    var status: String
}

struct AdapterStats: Codable, Sendable {
    var evaluationRuns: [String] = []
    var ratings: [Double] = []
    var activeRatings: [Double] = []
    /// Paired comparisons of one task, the candidate against the active
    /// adapter: the run each was read from and the signed preference in rating
    /// points, positive when the candidate is the better one.
    var comparisonRuns: [String] = []
    var comparisonDeltas: [Double] = []

    init() {}

    /// Decoded field by field, so a `state.json` written before the comparison
    /// fields existed still loads and keeps its counts.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        evaluationRuns = try container.decodeIfPresent([String].self, forKey: .evaluationRuns) ?? []
        ratings = try container.decodeIfPresent([Double].self, forKey: .ratings) ?? []
        activeRatings = try container.decodeIfPresent([Double].self, forKey: .activeRatings) ?? []
        comparisonRuns = try container.decodeIfPresent([String].self, forKey: .comparisonRuns) ?? []
        comparisonDeltas = try container.decodeIfPresent([Double].self, forKey: .comparisonDeltas) ?? []
    }

    var mean: Double? {
        ratings.isEmpty ? nil : ratings.reduce(0, +) / Double(ratings.count)
    }

    var activeMean: Double? {
        activeRatings.isEmpty ? nil : activeRatings.reduce(0, +) / Double(activeRatings.count)
    }

    var comparisonMean: Double? {
        comparisonDeltas.isEmpty
            ? nil : comparisonDeltas.reduce(0, +) / Double(comparisonDeltas.count)
    }
}

/// A preference between two runs of one task, written by the
/// `agent-browser-rate` skill as `frame-comparison.json` in the run it names
/// as `a`. The delta is `a` minus `b` in rating points, and its magnitude is
/// the skill's convention, not the rater's.
struct FrameComparison: Decodable, Sendable {
    struct Side: Decodable, Sendable {
        var run: String
        var adapter: String
    }

    var preference: String
    var strength: String
    var delta: Double
    var reason: String
    var a: Side
    var b: Side

    static func load(from run: URL) -> FrameComparison? {
        let url = run.appendingPathComponent("frame-comparison.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(FrameComparison.self, from: data)
    }
}

/// The adapter store is the `adapters/` directory. One JSON file names the
/// active and candidate adapters; each adapter directory carries a manifest
/// and the LoRA files the runtime loads.
final class AdapterStore: @unchecked Sendable {
    private let lock = NSLock()

    struct State: Codable {
        var active: String?
        var candidate: String?
        var consecutiveDiscards: Int = 0
        var stats: [String: AdapterStats] = [:]
        var discarded: [String] = []
        var totalSteps: Int = 0
    }

    private var state: State

    init() {
        if let data = try? Data(contentsOf: Self.stateURL),
           let state = try? JSONDecoder().decode(State.self, from: data)
        {
            self.state = state
        } else {
            self.state = State()
        }
    }

    private static var stateURL: URL {
        AppPaths.adapters.appendingPathComponent("state.json")
    }

    var activeID: String? {
        lock.lock(); defer { lock.unlock() }
        return state.active
    }

    var candidateID: String? {
        lock.lock(); defer { lock.unlock() }
        return state.candidate
    }

    var consecutiveDiscards: Int {
        lock.lock(); defer { lock.unlock() }
        return state.consecutiveDiscards
    }

    var totalSteps: Int {
        lock.lock(); defer { lock.unlock() }
        return state.totalSteps
    }

    func directory(for id: String?) -> URL? {
        guard let id else { return nil }
        let url = AppPaths.adapters.appendingPathComponent(id, isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func choose(candidateProbability: Double) -> String? {
        lock.lock(); defer { lock.unlock() }
        if let candidate = state.candidate, Double.random(in: 0..<1) < candidateProbability {
            return candidate
        }
        return state.active
    }

    func manifest(for id: String) -> AdapterManifest? {
        loadManifest(id)
    }

    func allAdapters() -> [AdapterManifest] {
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: AppPaths.adapters,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        return directories.compactMap { loadManifest($0.lastPathComponent) }
    }

    func noteRating(run: URL, record: ConversationRecord, score: Double, settings: AgentSettings) {
        lock.lock()
        let adapter = record.adapterID ?? state.active ?? "base"
        var stats = state.stats[adapter] ?? AdapterStats()
        if adapter == state.candidate {
            stats.evaluationRuns.append(run.path)
            stats.ratings.append(score)
        } else {
            stats.activeRatings.append(score)
        }
        state.stats[adapter] = stats
        settle(settings)
        let snapshot = state
        lock.unlock()
        save(snapshot)
    }

    /// Read a paired comparison out of a run and record it against the
    /// candidate. Only a candidate-against-active pair counts, in either order;
    /// the delta is turned so that a positive number always means the candidate
    /// was the better one. A comparison does not need the run to have succeeded:
    /// it says which of two runs is better, not whether either worked.
    func noteComparison(run: URL, settings: AgentSettings) {
        lock.lock()
        guard let candidate = state.candidate,
              let comparison = FrameComparison.load(from: run)
        else {
            lock.unlock()
            return
        }
        let baseline = state.active ?? "base"
        let delta: Double
        switch (comparison.a.adapter, comparison.b.adapter) {
        case (candidate, baseline):
            delta = comparison.delta
        case (baseline, candidate):
            delta = -comparison.delta
        default:
            lock.unlock()
            return
        }
        var stats = state.stats[candidate] ?? AdapterStats()
        guard !stats.comparisonRuns.contains(run.path) else {
            lock.unlock()
            return
        }
        stats.comparisonRuns.append(run.path)
        stats.comparisonDeltas.append(delta)
        state.stats[candidate] = stats
        settle(settings)
        let snapshot = state
        lock.unlock()
        save(snapshot)
    }

    /// Promotion needs evidence of success and evidence of improvement. The
    /// ratings decide success. The paired comparisons decide improvement when
    /// there are any, because a free 0-100 clusters near the top and cannot
    /// separate two good runs; the rating means decide it otherwise. A
    /// preference set still being collected neither promotes nor discards.
    private func candidateVerdict(stats: AdapterStats, settings: AgentSettings)
        -> (promote: Bool, discard: Bool)
    {
        guard state.candidate != nil else { return (false, false) }
        // Ratings are on a 0-100 scale and `candidateMargin` is a share of it.
        let margin = settings.candidateMargin * 100
        let required = settings.candidateEvaluationRuns
        // The baseline's ratings live under the adapter that ran them, not under
        // the candidate, so the comparison reads them from there.
        let baseline = state.active ?? "base"
        let activeMean = state.stats[baseline]?.activeMean ?? 0
        let usesPreference = !stats.comparisonDeltas.isEmpty
        let preferenceReady = stats.comparisonDeltas.count >= required
        let improved =
            usesPreference
            ? (preferenceReady && (stats.comparisonMean ?? 0) >= margin)
            : (stats.mean ?? 0) >= (activeMean + margin)
        let evaluated = stats.evaluationRuns.count >= required
        // A candidate must actually succeed before it replaces the baseline.
        // Beating an empty baseline is not evidence: with no active adapter the
        // baseline mean is zero, and any non-zero score would promote.
        let promoted = evaluated && (stats.mean ?? 0) >= 50 && improved
            && !stats.ratings.contains(0)
        let settled = evaluated && (!usesPreference || preferenceReady)
        return (promoted, settled && !promoted)
    }

    /// Apply `candidateVerdict`. The lock is held by the caller.
    private func settle(_ settings: AgentSettings) {
        guard let candidate = state.candidate, let stats = state.stats[candidate] else { return }
        let verdict = candidateVerdict(stats: stats, settings: settings)
        if verdict.promote {
            state.active = candidate
            state.candidate = nil
            state.consecutiveDiscards = 0
            updateManifestStatus(candidate, status: "active")
        } else if verdict.discard {
            state.candidate = nil
            state.consecutiveDiscards += 1
            state.discarded.append(candidate)
            updateManifestStatus(candidate, status: "discarded")
        }
    }

    func promoteCandidate(id: String) {
        lock.lock()
        state.candidate = id
        state.stats[id] = AdapterStats()
        let snapshot = state
        lock.unlock()
        save(snapshot)
        updateManifestStatus(id, status: "candidate")
    }

    func addSteps(_ count: Int) {
        lock.lock()
        state.totalSteps += count
        let snapshot = state
        lock.unlock()
        save(snapshot)
    }

    private func updateManifestStatus(_ id: String, status: String) {
        guard var manifest = loadManifest(id) else { return }
        manifest.status = status
        write(manifest)
    }

    private func loadManifest(_ id: String) -> AdapterManifest? {
        let url = AppPaths.adapters.appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(AdapterManifest.self, from: data)
    }

    func write(_ manifest: AdapterManifest) {
        let directory = AppPaths.adapters.appendingPathComponent(manifest.id, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(manifest) {
            try? FS.atomicWrite(data, to: directory.appendingPathComponent("manifest.json"))
        }
    }

    private func save(_ state: State) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(state) {
            try? FS.atomicWrite(data, to: Self.stateURL)
        }
    }
}
