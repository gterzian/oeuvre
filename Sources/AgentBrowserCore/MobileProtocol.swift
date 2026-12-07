import CoreGraphics
import Foundation
import MLXLMCommon

/// The action vocabulary a task runs under. The desktop protocol is the
/// harness's own grid-and-pointer contract; the mobile protocol is the
/// `mobile_use` contract OpenMobile-2 was trained on, expressed in a 999 by 999
/// screen space.
enum AgentProtocol: String, Codable, Sendable {
    case desktop
    case mobile

    var tools: [ToolSpec] {
        switch self {
        case .desktop:
            return BrowserPrompt.tools
        case .mobile:
            // The snapshot's system prompt carries the tool declaration
            // verbatim. Passing a spec as well would render it twice.
            return []
        }
    }

    func systemPrompt(_ context: PromptContext) throws -> String {
        switch self {
        case .desktop:
            return BrowserPrompt.system(context)
        case .mobile:
            return try MobilePrompt.systemPrompt()
        }
    }

    /// Whether captures draw the action grid and the pointer. The mobile
    /// snapshot was trained on bare screenshots, and its vocabulary has no
    /// pointer or cell.
    var drawsCaptureOverlay: Bool {
        switch self {
        case .desktop: return true
        case .mobile: return false
        }
    }

    /// The longest edge a capture is resized to before the model sees it. The
    /// mobile snapshot was trained on 999-pixel screens, so it keeps that
    /// detail; the desktop grid fits comfortably at the smaller size.
    var captureDimension: Int {
        switch self {
        case .desktop: return 768
        case .mobile: return 999
        }
    }
}

/// The `mobile_use` contract. Coordinates are fractions of a square screen, so
/// the model's space does not depend on the viewport's aspect ratio.
enum MobilePrompt {
    static let screenExtent: CGFloat = 999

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
                rejection: "the call carried no action name; mobile_use needs one of click, long_press, swipe, type, answer, system_button, wait or terminate"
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
                rejection: "action \(rawName) is not one of click, long_press, swipe, type, answer, system_button, wait or terminate"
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
