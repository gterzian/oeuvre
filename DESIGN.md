# Agent Browser: design

The agent browser is a macOS app that lets a small local model work in web
pages the way a person does. A person writes a task in plain words, the model
looks at the page as an image and acts through pointer and keyboard input, and
the window shows the person the same frames the model sees.

Two agents share the project. The coding agent (pi) writes the app, writes web
apps for the model to work in, gives the model tasks and rates the runs. The
browser agent is the model inside the Swift loop. The proof of concept answers
two questions: whether a small local model can interact with a page in this
embodied way, and whether the loop of coding agent and app makes the model
better at the work.

## Stages

The first stage uses single-page web apps with text fields, buttons,
checkboxes, radio buttons, select menus and scrolling. Its goal is to see
whether the model can place pointer actions and key presses from captures
alone. The second stage uses longer tasks on one page: a todo list on which
the model adds several tasks, completes some, deletes one and filters; a
shopping cart with quantities; pages that update after a delay. Later stages
add cross-origin frames, several tabs and permission boundaries.

## Guiding principle

The browser agent uses the browser the way a person does. Pixels and input
events are the default; interpretation stays with the model. The engine
delivers a page as layers, the capture service composes them, and the window
shows the same composition.

## What the model sees and does

A task starts with one agent tab. A capture is an image of the page area, taken
after the page settles. The model may request a region at higher resolution or
a short sequence of frames. Captures carry a grid overlay. The model's tools
are pointer moves, clicks, drags, scrolls, key presses, typing, captures and
waits. Input actions arrive in one batch per tool call; the tool result carries
the capture taken at the settled point after the batch.

## The pointer as the agent's body

The attempt is an embodied browser agent, not a text interface to a page: the
lessons come from embodied agents in virtual worlds, where the agent has a body
it moves and a view it has to read, and learns from what changed after it moved.
The pointer is that body. It has one position, it stays there between batches,
and it moves the way a hand does: to a cell for the coarse aim, then by a few
points to correct one.

The pointer's position is part of the observation, in both channels. Every
capture draws it as the cell that holds it: that cell is tinted and outlined,
with a dot at the exact point inside it. The grid keeps its cell names, because
naming a cell is the action vocabulary the model already has; counting cells
from the tinted one is the second vocabulary, and it is what training has to
develop. The result reports the pointer in points. Every result ends with the
pointer's cell and point and with the element that has focus after the batch,
so a batch that pressed where nothing was, or typed into nothing, says so in
the text as well as in the image.

Actions therefore split into moving the body and acting where it is. A move
names a cell, which is the base model's working vocabulary, or steps whole cells
from the pointer, or nudges by points for aim finer than a cell. A click without
a cell presses where the pointer already is, which is how a batch moves and
presses in a single step. Nothing is
confirmed by the fact that the harness delivered an event, so an action's
outcome is delivered or rejected, and what the page shows afterwards is the
result that counts.

## Grid overlay

Ruled lines divide the capture into cells; nothing is labelled. The grid exists
in the image the model receives and as a view option in the window, and it is a
ruler for counting moves, not an address space. A
refined capture of a region carries a finer grid whose labels are local to the
region; an action on that capture maps back through the region. The capture
service draws the grid as the last step of composition, then the pointer above
it.

## Agent loop

The loop is Swift code. It runs Qwen3.5-9B-4bit through MLX Swift, with an
optional LoRA adapter chosen in settings. The conversation is rendered through
the model's chat template together with the browser tool declarations. The
loop parses tool calls, asks the harness to apply them, appends the results and
captures, and calls the model again. A reply without tool calls ends the task.

The model runtime keeps one chat session per task. A session owns the KV cache,
so a turn that adds a tool result and a capture prefills those messages instead
of the whole transcript and its images again. The runtime reuses the session
only while the window it is given grows and its earlier messages still
fingerprint the same; a rewritten capture, a new task or a different adapter
starts a fresh session. The cache is released when the task ends, and each turn
logs its prompt, cached, generated and first-token counts to the app log.

The conversation file is written after every message. A tool call in flight at
an interruption receives an interrupted result on resume, so the model asks
for a capture and every action runs once. A person's message joins at the next
point between tool calls. The loop sits behind a small interface so it can
move into its own process later.

## Actions as UI events

The harness supplies positions in points from the top-left of the web area and
calls `WebviewProvider::send_ui_event`, the same entry point platform input
takes. A click is a pointer move, pointer down and pointer up with the main
button. A move places the pointer without pressing. A drag moves, presses,
moves along a path and releases. A scroll turns the wheel where the pointer is.
A key press carries a key name, physical code and modifier set. Typing sends key
events for ASCII and IME commit events for other text. The harness keeps the
pointer button state.

The `act` tool carries a `note` and a list of actions: `click`, `move`,
`drag`, `scroll`, `key`, `type`, `wait`. A `move` names a cell or a `dx`/`dy`
offset in points; `click`, `drag` and `scroll` name a cell or act where the
pointer is. The `capture` tool takes an optional cell region and an optional
frame count. Result lines say `delivered` or name why an action was rejected,
end with the pointer's cell and point and with the focused element, and are
followed by the settled status.

## Capture timing

The engine renders when a rendering opportunity and a UI state update are both
present. Only the embedder raises opportunities. The harness raises one after
a batch, on a capture call, and at the end of a wait. The window repaints from
the capture service's layers and raises none of its own.

While the loop waits for the model, no opportunity is granted. Timers, network
responses and scripts still run and collect as one batched update. Work tied to
rendering—animation frame callbacks, CSS animation sampling, observers—advances
at the next opportunity.

A tab is settled when no update is queued, no render is in flight, the scene
reports no animation, and no navigation or network request the page started is
outstanding. In this implementation the harness follows the composition stream
from the engine, re-grants an opportunity whenever `request_next_frame`
arrives, and waits for a quiet interval; a page that never settles gets a
capture after a deadline with a `still active` note. Each composition carries
its kind: content update, deadline, or out-of-band video frame. Frames rendered
during settling enter a short buffer of recent captures.

## The app

The window holds a task panel on the left, the composed agent tab in the
center, and a debug panel at the bottom. The task panel shows the task text,
status, step history, a message box and a stop control. The main area shows
the capture service's composition. The debug panel has a toolbar, a table of
entries and a detail pane: the toolbar holds the task selector, kind filters, a
text filter, follow, clear, copy, reveal and the adapter name; the detail tabs
are Prompt, Thinking, Output and Timing. The View menu toggles the panel. The
settings window chooses the adapter and sets the trainer budget and capture
options.

## Harness components

- **App shell**: AppKit windows, task panel, debug panel, agent tab view.
- **Engine bridge**: owns the `WebviewProvider`, implements `Embedder`,
  forwards callbacks to Swift, and presents captures.
- **Capture service**: keeps the latest topology and surface of every layer,
  composes, draws the grid, resolves cells, encodes images, and runs the
  capture points and settling loop.
- **Agent loop**: conversation, model turn, tool calls, persistence, debug and
  CDP reporting.
- **CDP service**: formal-web's server inside the binding crate, with the
  `Agent` domain routed to the loop.

## Testing with a coding agent

A test writes a web app, launches it, prompts the browser agent, verifies the
app's log and rates the run. The skill `agent-browser-test` offers one command
per step and uses CDP internally. Web apps record pointer, key, scroll, focus,
input and submit events and call `trace(name, data)` at each logical step. The
page keeps the log in `window.__agentBrowserLog`; `prompt` reads it over CDP
after the task and writes `app-log.jsonl` into the run directory. Keeping the
test app to one page keeps the log available for the whole task.

`launch <name>` copies `trace.js` next to the site, opens its `index.html` from
a `file://` URL in the agent tab, starts or reuses the app with the CDP
endpoint, and prints the URL. `prompt "<text>" --timeout <seconds>` starts a
task, prints each step and the final reply, saves the run and marks a timeout.
`verify <name>` evaluates `test.json`, prints the check report and pointer-miss
share, ends the run and returns the verdict in its exit code.
`rate <score> "<justification>"` stores the coding agent's rating in the run
directory.

Checks are `entry`, `sequence`, `absent`, `value` and `budget`. The verdict is
success when every required check passes and the weighted score reaches the
threshold, partial when required checks pass below the threshold, and failure
when a required check fails.

## CDP control endpoint

The endpoint starts only when `--cdp-port` is passed. The custom `Agent`
domain requires the per-process token written to `cdp-auth.json`; its methods
and events are unavailable to an unauthenticated caller. Standard `Page`,
`Runtime`, `Input`, `DOM` and `Accessibility` capabilities are disabled by
default and enabled explicitly for trusted test automation. Navigation is
limited to configured file roots and network origins. `startTask` takes
`teacher`, which opens the task without the model loop, and `adapter`, which
pins the adapter for the run.

## Local model and fine-tuning loop

The model is Qwen3.5-9B-4bit. The app adds MLX Swift and can train through
LoRA. Training is enabled with `--training`, which the test skill passes when
`AGENT_BROWSER_TRAINING` is set.

The coding agent is task setter, environment author and reward model. It
writes web apps and tasks, launches and prompts, verifies and rates. Training
is a property of the app; the ordinary testing work is the experience the app
trains on.

The task setter may use any page, including a crowded or misleading one. The
agent is measured on whether it can act, read the page's own result and adjust;
a wrong press that the next step corrects is training data, not a page bug. The
page contract is mechanical: stable ids, `trace.js`, a result line or app-log
entry for each step, and a completion the checks can find. The rules are in
`examples/README.md`.

Three readings make the loop. The task setter chooses the page and the task and
writes the completion check. The per-step critic reads the capture before a
batch, the page's result line and the capture after it; it marks whether the
step landed, whether it advanced or needs a retry, and whether the assistant
turn should be a training target. The final rater reads the run's frames and
judges the outcome, blind to the log. A miss marked `train: false` stays in the
trajectory as context for the correction that follows; the correction is the
example. A run that misses, reads the result and recovers therefore teaches the
recovery instead of the miss.

A run now carries two readings. `rating.json` is written in context, with the
app log and the trajectory in front of it, and it is what the trainer reads.
`frame-rating.json` is written by the `agent-browser-rate` skill from the task
and the run's first and last capture alone, in a fresh context with no tools:
the same information the policy had. The second is the one that can be
compared across pages, because it depends on nothing but the frames. They are
kept side by side until they agree on a sample; where they disagree, the
in-context rating used evidence the policy could not see.

Two runs of one task can also be put side by side for the rater, which answers
which of the two better shows the task done rather than scoring either alone.
That answer is written as a signed delta in rating points, the magnitudes fixed
by the skill and not by the rater. It is the shape a promotion margin wants,
because a free 0-100 clusters near the top and cannot separate two good runs.
A task is run once per adapter — `Agent.startTask` takes a pinned adapter for
that — in a separate trainer-isolated evaluation root. The comparison binds
both run identities and their common cohort. Recording it with
`AGENT_BROWSER_PROMOTION_DATA_DIR` writes a versioned import into the active
trainer's store; the store validates every hash before counting the pair. The
mean delta over `candidateEvaluationRuns` pairs must clear `candidateMargin`,
and both runs' required checks determine success evidence.

A trajectory is the complete record of a run: system prompt, messages, tool
calls, results, captures, the web app log, task, seed, site label, adapter and
rating. A training example is one step: the window the model received and the
assistant turn it produced, including the `<think>` trace and the structured
tool call. The target is rendered by the same chat template and tool schemas
the session uses, so the model learns the XML function-call dialect it is asked
for rather than a format that appears only in the targets. Runs scoring 50 or
higher supply examples, and a run is dropped whole when any batch pressed on
nothing. The rating reaches the trainer as a gate and a per-run choice, not as
a weight: nothing ranks two runs of the same task against each other, nothing
scales a turn's loss by its score, and nothing trains on a run that scored
below 50 — so ten teacher runs of one task supply ten sets of examples and a
100 and a 60 teach the same thing. Scaling a turn's loss by its score is not a
way to make the score a weight either: the optimizer is Adam, whose update is
invariant to the overall scale of a gradient, so the score can only select or
rank examples until the update rule changes.

The coding agent can also drive a run itself through `scripts/teacher.mjs`.
`Agent.startTask` with `teacher: true` opens the task without the model loop,
and `Agent.act` submits one batch through the same `ActionPlayer` and
`CaptureService` path the model uses, so the recorded pointer, result line and
capture are the harness's own. The batch carries the grounded `thinking` text
that reads the capture and the previous result line and names the next embodied
step; that text is the reasoning half of the example. A teacher conversation is
marked `teacher`, so its rating supplies examples without moving the
active/candidate comparison.

The trainer watches the trajectories directory. An example is admitted only
from a completed run that carries a bound `run-identity.json`, a passing
required check, a rating of at least 50 and a complete `step-reviews.json`, and
the verifier, the rating and the review each name the same run, attempt and
identity hash; anything less is recorded as rejected rather than partly used.
A run recorded before that contract has no identity file and cannot be
admitted, because the verifier refuses such a run too.

It freezes each admitted example and its capture bytes before taking the first
step, and yields after the current step when a task starts. A session starts
when at least `trainingSessionExamples` new examples exist, trains them
`trainingPasses` times — one optimizer update per example per pass — and
records them as consumed, so a session revisits its own set and an earlier set
is never collected again. A pass is cheap against the cost of verifying more
examples, which is why the count is a setting rather than a new data hunt. One example is one
conversation prepared twice: once with the assistant turn and once without it,
so the prompt render gives the token where the assistant turn begins. The turn
is rendered by the same template, with `BrowserPrompt.tools`, so it carries
the `<think>` block and the XML function-call dialect the session asks for.
Preparing the prompt a second time repeats the image work; a template-aware
turn measurement can recover that if it becomes the bottleneck.

A step prefills the prompt into a KV cache in evaluation mode and then forwards
the assistant turn as one causal query against that cache inside a single
gradient trace. The window is never forwarded whole: the prompt is context, not
graph, so the forward and the backward hold the turn's positions only, and the
state the prefill returns carries the prompt's M-RoPE anchor into the turn.
Walking the turn one token at a time was the earlier shape; it built a decoder
graph per position, so a 181-token turn became thousands of Metal command
buffers and the step was bound by submission rather than by the GPU. On the
fixture (one real turn repeated, 4 examples three times each) the batched turn
took a 4B session from 313.6 s to 183.9 s, from a 7.6 GB to a 4.8 GB peak, and
from one core in the Metal submit path to about 45% CPU. LoRA weights are
written every `checkpointEverySteps` steps and once more at the last completed
step. `adapters.safetensors` is the serving checkpoint;
`training-checkpoint.safetensors` carries the same weights, Adam moments and
MLX random state. Both are replaced atomically. `session.json` names the frozen
dataset hash, seed and learning rate, so resume validates the exact inputs and
restores the optimizer before continuing. A step is one blocking GPU call, so cancellation is
observed at the next step boundary; quitting waits briefly for that boundary,
and when it does not arrive the process leaves without running MLX's static
destructors, because releasing the Metal device under a step in flight crashes
in the command encoder. A finished session's last checkpoint becomes a
candidate adapter with a manifest recording the base model, parent, experience
hash, hyperparameters, system prompt, grid and window settings.

Trajectories reach the trainer from two sources, and they are the two arms of
the loop. A teacher run is written by the coding agent driving the harness, so
the up-front set distils a stronger model into the policy: it teaches the
environment itself — the grid, the pointer, the result lines, the call
format — and its rating never moves the adapter comparison. A run the loop
performed itself is the self-improvement arm: the coding agent rates it from
the app log, and a run that reaches a success becomes an example at a later
session, because a model run carries no `teacher` flag. Both arms pass the
same success gate: a score of 50, a passing required goal check, and no
required language failure. Within a run, `step-reviews.json` decides which
assistant turns are targets; a miss the critic marks `train: false` supplies
context for the correction, not a training target.

An example grounds language and action in both directions. The capture and the
previous result lines are the observation; the assistant turn is a short
thought that names the pointer cell and the target, followed by the `act` call
whose cells say where the pointer goes; the tool result describes the action
back in the harness's own words (`press input#name, focus input#name value
"Grace"`, `checked true`). The teacher's thinking is written from the previous
step's real result line, so its language attaches to an action the page
actually performed, and a model run the self-improvement arm collects has the
same shape.

`verify` writes a mechanical step review beside the checks: a click is
unlanded when the result says `press none` or presses `body`/`html`, and a
type is unlanded when the keys went nowhere. The `agent-browser-critic` skill
reads the before and after captures and the real result line, corrects the
mechanical reading when a press reached the wrong control, and writes the
`train` flags the trainer uses. The `language` check stays: for each `act`, the
thought and note must name the cell the call moves to and the control the
result line reports. That is what turns the self-improvement arm from
successful outcomes into successful, grounded outcomes.

The target keeps the thought rather than only the call for the same reason. A
VLM fine-tuned on actions alone drifts away from the language and visual
grounding it was pretrained on — the catastrophic forgetting a small,
task-specific update invites. Pairing each action with the observation-grounded
thought keeps the language path in the loss, and LoRA at rank 8 on a 1e-5
learning rate bounds how far the base can move. The `language` check is what
keeps the pairing honest: without it the loss still covers the thought, but
nothing requires the thought to describe the action actually taken.

A recovery run is not a training set by itself. Marking the miss
`train: false` removes that turn as a target, but the correction's window
begins after the miss; the initial state exists only in the turn that was
marked out. A session needs a correct run that starts from the initial state,
or the policy never sees where the task begins. The recovery run supplies the
correction; the correct run supplies the start. `trainingExamples` filters
targets, not context, so a later turn still carries the failed result line.

The prompt asks for the same short grounded observation the teacher targets
carry — the pointer's cell, the control's cell and what it is, and what the
last result line showed — so the instruction and the targets pull in the same
direction. Restating the task is still forbidden, because the task is not
evidence about the page.

### Open-ended tasks

The current teacher set names both the control and the value: type this name
into the name field, tick the box, press Submit. That teaches the mapping from
an explicit instruction to a pointer and a key, not the decision of which
control carries the goal. The next curriculum should state the outcome — for
example `Log in Grace`, `Subscribe with grace@example.com`, or `Find the
cheapest plan` — and let the page's labels, state and result lines decide the
path. The task setter still writes the completion check, but the check should
name the outcome, not the batches; several paths may be correct.

That changes what the loop has to judge. `verify` should accept any path that
reaches the named outcome and should count the misses and recoveries rather
than reject a run for one. The step critic is the right place to say whether a
step advanced toward the goal, because the page's result line is local and the
goal is not. The final rater still judges the last frame, but it is no longer
the only signal: a run that eventually logs in after a wrong press is evidence
of recovery, not a lower score for the detour.

The useful order is a curriculum, not a jump: a page whose control is named in
the task, then the same page with the goal only, then a page with more than one
plausible control, then a deliberately awkward layout. The teacher should write
the first goal-only runs; the self-improvement arm then supplies the runs where
the policy found a different path. The task phrasing should vary within each
stage, or the policy will learn the sentence rather than the goal.

The language check needs the same change: when the task does not name a
control, the thought cannot be required to name the control before it is
discovered. It should name the cell it moves to and what the last result line
reported, and the step critic decides whether that observation supports the
step. The open loop already has the three readings it needs — task setter,
step critic, final rater; what is missing is the goal-only task generator and
the curriculum that introduces it.

When a task starts, the app assigns the active adapter or, with a set
probability, the candidate for development experience. Those runs may supply
successful trajectories, but they do not promote the candidate. Promotion
accepts only pinned, trainer-isolated test runs imported as immutable pairs.
The candidate must have at least `candidateEvaluationRuns` successful
evidential runs, no zero, and a paired mean preference at least
`candidateMargin` in its favour. A partial set of pairs neither promotes nor
discards it. The adapter store keeps every promoted adapter and its manifest.

The trainer's budget is a maximum number of steps, a maximum data-directory
size and a maximum number of consecutive discards. The progress view shows the
trainer state, step and loss, latest checkpoint, candidate and active means,
and promotion history.

The loop keeps one `ChatSession` per task and asks it to append only the
messages a turn adds, so the session's KV cache is reused when it can reconcile
the new window with what it already holds. Reuse compares the window against
what the session was sent, which is why capture aging must not change the
window's fingerprint: an aged capture loses its images and gains an `omitted.`
line, so a capture is fingerprinted by the note it carried, not by its images.
One cost remains: every turn appends a capture image, and Qwen35 does not
implement `PreparedInputSplitting` (only Qwen25VL does), so a turn that adds
media rebuilds the KV cache and re-prefills the whole window. The prefill
returns to the new messages only when Qwen35 can split a prepared input at the
cached prefix.

## Data directory

The data directory holds `environments/<name>/` (site, `test.json`, tasks and
a copy of the site at run time),
`trajectories/<run>/` (conversation, captures, app log, task, seed, site
label, adapter and rating), `adapters/<id>/` (manifest and checkpoints), and
`journal.md` (the coding agent's rounds and next plan). Evaluation uses a
separate data root with `evaluation-runs/` and `evaluation-cohorts/` markers;
the runner refuses the trainer's primary root. The data directory is
`.data/` in the repository for development and training runs, and
`~/Library/Application Support/agent-browser/` when the app runs with neither
a `--data-dir` argument nor `AGENT_BROWSER_DATA_DIR`.

## Repository and embedding

The Swift app, binding crate, build scripts, test skill and this document live
in this repository. The engine is a git dependency at the revision in
`formal-web.pin`, and the CDP client the test skill drives lives in
`.agents/skills/agent-browser-test/scripts/cdp.mjs`, vendored from the engine
repository's browser-debug skill and rewritten on Node's built-in `WebSocket`
so the skill needs no installed package. The binding crate depends on the
`webview` package, and the build copies the helper executables into the app
bundle's resources. The engine receives that directory as
`extensions_directory`.

Changes made in formal-web for this embedding are general embedder
capabilities: the composition kind travels with composed layers; the CDP server
lets the embedder register a domain and emit events on it; the `Input` domain
delivers key and text events; `Runtime.callFunctionOn`, `DOM.getBoxModel` and
`DOM.getContentQuads` answer; pointer down/up produce a trusted DOM click.
`formal-web.pin` names the pushed formal-web revision that carries these
changes; the binding crate and the helpers both resolve from it, and a build
adds no patch of its own.

## Open questions

- How accurately does the model place clicks on the grid, and does refinement
  pay for its extra capture?
- Which cell size gives the most accurate clicks, with the grid on and off?
- How are labels drawn to stay legible over light and dark content?
- Does the chat template accept an image inside a tool result?
- What does a resumed tab restore beyond its URL?
- Does typing long or non-Latin text use IME or paste?
- How much visible change ends a wait until change?
- What default and upper bound fit `max_ms`?
- Does a task continue when the CDP client disconnects?
- How many image tokens does one capture cost at the default viewport?
- How does a step's cost grow with a turn of several hundred positions, now that
  the linear-attention state per position is the only term the backward pass
  keeps? Turns of 166 to 218 positions peak between 4.6 and 5.5 GB.
- How many rated runs before the model completes the easy starter tasks?
- What does one 9B step cost, and does a 9B session keep the call schema the
  smaller sessions lost?
- Which selection rules and hyperparameters give the largest gain?
- How many evaluation runs and which margin make a reliable promotion?
- Which share of older examples keeps earlier skills from fading?
- When does training on pairs of successful and failed runs add value?
- Does a step-level critic agree with the page's result line often enough to
  mark `train` without a person checking it?
- Does a recovery run's correction teach the next run to retry, or only to
  repeat the correction cell?
- Would a required evidence contract — every control emits an id'd focus, input
  and click, every task ends in one named completion entry — make pages
  comparable without a rater at all?
- How closely do coding-agent ratings agree with the person's?
- Does a rating need the captures, or do the log and notes suffice?
- Does thinking pay for its generation time?
