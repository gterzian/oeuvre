import CryptoKit
import Foundation

struct AdapterManifest: Codable, Sendable {
    var id: String
    var baseModel: String
    var parentAdapter: String?
    var experienceHash: String
    var datasetCohorts: [String: Int]?
    var datasetSchemaVersion: Int?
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
    /// adapter: immutable comparison versions and signed preferences in rating
    /// points, positive when the candidate is the better one.
    var comparisonRuns: [String] = []
    var comparisonDeltas: [Double] = []
    var comparisonCohortIDs: [String] = []
    var comparisonTaskIDs: [String] = []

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
        comparisonCohortIDs =
            try container.decodeIfPresent([String].self, forKey: .comparisonCohortIDs) ?? []
        comparisonTaskIDs =
            try container.decodeIfPresent([String].self, forKey: .comparisonTaskIDs) ?? []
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
        var runID: String
        var adapter: String
        var recordHash: String
        var conversationHash: String
        var identityHash: String
        var taskHash: String
        var environmentHash: String
        var adapterHash: String
    }

    struct Cohort: Decodable, Sendable {
        var id: String
        var hash: String
        var path: String
    }

    var schemaVersion: Int
    var evaluatorKind: String
    var preference: String
    var strength: String
    var delta: Double
    var reason: String
    var comparedAt: String
    var task: String
    var a: Side
    var b: Side
    var cohort: Cohort
    var versionHash: String

    static func load(from run: URL) -> FrameComparison? {
        let url = run.appendingPathComponent("frame-comparison.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(FrameComparison.self, from: data)
    }
}

private struct EvaluationRunIdentity: Decodable {
    var schemaVersion: Int
    var identityHash: String
    var attemptID: String
    var runID: String
    var runDir: String
    var name: String
    var siteLabel: String
    var task: String
    var taskHash: String
    var environmentHash: String
    var adapter: String
    var adapterHash: String
    var suiteRunID: String?
    var suiteTaskID: String?
    var cohortID: String
    var split: String
    var trainingAllowed: Bool
    var recordHash: String
    var conversationHash: String
}

private struct BoundEvaluationSide {
    var directory: URL
    var identity: EvaluationRunIdentity
    var record: ConversationRecord
    var verificationScore: Double
    var verificationSucceeded: Bool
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

    /// Re-reads the state of the root the app is working in after a root
    /// switch: the active and candidate adapters belong to that directory.
    func reload() {
        lock.lock()
        defer { lock.unlock() }
        if let data = try? Data(contentsOf: Self.stateURL),
           let decoded = try? JSONDecoder().decode(State.self, from: data)
        {
            state = decoded
        } else {
            state = State()
        }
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
        if adapter == state.candidate, !isIsolatedEvaluation(run: run) {
            lock.unlock()
            return
        }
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

    private func validateComparison(
        _ comparison: FrameComparison,
        from containingRun: URL,
        candidate: String,
        baseline: String
    ) -> (BoundEvaluationSide, BoundEvaluationSide)? {
        guard comparison.schemaVersion == 1,
              comparison.evaluatorKind == "blind-pair",
              comparison.a.runID != comparison.b.runID,
              comparison.a.taskHash == comparison.b.taskHash,
              comparison.a.environmentHash == comparison.b.environmentHash,
              comparison.a.adapter != comparison.b.adapter,
              Set([comparison.a.adapter, comparison.b.adapter]) == Set([candidate, baseline]),
              URL(fileURLWithPath: comparison.a.run).standardizedFileURL.path
                == containingRun.standardizedFileURL.path,
              let a = validateEvaluationSide(comparison.a),
              let b = validateEvaluationSide(comparison.b),
              a.identity.cohortID == b.identity.cohortID,
              a.identity.suiteRunID != nil,
              b.identity.suiteRunID != nil,
              a.identity.suiteRunID != b.identity.suiteRunID,
              a.identity.suiteTaskID != nil,
              a.identity.suiteTaskID == b.identity.suiteTaskID,
              a.identity.task == b.identity.task,
              a.identity.taskHash == b.identity.taskHash,
              a.identity.environmentHash == b.identity.environmentHash,
              comparison.task == a.identity.task,
              comparison.cohort.id == a.identity.cohortID,
              comparisonHashIsValid(comparison, from: containingRun),
              cohortIsValid(comparison, sides: [a, b])
        else {
            return nil
        }
        let formatter = ISO8601DateFormatter()
        guard let comparedAt = formatter.date(from: comparison.comparedAt),
              comparedAt >= a.record.createdAt,
              comparedAt >= b.record.createdAt,
              Date().timeIntervalSince(comparedAt) <= 30 * 24 * 60 * 60
        else {
            return nil
        }
        for side in [a, b] {
            guard let actualAdapterHash = adapterHash(for: side.identity.adapter),
                  side.identity.adapterHash == actualAdapterHash
            else {
                return nil
            }
        }
        if candidate != "base" {
            guard let manifest = manifest(for: candidate),
                  (comparison.a.adapter == candidate ? a : b).record.createdAt >= manifest.createdAt
            else {
                return nil
            }
        }
        return (a, b)
    }

    private func validateEvaluationSide(_ side: FrameComparison.Side)
        -> BoundEvaluationSide?
    {
        let directory = URL(fileURLWithPath: side.run, isDirectory: true)
            .standardizedFileURL
        let identityURL = directory.appendingPathComponent("run-identity.json")
        guard let identityData = try? Data(contentsOf: identityURL),
              let identity = try? JSONDecoder().decode(
                EvaluationRunIdentity.self,
                from: identityData
              ),
              let object = try? JSONSerialization.jsonObject(
                with: identityData
              ) as? [String: Any],
              identity.schemaVersion == 1,
              identity.trainingAllowed == false,
              identity.split == "test",
              identity.identityHash == canonicalHash(object, excluding: "identityHash"),
              identity.runID == side.runID,
              identity.adapter == side.adapter,
              identity.taskHash == side.taskHash,
              identity.environmentHash == side.environmentHash,
              identity.recordHash == side.recordHash,
              identity.conversationHash == side.conversationHash,
              identity.identityHash == side.identityHash,
              identity.adapterHash == side.adapterHash,
              identity.runDir == directory.path,
              fileHash(directory.appendingPathComponent("record.json")) == side.recordHash,
              fileHash(directory.appendingPathComponent("conversation.json"))
                == side.conversationHash,
              let record = ConversationStore.load(from: directory)?.1,
              record.id == identity.runID,
              record.task == identity.task,
              record.siteLabel == identity.siteLabel,
              (record.adapterID ?? "base") == identity.adapter,
              record.status != .running,
              FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("rating.json").path
              ) == false
        else {
            return nil
        }
        let verifyURL = directory.appendingPathComponent("verify.json")
        guard let verifyData = try? Data(contentsOf: verifyURL),
              let verify = try? JSONSerialization.jsonObject(with: verifyData)
                as? [String: Any],
              verify["runID"] as? String == identity.runID,
              verify["identityHash"] as? String == identity.identityHash,
              verify["attemptID"] as? String == identity.attemptID,
              let score = (verify["score"] as? NSNumber)?.doubleValue
        else {
            return nil
        }
        guard validateSuiteMembership(identity, directory: directory) else {
            return nil
        }
        return BoundEvaluationSide(
            directory: directory,
            identity: identity,
            record: record,
            verificationScore: score * 100,
            verificationSucceeded: verify["requiredFailed"] as? Bool != true
                && verify["verdict"] as? String == "success"
        )
    }

    private func validateSuiteMembership(
        _ identity: EvaluationRunIdentity,
        directory: URL
    ) -> Bool {
        guard let suiteRunID = identity.suiteRunID,
              let suiteTaskID = identity.suiteTaskID
        else {
            return false
        }
        let evaluationRoot = directory
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let cohortURL = evaluationRoot
            .appendingPathComponent("evaluation-cohorts", isDirectory: true)
            .appendingPathComponent(suiteRunID, isDirectory: true)
            .appendingPathComponent("evaluation-cohort.json")
        guard let data = try? Data(contentsOf: cohortURL),
              let cohort = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let cohortHash = cohort["cohortHash"] as? String,
              canonicalHash(cohort, excluding: "cohortHash") == cohortHash,
              cohort["cohortID"] as? String == identity.cohortID,
              cohort["suiteRunID"] as? String == suiteRunID,
              cohort["split"] as? String == "test",
              cohort["trainingAllowed"] as? Bool == false,
              let runs = cohort["runs"] as? [[String: Any]]
        else {
            return false
        }
        return runs.contains { run in
            run["runID"] as? String == identity.runID
                && run["identityHash"] as? String == identity.identityHash
                && run["taskID"] as? String == suiteTaskID
                && run["taskHash"] as? String == identity.taskHash
                && run["environmentHash"] as? String == identity.environmentHash
                && run["adapterHash"] as? String == identity.adapterHash
        }
    }

    private func cohortIsValid(
        _ comparison: FrameComparison,
        sides: [BoundEvaluationSide]
    ) -> Bool {
        let url = URL(fileURLWithPath: comparison.cohort.path)
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              canonicalHash(object, excluding: "cohortHash") == comparison.cohort.hash,
              object["cohortHash"] as? String == comparison.cohort.hash,
              object["trainingAllowed"] as? Bool == false,
              object["split"] as? String == "test",
              object["cohortID"] as? String == comparison.cohort.id,
              let runs = object["runs"] as? [[String: Any]],
              runs.count == 2
        else {
            return false
        }
        return sides.allSatisfy { side in
            runs.contains { entry in
                entry["runID"] as? String == side.identity.runID
                    && entry["recordHash"] as? String == side.identity.recordHash
                    && entry["conversationHash"] as? String == side.identity.conversationHash
                    && entry["identityHash"] as? String == side.identity.identityHash
                    && entry["adapter"] as? String == side.identity.adapter
                    && entry["adapterHash"] as? String == side.identity.adapterHash
                    && entry["taskHash"] as? String == side.identity.taskHash
                    && entry["environmentHash"] as? String
                        == side.identity.environmentHash
            }
        }
    }

    private func comparisonHashIsValid(_ comparison: FrameComparison, from run: URL) -> Bool {
        guard let data = try? Data(
            contentsOf: run.appendingPathComponent("frame-comparison.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return false
        }
        return object["versionHash"] as? String == comparison.versionHash
            && canonicalHash(object, excluding: "versionHash") == comparison.versionHash
    }

    private func isIsolatedEvaluation(run: URL) -> Bool {
        guard let data = try? Data(contentsOf: run.appendingPathComponent("run-identity.json")),
              let identity = try? JSONDecoder().decode(
                EvaluationRunIdentity.self,
                from: data)
        else {
            return false
        }
        return !identity.trainingAllowed && identity.split == "test"
    }

    private func adapterHash(for adapter: String) -> String? {
        if adapter == "base" {
            return canonicalHash(["id": "base"], excluding: "__none__")
        }
        guard let directory = directory(for: adapter) else { return nil }
        return directoryHash(directory)
    }

    private func directoryHash(_ directory: URL) -> String? {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsPackageDescendants]
        ) else {
            return nil
        }
        let prefix = directory.standardizedFileURL.path + "/"
        let files = enumerator.compactMap { value -> (String, URL)? in
            guard let url = value as? URL,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            else {
                return nil
            }
            let path = url.standardizedFileURL.path
            return (String(path.dropFirst(prefix.count)), url)
        }.sorted { $0.0 < $1.0 }
        var digest = SHA256()
        for (relativePath, file) in files {
            guard let data = try? Data(contentsOf: file) else { return nil }
            digest.update(data: Data(relativePath.utf8))
            digest.update(data: Data([0]))
            digest.update(data: data)
        }
        return "sha256:" + digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func canonicalHash(
        _ object: [String: Any],
        excluding excludedKey: String
    ) -> String {
        var body = object
        body.removeValue(forKey: excludedKey)
        guard let data = try? JSONSerialization.data(
            withJSONObject: body,
            options: [.sortedKeys, .withoutEscapingSlashes]
        ) else {
            return ""
        }
        return sha256(data)
    }

    private func fileHash(_ url: URL) -> String? {
        (try? Data(contentsOf: url)).map(sha256)
    }

    private func sha256(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Read a paired comparison out of a run and record it against the
    /// candidate. Only a candidate-against-active pair counts, in either order;
    /// the delta is turned so that a positive number always means the candidate
    /// was the better one. A comparison does not need the run to have succeeded:
    /// it says which of two runs is better, not whether either worked.
    func noteComparison(run: URL, settings: AgentSettings) {
        lock.lock()
        guard let candidate = state.candidate,
              let comparison = FrameComparison.load(from: run),
              let pair = validateComparison(
                comparison,
                from: run,
                candidate: candidate,
                baseline: state.active ?? "base"
              )
        else {
            lock.unlock()
            return
        }
        let baseline = state.active ?? "base"
        let delta: Double
        let candidateSide: BoundEvaluationSide
        let baselineSide: BoundEvaluationSide
        switch (comparison.a.adapter, comparison.b.adapter) {
        case (candidate, baseline):
            delta = comparison.delta
            candidateSide = pair.0
            baselineSide = pair.1
        case (baseline, candidate):
            delta = -comparison.delta
            candidateSide = pair.1
            baselineSide = pair.0
        default:
            lock.unlock()
            return
        }
        var stats = state.stats[candidate] ?? AdapterStats()
        let pairID = comparison.versionHash
        var baselineStats = state.stats[baseline] ?? AdapterStats()
        guard !stats.comparisonRuns.contains(pairID),
              !stats.evaluationRuns.contains(candidateSide.directory.path),
              !baselineStats.evaluationRuns.contains(baselineSide.directory.path)
        else {
            lock.unlock()
            return
        }
        if !stats.evaluationRuns.contains(candidateSide.directory.path) {
            stats.evaluationRuns.append(candidateSide.directory.path)
            stats.ratings.append(
                candidateSide.verificationSucceeded ? candidateSide.verificationScore : 0
            )
        }
        stats.comparisonRuns.append(pairID)
        stats.comparisonDeltas.append(delta)
        stats.comparisonCohortIDs.append(comparison.cohort.id)
        stats.comparisonTaskIDs.append(
            candidateSide.identity.suiteTaskID ?? candidateSide.identity.taskHash
        )
        state.stats[candidate] = stats
        if !baselineStats.activeRatings.contains(baselineSide.verificationScore)
            || !baselineStats.evaluationRuns.contains(baselineSide.directory.path)
        {
            baselineStats.activeRatings.append(
                baselineSide.verificationSucceeded ? baselineSide.verificationScore : 0
            )
            baselineStats.evaluationRuns.append(baselineSide.directory.path)
            state.stats[baseline] = baselineStats
        }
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
        let distinctTasks = Set(stats.comparisonTaskIDs).count
            >= min(3, required)
        let oneCohort = Set(stats.comparisonCohortIDs).count == 1
        // A candidate must actually succeed before it replaces the baseline.
        // Beating an empty baseline is not evidence: with no active adapter the
        // baseline mean is zero, and any non-zero score would promote.
        let promoted = evaluated && distinctTasks && oneCohort
            && (stats.mean ?? 0) >= 50 && improved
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
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let path = directory.appendingPathComponent("manifest.json")
            try FS.atomicWrite(encoder.encode(manifest), to: path)
        } catch {
            AgentLog.write(
                "adapter manifest save failed id=\(manifest.id): \(error.localizedDescription)"
            )
        }
    }

    private func save(_ state: State) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FS.atomicWrite(encoder.encode(state), to: Self.stateURL)
        } catch {
            AgentLog.write(
                "adapter state save failed path=\(Self.stateURL.path): \(error.localizedDescription)"
            )
        }
    }
}
