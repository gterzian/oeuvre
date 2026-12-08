# Agent Browser design

A small local vision-language model looks at a page as an image and acts on it
through a pointer and the keyboard. The harness is Swift and AppKit; formal-web
is the engine; MLX Swift serves Qwen3.5. The question the design serves is
whether a model can learn grounded browser behaviour from demonstrations and
from its own verified runs, without a person driving every page.

## The loop

One task is one episode. The app opens a page, records the task, captures the
bare page, and lets the model choose one `mobile_use` call per turn. The call
is delivered to the engine, the page settles, a new screenshot is attached to
the tool result, and the next turn reads that result. The episode ends when the
model calls `terminate` or the harness reaches a turn, action, time or
repeated-state budget.

Every run is a directory:

- `conversation.json` holds the messages, the captures and the action receipts.
- `captures/step-<n>-<m>.png` holds the bare page after each call.
- `app-log.jsonl` holds what the page itself recorded.
- `verify.json` scores the page's log against `test.json`.
- `step-reviews.json` marks each assistant turn as a training target or as
  context for a later correction.
- `rating.json` is the operator's judgement, and `run-identity.json` binds the
  task, environment, adapter and record hashes.

A run enters a training session only with a complete identity, a passing
required check, a rating of at least 50 and a complete step review.

## One protocol

There is one action vocabulary: `mobile_use`, declared by the system prompt
itself. The prompt is `Sources/AgentBrowserCore/Resources/MobilePrompt.txt`,
read from the app bundle. Because it declares the tool, the runtime passes no
separate tool specification.

The model sees the bare composed page resized to 999 points on its longest
edge. Coordinates are absolute points in a 999 by 999 screen and map
proportionally onto the 1280 by 720 viewport. There is no grid overlay and no
visible pointer. The initial screenshot is pinned to the task message; each
tool result carries the screenshot its action produced.

Actions:

| action | delivered |
| --- | --- |
| `click`, `long_press` | pointer events at the mapped point |
| `swipe` | a pointer drag; if the document's scroll offset did not move, the same gesture turns the wheel, so a tall page is reachable |
| `type` | key events after the focused element is checked to accept text |
| `answer` | recorded in the tool result; the episode continues |
| `system_button` | Back, Home, Menu or Enter through history or keys |
| `wait` | a pause, with a capture after it |
| `terminate` | ends the episode with success or failure |

`Actions.swift` owns delivery. `AgentLoop.swift` owns the turn, the budgets,
the receipts and the capture that follows a call. The page-side observer names
the element a press hit and the element that holds focus, because the engine
does not expose `document.activeElement` or implement `focus()`.

## Page review

A task can run in review mode. The prompt asks the model to judge the page
before acting: if the next step is not obvious — unlabelled controls, equally
likely choices, a required control hidden or disabled without explanation, an
ambiguous confirmation — it calls `mobile_use action=critique` with the
problem, why it is ambiguous, and the smallest fix. The run ends `reviewed`,
which is a completed review, not a failed task.

`review.json` beside the environment records `clear`, `revise` or `failed`.
The coding agent treats `revise` as a request to change the page and runs the
review again; `clear` makes the page eligible for demonstrations and training.
A generated page is training data only after a `clear` review, so confusing
pages are revised rather than learned as if they were the task.

## Curriculum

The training set is generated rather than hand-built.

`scripts/curriculum/pages.mjs` combines seeded controls, labels, layouts,
styles, disabled states, dialogs and below-fold forms into a page spec. The
page writes `goal_reached` only when its goal state is actually reached, so
success is checked in code; `window.__curriculumState()` exposes each control's
role, label, value, checked state and current rectangle.

`generate.mjs` writes a deterministic slice. Train pages use the form, choice
and scroll families with the card and stack layouts. Held-out pages use the
dialog and login families with the split and wide layouts. The two sets share
no family and no layout, so an adapter cannot be promoted on the shapes it was
trained on.

`oracle.mjs` measures the pages with `getBoundingClientRect()`, chooses the
control that advances the goal, and drives it with `mobile_use` calls through
`Agent.act`. Its text names the visible label and where the control is drawn,
never its id or coordinates. The run is a real conversation, result line and
capture, and it ends with `terminate`.

`propose.mjs` reads the model's solve rate per page, samples the pages near
the middle of the band, and writes a mutation: a distractor, an outcome-only
task, or a form below the fold. Always-solved and never-solved pages keep a
small exploratory share. Teacher and oracle runs are excluded from the rate,
so the proposer measures the policy rather than its own demonstrations.

`critique.mjs` records a scripted critique demonstration on an unclear page.
The teacher run uses review mode and submits a `mobile_use` critique; the
environment's `review.json` becomes `revise`. Those runs are critique training
examples, never completion examples.

## Training

The policy has two targets. On a `clear` page it must complete the task. On a
`revise` page it must call `mobile_use action=critique` with concrete feedback
instead of guessing. Completion examples come only from clear pages; critique
examples come from revise pages. The same adapter learns both, and evaluation
counts both completion and critique, plus false critiques on clear pages.

The trainer freezes a session's examples before it starts. One example is one
assistant turn; the window is prefilled as context and the loss covers only
that turn. A session hashes its dataset, records the seed, optimizer and step
shape, and resumes from a checkpoint only when they match.

The base snapshot is read only. A LoRA adapter is a few megabytes beside the
trajectories. `trainingBatchSize` remains 1 until real gradient accumulation
lands. The model runtime is the only target that imports MLX.

Promotion comes only from isolated test runs: a candidate must beat the active
adapter over the configured number of paired runs, on held-out tasks and on
hand-written pages the generator never produced. The held-out families are
the narrowing guard.

## Evaluation

`verify` evaluates a page's own log and writes the mechanical step review.
`run-suite.mjs` runs one adapter in a trainer-isolated data root, binds every
attempt to a fresh run, environment and adapter hash, and publishes the cohort
as runs earn their identities. `agent-browser-rate` judges a run from its first
and last captures in a fresh context, blind to the log. A paired comparison
needs two bound test runs of the same task, cohort and environment hash.

One run is one sample. The same snapshot can complete a generated form on one
attempt and miss a field on the next, so a comparison is several runs per side
and a pass rate, not a single episode.

## Boundaries

- The window is a view: the task arrives over the custom `Agent` CDP domain and
  configuration is `settings.json`.
- A task binds a navigation scope at start; file pages stay under the data
  directory's `environments/` and the starting page's directory, and network
  pages must match an allowed origin.
- The CDP `Agent` domain requires a per-process token. Standard CDP is off
  unless the trusted test launcher supplies `--cdp-full-access`.
- The data directory is a git-ignored artifact store. The repository holds the
  code, the generated-page renderer, the skills and the design.
