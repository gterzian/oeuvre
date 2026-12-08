import CoreGraphics
import Foundation
import XCTest
@testable import AgentBrowserCore

final class MobileContractTests: XCTestCase {
    func testTheMobilePromptLoadsFromItsOwnFile() throws {
        let prompt = try MobilePrompt.systemPrompt()
        XCTAssertTrue(prompt.hasPrefix("# Tools"))
        XCTAssertTrue(prompt.contains("\"name\": \"mobile_use\""))
        XCTAssertTrue(prompt.contains("The screen's resolution is 999x999."))
        XCTAssertTrue(prompt.contains("screenshots.\\n* This is an interface"))
    }

    func testReviewPromptAddsTheCritiqueContract() throws {
        let prompt = try MobilePrompt.reviewPrompt()
        XCTAssertTrue(prompt.contains("# Page review"))
        XCTAssertTrue(prompt.contains("action` set to `critique"))
        XCTAssertTrue(prompt.contains("design feedback, not as"))
    }

    func testCritiqueNeedsReviewText() throws {
        XCTAssertNil(MobileActionParser.parse(arguments: ["action": "critique"]).action)
        let parsed = MobileActionParser.parse(arguments: [
            "action": "critique",
            "text": "The form has two identical Submit buttons.",
        ])
        XCTAssertEqual(
            try XCTUnwrap(parsed.action),
            .critique("The form has two identical Submit buttons.")
        )
    }

    func testClickParsesRawCoordinateText() throws {
        // Without a tool schema the Qwen XML parser leaves the parameter as the
        // text the model wrote, so the reader must accept that shape.
        let parsed = MobileActionParser.parse(arguments: [
            "action": "click",
            "coordinate": "[163, 718]",
        ])
        let action = try XCTUnwrap(parsed.action)
        guard case .click(let point) = action else {
            return XCTFail("expected a click, got \(action)")
        }
        XCTAssertEqual(point, CGPoint(x: 163, y: 718))
    }

    func testClickParsesNormalizedArray() throws {
        let parsed = MobileActionParser.parse(arguments: [
            "action": "click",
            "coordinate": [240, 480],
        ])
        guard case .click(let point) = try XCTUnwrap(parsed.action) else {
            return XCTFail("expected a click")
        }
        XCTAssertEqual(point, CGPoint(x: 240, y: 480))
    }

    func testSwipeNeedsBothPoints() {
        let parsed = MobileActionParser.parse(arguments: [
            "action": "swipe",
            "coordinate": "[10, 20]",
        ])
        XCTAssertNil(parsed.action)
        XCTAssertTrue(parsed.rejection?.contains("coordinate2") ?? false)
    }

    func testSystemButtonIsNormalized() throws {
        let parsed = MobileActionParser.parse(arguments: [
            "action": "system_button",
            "button": "back",
        ])
        XCTAssertEqual(try XCTUnwrap(parsed.action), .systemButton("Back"))
    }

    func testTerminateRequiresAKnownStatus() {
        XCTAssertNil(
            MobileActionParser.parse(arguments: ["action": "terminate"]).action
        )
        XCTAssertNil(
            MobileActionParser.parse(arguments: [
                "action": "terminate",
                "status": "done",
            ]).action
        )
        XCTAssertEqual(
            MobileActionParser.parse(arguments: [
                "action": "terminate",
                "status": "success",
            ]).action,
            .terminate(success: true)
        )
    }

    func testCoordinateOutsideTheScreenIsRejected() {
        XCTAssertNil(
            MobileActionParser.parse(arguments: [
                "action": "click",
                "coordinate": [1000, 10],
            ]).action
        )
    }

    func testScreenSpaceMapsProportionallyOntoTheViewport() {
        let viewport = CGSize(width: 1280, height: 720)
        XCTAssertEqual(
            MobileActionParser.viewportPoint(CGPoint(x: 0, y: 0), in: viewport),
            CGPoint(x: 0, y: 0)
        )
        XCTAssertEqual(
            MobileActionParser.viewportPoint(CGPoint(x: 999, y: 999), in: viewport),
            CGPoint(x: 1280, y: 720)
        )
        XCTAssertEqual(
            MobileActionParser.viewportPoint(CGPoint(x: 499.5, y: 499.5), in: viewport),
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
            toolName: "mobile_use",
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
