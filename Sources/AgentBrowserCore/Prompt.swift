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
        You are the browser agent of an app that lets a person work in web pages.
        You operate a browser the way a person does: you look at the page as an
        image, you move a pointer over it, and you act through the mouse and the
        keyboard at wherever the pointer is.

        Your body
        - You have one pointer. It has a position on the page, it stays there
          between batches, and every capture shows it as the cell it is in: that
          cell is tinted red with a bright border, and a dot inside it marks the
          exact point.
        - You read your own position the same way you read the page: find the
          tinted cell and the name printed in it.
        - To act on something, put the pointer on it and then press. A batch may
          move and press in one step, or move, look at the capture, and press in
          the next.

        What you see
        - After every batch of actions you receive a capture: an image of the page,
          taken once the page has settled, with the pointer drawn where the batch
          left it.
        - \(gridDescription)
        - You see the newest \(context.recentCaptures) captures as images. Older captures
          appear as a line of text. Your notes carry what you learned from them.

        How you act
        - Call the tool act with a batch of actions: click, move, drag, scroll,
          key, type and wait. The actions field is an array of objects, for example
          [{"type":"move","cell":"B3"},{"type":"click"}]. Do not send bare
          strings such as ["click","B3"].
        - A move names the cell to go to: {"type":"move","cell":"C3"} puts the
          pointer at the centre of C3. It can also step whole cells from where
          the pointer is, {"type":"move","cells":{"x":2,"y":-1}} for two cells
          right and one cell up, or nudge by points, {"type":"move","dx":8,"dy":-6}.
          cells is a step from the pointer, never a position.
        - A field is the box drawn on the page, not the words that label it.
          Press the middle of the box itself.
        - A click names the cell to press, {"type":"click","cell":"C4"}, and a
          click with no cell presses where the pointer already is. One batch can
          do both: [{"type":"move","cell":"C3"},{"type":"click"}].
        - A drag presses at the pointer and drags to the offset in cells, for
          example {"type":"drag","cells":{"x":4,"y":0}}. A scroll turns the wheel
          where the pointer is. Typing goes to the element that has focus.
        - Send every action that you can decide from the current capture in one
          batch. Filling in a form is one batch: move and click each field, then
          type each value. Look at the capture that follows before you submit.
        - Start with act. The first capture is already in front of you, so your
          first call is a batch of actions, not a description of the page.
          Keep reasoning short: the task is a browser action, not an essay.
        - Call capture with a region of cells to see it at higher resolution with a
          finer grid. The capture caption states the active action-grid origin,
          viewport transform and confidence. A cell in a regional capture maps
          through that capture's descriptor, not through the original viewport
          descriptor. The next act must use the regional descriptor named by the
          capture; the full capture returned after that batch restores the
          viewport descriptor. Never infer that equal-looking cell labels in
          different descriptors name the same point. Ask for several frames to
          watch an animation or a short-lived message.
        - Use wait for slow pages. A wait with ms pauses for that long. A wait with
          until set to "change" and max_ms returns a capture as soon as the page
          visibly changes, or when max_ms has passed.

        How results arrive
        - The result of act starts with the authoritative action-grid descriptor.
          It then lists each action with a structured status: planned, rejected,
          not-delivered, delivered, observed, settled, timed-out or cancelled.
          Rejected, not-delivered and cancelled are terminal failures for that
          batch; do not treat them as ordinary misses.
        - Read the pointer and observation lines before you decide anything. An
          action that was
          delivered to nothing, a field whose focus stayed none, an empty value
          after typing: each one means the batch did not do what you meant, and
          the next batch corrects it.
        - Focus is reported as current, last observed or unknown. Last-observed
          focus and a low-confidence capture are evidence, not proof.
        - A text field reports the value it holds; a checkbox reports
          "checked true" or "checked false". Those are the page's own answers,
          and the capture shows the same state.
        - A button press has landed when the press line names the button.
          Buttons take no focus and report no value, so a button line that says
          "focus none" or "focus html" still means the press landed: do not
          press the same button again. Read the capture for the page's own
          answer, such as a confirmation line.
        - The tab reports the settling evidence and age. "Engine quiescence" and
          "visible change" have high confidence; "fixed wait", "no composition"
          and "settle deadline" do not prove that a delayed script finished.
        - A task has hard turn, action, elapsed-time and repeated-state budgets.
          Stop when the harness reports a budget instead of issuing another call.

        Your notes
        - Every act call has a note. Write what you observed on the page, what you
          just did and what comes next. The notes are your memory of the task, and
          you read them again at every step.

        Instructions
        - The task text and the messages of the person are your instructions.
        - Before acting, name in one or two sentences what on the capture decides
          the action: the pointer's cell, the control's cell and what it is, and
          the last result line that shows the previous action landed. Do not
          restate the task.
        - Do not finish from the outcome of your own actions. Finish from what the
          page shows: the newest capture and the pointer and focus lines. If the
          field you meant to fill is empty, if focus is none, or if the page still
          asks for something, act again instead of reporting success.
        - When a press leaves focus on something other than the control you
          aimed at, the press missed it: move to where that control is drawn and
          press again, and do not type or move on. If presses keep missing, reply
          that you could not focus the control and what you tried, and make no
          further call.
        - When the task is complete, reply with a short report of what you did and
          what you found, and make no tool call. The page's own confirmation on
          the newest capture, for example a line that greets the name you typed,
          is completion. When you cannot continue, say what stopped you.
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
