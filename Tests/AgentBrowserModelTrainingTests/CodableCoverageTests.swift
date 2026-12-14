import CoreGraphics
import Foundation
import XCTest
@testable import AgentBrowserCore

/// Records carry hand-written `CodingKeys`, because each one has to keep
/// loading a file written before a field existed. A hand-written key list also
/// drives the synthesized encoder, so a field missing from it is dropped on
/// save without a warning: the record reads back as if the field had never been
/// set. These tests encode one instance of each record and check that every
/// stored property appears in the JSON, which is the failure that cost a day of
/// training runs their contract fingerprint.
final class CodableCoverageTests: XCTestCase {
    private func assertEveryFieldSurvives<T: Encodable>(
        _ value: T,
        _ name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let data = try JSONEncoder().encode(value)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any],
            "\(name) did not encode to an object",
            file: file,
            line: line
        )
        for child in Mirror(reflecting: value).children {
            guard let label = child.label else { continue }
            if case Optional<Any>.none = child.value { continue }
            XCTAssertNotNil(
                json[label],
                "\(name) drops \"\(label)\" when encoded; add it to CodingKeys",
                file: file,
                line: line
            )
        }
    }

    private func makeRecord() -> ConversationRecord {
        var record = ConversationRecord(
            task: "Delete the draft named Q3 notes.",
            siteLabel: "draft-delete",
            systemPrompt: "prompt",
            grid: GridDescriptor.make(viewport: CGSize(width: 1280, height: 720), cellSize: 64),
            viewport: CGSize(width: 1280, height: 720)
        )
        record.contractFingerprint = "sha256:abc"
        record.seed = "seed"
        record.adapterID = "candidate-1"
        record.teacher = true
        record.review = true
        record.turnCount = 2
        record.actionCount = 3
        record.taskStartedAt = Date()
        record.sessionFingerprint = "sha256:def"
        return record
    }

    func testTheConversationRecordKeepsEveryField() throws {
        try assertEveryFieldSurvives(makeRecord(), "ConversationRecord")
    }

    func testTheContractFingerprintSurvivesARoundTrip() throws {
        let record = makeRecord()
        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(ConversationRecord.self, from: data)
        XCTAssertEqual(decoded.contractFingerprint, "sha256:abc")
    }

    func testTheStepRecordKeepsEveryField() throws {
        let step = StepRecord(
            index: 1,
            note: "note",
            actionSummaries: ["act click"],
            resultLines: ["1 click: delivered"],
            capturePaths: ["/tmp/a.png"],
            timestamp: Date(),
            duration: 0.5
        )
        try assertEveryFieldSurvives(step, "StepRecord")
    }

    func testTheSettingsKeepEveryField() throws {
        var settings = AgentSettings.defaults
        settings.adapterID = "candidate-1"
        settings.modelDirectory = "/tmp/model"
        settings.trainingLearningRate = 1e-5
        settings.trainingDataset = "/tmp/dataset"
        try assertEveryFieldSurvives(settings, "AgentSettings")
    }

    func testTheAdapterStatsKeepEveryField() throws {
        var stats = AdapterStats()
        stats.evaluationRuns = ["run"]
        stats.ratings = [100]
        stats.activeRatings = [90]
        stats.comparisonRuns = ["run"]
        stats.comparisonDeltas = [0.5]
        stats.comparisonCohortIDs = ["cohort"]
        stats.comparisonTaskIDs = ["task"]
        try assertEveryFieldSurvives(stats, "AdapterStats")
    }
}
