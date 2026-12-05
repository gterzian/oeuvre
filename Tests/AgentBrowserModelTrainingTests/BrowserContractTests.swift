import CoreGraphics
import Foundation
import XCTest
@testable import AgentBrowserCore

final class BrowserContractTests: XCTestCase {
    func testObjectActionBatchRejectsPartialParsing() {
        let actions: [Any] = [
            ["type": "move", "cell": "B3"],
            ["type": "unknown", "cell": "C4"],
        ]
        let arguments: [String: Any] = ["actions": actions]
        let parsed = ActionParser.parse(arguments: arguments)

        XCTAssertEqual(parsed.count, 1)
        XCTAssertNotNil(
            ActionParser.partialRejection(
                arguments: arguments,
                parsedCount: parsed.count
            )
        )
    }

    func testRefinedGridRetainsViewportCoordinates() throws {
        let viewport = GridDescriptor.make(
            viewport: CGSize(width: 1_280, height: 720),
            cellSize: 64
        )
        let start = try XCTUnwrap(viewport.cellRect(label: "C2"))
        let end = try XCTUnwrap(viewport.cellRect(label: "D3"))
        let region = start.union(end)
        let refined = viewport.refined(region: region)
        let point = try XCTUnwrap(refined.point(label: "B2", at: nil))

        XCTAssertEqual(refined.origin, region)
        XCTAssertEqual(refined.cellWidth, region.width / 4)
        XCTAssertEqual(refined.cellHeight, region.height / 4)
        XCTAssertEqual(refined.cellLabel(for: point), "B2")
        XCTAssertGreaterThanOrEqual(point.x, region.minX)
        XCTAssertLessThanOrEqual(point.x, region.maxX)
        XCTAssertGreaterThanOrEqual(point.y, region.minY)
        XCTAssertLessThanOrEqual(point.y, region.maxY)
    }

    func testNavigationScopeIsBoundToStartingFileSite() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let site = root.appendingPathComponent("site", isDirectory: true)
        let other = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        setenv("AGENT_BROWSER_ALLOWED_FILE_ROOTS", root.path, 1)
        defer { unsetenv("AGENT_BROWSER_ALLOWED_FILE_ROOTS") }

        let scope = try BrowserNavigationScope(
            startURL: site.appendingPathComponent("index.html").absoluteString,
            allowedOrigins: []
        )

        XCTAssertTrue(
            scope.allows(site.appendingPathComponent("next.html").absoluteString)
        )
        XCTAssertFalse(
            scope.allows(other.appendingPathComponent("index.html").absoluteString)
        )
        XCTAssertFalse(scope.allows("javascript:alert(1)"))
    }

    func testSettingsRejectInvertedActionBudgets() {
        var settings = AgentSettings()
        settings.maxActionsPerBatch = 2
        settings.maxTaskActions = 1

        XCTAssertThrowsError(try settings.validate()) { error in
            XCTAssertTrue(error.localizedDescription.contains("maxActionsPerBatch"))
        }
    }

    func testExplicitBaseDoesNotFallBackToConfiguredAdapter() {
        var record = ConversationRecord(
            task: "task",
            siteLabel: "site",
            adapterID: nil,
            systemPrompt: "system",
            grid: GridDescriptor.make(
                viewport: CGSize(width: 1280, height: 720),
                cellSize: 64
            ),
            viewport: CGSize(width: 1280, height: 720)
        )
        record.adapterExplicit = true

        XCTAssertNil(record.selectedAdapter(configured: "candidate"))
        record.adapterExplicit = false
        XCTAssertEqual(record.selectedAdapter(configured: "candidate"), "candidate")
    }
}
