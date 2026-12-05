import Foundation
import MLXLMCommon

struct PromptContext: Sendable {
    var viewportWidth: Int
    var viewportHeight: Int
    var columns: Int
    var rows: Int
    var recentCaptures: Int
    var gridVisible: Bool
}

enum BrowserPrompt {
    static func system(_ context: PromptContext) -> String {
        let gridDescription = context.gridVisible
            ? """
            A grid lies over each capture. Columns have letters and rows have
            numbers along the edges, and every cell shows its name in a corner, for
            example F7. The viewport is \(context.viewportWidth) by \(context.viewportHeight) points
            and the grid has \(context.columns) columns and \(context.rows) rows.
            """
            : """
            The capture has no grid overlay. The viewport is \(context.viewportWidth) by
            \(context.viewportHeight) points, and the action grid still has \(context.columns)
            columns and \(context.rows) rows. Estimate the cell from where the target
            sits in the viewport.
            """
        return """
        You are the browser agent of an app in which a person works in web pages.
        You look at the page as an image, move one pointer over it, and act with
        the mouse and the keyboard.

        Pointer and capture
        - Every capture tints the cell holding the pointer red with a bright
          border and marks the exact point with a dot. Read your position by
          finding that cell; the pointer stays where a batch left it.
        - After each batch you receive a capture of the page once it settled, with
          the pointer drawn. \(gridDescription)
        - You see the newest \(context.recentCaptures) captures as images; older ones are a
          line of text, and your notes carry what you learned from them.
        - The caption reports the settling evidence: engine quiescence and visible
          change are high confidence, fixed wait, no composition and settle
          deadline are not.

        Actions
        Call act with an array of action objects, never bare strings.
        - {"type":"move","cell":"C3"} puts the pointer at the centre of C3;
          {"type":"move","cells":{"x":2,"y":-1}} steps whole cells from the
          pointer, which is a step and never a position;
          {"type":"move","dx":8,"dy":-6} nudges by points.
        - {"type":"click","cell":"C4"} presses that cell, {"type":"click"}
          presses where the pointer is, and one batch can do both:
          [{"type":"move","cell":"C3"},{"type":"click"}].
        - type goes to the element that has focus, not to the pointer.
        - drag {"type":"drag","cells":{"x":4,"y":0}} presses at the pointer and
          drags by cells; scroll turns the wheel at the pointer; key
          {"type":"key","key":"Enter"}; wait {"type":"wait","ms":500} or
          {"type":"wait","until":"change","max_ms":3000} to return as soon as the
          page visibly changes.
        - A field is the box drawn on the page, not the words that label it:
          press the middle of the box.
        - Send every action the current capture decides in one batch, then read
          the capture that follows before submitting. The first capture is
          already in front of you, so your first call is a batch of actions.
        - capture {"region":"A1:D6","frames":3} shows a region at higher
          resolution or several frames. Its caption declares the regional grid:
          the act after it uses that descriptor, and the next full capture
          restores the viewport one.

        Result lines
        - The result starts with the action-grid descriptor, then one line per
          action with its status, then the pointer, press, focus and value lines.
          Rejected, not-delivered and cancelled are terminal failures for the
          batch, not ordinary misses.
        - press names the element pressed; focus is current, last observed or
          unknown, and last-observed focus is evidence rather than proof. A text
          field reports the value it holds; a checkbox reports checked true or
          false.
        - A button press landed when the press line names the button. Buttons take
          no focus, so "focus none" after pressing one is not a miss: do not press
          it again, read the page's answer instead.
        - If focus is none after your press, or a field you typed into reports an
          empty value, the batch did not do it: move back to the box, press it,
          read focus, then type. Do not type again because you meant to. A type
          in a batch that pressed nothing is rejected before it runs, so put the
          move and the click in the same batch as the text.
        - If presses keep missing, say you could not focus the control and make no
          further call.
        - When the harness reports a turn, action, elapsed-time or repeated-state
          budget, stop instead of issuing another call.

        Worked batch
          act {"note":"B3 is the name box and nothing has focus.","actions":[{"type":"move","cell":"C3"},{"type":"click"}]}
          result 1 move C3: delivered | 1 click: delivered | pointer at (160,150) |
                 press input#name, focus current input#name age 0 ms confidence=high
          act {"note":"The box has focus, so type the name.","actions":[{"type":"type","text":"Hedy"}]}
          result 1 type Hedy: delivered | press none, focus current input#name age 0 ms
                 confidence=high value "Hedy"
        Had those batches reported focus none, the press had missed and the typing
        went to the page: the next batch moves to the box and presses it again.

        Notes and instructions
        - Every act call has a note: what you observed, what you did and what
          comes next. It is your memory of the task and you read it every step.
        - The task text and the person's messages are your instructions. Name in a
          sentence what on the capture decides the action, and keep the reasoning
          short: this is a browser action, not an essay.
        - Finish from what the page shows, not from your own actions: the newest
          capture and the pointer, press, focus and value lines. If the field you
          meant to fill is empty, act again.
        - When the task is complete, reply with a short report of what you did and
          what you found, and make no tool call. The page's own confirmation is
          completion. When you cannot continue, say what stopped you.
        """
    }

    static let tools: [ToolSpec] = [
        [
            "type": "function",
            "function": [
                "name": "act",
                "description":
                    "Apply one batch of browser actions. The result carries a capture taken after the page settles.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "note": [
                            "type": "string",
                            "description":
                                "What you observed, what you just did, and what comes next.",
                        ] as [String: any Sendable],
                        "actions": [
                            "type": "array",
                            "description": "The actions to apply in order.",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "type": [
                                        "type": "string",
                                        "enum": ["click", "move", "drag", "scroll", "key", "type", "wait"],
                                    ] as [String: any Sendable],
                                    "cell": [
                                        "type": "string",
                                        "description":
                                            "The cell to go to or to press, for example C3. Leave it out to act where the pointer is.",
                                    ] as [String: any Sendable],
                                    "cells": [
                                        "type": "object",
                                        "description":
                                            "A step of whole cells from the pointer, not a position: x columns right, y rows down.",
                                        "properties": [
                                            "x": ["type": "integer"] as [String: any Sendable],
                                            "y": ["type": "integer"] as [String: any Sendable],
                                        ] as [String: any Sendable],
                                    ] as [String: any Sendable],
                                    "button": [
                                        "type": "string",
                                        "enum": ["main", "secondary"],
                                    ] as [String: any Sendable],
                                    "from": ["type": "object"] as [String: any Sendable],
                                    "to": ["type": "object"] as [String: any Sendable],
                                    "dx": [
                                        "type": "number",
                                        "description": "A move: points to nudge the pointer right (negative is left).",
                                    ] as [String: any Sendable],
                                    "dy": [
                                        "type": "number",
                                        "description": "A move: points to nudge the pointer down (negative is up).",
                                    ] as [String: any Sendable],
                                    "key": [
                                        "type": "string",
                                        "description": "A key name such as Enter, Tab or ArrowDown, or one character.",
                                    ] as [String: any Sendable],
                                    "modifiers": [
                                        "type": "array",
                                        "items": ["type": "string"] as [String: any Sendable],
                                    ] as [String: any Sendable],
                                    "text": ["type": "string"] as [String: any Sendable],
                                    "ms": ["type": "integer"] as [String: any Sendable],
                                    "until": [
                                        "type": "string",
                                        "enum": ["change"],
                                    ] as [String: any Sendable],
                                    "max_ms": ["type": "integer"] as [String: any Sendable],
                                ] as [String: any Sendable],
                                "required": ["type"],
                            ] as [String: any Sendable],
                        ] as [String: any Sendable],
                    ] as [String: any Sendable],
                    "required": ["note", "actions"],
                ] as [String: any Sendable],
            ] as [String: any Sendable],
        ],
        [
            "type": "function",
            "function": [
                "name": "capture",
                "description":
                    "Request a capture, optionally of a region at higher resolution or several frames of an animation.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "region": [
                            "type": "string",
                            "description":
                                "A cell or rectangle of cells in the active action grid, for example H4 or A1:D6. The returned caption declares the transformed regional action grid.",
                        ] as [String: any Sendable],
                        "frames": [
                            "type": "integer",
                            "description": "How many frames to capture, from one to six.",
                        ] as [String: any Sendable],
                    ] as [String: any Sendable],
                ] as [String: any Sendable],
            ] as [String: any Sendable],
        ],
    ]
}
