import CoreGraphics
import Foundation
import MLXLMCommon

/// The `mobile_use` contract. Coordinates are fractions of a square screen, so
/// the model's space does not depend on the viewport's aspect ratio.
enum MobilePrompt {
    static let screenExtent: CGFloat = 999

    /// The longest edge a capture is resized to before the model sees it. The
    /// snapshot was trained on 999-pixel screens, so it keeps that detail.
    static let captureDimension = 999

    /// The snapshot's system prompt, kept as the text file the model was
    /// trained with. It declares `mobile_use` itself, so the runtime passes no
    /// separate tool specification and the chat template renders it once.
    static func systemPrompt() throws -> String {
        guard let url = Bundle.module.url(
            forResource: "MobilePrompt",
            withExtension: "txt"
        ) else {
            throw MobilePromptError.missingResource
        }
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw MobilePromptError.unreadableResource(
                path: url.path,
                reason: error.localizedDescription
            )
        }
    }

    /// The base prompt plus the design-review instruction. Review mode is a
    /// separate run from a training run: a page the reviewer rejects is
    /// revised before the task is treated as a clear training example.
    static func reviewPrompt() throws -> String {
        let base = try systemPrompt()
        // The tool declaration is part of the base prompt, so the review
        // variant must add `critique` to the enum and the action list the
        // model actually reads. Appending prose alone is not enough.
        let withCritique = base
            .replacingOccurrences(
                of: "\"enum\": [\"click\", \"long_press\", \"swipe\", \"type\", \"answer\", \"system_button\", \"wait\", \"terminate\"]",
                with: "\"enum\": [\"click\", \"long_press\", \"swipe\", \"type\", \"answer\", \"critique\", \"system_button\", \"wait\", \"terminate\"]"
            )
            .replacingOccurrences(
                of: "* `answer`: Output the answer.",
                with: "* `answer`: Output the answer.\n* `critique`: End a page review with concrete design feedback when the page makes the next step unclear."
            )
        return withCritique + "\n\n" + reviewGuidance
    }

    static let reviewGuidance = """
    # Page review

    This run is also a design review. Before acting, ask whether the page makes
    the next step obvious to someone who has not seen it.

    Critique the page instead of guessing when:

    - the control the task asks for is not visibly labelled, or two controls
      look equally likely;
    - a required control is hidden, disabled without a visible reason, or below
      the fold with no sign that the page continues;
    - the confirmation is missing, ambiguous, or off screen;
    - a label does not describe the control it names;
    - the page shows a confirmation while a required control still looks
      unchecked, unselected or empty, or any visible state contradicts the
      confirmation.

    Do not critique because the task is difficult, because the page is long, or
    because you made a mistake. If the page is clear, complete the task
    normally.

    To critique, call `mobile_use` with `action` set to `critique` and `text`
    set to a short, concrete review containing:

    1. the exact thing on the screen that costs the person thought;
    2. why it is ambiguous or misleading;
    3. the smallest change that would make the next step obvious.

    A critique ends the run. The harness records it as design feedback, not as
    a failed task, and the person who wrote the page will use it to revise the
    page.

    <IMPORTANT>
    This run is a review first and a task second. Before your first click,
    check the page against the list above. If the task's target is not named
    by a visible label, or two controls look alike, or a required control is
    hidden or disabled without a visible reason, you MUST call `mobile_use`
    with `action` set to `critique` as your first action. Do not guess and do
    not complete the task on a page that fails this check. Completing a task
    on an unclear page is a failed review; a critique is a successful one.
    </IMPORTANT>
    """
}

enum MobilePromptError: Error, LocalizedError {
    case missingResource
    case unreadableResource(path: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .missingResource:
            return "The mobile system prompt resource MobilePrompt.txt is missing from the app bundle."
        case .unreadableResource(let path, let reason):
            return "The mobile system prompt could not be read at \(path): \(reason)"
        }
    }
}

/// One `mobile_use` call after argument parsing, still in the model's 999 by
/// 999 screen space.
enum MobileAction: Sendable, Equatable {
    case click(CGPoint)
    case longPress(CGPoint, seconds: Double)
    case swipe(CGPoint, CGPoint)
    case type(String)
    case answer(String)
    case critique(String)
    case systemButton(String)
    case wait(seconds: Double)
    case terminate(success: Bool)
}

enum MobileActionParser {
    struct Result: Sendable {
        var action: MobileAction?
        var rejection: String?
    }

    static func parse(arguments: [String: Any]) -> Result {
        guard let rawName = arguments["action"] as? String else {
            return Result(
                action: nil,
                rejection: "the call carried no action name; mobile_use needs one of click, long_press, swipe, type, answer, critique, system_button, wait or terminate"
            )
        }
        let name = rawName.trimmingCharacters(in: .whitespaces).lowercased()
        switch name {
        case "click", "long_press":
            guard let point = coordinate(arguments["coordinate"]) else {
                return Result(
                    action: nil,
                    rejection: "\(name) needs coordinate as two numbers in the 999 by 999 screen, for example [163, 718]"
                )
            }
            if name == "click" {
                return Result(action: .click(point), rejection: nil)
            }
            let seconds = number(arguments["time"]) ?? 1.0
            return Result(
                action: .longPress(point, seconds: min(max(seconds, 0.1), 10)),
                rejection: nil
            )
        case "swipe":
            guard let start = coordinate(arguments["coordinate"]),
                  let end = coordinate(arguments["coordinate2"])
            else {
                return Result(
                    action: nil,
                    rejection: "swipe needs coordinate and coordinate2 as two points in the 999 by 999 screen"
                )
            }
            return Result(action: .swipe(start, end), rejection: nil)
        case "type":
            guard let text = arguments["text"] as? String else {
                return Result(
                    action: nil,
                    rejection: "type needs the text to enter in `text`"
                )
            }
            return Result(action: .type(text), rejection: nil)
        case "answer":
            guard let text = arguments["text"] as? String else {
                return Result(
                    action: nil,
                    rejection: "answer needs the text in `text`"
                )
            }
            return Result(action: .answer(text), rejection: nil)
        case "critique":
            guard let text = arguments["text"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                return Result(
                    action: nil,
                    rejection: "critique needs the review text in `text`"
                )
            }
            return Result(action: .critique(text), rejection: nil)
        case "system_button":
            guard let button = arguments["button"] as? String else {
                return Result(
                    action: nil,
                    rejection: "system_button needs `button`: Back, Home, Menu or Enter"
                )
            }
            let known = ["back", "home", "menu", "enter"]
            let normalized = button.trimmingCharacters(in: .whitespaces).lowercased()
            guard known.contains(normalized) else {
                return Result(
                    action: nil,
                    rejection: "system_button \(button) is not one of Back, Home, Menu or Enter"
                )
            }
            return Result(
                action: .systemButton(normalized.prefix(1).uppercased() + normalized.dropFirst()),
                rejection: nil
            )
        case "wait":
            let seconds = number(arguments["time"]) ?? 1.0
            return Result(
                action: .wait(seconds: min(max(seconds, 0), 30)),
                rejection: nil
            )
        case "terminate":
            guard let status = arguments["status"] as? String else {
                return Result(
                    action: nil,
                    rejection: "terminate needs status success or failure"
                )
            }
            let normalized = status.trimmingCharacters(in: .whitespaces).lowercased()
            guard normalized == "success" || normalized == "failure" else {
                return Result(
                    action: nil,
                    rejection: "terminate status \(status) is not success or failure"
                )
            }
            return Result(action: .terminate(success: normalized == "success"), rejection: nil)
        default:
            return Result(
                action: nil,
                rejection: "action \(rawName) is not one of click, long_press, swipe, type, answer, critique, system_button, wait or terminate"
            )
        }
    }

    /// A coordinate arrives as a JSON array when a schema normalized it and as
    /// the raw text otherwise, because the snapshot's prompt declares the tool
    /// itself and the runtime parses without a declaration.
    static func coordinate(_ value: Any?) -> CGPoint? {
        if let array = value as? [Any] {
            guard array.count >= 2,
                  let x = number(array[0]),
                  let y = number(array[1])
            else { return nil }
            return point(x: x, y: y)
        }
        if let object = value as? [String: Any] {
            guard let x = number(object["x"]), let y = number(object["y"]) else {
                return nil
            }
            return point(x: x, y: y)
        }
        if let text = value as? String {
            let cleaned = text.trimmingCharacters(in: CharacterSet(charactersIn: " ()[]"))
            let parts = cleaned.split(whereSeparator: { $0 == "," || $0 == " " })
                .map(String.init)
            guard parts.count >= 2,
                  let x = Double(parts[0]),
                  let y = Double(parts[1])
            else { return nil }
            return point(x: x, y: y)
        }
        return nil
    }

    private static func point(x: Double, y: Double) -> CGPoint? {
        guard x.isFinite, y.isFinite else { return nil }
        let extent = MobilePrompt.screenExtent
        guard (0...Double(extent)).contains(x), (0...Double(extent)).contains(y) else {
            return nil
        }
        return CGPoint(x: x, y: y)
    }

    static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? String { return Double(value) }
        return nil
    }

    /// The model's square screen mapped onto the viewport. The screenshot is
    /// resized to a square before the model sees it, so the map is proportional
    /// on both axes and needs no letterbox offset.
    static func viewportPoint(_ point: CGPoint, in viewport: CGSize) -> CGPoint {
        let extent = MobilePrompt.screenExtent
        return CGPoint(
            x: point.x / extent * viewport.width,
            y: point.y / extent * viewport.height
        )
    }
}
