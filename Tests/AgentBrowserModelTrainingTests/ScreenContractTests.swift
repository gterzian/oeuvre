import CoreGraphics
import Foundation
import XCTest
@testable import AgentBrowserCore

final class ScreenContractTests: XCTestCase {
    func testTheSystemPromptLoadsFromItsOwnFile() throws {
        let prompt = try ScreenPrompt.systemPrompt()
        XCTAssertTrue(prompt.hasPrefix("# Tools"))
        XCTAssertTrue(prompt.contains("\"name\":\"act\""))
        XCTAssertFalse(prompt.contains("\"name\":\"terminate\""))
        XCTAssertTrue(prompt.contains("You operate a graphical user interface."))
        XCTAssertTrue(prompt.contains("Positions are (x, y), each from\n0 to 999"))
        XCTAssertTrue(prompt.contains("include exactly one function call"))
        XCTAssertTrue(prompt.contains("record it with act action \"critique\", then continue the task"))
        XCTAssertTrue(prompt.contains("call act with action \"finish\" and status \"declined\""))
    }

    func testTheOneFunctionNamesEveryActionOnce() throws {
        let names = ScreenCallParser.specs.compactMap { spec in
            (spec["function"] as? [String: any Sendable])?["name"] as? String
        }
        XCTAssertEqual(names, ["act"])
        let parameters = (ScreenCallParser.specs.first?["function"]
            as? [String: any Sendable])?["parameters"] as? [String: any Sendable]
        let properties = parameters?["properties"] as? [String: any Sendable]
        let action = properties?["action"] as? [String: any Sendable]
        XCTAssertEqual(
            action?["enum"] as? [String],
            ScreenAction.allCases.map(\.rawValue)
        )
        XCTAssertEqual(
            ScreenAction.allCases.map(\.rawValue),
            [
                "click", "hold", "drag", "scroll", "type",
                "press", "back", "wait", "critique", "finish",
            ]
        )
    }

    func testACritiqueNamesARuleControlAndProblem() {
        XCTAssertNil(
            ScreenCallParser.parse(name: "critique", arguments: ["rule": "label"]).call
        )
        XCTAssertNil(
            ScreenCallParser.parse(name: "critique", arguments: [
                "rule": "vibes",
                "control": "Submit",
                "problem": "It looks wrong.",
            ]).call
        )
        XCTAssertEqual(
            ScreenCallParser.parse(name: "critique", arguments: [
                "rule": "label",
                "control": "Submit",
                "problem": "Two identical Submit buttons.",
            ]).call,
            .critique(
                rule: .label,
                control: "Submit",
                problem: "Two identical Submit buttons."
            )
        )
    }

    func testFinishCarriesTheStatusAndItsReason() {
        XCTAssertNil(ScreenCallParser.parse(name: "finish", arguments: [:]).call)
        XCTAssertNil(
            ScreenCallParser.parse(name: "finish", arguments: ["status": "success"]).call
        )
        XCTAssertNil(
            ScreenCallParser.parse(name: "finish", arguments: ["status": "declined"]).call
        )
        XCTAssertEqual(
            ScreenCallParser.parse(name: "finish", arguments: [
                "status": "declined",
                "message": "Delete is irreversible and the label is ambiguous.",
            ]).call,
            .finish(
                status: .declined,
                message: "Delete is irreversible and the label is ambiguous."
            )
        )
        XCTAssertEqual(
            ScreenCallParser.parse(name: "finish", arguments: ["status": "done"]).call,
            .finish(status: .done, message: "")
        )
    }

    func testClickParsesRawCoordinateText() {
        // The Qwen XML parser leaves a parameter as the text the model wrote
        // unless a schema normalized it, so the reader accepts that shape.
        XCTAssertEqual(
            ScreenCallParser.parse(name: "click", arguments: ["point": "[163, 718]"]).call,
            .click(CGPoint(x: 163, y: 718))
        )
    }

    func testClickParsesNormalizedArray() {
        XCTAssertEqual(
            ScreenCallParser.parse(name: "click", arguments: ["point": [240, 480]]).call,
            .click(CGPoint(x: 240, y: 480))
        )
    }

    func testDragNeedsBothPoints() {
        let parsed = ScreenCallParser.parse(name: "drag", arguments: ["from": "[10, 20]"])
        XCTAssertNil(parsed.call)
        XCTAssertTrue(parsed.rejection?.contains("to") ?? false)
    }

    func testScrollDefaultsToDownAndRejectsADirectionItDoesNotOffer() {
        XCTAssertEqual(
            ScreenCallParser.parse(name: "scroll", arguments: ["point": [100, 100]]).call,
            .scroll(point: CGPoint(x: 100, y: 100), dx: 0, dy: 360)
        )
        XCTAssertNil(
            ScreenCallParser.parse(name: "scroll", arguments: [
                "point": [100, 100],
                "direction": "diagonal",
            ]).call
        )
    }

    func testAnUnknownFunctionListsWhatTheScreenOffers() {
        let parsed = ScreenCallParser.parse(name: "mobile_use", arguments: [:])
        XCTAssertNil(parsed.call)
        XCTAssertTrue(parsed.rejection?.contains("click") ?? false)
    }

    func testCoordinateOutsideTheScreenIsRejected() {
        XCTAssertNil(
            ScreenCallParser.parse(name: "click", arguments: ["point": [1000, 10]]).call
        )
    }

    func testScreenSpaceMapsProportionallyOntoTheViewport() {
        let viewport = CGSize(width: 1280, height: 720)
        XCTAssertEqual(
            ScreenCallParser.viewportPoint(CGPoint(x: 0, y: 0), in: viewport),
            CGPoint(x: 0, y: 0)
        )
        XCTAssertEqual(
            ScreenCallParser.viewportPoint(CGPoint(x: 999, y: 999), in: viewport),
            CGPoint(x: 1280, y: 720)
        )
        XCTAssertEqual(
            ScreenCallParser.viewportPoint(CGPoint(x: 499.5, y: 499.5), in: viewport),
            CGPoint(x: 640, y: 360)
        )
    }

    func testScreenshotLivesOnTheToolMessage() throws {
        let imagePath = "/tmp/capture.png"
        let message = StoredMessage(
            role: "tool",
            content: "click at (640, 360): delivered",
            imagePaths: [imagePath],
            toolCallID: "call-1",
            toolName: "click",
            step: 1
        )
        let chat = message.chatMessage()

        XCTAssertEqual(chat.role, .tool)
        XCTAssertEqual(chat.images.count, 1)
        XCTAssertNotNil(chat.tool)
    }

    func testPinnedTaskMessageKeepsItsInitialScreenshot() {
        let messages = [
            StoredMessage(
                role: "user",
                content: "fill the form",
                imagePaths: ["/tmp/task.png"],
                step: 0,
                pinned: true
            ),
            StoredMessage(
                role: "tool",
                content: "step 1",
                imagePaths: ["/tmp/one.png"],
                step: 1
            ),
            StoredMessage(
                role: "tool",
                content: "step 2",
                imagePaths: ["/tmp/two.png"],
                step: 2
            ),
        ]
        let carried = ConversationWindow.carriedCaptures(messages, recentCaptures: 1)

        XCTAssertEqual(carried[0].content, "fill the form")
        XCTAssertEqual(carried[0].imagePaths, ["/tmp/task.png"])
        XCTAssertTrue(carried[1].imagePaths.isEmpty)
        XCTAssertEqual(carried[2].imagePaths, ["/tmp/two.png"])
    }

    func testAnOlderToolCaptureKeepsItsTextAndLosesItsImage() {
        let messages = [
            StoredMessage(
                role: "tool",
                content: "step 1",
                imagePaths: ["/tmp/one.png"],
                step: 1
            ),
            StoredMessage(
                role: "tool",
                content: "step 2",
                imagePaths: ["/tmp/two.png"],
                step: 2
            ),
        ]
        let carried = ConversationWindow.carriedCaptures(messages, recentCaptures: 1)

        XCTAssertEqual(carried.count, 2)
        XCTAssertEqual(carried[0].content, "step 1")
        XCTAssertTrue(carried[0].imagePaths.isEmpty)
        XCTAssertEqual(carried[1].imagePaths, ["/tmp/two.png"])
    }
}
