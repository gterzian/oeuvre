import CoreGraphics
import Foundation

struct CellTarget: Sendable, Equatable {
    var cell: String
    var at: CGPoint?
}

/// Where a pointer action happens: a named cell, wherever the pointer already
/// is, a move of whole cells from there, or a nudge in points. A batch can move
/// the pointer and click in the same step; the capture that follows shows where
/// it landed.
enum PointerTarget: Sendable, Equatable {
    case cell(CellTarget)
    case here
    /// An absolute point in viewport coordinates, which is how the mobile
    /// protocol's screen-space coordinates arrive after mapping.
    case point(CGPoint)
    /// Whole cells from where the pointer is: x columns right, y rows down. The
    /// grid is a ruler to count with, not a set of names to read.
    case cells(x: Int, y: Int)
    /// A nudge in points, for aim finer than a cell.
    case offset(CGSize)
}

enum WaitSpec: Sendable, Equatable {
    case milliseconds(Int)
    case change(maxMilliseconds: Int)
}

enum AgentAction: Sendable, Equatable {
    case click(PointerTarget, button: String)
    case longPress(PointerTarget, seconds: Double)
    case move(PointerTarget)
    case drag(from: PointerTarget, to: PointerTarget)
    case scroll(PointerTarget, dx: Double, dy: Double)
    case key(String, modifiers: [String])
    case type(String)
    case wait(WaitSpec)
    /// The browser's own history step. formal-web has no back gesture, so this
    /// is the mobile Back system button's nearest supported control.
    case browserBack
}

enum ActionDeliveryStatus: String, Codable, Sendable {
    case planned
    case delivering
    case rejected
    case notDelivered = "not-delivered"
    case delivered
    case observed
    case settled
    case timedOut = "timed-out"
    case cancelled

    var isFailure: Bool {
        self == .rejected || self == .notDelivered || self == .timedOut || self == .cancelled
    }
}

enum ActionBatchPhase: String, Codable, Sendable {
    case planned
    case delivering
    case allActionsDelivered
    case settled
    case resultPersisted
    case recoveryRequired
}

enum ActionConsequence: String, Codable, Sendable {
    case readOnly
    case reversible
    case stateChanging
    case external
}

struct ActionReceipt: Codable, Sendable, Equatable {
    var id: String
    var index: Int
    var summary: String
    var status: ActionDeliveryStatus
    var consequence: ActionConsequence
    var detail: String
    var startedAt: Date?
    var completedAt: Date?

    var isTerminalFailure: Bool { status.isFailure }

    var resultLine: String {
        "\(index) \(summary): \(status.rawValue)\(detail.isEmpty ? "" : ", \(detail)")"
    }
}

struct ActionBatchRecord: Codable, Sendable, Equatable {
    var id: String
    var toolCallID: String?
    var step: Int
    var phase: ActionBatchPhase
    var createdAt: Date
    var receipts: [ActionReceipt]
    var settlement: ObservationConfidence?
    var recoveryReason: String?
}

enum ActionParser {
    /// Why a batch was rejected, in the terms the model used. `parse` reads the
    /// batch out of `actions`; a call that answers with the fields of one action
    /// at the top level, or with an `actions` array this reader cannot use, gets
    /// nothing back, and repeating it cannot tell it what to change.
    static func rejection(arguments: [String: Any]) -> String {
        let stray = arguments.keys.sorted().filter { $0 != "actions" && $0 != "note" }
        if arguments["actions"] != nil, stray.isEmpty {
            return "the actions array held no action this reader accepts"
        }
        if stray.isEmpty {
            return "the call carried no arguments"
        }
        return "the call put \(stray.joined(separator: ", ")) at the top level instead of inside an actions array"
    }

    static func parse(arguments: [String: Any]) -> [AgentAction] {
        guard let raw = arguments["actions"] else { return [] }
        if let objects = raw as? [[String: Any]] {
            return objects.compactMap { parseOne($0) }
        }
        if let object = raw as? [String: Any] {
            return [parseOne(object)].compactMap { $0 }
        }
        // Small models sometimes flatten the schema to a string sequence:
        // ["click", "B3", "type", "Ada"]. Accept it rather than discarding
        // an otherwise unambiguous batch.
        if let values = raw as? [Any] {
            return parseCompact(values)
        }
        if let text = raw as? String {
            let parts = text.split(whereSeparator: { $0 == "," || $0.isWhitespace })
            return parseCompact(parts.map(String.init))
        }
        return []
    }

    /// Object-form actions are strict: one malformed member rejects the batch
    /// instead of letting the remaining members execute out of sequence.
    static func partialRejection(arguments: [String: Any], parsedCount: Int) -> String? {
        guard let objects = arguments["actions"] as? [[String: Any]],
              parsedCount != objects.count
        else { return nil }
        let invalid = objects.count - parsedCount
        return "the actions array contained \(invalid) invalid \(invalid == 1 ? "entry" : "entries"); the batch was rejected before any action ran"
    }

    private static func parseCompact(_ values: [Any]) -> [AgentAction] {
        var actions: [AgentAction] = []
        var index = 0
        while index < values.count {
            guard let rawType = values[index] as? String else {
                index += 1
                continue
            }
            let type = rawType.lowercased()
            switch type {
            case "click", "move", "scroll":
                let following = index + 1 < values.count ? cellName(values[index + 1]) : nil
                let target: PointerTarget
                if let following, CellAddress(label: following) != nil {
                    target = .cell(CellTarget(cell: following, at: nil))
                    index += 2
                } else {
                    target = .here
                    index += 1
                }
                switch type {
                case "click": actions.append(.click(target, button: "main"))
                case "move": actions.append(.move(target))
                default: actions.append(.scroll(target, dx: 0, dy: 0))
                }
            case "type":
                guard index + 1 < values.count,
                      let text = values[index + 1] as? String
                else { index += 1; continue }
                actions.append(.type(text))
                index += 2
            case "key":
                guard index + 1 < values.count,
                      let key = values[index + 1] as? String
                else { index += 1; continue }
                actions.append(.key(key, modifiers: []))
                index += 2
            case "wait":
                let rawMilliseconds = index + 1 < values.count ? values[index + 1] : nil
                let milliseconds = Int(number(rawMilliseconds) ?? 250)
                actions.append(.wait(.milliseconds(max(0, min(milliseconds, 30_000)))))
                index += 2
            case "drag":
                guard index + 2 < values.count,
                      let from = cellName(values[index + 1]),
                      let to = cellName(values[index + 2]),
                      CellAddress(label: from) != nil,
                      CellAddress(label: to) != nil
                else { index += 1; continue }
                actions.append(.drag(
                    from: .cell(CellTarget(cell: from, at: nil)),
                    to: .cell(CellTarget(cell: to, at: nil))
                ))
                index += 3
            default:
                index += 1
            }
        }
        return actions
    }

    /// A short label for the debug history, tolerant of both the object and
    /// the compact action shapes.
    static func summary(arguments: [String: Any]) -> String {
        let raw = arguments["actions"]
        if let objects = raw as? [[String: Any]] {
            return objects.map { $0["type"] as? String ?? "?" }.joined(separator: ", ")
        }
        if let values = raw as? [Any] {
            let known: Set<String> = ["click", "move", "drag", "scroll", "key", "type", "wait"]
            return values.compactMap { ($0 as? String)?.lowercased() }
                .filter { known.contains($0) }
                .joined(separator: ", ")
        }
        return "?"
    }

    /// The action name. Small models sometimes put it under `key` (as in
    /// `{"key":"type","text":"Ada"}`) or omit it and leave only the fields
    /// that identify the action. Infer the action from those fields.
    private static func inferredType(_ object: [String: Any]) -> String {
        if let type = object["type"] as? String {
            let known: Set<String> = ["click", "move", "drag", "scroll", "key", "type", "wait"]
            return known.contains(type.lowercased()) ? type.lowercased() : ""
        }
        if object["text"] != nil { return "type" }
        if object["from"] != nil, object["to"] != nil { return "drag" }
        if object["cells"] != nil { return "move" }
        if object["dx"] != nil || object["dy"] != nil { return "scroll" }
        if object["cell"] != nil { return "click" }
        if object["key"] != nil {
            // `key` is the action name when it names a known action; otherwise
            // it is the key to press.
            let key = (object["key"] as? String ?? "").lowercased()
            let known: Set<String> = ["click", "move", "drag", "scroll", "key", "type", "wait"]
            return known.contains(key) ? key : "key"
        }
        if object["until"] != nil || object["ms"] != nil || object["max_ms"] != nil {
            return "wait"
        }
        return ""
    }

    private static func cellName(_ value: Any) -> String? {
        if let string = value as? String { return string }
        if let object = value as? [String: Any] { return object["cell"] as? String }
        return nil
    }

    static func parseOne(_ object: [String: Any]) -> AgentAction? {
        let type = inferredType(object)
        switch type {
        case "click":
            guard let target = target(object) else { return nil }
            let button = (object["button"] as? String ?? "main").lowercased()
            guard button == "main" || button == "secondary" else { return nil }
            return .click(target, button: button)
        case "move":
            guard let target = target(object, offsetAllowed: true) else { return nil }
            return .move(target)
        case "drag":
            // A drag names the offset it covers, counting cells from where the
            // pointer is; from and to also work for a drag between two cells.
            if let cells = object["cells"] as? [String: Any] {
                return .drag(
                    from: .here,
                    to: .cells(
                        x: Int(number(cells["x"]) ?? 0),
                        y: Int(number(cells["y"]) ?? 0)
                    )
                )
            }
            guard let from = object["from"] as? [String: Any],
                  let to = object["to"] as? [String: Any],
                  let fromTarget = target(from),
                  let toTarget = target(to)
            else { return nil }
            return .drag(from: fromTarget, to: toTarget)
        case "scroll":
            guard let target = target(object) else { return nil }
            return .scroll(
                target,
                dx: number(object["dx"]) ?? 0,
                dy: number(object["dy"]) ?? 0
            )
        case "key":
            guard let key = object["key"] as? String else { return nil }
            let modifiers = (object["modifiers"] as? [String]) ?? []
            let supportedModifiers: Set<String> = [
                "alt", "option", "control", "ctrl", "meta", "command", "cmd", "shift",
            ]
            guard modifiers.allSatisfy({ supportedModifiers.contains($0.lowercased()) }) else {
                return nil
            }
            return .key(key, modifiers: modifiers)
        case "type":
            guard let text = object["text"] as? String else { return nil }
            return .type(text)
        case "wait":
            if let until = object["until"] as? String, until.lowercased() == "change" {
                let maxMs = Int(number(object["max_ms"]) ?? 5_000)
                return .wait(.change(maxMilliseconds: max(100, min(maxMs, 30_000))))
            }
            let ms = Int(number(object["ms"]) ?? number(object["duration_ms"]) ?? 250)
            return .wait(.milliseconds(max(0, min(ms, 30_000))))
        default:
            return nil
        }
    }

    /// A cell names the target; no cell means the pointer's current position,
    /// which is how a batch clicks where an earlier action moved it. Only a
    /// move may name an offset, because that is the action that defines it.
    private static func target(_ object: [String: Any], offsetAllowed: Bool = false) -> PointerTarget? {
        if let cell = object["cell"] as? String {
            guard CellAddress(label: cell) != nil else { return nil }
            return .cell(CellTarget(cell: cell, at: point(object["at"])))
        }
        if offsetAllowed {
            if let cells = object["cells"] as? [String: Any] {
                return .cells(
                    x: Int(number(cells["x"]) ?? 0),
                    y: Int(number(cells["y"]) ?? 0)
                )
            }
            if let cells = object["cells"] as? [Any], cells.count >= 2 {
                return .cells(
                    x: Int(number(cells[0]) ?? 0),
                    y: Int(number(cells[1]) ?? 0)
                )
            }
            let dx = number(object["dx"])
            let dy = number(object["dy"])
            if dx != nil || dy != nil {
                return .offset(CGSize(width: dx ?? 0, height: dy ?? 0))
            }
        }
        return .here
    }

    private static func point(_ value: Any?) -> CGPoint? {
        if let array = value as? [NSNumber], array.count >= 2 {
            return CGPoint(x: array[0].doubleValue, y: array[1].doubleValue)
        }
        if let object = value as? [String: Any] {
            let x = number(object["x"]) ?? 0.5
            let y = number(object["y"]) ?? 0.5
            return CGPoint(x: x, y: y)
        }
        return nil
    }

    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? String { return Double(value) }
        return nil
    }
}

enum ActionPlayer {
    /// Delivers one non-wait action. Waits are async browser operations and are
    /// applied by `AgentLoop` so every wait receives the same settle/change
    /// semantics regardless of its position in a batch.
    static func apply(
        _ action: AgentAction,
        receipt: ActionReceipt,
        grid: GridDescriptor,
        pointer: Pointer,
        engine: EngineBridge,
        pressedInBatch: Bool
    ) async -> ActionReceipt {
        var result = receipt
        result.completedAt = nil
        switch action {
        case .click(let target, let button):
            guard let point = resolve(target, grid: grid, pointer: pointer) else {
                return rejected(result, "the cell lies outside the active grid")
            }
            result = delivered(result, click(point: point, button: button, engine: engine))
            if result.status == .delivered {
                pointer.move(to: point, within: grid.origin)
            }
        case .longPress(let target, let seconds):
            guard let point = resolve(target, grid: grid, pointer: pointer) else {
                return rejected(result, "the point lies outside the active viewport")
            }
            result = delivered(
                result,
                await pressAndHold(point: point, seconds: seconds, engine: engine)
            )
            if result.status == .delivered {
                pointer.move(to: point, within: grid.origin)
            }
        case .move(let target):
            guard let point = resolve(target, grid: grid, pointer: pointer) else {
                return rejected(result, "the cell lies outside the active grid")
            }
            result = delivered(
                result,
                sendPointer(phase: "move", point: point, buttons: 0, engine: engine)
            )
            if result.status == .delivered {
                pointer.move(to: point, within: grid.origin)
            }
        case .drag(let from, let to):
            guard let start = resolve(from, grid: grid, pointer: pointer),
                  let end = resolve(to, grid: grid, pointer: pointer)
            else {
                return rejected(result, "a cell lies outside the active grid")
            }
            result = delivered(result, drag(from: start, to: end, engine: engine))
            if result.status == .delivered {
                pointer.move(to: end, within: grid.origin)
            }
        case .scroll(let target, let dx, let dy):
            guard let point = resolve(target, grid: grid, pointer: pointer) else {
                return rejected(result, "the cell lies outside the active grid")
            }
            result = delivered(
                result,
                scroll(point: point, dx: dx, dy: dy, engine: engine)
            )
            if result.status == .delivered {
                pointer.move(to: point, within: grid.origin)
            }
        case .key(let key, let modifiers):
            result = delivered(
                result,
                press(key: key, modifiers: modifiers, engine: engine)
            )
        case .type(let text):
            // Keystrokes go to whatever has focus, so a `type` in a batch that
            // never pressed anything reaches the page and leaves the field
            // empty. Reading that back afterwards costs the turn: the model has
            // already moved on, and the value line it reads belongs to a field it
            // thought it had filled. Refuse it before it runs instead, unless an
            // earlier press in this batch had time to move focus.
            if !pressedInBatch {
                let reading = textFocus(engine: engine)
                guard reading.acceptsText else {
                    return rejected(
                        result,
                        "focus \(reading.state) \(reading.name) takes no typing; press the field in this batch before you type"
                    )
                }
            }
            result = delivered(result, type(text: text, engine: engine))
        case .wait:
            return rejected(result, "waits must be applied by the asynchronous browser loop")
        case .browserBack:
            // history.back() is a page script, not an input event: the engine's
            // UI event set has no browser-chrome control. Navigation still goes
            // through the same scope check as any page-initiated navigation.
            let applied = engine.evaluate("(() => { history.back(); return 'back'; })()") as? String
            result = delivered(result, applied == "back")
        }
        return result
    }

    static func receipt(
        for action: AgentAction,
        index: Int,
        batchID: String
    ) -> ActionReceipt {
        ActionReceipt(
            id: "\(batchID)-action-\(index)",
            index: index,
            summary: name(of: action),
            status: .planned,
            consequence: consequence(of: action),
            detail: "",
            startedAt: nil,
            completedAt: nil
        )
    }

    static func name(of action: AgentAction) -> String {
        switch action {
        case .click(let target, let button):
            return "click \(name(of: target))\(button == "main" ? "" : " with \(button) button")"
        case .longPress(let target, let seconds):
            return "long press \(name(of: target)) for \(String(format: "%.1f", seconds)) s"
        case .move(let target):
            return "move \(name(of: target))"
        case .drag(let from, let to):
            return "drag \(name(of: from)) to \(name(of: to))"
        case .scroll(let target, let dx, let dy):
            return "scroll \(name(of: target)) by (\(Int(dx.rounded())), \(Int(dy.rounded())))"
        case .key(let key, let modifiers):
            let prefix = modifiers.isEmpty ? "" : modifiers.joined(separator: "+") + "+"
            return "key \(prefix)\(key)"
        case .type(let text):
            return "type \(preview(text))"
        case .wait(.milliseconds(let milliseconds)):
            return "wait \(milliseconds) ms"
        case .wait(.change(let maxMilliseconds)):
            return "wait until change, max \(maxMilliseconds) ms"
        case .browserBack:
            return "browser back"
        }
    }

    static func consequence(of action: AgentAction) -> ActionConsequence {
        switch action {
        case .move, .scroll:
            return .reversible
        case .wait:
            return .readOnly
        case .click, .longPress, .drag, .key, .type, .browserBack:
            return .stateChanging
        }
    }

    private static func rejected(
        _ receipt: ActionReceipt,
        _ detail: String
    ) -> ActionReceipt {
        var receipt = receipt
        receipt.status = .rejected
        receipt.detail = detail
        receipt.completedAt = Date()
        return receipt
    }

    private static func delivered(_ receipt: ActionReceipt, _ ok: Bool) -> ActionReceipt {
        var receipt = receipt
        receipt.status = ok ? .delivered : .notDelivered
        receipt.detail = ok ? "" : "the engine refused the event"
        receipt.completedAt = Date()
        return receipt
    }

    /// Moves the pointer to where the target names and returns that point.
    private static func resolve(
        _ target: PointerTarget,
        grid: GridDescriptor,
        pointer: Pointer
    ) -> CGPoint? {
        let bounds = grid.origin
        switch target {
        case .cell(let cell):
            guard let point = grid.point(label: cell.cell, at: cell.at) else { return nil }
            return clamped(point, within: bounds)
        case .here:
            return pointer.position
        case .point(let point):
            return clamped(point, within: bounds)
        case .cells(let x, let y):
            let current = pointer.position
            let moved = CGPoint(
                x: current.x + CGFloat(x) * grid.cellWidth,
                y: current.y + CGFloat(y) * grid.cellHeight
            )
            return clamped(moved, within: bounds)
        case .offset(let offset):
            let current = pointer.position
            let moved = CGPoint(x: current.x + offset.width, y: current.y + offset.height)
            return clamped(moved, within: bounds)
        }
    }

    private static func clamped(_ point: CGPoint, within bounds: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, bounds.minX + 0.5), bounds.maxX - 0.5),
            y: min(max(point.y, bounds.minY + 0.5), bounds.maxY - 0.5)
        )
    }

    private static func name(of target: PointerTarget) -> String {
        switch target {
        case .cell(let cell):
            return cell.cell
        case .here:
            return "at pointer"
        case .point(let point):
            return "at (\(Int(point.x.rounded())), \(Int(point.y.rounded())))"
        case .cells(let x, let y):
            let across = x == 0 ? nil : (x > 0 ? "\(x) right" : "\(-x) left")
            let down = y == 0 ? nil : (y > 0 ? "\(y) down" : "\(-y) up")
            let parts = [across, down].compactMap { $0 }
            return parts.isEmpty ? "no cells" : "by " + parts.joined(separator: ", ")
        case .offset(let offset):
            let dx = Int(offset.width.rounded())
            let dy = Int(offset.height.rounded())
            return "by (\(dx), \(dy)) points"
        }
    }

    private static func preview(_ text: String) -> String {
        let trimmed = text.replacingOccurrences(of: "\n", with: "\\n")
        return trimmed.count > 40 ? String(trimmed.prefix(40)) + "…" : trimmed
    }

    private static func click(point: CGPoint, button: String, engine: EngineBridge) -> Bool {
        let buttons = button == "secondary" ? 2 : 1
        var ok = sendPointer(phase: "move", point: point, buttons: 0, engine: engine)
        ok = sendPointer(
            phase: "down",
            point: point,
            buttons: buttons,
            button: button,
            engine: engine
        ) && ok
        ok = sendPointer(
            phase: "up",
            point: point,
            buttons: 0,
            button: button,
            engine: engine
        ) && ok
        return ok
    }

    /// A touchscreen long press: pointer down, hold, pointer up at the same
    /// point. The wait is asynchronous so a task's other work is not blocked.
    private static func pressAndHold(
        point: CGPoint,
        seconds: Double,
        engine: EngineBridge
    ) async -> Bool {
        var ok = sendPointer(phase: "move", point: point, buttons: 0, engine: engine)
        ok = sendPointer(phase: "down", point: point, buttons: 1, engine: engine) && ok
        if ok {
            try? await Task.sleep(for: .seconds(min(max(seconds, 0.1), 10)))
        }
        ok = sendPointer(phase: "up", point: point, buttons: 0, engine: engine) && ok
        return ok
    }

    private static func drag(from: CGPoint, to: CGPoint, engine: EngineBridge) -> Bool {
        var ok = sendPointer(phase: "move", point: from, buttons: 0, engine: engine)
        ok = sendPointer(phase: "down", point: from, buttons: 1, engine: engine) && ok
        let steps = 8
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let point = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            ok = sendPointer(phase: "move", point: point, buttons: 1, engine: engine) && ok
        }
        ok = sendPointer(phase: "up", point: to, buttons: 0, engine: engine) && ok
        return ok
    }

    private static func scroll(point: CGPoint, dx: Double, dy: Double, engine: EngineBridge) -> Bool {
        var ok = sendPointer(
            phase: "move",
            point: point,
            buttons: 0,
            engine: engine
        )
        let event: [String: Any] = [
            "type": "wheel",
            "x": point.x,
            "y": point.y,
            "dx": dx,
            "dy": dy,
            "modifiers": 0,
        ]
        ok = engine.send(JSON.string(event)) && ok
        return ok
    }

    private static func sendPointer(
        phase: String,
        point: CGPoint,
        buttons: Int,
        button: String = "main",
        engine: EngineBridge
    ) -> Bool {
        let event: [String: Any] = [
            "type": "pointer",
            "phase": phase,
            "x": point.x,
            "y": point.y,
            "buttons": buttons,
            "button": button,
            "modifiers": 0,
        ]
        return engine.send(JSON.string(event))
    }

    private static func press(key: String, modifiers: [String], engine: EngineBridge) -> Bool {
        let bits = modifierBits(modifiers)
        let code = keyCode(for: key)
        let shifted = modifiers.contains { $0.lowercased() == "shift" }
        let text = key.count == 1 && shifted ? key.uppercased() : key
        let down: [String: Any] = [
            "type": "key",
            "phase": "down",
            "key": key,
            "code": code,
            "text": key.count == 1 ? text : NSNull(),
            "modifiers": bits,
        ]
        let up: [String: Any] = [
            "type": "key",
            "phase": "up",
            "key": key,
            "code": code,
            "text": NSNull(),
            "modifiers": bits,
        ]
        let ok = engine.send(JSON.string(down)) && engine.send(JSON.string(up))
        return ok
    }

    /// What the page says about the element that holds focus.
    struct TextFocusReading {
        var acceptsText: Bool
        var state: String
        var name: String
    }

    /// Whether the focused element can take text, read from the page's own
    /// observation record. An unreadable page reports `acceptsText`, so an
    /// engine that cannot answer never blocks a batch that might be right.
    private static func textFocus(engine: EngineBridge) -> TextFocusReading {
        let script = """
        (() => {
          const observation = window.__agentBrowserObservation || {};
          const target = observation.focusTarget;
          const state = observation.focusState || "unknown";
          const name = observation.focusName || "none";
          if (state !== "current" || !target) {
            return JSON.stringify({ acceptsText: true, state: state, name: name });
          }
          const tag = String(target.tagName || "").toLowerCase();
          const kind = String(target.type || "").toLowerCase();
          const textless = ["button", "submit", "reset", "checkbox", "radio", "file",
                            "range", "color", "image", "hidden"];
          const acceptsText = target.isContentEditable === true
            || tag === "textarea"
            || (tag === "input" && !textless.includes(kind));
          return JSON.stringify({ acceptsText: acceptsText, state: state, name: name });
        })()
        """
        guard let json = engine.evaluate(script) as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return TextFocusReading(acceptsText: true, state: "unknown", name: "unknown")
        }
        return TextFocusReading(
            acceptsText: object["acceptsText"] as? Bool ?? true,
            state: object["state"] as? String ?? "unknown",
            name: object["name"] as? String ?? "none"
        )
    }

    private static func type(text: String, engine: EngineBridge) -> Bool {
        for character in text {
            if character == "\n" {
                if !press(key: "Enter", modifiers: [], engine: engine) {
                    return false
                }
            } else if character.isASCII {
                if !press(key: String(character), modifiers: [], engine: engine) {
                    return false
                }
            } else {
                let event: [String: Any] = [
                    "type": "ime",
                    "text": String(character),
                ]
                if !engine.send(JSON.string(event)) {
                    return false
                }
            }
        }
        return true
    }

    private static func modifierBits(_ modifiers: [String]) -> Int {
        var bits = 0
        for modifier in modifiers {
            switch modifier.lowercased() {
            case "alt", "option": bits |= 0x01
            case "control", "ctrl": bits |= 0x08
            case "meta", "command", "cmd": bits |= 0x40
            case "shift": bits |= 0x200
            default: break
            }
        }
        return bits
    }

    static func keyCode(for key: String) -> String {
        if key.count == 1, let scalar = key.uppercased().unicodeScalars.first {
            switch scalar.value {
            case 65...90: return "Key\(key.uppercased())"
            case 48...57: return "Digit\(key)"
            case 32: return "Space"
            case 46: return "Period"
            case 44: return "Comma"
            case 47: return "Slash"
            case 59: return "Semicolon"
            case 39: return "Quote"
            case 91: return "BracketLeft"
            case 93: return "BracketRight"
            case 92: return "Backslash"
            case 45: return "Minus"
            case 61: return "Equal"
            case 96: return "Backquote"
            default: return "Unidentified"
            }
        }
        switch key {
        case "Enter", "Return": return "Enter"
        case "Tab": return "Tab"
        case "Escape", "Esc": return "Escape"
        case "Backspace": return "Backspace"
        case "Delete": return "Delete"
        case "ArrowUp": return "ArrowUp"
        case "ArrowDown": return "ArrowDown"
        case "ArrowLeft": return "ArrowLeft"
        case "ArrowRight": return "ArrowRight"
        case "Home": return "Home"
        case "End": return "End"
        case "PageUp": return "PageUp"
        case "PageDown": return "PageDown"
        case "Space": return "Space"
        default: return "Unidentified"
        }
    }
}
