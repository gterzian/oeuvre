---
name: agent-browser-critic
description: Review a finished browser run one step at a time from the capture
  before each action, the action's real result line and the capture after it.
  Writes step-reviews.json marking each assistant turn as a training target or
  as context for the correction that follows. Use when a run needs step-level
  evidence for recovery training, or when a missed action should stay in the
  trajectory without becoming a target.
---

# agent-browser-critic

The final rater sees the task and the first and last capture. This critic sees
the step: the capture before the batch, the action, the page's own result line,
and the capture after. It decides whether the step landed, whether it advanced
or needs a retry, and whether the trainer should learn that assistant turn.

A missed action is useful context. The correction step's window carries the
failed result line and the capture after the miss; the failed turn itself is
not a target. The trainer reads `step-reviews.json` and skips a turn whose
`train` is false.

`verify` writes a mechanical baseline for every run: a click is unlanded when
the result says `press none` or presses `body`/`html`, and a type is unlanded
when the keys went nowhere. That baseline cannot tell a wrong control that did
receive the press from the intended control. The critic corrects that reading.

## 1. Stage the steps

```bash
node .agents/skills/agent-browser-critic/scripts/prepare <run directory>
```

Writes `step-critic/steps.json` and one prompt per actor turn under
`step-critic/prompt-<step>.md`, and prints the command for each step. Each
prompt carries the task, the assistant's thought and note, the tool call, the
real result line, and the paths of the before and after captures.

## 2. Run the critic

```bash
pi --print --no-session --no-tools --model "$PI_PROVIDER/$PI_MODEL" \
  "@.../before.png" "@.../after.png" \
  "$(cat .../prompt-1.md)" > .../answer-1.txt
```

Blindness to the rest of the run is not required here: the result line is the
evidence. Do not let the critic read `rating.json` or `verify.json`; it is
judging the step, not repeating the final score.

## 3. Record the answer

```bash
node .agents/skills/agent-browser-critic/scripts/record <answer file> \
  --run <run directory> --step <n>
```

The answer is one JSON object:

```json
{
  "landed": true,
  "progress": "advance",
  "train": true,
  "correction": null,
  "reason": "The click focused input#name, so the caret is in the field."
}
```

- `landed`: the action reached what it aimed at, from the result line.
- `progress`: `advance`, `retry`, or `regress`.
- `train`: true for a correct action or a correction; false for the miss the
  next step corrects. The trainer uses this field.
- `correction`: for a retry, the actions and note that should have been used;
  otherwise `null`.
- `reason`: one or two sentences tied to the result line.

`record` merges the answer into `step-reviews.json`, preserving the mechanical
entries for steps the critic did not review.

## The loop

The task setter writes the page and task. The agent runs. `verify` writes the
mechanical step baseline and the final checks. The critic marks the steps worth
learning. The final rater judges the run from its frames. The trainer collects
the marked steps, the candidate is evaluated, and the next task starts from the
result. A run that misses, reads the result and corrects itself supplies the
correction without teaching the miss.
