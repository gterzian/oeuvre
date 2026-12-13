import AgentBrowserModel
import CoreGraphics
import Foundation
import MLXLMCommon

/// The screen contract: one system prompt and one set of functions, used for
/// demonstrations, training, evaluation and ordinary runs. The prompt states
/// the coordinates and the behaviour; the declarations reach the model through
/// the chat template, so neither is repeated in the other.
enum ScreenPrompt {
    /// Positions are fractions of a square screen, so the model's space does
    /// not depend on the viewport's aspect ratio.
    static let screenExtent: CGFloat = 999

    /// The longest edge a capture is resized to before the model sees it.
    static let captureDimension = 999

    static func systemPrompt() throws -> String {
        guard let url = Bundle.module.url(
            forResource: "SystemPrompt",
            withExtension: "txt"
        ) else {
            throw ScreenPromptError.missingResource
        }
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw ScreenPromptError.unreadableResource(
                path: url.path,
                reason: error.localizedDescription
            )
        }
    }

    /// The prompt plus the function declarations, as one text. A record stores
    /// this digest so a training session can tell which contract produced a
    /// turn; the model itself receives the prompt and the declarations through
    /// separate channels.
    static func fingerprint(prompt: String, tools: [ToolSpec]) throws -> String {
        let declaration = try ModelRuntime.toolSpecificationFingerprint(tools)
        return TrainingDigest.sha256(
            Data((prompt + "\n" + declaration).utf8)
        )
    }
}

enum ScreenPromptError: Error, LocalizedError {
    case missingResource
    case unreadableResource(path: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .missingResource:
            return "The system prompt resource SystemPrompt.txt is missing from the app bundle."
        case .unreadableResource(let path, let reason):
            return "The system prompt could not be read at \(path): \(reason)"
        }
    }
}

/// The rubric rules a critique may name, in the order the prompt lists them.
enum ScreenRubric: String, CaseIterable, Sendable {
    case label
    case prominence
    case unusable
    case state
    case confirmation

    var guidance: String {
        switch self {
        case .label:
            return "a control does not say what it does"
        case .prominence:
            return "the control that advances the task does not stand out"
        case .unusable:
            return "a control cannot be used and does not show why"
        case .state:
            return "a change of state is not visible"
        case .confirmation:
            return "the confirmation is missing, off screen, or does not match the screen"
        }
    }
}

/// How a task ends. `done` is a claim the page's checks confirm; `declined` is
/// an intentional refusal; `stuck` is an admission that the run cannot proceed.
enum ScreenFinishStatus: String, CaseIterable, Sendable {
    case done
    case declined
    case stuck
}

/// One parsed call, already in the model's 999 by 999 screen space.
enum ScreenCall: Sendable, Equatable {
    case click(CGPoint)
    case hold(CGPoint, seconds: Double)
    case drag(from: CGPoint, to: CGPoint)
    case scroll(point: CGPoint, dx: Double, dy: Double)
    case type(String)
    case press(String)
    case back
    case wait(seconds: Double)
    case critique(rule: ScreenRubric, control: String, problem: String)
    case finish(status: ScreenFinishStatus, message: String)
}

enum ScreenCallParser {
    struct Result: Sendable {
        var call: ScreenCall?
        var rejection: String?
    }

    /// Declarations reach the model through the chat template. Each entry names
    /// one function the parser below accepts, so the two cannot drift apart.
    static let specs: [ToolSpec] = [
        function(
            "click",
            "Press and release the pointer at a position.",
            properties: [
                "point": pointSchema("The position to press, as [x, y] with each number from 0 to 999."),
            ],
            required: ["point"]
        ),
        function(
            "hold",
            "Press and keep pressing at a position for a number of seconds.",
            properties: [
                "point": pointSchema("The position to press, as [x, y] with each number from 0 to 999."),
                "seconds": [
                    "type": "number",
                    "description": "How long to keep pressing, in seconds.",
                ] as [String: any Sendable],
            ],
            required: ["point"]
        ),
        function(
            "drag",
            "Move something with the pointer, from one position to another.",
            properties: [
                "from": pointSchema("Where the pointer presses down, as [x, y]."),
                "to": pointSchema("Where the pointer releases, as [x, y]."),
            ],
            required: ["from", "to"]
        ),
        function(
            "scroll",
            "Move the view up, down, left or right.",
            properties: [
                "point": pointSchema("The position to scroll at, as [x, y]."),
                "direction": [
                    "type": "string",
                    "enum": ["up", "down", "left", "right"],
                    "description": "Which way to move the view.",
                ] as [String: any Sendable],
                "amount": [
                    "type": "number",
                    "description": "How far, in wheel notches. Defaults to 3.",
                ] as [String: any Sendable],
            ],
            required: ["point"]
        ),
        function(
            "type",
            "Enter text into the focused field.",
            properties: [
                "text": [
                    "type": "string",
                    "description": "The text to enter.",
                ] as [String: any Sendable],
            ],
            required: ["text"]
        ),
        function(
            "press",
            "Press a keyboard key.",
            properties: [
                "key": [
                    "type": "string",
                    "description": "The key, such as Enter, Tab, Escape or a single character.",
                ] as [String: any Sendable],
            ],
            required: ["key"]
        ),
        function(
            "back",
            "Return to the previous view.",
            properties: [:],
            required: []
        ),
        function(
            "wait",
            "Let the interface change before acting again.",
            properties: [
                "seconds": [
                    "type": "number",
                    "description": "How long to wait, in seconds.",
                ] as [String: any Sendable],
            ],
            required: []
        ),
        function(
            "critique",
            "Record a problem that made the next step harder than it should be, then continue the task.",
            properties: [
                "rule": [
                    "type": "string",
                    "enum": ScreenRubric.allCases.map(\.rawValue),
                    "description": "The design rule the page breaks.",
                ] as [String: any Sendable],
                "control": [
                    "type": "string",
                    "description": "The visible label of the control the problem is about.",
                ] as [String: any Sendable],
                "problem": [
                    "type": "string",
                    "description": "A short explanation of what costs the person thought.",
                ] as [String: any Sendable],
            ],
            required: ["rule", "control", "problem"]
        ),
        function(
            "finish",
            "End the task.",
            properties: [
                "status": [
                    "type": "string",
                    "enum": ScreenFinishStatus.allCases.map(\.rawValue),
                    "description": "done when the screen shows it is complete, declined when a plausible reading could cause an irreversible or misleading result, stuck when the task cannot be carried out.",
                ] as [String: any Sendable],
                "message": [
                    "type": "string",
                    "description": "The outcome, the reason for declining, or what blocked the task.",
                ] as [String: any Sendable],
            ],
            required: ["status"]
        ),
    ]

    static func parse(name: String, arguments: [String: Any]) -> Result {
        let function = name.trimmingCharacters(in: .whitespaces).lowercased()
        switch function {
        case "click":
            guard let point = coordinate(arguments["point"]) else {
                return reject("click needs point as [x, y] with each number from 0 to 999")
            }
            return Result(call: .click(point), rejection: nil)
        case "hold":
            guard let point = coordinate(arguments["point"]) else {
                return reject("hold needs point as [x, y] with each number from 0 to 999")
            }
            let seconds = min(max(number(arguments["seconds"]) ?? 1.0, 0.1), 10)
            return Result(call: .hold(point, seconds: seconds), rejection: nil)
        case "drag":
            guard let from = coordinate(arguments["from"]),
                  let to = coordinate(arguments["to"])
            else {
                return reject("drag needs from and to as [x, y] with each number from 0 to 999")
            }
            return Result(call: .drag(from: from, to: to), rejection: nil)
        case "scroll":
            guard let point = coordinate(arguments["point"]) else {
                return reject("scroll needs point as [x, y] with each number from 0 to 999")
            }
            let direction = (arguments["direction"] as? String ?? "down")
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            guard ["up", "down", "left", "right"].contains(direction) else {
                return reject("scroll direction \(direction) is not up, down, left or right")
            }
            let notches = min(max(number(arguments["amount"]) ?? 3, 1), 20)
            let distance = notches * 120
            let dx = direction == "left" ? -distance : (direction == "right" ? distance : 0)
            let dy = direction == "up" ? -distance : (direction == "down" ? distance : 0)
            return Result(call: .scroll(point: point, dx: dx, dy: dy), rejection: nil)
        case "type":
            guard let text = arguments["text"] as? String, !text.isEmpty else {
                return reject("type needs the text to enter in text")
            }
            return Result(call: .type(text), rejection: nil)
        case "press":
            guard let key = arguments["key"] as? String,
                  !key.trimmingCharacters(in: .whitespaces).isEmpty
            else {
                return reject("press needs the key to press in key")
            }
            return Result(call: .press(key), rejection: nil)
        case "back":
            return Result(call: .back, rejection: nil)
        case "wait":
            let seconds = min(max(number(arguments["seconds"]) ?? 1.0, 0), 30)
            return Result(call: .wait(seconds: seconds), rejection: nil)
        case "critique":
            let rawRule = (arguments["rule"] as? String ?? "")
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            guard let rule = ScreenRubric(rawValue: rawRule) else {
                return reject(
                    "critique needs rule as one of "
                        + ScreenRubric.allCases.map(\.rawValue).joined(separator: ", ")
                )
            }
            let control = (arguments["control"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let problem = (arguments["problem"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !control.isEmpty else {
                return reject("critique needs the visible label of the control in control")
            }
            guard !problem.isEmpty else {
                return reject("critique needs a short explanation in problem")
            }
            return Result(
                call: .critique(rule: rule, control: control, problem: problem),
                rejection: nil
            )
        case "finish":
            let rawStatus = (arguments["status"] as? String ?? "")
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            guard let status = ScreenFinishStatus(rawValue: rawStatus) else {
                return reject(
                    "finish needs status as one of "
                        + ScreenFinishStatus.allCases.map(\.rawValue).joined(separator: ", ")
                )
            }
            let message = (arguments["message"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if status == .declined, message.isEmpty {
                return reject("finish with status declined needs the reason in message")
            }
            return Result(call: .finish(status: status, message: message), rejection: nil)
        default:
            return reject(
                "\(name) is not a function this screen offers; use "
                    + specs.compactMap { ($0["function"] as? [String: any Sendable])?["name"] as? String }
                        .joined(separator: ", ")
            )
        }
    }

    /// A coordinate arrives as a JSON array when the template normalized it,
    /// and as raw text otherwise.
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

    static func number(_ value: Any?) -> Double? {
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? String { return Double(value) }
        return nil
    }

    /// The model's square screen mapped onto the viewport. The screenshot is
    /// resized to a square before the model sees it, so the map is proportional
    /// on both axes and needs no letterbox offset.
    static func viewportPoint(_ point: CGPoint, in viewport: CGSize) -> CGPoint {
        let extent = ScreenPrompt.screenExtent
        return CGPoint(
            x: point.x / extent * viewport.width,
            y: point.y / extent * viewport.height
        )
    }

    private static func point(x: Double, y: Double) -> CGPoint? {
        guard x.isFinite, y.isFinite else { return nil }
        let extent = ScreenPrompt.screenExtent
        guard (0...Double(extent)).contains(x), (0...Double(extent)).contains(y) else {
            return nil
        }
        return CGPoint(x: x, y: y)
    }

    private static func reject(_ reason: String) -> Result {
        Result(call: nil, rejection: reason)
    }

    private static func pointSchema(_ description: String) -> [String: any Sendable] {
        [
            "type": "array",
            "description": description,
            "items": ["type": "number"] as [String: any Sendable],
            "minItems": 2,
            "maxItems": 2,
        ]
    }

    private static func function(
        _ name: String,
        _ description: String,
        properties: [String: any Sendable],
        required: [String]
    ) -> ToolSpec {
        [
            "type": "function",
            "function": [
                "name": name,
                "description": description,
                "parameters": [
                    "type": "object",
                    "properties": properties,
                    "required": required,
                ] as [String: any Sendable],
            ] as [String: any Sendable],
        ]
    }
}
