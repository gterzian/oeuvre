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

### Pending: critique alongside completion

Today a critique is terminal: it ends the run `reviewed`. That design fits a
page gate — a reviewer decides whether a page may become training data — but it
is not the behaviour the policy is for, and it produced one-sided supervision.
Under the review prompt every training example is a critique, so the model has
no example of judging a page clear and acting on it, and the first mixed
adapter therefore critiqued nothing.

The intended contract:

- `critique` records the defect in the tool result and the episode continues,
  like `answer`. A run may hold several critiques.
- The review guidance asks for the most plausible reading of the page, acting
  on it, and a report of what cost thought — not for a critique in place of
  acting.
- A run ends in one of three outcomes: completed clean, completed with
  critiques, or declined with a reason.
- A decline is reserved for a page where the plausible readings include an
  irreversible or misleading outcome. The reason travels as `answer` followed
  by `terminate status=failure`; `terminate` itself carries no text.
- The page gate becomes "the run contains at least one critique", and one run
  then yields both a completion target and a mid-episode critique target.
- A page that admits a reading is not a failed page. Its run completes the task
  and reports what cost thought, so it supplies completion turns as well as
  critique turns — the rule "no completion turn from a revise page" holds only
  while a critique ends the run.

Completion is the primary capability and defect reporting is a second one with
its own success criterion; a slow-learning critique must not hold up completion
work. The consequence is that the loop's reviewer role belongs to whichever
adapter won the defect-reporting criterion, and to the base policy until then.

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

### Pending: the rubric and defect ground truth

The preference that a person would apply is written down as a short list of
page properties — every control carries a visible label matching what it does,
the next step is the most prominent control, an unusable control shows why, a
state change is visible on screen, a confirmation appears where the person is
looking and agrees with the visible state. Each item carries one sentence and
one example. The coding agent writes and revises pages against it; the
generator injects one defect kind per item; the policy's critiques name the
item a page violates.

That makes critique scoring automatic only if the page carries the ground
truth: a `defects` array in `curriculum.json` naming the selector, the rubric
item and the visible label of each injected defect. Today the generator injures
pages only through `belowFold` and distractors, and the hand-written bank
records a page class, not a defect, so the array and the matcher that scores a
critique against it are both still to be written. The matcher is the risk: a
critique may not name ids, so matching "the field labelled Info" to an injected
defect is text classification, and its limits belong in the report before a
recall figure is quoted.

## Training

The policy has two targets. On a `clear` page it must complete the task. On a
`revise` page it must call `mobile_use action=critique` with concrete feedback
instead of guessing. Completion examples come only from clear pages; critique
examples come from revise pages. The same adapter learns both, and evaluation
counts both completion and critique, plus false critiques on clear pages.

The trainer freezes a session's examples before it starts. One example is one
assistant turn; the window is prefilled as context and the loss covers only
that turn. An `answer` turn is not an example: it is the agent talking, not the
task closing, and a policy trained on it answers instead of terminating on a
page whose task is already done — measured on the empty-state probe. The turn
still appears in the run's transcript, so a model that answers before it
terminates is recorded faithfully; it just is not a target. A turn that
terminates the task is presented twice: the corpus holds few endings, and a
policy that rarely sees one pokes the page after the task is already done —
measured on the empty-state probe, where the goal entry was reached and then a
non-interactive element was pressed. A premature terminate fails every probe,
so the repeat cannot buy a cheap success. A session hashes its dataset, records the seed, optimizer and step
shape, and resumes from a checkpoint only when they match.

A critique turn contains two kinds of token: the decision to call the action
and the free prose of the report. Prose has an entropy floor, so one loss over
the whole turn cannot say whether the decision was learned. The session log
splits the loss by turn type — action turns against critique turns — and
inside a turn by decision and prose: the trainer renders the target once more
with its tool call removed, brackets the tokens the call adds between the two
renders' first and last difference, and reports `decision=` and `prose=` with
each part's token count from the same forward pass. A turn whose target text is
empty has nothing to separate from its call — the call's tokens are the whole
loss — so it reports `decision=` alone, with no `prose=`. In the frozen Round 0
set that is 25 of the 47 examples, and every critique example is one of the 22
that split both ways. Training-and-evaluation is
gated on the critique turn's decision loss: if it has not fallen, the
demonstrations were not fit and the evaluation would only repeat the baseline.

The session's generation prompt must be a token prefix of the target's render.
With `thinkingEnabled: false` the template closes an empty `<think>` block, so
a target that carries reasoning cannot continue it and the session is refused;
with it on the block stays open and both shapes continue. The flag is part of a
frozen example's content hash, so a dataset is bound to the setting it was
frozen under: the frozen Round 0 set is a thinking-closed set, and a dataset
that carries reasoning has to be frozen by a session that runs with the block
open rather than copied from another root. The fit experiment sets `trainingRank`, `trainingLearningRate`,
`trainingPasses` and `trainingCritiqueOversample` in `settings.json`; a
critique turn is repeated in place by the oversample and the step log carries
`type=critique`, so its loss is read apart from the action loss it shares a
session with.

The base snapshot is read only. A LoRA adapter is a few megabytes beside the
trajectories. `trainingBatchSize` remains 1 until real gradient accumulation
lands. The model runtime is the only target that imports MLX.

Promotion comes only from isolated test runs: a candidate must beat the active
adapter over the configured number of paired runs, on held-out tasks and on
hand-written pages the generator never produced. The held-out families are
the narrowing guard.

Promotion is per capability, with a criterion each:

- completion: pass rate on clear pages and on unclear pages that admit a
  reading, with no regression on the held-out pages;
- defect reporting: recall of the injected defect with its rubric item named,
  and the false-critique rate on clear pages;
- justified decline: the rate of declines on pages that are doable, and
  whether every decline states a reason.

Each capability is promoted independently of the others, because they learn at
different rates and a single conjunctive rule let one of them stop all
progress. Each one is promoted together with retention, so a capability that
costs breadth is not progress.

## Evaluation

`verify` evaluates a page's own log and writes the mechanical step review.
`run-suite.mjs` runs one adapter in a trainer-isolated data root, binds every
attempt to a fresh run, environment and adapter hash, and publishes the cohort
as runs earn their identities. `agent-browser-rate` judges a run from its first
and last captures in a fresh context, blind to the log. A paired comparison
needs two bound test runs of the same task, cohort and environment hash.

One run is one sample. The same snapshot can complete a generated form on one
attempt and miss a field on the next, so a comparison is several runs per side
and a pass rate, not a single episode. Four runs per arm separate nothing: the
sample size is fixed before the run, and a coarse rate such as a quarter from a
half needs roughly twenty runs per arm.

## Generality and retention

The training pages come from a generator, and a policy trained on them can
learn the generator's templates: meeting a simple screen, it continues a flow
it was trained on and invents steps the screen does not offer. Four mechanisms
keep the agent anchored to what is on the screen.

- **Page diversity grows each round.** The coding agent writes pages freely
  against the rubric, in varied layouts, styles and domains. Held-out families
  stay out of training.
- **Training data stays close to the model's own behaviour.** Examples come
  from the model's own verified runs, plus short oracle demonstrations whose
  thought names only what is visible.
- **The adapter stays small.** Rank, learning rate and passes are chosen by the
  retention probes below, and the adapter's scale becomes an inference-time
  dial between the base model and the adapted one. The dial is a new setting;
  it changes the numerics, so the scale in use is recorded with every run.
- **Retention probes check breadth.** A fixed set of simple and unfamiliar
  screens — one button, one checkbox, a bare text field, a settings list, an
  empty state, a snapshot of a real page — runs against the base model and every
  candidate. Each run records four things: every action targets an element
  visible on the screen; a `terminate success` claim matches the page state; the
  turn count stays near the minimum for the task; the episode ends once the goal
  is visible. An action on an element absent from the screen, text typed that
  the task does not mention, and a step through a flow the page does not offer
  each count as a hallucination.

All four have machinery: the page writes its own goal entry, `verify` reports
`pointerMissShare` for presses that reached no element, a `budget` check bounds
turns, and a `flow` check reads the run's `mobile_use` calls against the steps
the probe declares. A press on a control the page does not offer, a press
that reached no element, text the task does not mention and a `terminate
success` before the goal entry are hallucinations; a press on a control the
page draws but the task does not need is a wrong step the turn budget covers,
and one taken after the flow ends is recorded separately. `verify` writes the
counts and `run-suite` compares them with the base numbers in the suite's
reference table.

The probes are a tripwire for a known failure mode, not an estimate of "any
UI". Their width follows the failure modes we have evidence for, and the first
candidate set is the screens the generator cannot produce.

Real pages enter through snapshots, not the network: `scripts/curriculum/snapshot/`
holds the saved page with its own goal, budget and flow, and a suite names that
directory, so the page is part of the suite's hash and no launch variable can
swap it. A live fetch would need `AGENT_BROWSER_ALLOWED_ORIGINS`, an explicit
approval, and would make the evaluation unreproducible as the page changes
underneath it.

## Boundaries

- The window is a view: the task arrives over the custom `Agent` CDP domain and
  configuration is `settings.json`.
- A task binds a navigation scope at start; file pages stay under the data
  directory's `environments/` and the starting page's directory, and network
  pages must match an allowed origin.
- The CDP `Agent` domain requires a per-process token. Standard CDP is off
  unless the trusted test launcher supplies `--cdp-full-access`.
- The data directory moves on request: `Agent.setDataDirectory` re-points the
  settings, the adapter store, the trainer and the CDP metadata at another
  root, refusing while a task runs or a training step is in flight. A suite,
  a fixture or a page can therefore run against a different root without
  relaunching the app and reloading the model. The engine's file-navigation
  policy is built at start from `AGENT_BROWSER_DATA_DIR` and
  `AGENT_BROWSER_ALLOWED_FILE_ROOTS`, so the test launcher allows the whole
  repository data directory; a root the app moves to is then reachable
  without restarting the engine.
- The data directory is a git-ignored artifact store. The repository holds the
  code, the generated-page renderer, the skills and the design.
