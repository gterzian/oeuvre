# Agent Browser

An embodied browser use proof of concept: a small local model looks at a page
as an image, acts through pointer and keyboard input, and the app shows the
person the same frames. The harness is Swift with AppKit; formal-web is the
engine, and MLX Swift runs Qwen3.5-9B-4bit on the Mac.

## Build

The engine comes from GitHub at the revision `formal-web.pin` records.
`Engine/Cargo.toml` names that revision as a git dependency and
`scripts/setup.sh` installs the three helper executables from the same
revision, so a build needs no local formal-web checkout and no patch. Clone
the engine repository only to read it or to change it, and when a change lands
move the pin and the `rev =` values together — setup.sh fails when they
disagree. The model snapshot layout defaults to `../Models/`.

```bash
scripts/setup.sh
scripts/build-app.sh
open "dist/Agent Browser.app"
```

The app needs `AGENT_BROWSER_MODEL` (a local snapshot directory) and
`AGENT_BROWSER_EXTENSIONS` (the directory holding `formal-web-content`,
`formal-web-net` and `formal-web-graphics`) when it runs outside the bundle.
`scripts/run-app.sh` fills both for the development layout.

`build-app.sh` signs the bundle first and then writes
`dist/agent-browser-build.json`: the formal-web revision and remote, the app
binary and binding library hashes, and one hash per helper executable. It
fails when a required helper is missing, so the bundle never ships an
incomplete engine.

MLX's Metal kernels are compiled as part of the build by the toolchain the
OS mounts under `/var/run/com.apple.security.cryptexd/mnt/`. A mount gets a new
suffix on each boot, and a build plan cached against the old one fails with
`unable to spawn process .../metal`. Removing
`.build/out/Intermediates.noindex/XCBuildData` makes the next build plan
against the mounted toolchain and keeps the compiled objects.

## Run and test

The app has to be started outside the coding agent's sandbox, in a terminal of
its own, because MLX builds its Metal library on first use: the Metal compiler
service writes a frontend cache (`monolithic_metal.pcm` under
`$DARWIN_USER_CACHE_DIR/dev.oeuvre.agent-browser/com.apple.metalfe`), and a
sandboxed launch cannot issue the file extension that lets the service write
it, so MLX stops at `Unable to build metal library from source`. A run started
inside the sandbox may get as far as one turn on an already-warm cache and then
trap on the next kernel variant, which is the same failure at a later point.

```bash
cd /Users/Gregory/Projects/oeuvre
scripts/stop-app.sh
AGENT_BROWSER_DATA_DIR=$PWD/.data \
AGENT_BROWSER_MODEL=$HOME/Projects/Models/Qwen3.5-9B-4bit \
  scripts/run-app-test.sh --cdp-full-access
```

For an evaluation root, point `AGENT_BROWSER_DATA_DIR` at it instead. The agent
drives the running app over CDP.

The coding agent uses the `agent-browser-test` skill in
`.agents/skills/agent-browser-test/`. It writes a web app in the data
directory, launches it, prompts the browser agent, verifies the app's log and
rates the run. The CDP endpoint is off unless `--cdp-port` is passed; the test
skill starts a launch with it on. The custom `Agent` domain requires a
per-process token from `cdp-auth.json`; broad standard CDP access is disabled
unless the trusted test launcher supplies `--cdp-full-access`. A task binds a
navigation scope at start: file pages must stay under the data directory's
`environments/` (plus any `AGENT_BROWSER_ALLOWED_FILE_ROOTS` entries) and the
starting page's own directory, and network pages must match an origin from
`AGENT_BROWSER_ALLOWED_ORIGINS`. A navigation outside that scope is refused and
the task keeps its original scope.

The `agent-browser-rate` skill in `.agents/skills/agent-browser-rate/` rates a
finished run from its task and its first and last captures, in a fresh context
with no tools, so the number comes from what the policy could see rather than
from the app log. It writes `frame-rating.json` next to `rating.json`; given two
runs of one task it asks which is better instead, and writes
`frame-comparison.json` with a signed delta.

The `agent-browser-critic` skill reviews a run one step at a time: the capture
before the batch, the page's result line, and the capture after. It writes
`step-reviews.json`, marking a missed turn `train: false` so the correction
that follows is the example and the miss stays only as context.

`scripts/run-suite.mjs` runs one adapter in an explicit, trainer-isolated data
root and writes a hash-bound pass-rate report. It installs each task's source,
launches and prompts fresh attempts, verifies every completed run, and never
rates a run. The suite files are in `scripts/suites/`.

The design document is `DESIGN.md`. The unit suites are in `Tests/`: run
`swift test --disable-automatic-resolution` and
`node --test Tests/TrainingEvaluationTests.mjs`. Neither needs a browser, a
model or a data directory; `Tests/README.md` says what each one covers.

The data directory is `.data/` in this
repository: git-ignored, holding environments, trajectories, adapters and the
app log. `scripts/run-app.sh` and `scripts/run-app-test.sh` point the app at
it, and the test skill defaults to it. The app falls back to
`~/Library/Application Support/agent-browser/` when nothing sets a data
directory.

## The window

The window shows the last frame the agent received and the session transcript.
It has no controls: the task arrives over the `Agent` CDP domain and everything
else is `settings.json`, so a person drives the app the same way the coding agent
does.

The transcript prints every entry the loop records, newest last, with the text
the entry carries rather than a summary: the system prompt, each turn's
reasoning, its output and tool calls, each tool result, and each capture's
caption and path. A request prints its sizes and only the messages that turn
added, so the window does not repeat the whole window once per turn — the earlier
messages are already in the transcript where they arrived. Startup failures and
the reply that ends a task appear as `session` lines.

## Protocols

A task runs under one action vocabulary, selected by `agentProtocol` in
`settings.json`, `--protocol desktop|mobile`, or `AGENT_BROWSER_PROTOCOL`. The
default is `desktop`, the grid-and-pointer contract described below.

`mobile` runs the `mobile_use` contract: a bare screenshot, absolute points in
a 999-square screen, and the tool call declared in the prompt rather than in a
tool spec. The vocabulary is carried by the system prompt, which is the
OpenMobile-2 snapshot's prompt verbatim, kept in
`Sources/AgentBrowserCore/Resources/MobilePrompt.txt` and read from the app
bundle; it declares the tool itself, so the runtime passes no separate tool
spec and the template renders the declaration once. Any model that follows the
prompt can drive it: `Qwen3.5-9B-4bit` completes `examples/accept-terms` under
this protocol with no adapter and no grid, while the snapshot the prompt came
from narrates its own training environment on the same page — the runs are in
that example's README. The screenshot is the bare composed page without the
grid or pointer, resized to 999 points on its longest edge; the model's
coordinates are read in a 999 by 999 screen and map proportionally to the
viewport, so a 16:9 page and a square one use the same normalized space. The
initial screenshot rides on the first user message, and every result's
screenshot rides on its tool message, because that is where the prompt says the
environment puts it; `StoredMessage.chatMessage` renders tool images inside the
tool response. The conversation window keeps an older tool message's text while
stripping only its image, and the task message is pinned so the initial
screenshot survives trimming and the task text is never dropped.

The eight actions map onto the UI events the engine delivers:

| `mobile_use` | delivered |
| --- | --- |
| `click` | pointer move, down and up at the mapped point |
| `long_press` | pointer down, hold for `time`, pointer up |
| `swipe` | pointer drag from `coordinate` to `coordinate2` |
| `type` | keyboard events, after the same focus check the desktop `type` uses |
| `answer` | recorded in the tool result; the task continues |
| `system_button` Back | `history.back()`, because the engine has no back input |
| `system_button` Home / Menu / Enter | the Home, Escape and Enter keys |
| `wait` | a wait of `time` seconds |
| `terminate` | closes the task `success` as finished or `failure` as stopped |

`answer` does not end a task: the prompt asks for `terminate` to close it. The
report is the terminate call's status, since that call carries no text.

The converted snapshot comes from `scripts/convert-model.sh`, which runs
mlx-vlm's converter over a local Hugging Face snapshot:

```bash
# Any local vision-language snapshot; the third argument is the bit width,
# or `none` for unquantized weights.
scripts/convert-model.sh "$HOME/Projects/Models/<snapshot>" \
  "$HOME/Projects/Models/<snapshot>-4bit" 4

AGENT_BROWSER_MODEL=$HOME/Projects/Models/<snapshot>-4bit \
AGENT_BROWSER_PROTOCOL=mobile \
  scripts/run-app-test.sh --cdp-full-access
```

## The pointer

The agent has one pointer, and it is the body it moves around the page. It has
a position in viewport points, it starts at the centre of the middle cell and
returns there at the start of every task so two runs of one task differ in the
model and nothing else, it survives between batches, and every capture shows it
as the cell that holds it:
tinted and outlined, with a dot at the exact point inside it. Actions address
the page two ways. The primary one names the cell — `{"type":"move","cell":"C3"}`
then `{"type":"click"}`, or `{"type":"click","cell":"C4"}` — which the base
model can already do. The secondary one steps whole cells from the pointer
(`{"type":"move","cells":{"x":2,"y":-1}}`) or nudges by points
(`{"type":"move","dx":8,"dy":-6}`); that is the counting skill training is for,
and the base model reads it as a position rather than a step, which is why it
replayed the same delta into the corner on run `20261129-143310-hello-E92F31`.

The overlay keeps the cell names in the corners and along the edges, because
naming a cell needs them, and the active cell is drawn over them. The result
reports the pointer in points (`pointer at (672, 390)`) and the focused
element.

Every `act` result ends with the pointer's point and with the page's own
account of the batch:

```
1 move C3: delivered
2 click at pointer: delivered
pointer at (160, 150)
press input#name, focus input#name value "Ada"
```

Keystrokes go to whatever has focus, so a `type` that follows no press is
refused before it runs: when a batch has delivered no `click`, the harness asks
the page whether the focused element takes text (`textarea`, a text-like
`input`, or `contentEditable`) and rejects the action otherwise, with
`focus <state> <name> takes no typing; press the field in this batch before you
type`. The rejection is terminal for the action, so the model reads it instead of
burning the turn on keystrokes that reached the page. The check does not fire
after a press in the same batch, where focus moves asynchronously, and it fails
open when the page cannot be read.
`press` is the element the last press landed on and `focus` the element that has
focus after the batch; both come from a listener the harness installs in the
page, because this engine does not expose `document.activeElement` or
implement `focus()` (the `:focus` style itself exists). A batch that pressed on nothing reads `press none`, and typing that
went nowhere keeps the value empty. The agent is told to finish from what the
page shows — the newest capture and this line — rather than from its own actions
having been delivered.

A batch that parses to no action still returns a capture, and its result names
what arrived and the shape that was expected, because a small model that gets
the arity wrong repeats the same call for every turn otherwise:

```
no valid actions: the call put type, cells at the top level instead of inside an actions array
```

## Turn cost

A task keeps a chat session between turns — the window grows by one tool result
and one capture — but the KV cache is rebuilt rather than extended, for the two
reasons below, so a turn pays for the whole prompt. Every turn writes one line to
the app log, which is the measurement to read before and after a change:

```
model turn prompt=2651 cached=0 generated=207 reused=false first=2.1s total=4.0s rate=114/s
```

`cached` is the part of the prompt the cache already held; a turn with
`cached=0` rebuilt the prompt cache. A task that outgrows the window, changes
adapter or starts over begins a new session and pays the full prefill again.
`rate` is the decode rate, `generated` over the turn's time less `first`, so a
snapshot's weight bytes can be compared without the prefill in the number: on
this task the 0.8B snapshot decodes at 76/s at 8 bits and 110-114/s at 4 bits;
with `MLX_QWEN_FOUR_GDN=0` the 8-bit snapshot reads 67-69/s on a 4-5k-token
prompt.

`maxTokens` in `settings.json` or `--max-tokens` on the launch sets what one turn
may generate, thinking block included; absent means 8192. An evaluation root
should set it near 1024: an action batch is a few hundred tokens, and a turn that
runs to 8192 spends minutes. A turn that spends the budget inside its
reason has nothing left for the call it was reasoning towards, and the run ends
there. The 0.8B snapshots do reach it: a base 0.8B turn wrote 14,675 characters
of reasoning, hit the limit and was generated again without thinking, which
costs a second generation on top of the first. A turn that may generate 8192
tokens takes up to about 110 s at the 4-bit snapshot's 77/s, so a task timeout
has to cover two of them.

Tasks also have persistent turn, action, batch, elapsed-time and repeated-state
budgets, set in `settings.json`. They stop a model that repeats a batch or
continues past the configured scope; `verify`'s `budget` check remains a score
signal rather than the safety boundary. An evaluation root wants them tight —
`maxTaskTurns` 12, `maxTaskSeconds` 240, `maxRepeatedStates` 2 — because a run
that wanders costs the whole suite rather than one sample.

Measured on the held-out form task with the 4B base: `prompt` 2846 → 3482 over
three turns, about 320 tokens a turn, `cached=0` and `reused=false` on every
turn, `first` 12.3 s → 17.6 s, 19–26 s a turn. A long run degrades: a turn at
4–5k tokens costs 40–80 s, so a 300 s task budget is about twelve turns.

`cached=0` because the library's append-only media rule is the only rule that can
accept a turn whose suffix carries a capture, and it requires the rendered prompt
to extend the cached tokens exactly. `Sources/AgentBrowserModel/Qwen35PreparedInputSplitting.swift`
supplies the carve that rule needs — Qwen3.5 has the Qwen VL prepared-input
layout, and its vision tower attends block-diagonally per image, so dropping a
cached image leaves the other items' features unchanged — but the rule declines
before the splitter is asked: the re-rendered transcript is not a token prefix of
the cache, because the cache holds the generated stream while the chat template
re-renders the assistant turn from its recorded thinking and tool calls. The
fallback rule cannot help either: `Qwen35.makeCache` returns `MambaCache` for the
24 linear-attention layers, `MambaCache` is not trimmable, so
`canTrimPromptCache` is false and any prefix divergence rebuilds the transcript.

`reused=false` is the capture window's doing: a session renders captures from its
own copy, so a window that dropped one would leave that image in the prompt
anyway. `ModelRuntime` records the image count of every message it hands the
session and starts a new one when the window changes those counts, which at
`recentCaptures: 1` is every turn. An older capture's message is dropped whole
rather than rewritten to say its image is gone; its caption, grid and result
line are already in the tool result above it.

`thinkingEnabled` (default false) primes the reasoning block. With it on, the 4B
generated 6,515 tokens in a single turn of the held-out form task and the small
snapshots restate their own result lines until the budget runs out, so a turn
that may think is a turn that may spend minutes saying nothing. Reasoning still
appears in the transcript whenever a model produces it.

## Training

The app trains a LoRA adapter from rated trajectories while no task runs. The
base snapshot is only read; a checkpoint is a few megabytes and lives beside
the trajectories, never in the model directory. The data directory is
git-ignored, so neither the weights nor the runs reach the repository.

| file | holds |
| --- | --- |
| `.data/adapters/<id>/adapters.safetensors` | the serving LoRA weights and their training step |
| `.data/adapters/<id>/training-checkpoint.safetensors` | serving weights plus Adam and RNG state for an exact resume |
| `.data/adapters/<id>/dataset/` | immutable frozen examples and capture bytes for the session |
| `.data/adapters/<id>/session.json` | the dataset hash, step shape, seed and optimizer settings used to resume |
| `.data/adapters/<id>/adapter_config.json` | fine-tune type, layers, rank, scale |
| `.data/adapters/<id>/manifest.json` | base model, parent, hyperparameters, status |
| `.data/adapters/state.json` | active and candidate adapter, ratings, preferences, step budget |
| `.data/adapters/experience.json` | versioned discovered, eligible, extracted, consumed and rejected records |

A run directory carries the evidence its rating is made from:

| file | holds |
| --- | --- |
| `trajectories/<run>/conversation.json` | the window, the turns, the captures |
| `trajectories/<run>/captures/step-<n>-<m>.png` | the page after each batch, with the grid and pointer |
| `trajectories/<run>/app-log.jsonl` | what the page itself recorded |
| `trajectories/<run>/verify.json` | the checks evaluated from that log, and their score |
| `trajectories/<run>/step-reviews.json` | the per-step critic's `landed` and `train` marks |
| `trajectories/<run>/rating.json` | the judged 0-100, the reason, and the check score it was made beside |
| `trajectories/<run>/frame-rating.json` | the blind 0-100 from the task and the first and last capture |
| `trajectories/<run>/frame-comparison.json` | the preference between this run and another of the same task, as a signed delta |
| `trajectories/<run>/run-identity.json` | immutable task, environment, adapter and source hashes |

Training is off unless `trainingEnabled` is true in the data directory's
`settings.json` or the app is started with `--training`. A session starts when
the trainer finds at least `trainingSessionExamples` new examples and no task
is running. One example is one step, and a session goes over its examples
`trainingPasses` times, so forty examples over three passes is 120 optimizer
updates from one verified set. `trainingLearningRate` sets the Adam step size;
when it is absent the session uses `1e-5`, and the manifest records the value
the session actually used. The per-step log line carries both the running mean
`loss=` and that step's `step_loss=`.

Examples are frozen before a session starts. A stable SHA-256 identifies the
ordered full example content, source rating/review versions, capture bytes,
model configuration, image dimension and tool schemas. `trainingBatchSize`
must remain `1`; another value disables the trainer with an explicit error
until real batch-gradient accumulation is implemented. Checkpoints preserve
Adam moments and MLX random state, and resume validates the exact dataset hash,
seed and learning rate before updating weights.

Two sources feed a session. A teacher run bootstraps the environment and its
rating never moves the candidate comparison. A model run that the coding agent
rates at 50 or higher is collected the same way, but promotion now comes only
from isolated test runs. Within a
run, `step-reviews.json` selects the assistant turns that are targets; a miss
the critic marks `train: false` is context for the correction that follows.
Dropping the teacher set therefore removes the bootstrap, not the
self-improvement arm: the trainer still watches model runs, promotes a
candidate when it beats the active adapter over `candidateEvaluationRuns` (or
by the mean of its paired preferences), and discards it otherwise.

A step's cost is the sequence the example presents: the system prompt, the
history and the captures. Training renders captures at the session's
`imageDimension` (768), not at their native size, and the app bounds MLX's
freed-buffer cache with `Memory.cacheLimit` (512 MiB) so a long session does not
retain a buffer for every shape it has seen. The window keeps one capture
(`recentCaptures`, default 1), so every example carries one image; raising the
count multiplies the image tokens of the prefill. Each step logs
`tokens= turn= images= active= cache= peak=`: `tokens` is the window, `turn`
the assistant turn the loss covers. The window is only prefilled, so `turn`,
not `tokens`, is what the backward pass holds.

The 4B teacher session on the fixed page: windows of 2788 to 3561 tokens with
turns of 166 to 217 positions, 17 to 19 seconds per step, peak 5143 MB
(`active` 2930 MB, `cache` at its 512 MB ceiling). The step forwards the turn
as one causal query against the prefilled context; on the training fixture
(one real turn repeated, 4 examples × 3 passes) the same step ran 12 steps in
183.9 s with a 4.8 GB peak and about 45% CPU, against 313.6 s, 7.6 GB and one
core in the Metal submit path when the turn was walked one token at a time.

The first 40-example session is also how the loss reads: the running mean fell
from 1.69 to 1.14, and per example the same turn position in each of the ten
runs fell
monotonically (first turn 1.69 to 1.02, fourth 1.18 to 0.87). Comparing the
same position across runs is what separates the loss moving from the examples
getting easier, since each run is the same page and task shape with another
name.

### Teacher runs

`scripts/teacher.mjs` records a run the coding agent drives itself. `start`
creates the task and opens the page; `act --file <batch.json>` submits one
batch of `actions`, a `note` and a `thinking` trace; `finish` closes the run.
The batch runs through the same `ActionPlayer`/`CaptureService` path as the
model's `act` tool, so every example is a real pointer position, a real result
line and a real capture. Nothing is fabricated from an earlier run. The page may
be well designed or deliberately awkward; the task is phrased the way a person
would ask it, and the run is useful when it reads the screen, observes the
result and adjusts.

The `thinking` text is the grounded reasoning the target learns: it reads the
capture and the previous result line, names the pointer's cell and the target's
cell, and states the next embodied step. The trainer renders the target
assistant turn through the same chat template and `BrowserPrompt.tools` the
session uses, so the model learns the XML function-call dialect it is asked for
and the `<think>` block before the call. A conversation records
`"teacher": true`, which keeps its rating out of the active/candidate
comparison while still supplying examples.

```bash
scripts/teacher.mjs start hello "Type Ada into the name field, tick the agree checkbox, then click Submit."
scripts/teacher.mjs act --file /tmp/batch.json
scripts/teacher.mjs finish "The page shows Hello Ada! ..."
.agents/skills/agent-browser-test/scripts/verify hello
.agents/skills/agent-browser-test/scripts/rate 100 "Every check passed from the page log."
```

### Compare two bases on one teacher set

The 2B/4B comparison holds the data constant: one teacher set on the fixed
hello page, generated once, copied into a second data directory with the
absolute `imagePaths` rewritten, and rated identically. Each directory keeps
its own `state.json`, `experience.json` and adapters, because a data directory
names one candidate. The set is asked in rotating paraphrases and every
environment requires the `language` check, so a run is evidence of grounded
language, not only of the right page state.

```bash
.data/grounded-4b/    # 10 teacher runs, 40 examples, trained on the 4B
.data/grounded-2b/    # the same runs, image paths rewritten, trained on the 2B
.data/compare-4b/     # the earlier single-phrasing round, kept with its checkpoint
```

Both use `trainingPasses: 3` and `trainingSessionExamples: 40` (120 steps),
`candidateAssignmentProbability: 0` so only `--adapter` chooses, and
`candidateEvaluationRuns: 99` so the promotion gate cannot discard a candidate
during the experiment. The checkpoints stay under
`.data/compare-<base>/adapters/<candidate-id>/`; they are data, not session
artifacts, and are not removed with a test run. A winner is carried into the
default store by copying its directory into `.data/adapters/` and naming it as
`active` in `.data/adapters/state.json`.

| base | candidate | hyperparameters |
| --- | --- | --- |
| Qwen3.5-4B-MLX-4bit | `candidate-1796275647` (grounded round) | rank 8, scale 2, lr 1e-5, 3 passes |
| Qwen3.5-4B-MLX-4bit | `candidate-1796273478` (earlier round, stopped) | rank 8, scale 2, lr 1e-5, 3 passes |

Held-out tasks (`hello-hedy`, `hello-ruth`, and a fresh copy of
`examples/hello/site`) are run three times per adapter with `--adapter`
pinned, and `verify` decides the pass rate. Before any adapter, the 4B base
passed `hello-hedy` 100% once (5 turns). The adapter runs and the 2B side are
the remaining work.

### Run a session

```bash
cd /Users/Gregory/Projects/oeuvre
cp .data/settings.training.json .data/settings.json   # session size and budget
scripts/build-app.sh                                  # after a source change
scripts/run-app-test.sh                               # outside the sandbox
```

A second terminal shows the progress:

```bash
tail -f .data/app.log        # trainer waiting|training|stopped|candidate ...
```

The trainer also stops on its data-directory budget
(`maxDataDirectoryMegabytes`, default 4096), so check `du -sm .data` before a
session: a scratch clone or a discarded experiment in there reads as
`stopped ... Data directory budget reached` rather than as a shortage of
examples.

The first step's `elapsed=` is measured from the start of the session and
includes Metal kernel compilation, so take the difference between two
`elapsed=` values as the cost of one example.

#### The corpus a session can use

A session admits a run only when the run carries a bound `run-identity.json`, a
passing required check, a rating of at least 50 and a complete
`step-reviews.json`, and the verifier, the rating and the review each name the
same run, attempt and identity hash. `prompt` and `scripts/teacher.mjs` write
the identity as the run ends, so only a run recorded under that contract can be
admitted: the trajectories already in `.data/trajectories/` have no identity
file, `verify` refuses a run without one, and those runs never reach a ledger
state beyond `discovered`. They are evidence about the base models, not a
corpus.

A corpus also carries the system prompt and the page it was collected on: the
window, the capture and the assistant turn are stored as rendered, so a change to
`BrowserPrompt.system` or to an example page's styling leaves the stored examples
showing a page and a prompt the app no longer produces. Collect a fresh teacher
set after such a change instead of training on the older bytes.

A new base starts from a new teacher set, which costs no generation:

```bash
scripts/build-app.sh                       # outside the sandbox
tail -f .data/app.log &                    # a second terminal
scripts/teacher-session.mjs --count 12     # stage, run, verify, review
```

`teacher-session` leaves each run unrated so the trainer stays idle until the
operator judges it. Rate a run with `--run` when the current-run pointer is on
another one:

```bash
.agents/skills/agent-browser-test/scripts/rate 90 "closed on the page's own confirmation" \
  --run .data/trajectories/<run>
```

Each teacher run contributes four assistant `act` turns and
`trainingSessionExamples` counts turns, so ten runs is the minimum for the
default forty and twelve leaves room for a turn the critic marks as context.

#### The 9B base

The training base is `Qwen3.5-9B-4bit` (5.6 GB, 32 layers, hidden size 4096,
affine 4-bit). The choice rests on what the smaller snapshots showed: at 0.8B
both adapters lost the call schema that their own bases kept, and a 4B base
passes `hello-hedy` 100% once with no adapter at all. The 9B is the next step up
in capacity, not a measured improvement. A LoRA adapter is valid only on the
base it was trained from, so the loop, the trainer and any evaluation of it
must load the same snapshot; `MLX_QWEN_FOUR_GDN=0`, set by
`scripts/run-app-test.sh`, is still required for adapter use.

The 9B base has no recorded session: no step cost, memory peak or decode rate.
The 4B session (windows of 2788–3561 tokens, turns of 166–217 positions) ran
17–19 s a step at a 5143 MB peak with `active` 2930 MB, and the 9B carries
about twice the weights and a wider hidden size, so expect materially more of
both on a 16 GB machine. The first session is therefore sized for one
observation rather than for a result: forty examples, three passes, a
checkpoint every ten steps, `candidateAssignmentProbability` at 0 so only the
base and a pinned adapter run, and the first two `elapsed=` lines read before
the rest of the session is planned.

### Run a fixture session

A change to the training step is checked on a handful of examples before a
real teacher set, in a data directory of its own:

```bash
node scripts/training-fixture.mjs            # writes .data/smoke-train/
AGENT_BROWSER_DATA_DIR=$PWD/.data/smoke-train \
  scripts/run-app-test.sh 2> /tmp/training-fixture-stderr.log
```

The fixture copies one real assistant turn — its window, its capture and its
`<think>` block plus tool call — once per example, so every step is the same
window and the same target. A step's `turn=` is then the whole cost of the
backward pass, the loss should come out finite and near the same value on
every step, and `peak=` should stay flat. The repetition is the only invented
part: its ratings record `"synthetic": true`, which keeps them out of the
active/candidate comparison, and an adapter it produces is a fixture artifact
rather than evidence about the model. `--count`, `--step` and `--source` size
the fixture; `--data-dir` puts it somewhere else.

### Evaluate the candidate

A finished session leaves its last checkpoint as the candidate, and a task
uses it while `candidateAssignmentProbability` is above zero.

```bash
.agents/skills/agent-browser-test/scripts/launch hello
.agents/skills/agent-browser-test/scripts/prompt \
  "Type Ada into the name field, tick the agree checkbox, then click Submit." --timeout 300
.agents/skills/agent-browser-test/scripts/verify hello
.agents/skills/agent-browser-test/scripts/cells \
  --expect C3=#name --expect D4=label.agree --expect B6=#submit
.agents/skills/agent-browser-test/scripts/rate 85 "Reason from the app log."
```

#### A paired evaluation

A candidate is judged only by trainer-isolated test runs. The evaluation data
directory must be separate from the trainer's root; `run-suite.mjs` enforces
that split, writes a cohort marker and binds every result to a fresh run,
environment and adapter hash. Run the same suite once for the baseline and once
for the candidate with a shared `--cohort-id`. The candidate adapter directory
must be copied unchanged into the isolated evaluation data root.

```bash
EVAL_ROOT="$PWD/.data/evaluation-v1"
COHORT="$(node -e 'console.log(require("node:crypto").randomUUID())')"
AGENT_BROWSER_DATA_DIR="$EVAL_ROOT" \
  node scripts/run-suite.mjs scripts/suites/heldout-v1.json \
  --adapter base --cohort-id "$COHORT" --suite-run-id baseline
AGENT_BROWSER_DATA_DIR="$EVAL_ROOT" \
  node scripts/run-suite.mjs scripts/suites/heldout-v1.json \
  --adapter <candidate id> --cohort-id "$COHORT" --suite-run-id candidate

# Choose two bound runs of the same task from the reports.
node .agents/skills/agent-browser-rate/scripts/prepare \
  "$CANDIDATE_RUN" --compare "$ACTIVE_RUN"
# run the command it prints, then
AGENT_BROWSER_PROMOTION_DATA_DIR="$PWD/.data" \
  node .agents/skills/agent-browser-rate/scripts/record \
  <answer file> --run "$CANDIDATE_RUN" --compare
```

`AGENT_BROWSER_PROMOTION_DATA_DIR` writes a hashed comparison import into the
active trainer store. The trainer validates both immutable run identities,
their cohort and adapter hashes, then counts each candidate success and
paired delta once. The candidate replaces the active adapter only after the
required number of pairs and a positive success and preference margin.

#### One run is one sample

The pointer returns to the middle cell at the start of every task, so two runs
of one task differ in the model and nothing else. They still differ: from that
same start on `hello-hedy`, the 4B base read the row-3 name box correctly in
`20261204-182324`, `20261204-182917` and `20261204-183450`, and built the whole
form onto the pointer's own cell — name at K7, agreement at K8, submit at K9 —
in `20261204-174949` and `20261204-174223`. One run per side is a coin toss. A
comparison is three runs per side, the same task text on both, and a pass rate.

### Stop a session

```bash
scripts/stop-app.sh          # or Cmd-Q; both wait for a step boundary
rm -rf .data/adapters/candidate-* .data/adapters/experience.json
```

The trainer consumes a trajectory the first time it collects it, so an
interrupted session leaves those examples marked in `experience.json` and no
session ever starts again until it is removed. The trajectories themselves
stay, so the examples are rebuilt on the next launch; nothing needs
generating twice.

### What the teacher data has to teach

Run `20261129-142446-hello-786C86` is the failure this data is aimed at. The
page was correct for the goal, the pointer counted exactly as asked, and the
model still failed:

- it moved one cell per turn — `(-5,-1)`, `(-3,-1)`, `(-1,-1)` — instead of
  counting once to the control;
- its first three batches moved without pressing, then it pressed without
  moving, five times at the same point;
- it stopped at `(32, 150)`, which was outside every control at the time, and
  kept clicking there;
- every result carried `focus none`, and it typed twice into nothing without
  reacting;
- it reported "Clicking the Submit button" while the pointer was in the empty
  margin, and never quoted the page.

Run `20261129-144243-hello-43FA33`, with cell names back as the vocabulary, went
back to four batches and reached two of the three controls — the agreement row
(`focus input#agree`) and the button (`#submit`) — and still failed, twice over:
it pressed the name field's *label* row, which this engine focuses only for
checkboxes, and it reported success by reading the error text off the page
("The form now shows 'Please enter a name' which indicates the submission was
processed"). So the habits above stand, and two more join them: press the
control's own box, not the text above it, and never report success from a page
that is asking for something.

So a teacher example has to show the habit, not just the endpoint:

1. one batch per sub-task: move, press and type together, then look;
2. one move that lands inside the control, preferably near its middle;
3. `focus none` in the result means the press hit nothing: move, then press;
4. never press twice at the same point without moving;
5. close from the page: quote what the page shows (`Hello Ada!`), never a
   restatement of the actions that were sent;
6. moving is not acting: a move changes nothing until a press follows it, so a
   batch that moves and then types must press in between. The result says so
   outright — `press none, focus none (the keys went nowhere)` — and run
   `20261129-145222-hello-DA3D0E` shows the base model doing it anyway.

### Known limits

- A 9B training step does not get through on this 16 GB machine. With the forty
  verified teacher examples frozen and the session started, the first MLX call
  failed with `[METAL] Command buffer execution failed: Caused GPU Timeout
  Error` at `step=0`; the retry trapped inside MLX's error handler at
  `LoRAContainer.init` (`MLX/ErrorHandler.swift:345`) and took the app down. The
  same corpus trains on `Qwen3.5-4B-MLX-4bit` at 17–19 s a step with a 5143 MB
  peak, so 9B is the first base whose step cost does not fit here. The window
  is text rather than image — one 768-pixel capture is about 730 of the 2.8–4.8k
  tokens — so shrinking captures is not the lever; the prefill and the wider
  backward pass are.
- The engine's helper processes can die in the middle of a session. A teacher
  set then fails at the next `Agent.startTask` with `navigation failed: failed
  to send navigate command: sending on a disconnected channel`, while the app
  stays up and keeps reporting the task as running (`trainer paused … Paused
  while an agent task runs`) with no helper in the process table. Restarting the
  app is the recovery; the app does not re-spawn the helpers or fail the task.
- The 9B base, on the held-out form task, pressed the agreement label, ticked
the box, never pressed the name field, typed into nothing (`press none, focus
current input#agree`), then submitted and read `press unknown, focus unknown
none ... (observation unavailable)` for the next two steps and looped. The
failure was aim and observation, not output shape: the batches were
well-formed and it retried after the page's complaint. This is the behaviour
the first 9B session trains against, at 47–104 s a turn with a full re-prefill
every turn.
- No session has been measured better than its base. The first paired campaign
  (`candidate-1796468806`, 120 steps on 40 teacher examples) returned two blind
  comparisons, both `clear` for base and both −10 points for the candidate, in a
  cohort where base completed the held-out form task in 6 turns (100%) and the
  candidate never completed it (0/2 at 25%, 2 and 8 turns). Both adapters fail
  the same way there: `move C3` then `type`, with nothing pressed, so the
  keystrokes reach the page and the field stays empty. Until a campaign returns a
  positive margin, a session is evidence that the training step runs, not that it
  improves the policy.
- The loss fits while the call schema breaks, so the next lever is the output
  contract rather than more steps. A grammar over the `act` batch, or a
  validate-and-repair retry, would stop a session from rewriting the shape it
  was meant to reinforce; another pass over the same forty examples is what
  broke it.
- Runs recorded before the identity contract cannot be migrated. They carry no
  `run-identity.json`, and `verify` refuses such a run, so the corpus is
  regenerated rather than re-verified: every record in the current ledger sits
  at `discovered`, and no example has reached `consumed` under these rules. A
  `rebind` command could hash an old run's own record and conversation and
  adopt it, and is deliberately absent: it would let an operator bless a run
  that was edited afterwards, which is what the identity binding exists to
  prevent.
- The task-local navigation veto has no end-to-end test. The policy rules are
  unit-tested on both sides of the ABI and the callback now returns a refusal,
  but no run has started on one site and followed a link into another under
  the same allowed root. Such a page is the test it needs: the link must be
  refused, the scope must stay on the starting site, and no observation from
  the second site may be accepted.
- The WebSocket listener of the CDP server is not authenticated; the token
  guards the custom `Agent.*` domain, and broad standard CDP is off unless
  `--cdp-full-access` is passed. Authenticating the transport itself — token or
  policy in the server, validated paths, no wildcard origin — is a formal-web
  change that also moves `formal-web.pin`.
- Cancellation and recovery, a resumed checkpoint that stops between the
  resumable and the serving write, a tampered admission, and a multi-frame
  regional capture are contracts with unit coverage and no reproduced run yet.
  The receipts, checkpoint state and hashes are in place, so each is a run away
  rather than a code change.
- Isolated paired promotion has not run end to end. The code path now binds
  both runs, the frozen cohort and imported comparison hashes, but this
  checkout still needs a completed multi-pair candidate evaluation. A pair
  costs two runs of one task, so
  `candidateEvaluationRuns` pairs is twice that many runs.
- The training set still comes from the fixed hello page. The agent has seen
  no crowded or misleading layout, and a policy trained here says nothing about
  how it behaves on one until recovery pages enter the set.
- Teacher tasks name the control and the value. Goal-only tasks (`Log in
  Grace`, `Find the cheapest plan`) are the next curriculum; they need outcome
  checks that accept several paths and a step critic that judges local
  progress against the goal.
- A recovery run must be paired with a correct run. Filtering the miss out of
  the targets leaves the correction's window starting after the miss, so the
  initial state has no example unless another run supplies it.
- A session updates one example at a time. `trainingBatchSize` values other
  than 1 are rejected explicitly; real gradient accumulation remains work.
- A task that starts mid-session stops the trainer at the step boundary; the
  session freezes its dataset and resumes with the saved Adam and RNG state.
- A GPU command-buffer timeout terminates the process inside a training step.
  The checkpoint written before it is what the next start resumes from.
- A model turn that adds a capture image re-prefills the whole window. The
  session keeps its KV cache, but Qwen35 has no `PreparedInputSplitting`, so
  mlx-swift-lm rebuilds on new media; `cached=` stays 0 and time to first token
  grows with the transcript. A Qwen35 media splitter would make turns after the
  first append-only.
- A click that lands on text produces pointer events with no element target in
  the page's trace, so a click on a label's words counts as a pointer miss in
  `verify` even though it toggled the control. Give a target text an id, or read
  the click as a hit only when the trace names an element.
- `getBoundingClientRect` returns a zero rect for every element in this engine,
  so `scripts/cells` reports no targets, and `element.focus()` leaves
  `document.activeElement` null. The engine's pointer press is the reliable
  account: press a cell centre in a teacher batch and read the `press`/`focus`
  result lines. The harness records those events itself rather than asking the
  page. These are `formal-web` gaps, not the harness's contract: fix them in
  the engine repository with an engine test, and delete the harness workaround
  once the engine provides the API. A workaround that remains is temporary and
  recorded here as such.
- `verify`'s `language` check reads the trajectory: every `act`'s thought and
  note must name the cell it moves to and the control the previous result line
  reported, and the final report must name the page's confirmation. A run that
  fails it cannot score a success or supply examples. Paraphrased tasks are in
  the teacher set; an absent-control task is the remaining data work.

- Fused GDN Qwen3.5 projections cannot serve LoRA adapters in this MLX
  snapshot. Loading one with the fusion enabled previously aborted in the
  first prefill on `[matmul] Last dimension of first input with shape (1,442,2048)
  must match second to last dimension of second input with shape (1024,8)` — a
  1024-wide thing meets a 2048-wide activation — and the process is gone before
  the first token. The only structural difference from the run that works is
  the Qwen3.5 GDN four-projection fusion: the model fuses `in_proj_qkv`, z, a
  and b into one physical quantized linear at load and keeps them as
  storage-sharing views (`Qwen35.swift`, `FusedQuantizedLinear.swift`), and the
  adapter replaces those views with `QLoRALinear` wrappers. Adapter training
  and the test skill now fail before model loading unless the process uses
  `MLX_QWEN_FOUR_GDN=0`; the app and test launcher set the unfused mode
  explicitly. The library fix still belongs in `mlx-swift-lm`.
- A 40-example session does not install the call grammar. Both 0.8B snapshots
  were trained on the same hello set — 10 rated teacher runs, 3 passes, 120
  steps — and neither ended with a usable batch shape.
  `Qwen3.5-0.8B-4bit` (loss 1.6133 → 0.8646, final `step_loss` 0.4439, 1.69 GB
  peak, about 9 s a step) started from a base that already put the action
  object one level too high and after the session blended the `act` and
  `capture` schemas: batches of `{cell, text}` entries with no `type`, plus a
  `capture` key inside `actions`, repeated unchanged for nine steps while the
  pointer stayed in K7. `Qwen3.5-0.8B-8bit` (loss 1.6354 → 0.8277, 2.05 GB peak,
  5.6 s a step) started from a base that emits a well-formed
  `move`/`type`/`click` batch and lost that shape: `{cell, text}` entries with
  the click and drag fields lifted to the top level, typing the page's own text
  ("Hedy", "agree to the greeting", "Submit") into A1..A6 while every result
  line said `press none, focus none`; its single press, late in the run, landed
  on `div#result`.
  On the same task in the same data directory the 8-bit base keeps the schema
  and aims each press at the page's title, C1, which reads `press h1`, and
  types into it without a caret; the adapter never moves the pointer at all. A
  session this size fits the loss; it does not fit the grammar, and the base
  snapshot keeps more of the call shape than either candidate does.
- The trainer pauses new sessions while a candidate is awaiting isolated
  evaluation. The import and paired promotion path needs a completed
  multi-pair campaign before its long-run behavior can be treated as evidence.

## Status

The app builds and the test skill is in place. The first launch, the model
warm-up and a full run need a session outside the sandbox: MLX builds its
Metal library on first use, and the engine's helper processes need their Mach
bootstrap environment. See formal-web's `AGENTS.md` for the sandbox note.
