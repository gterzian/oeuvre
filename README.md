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
scripts/build-app.sh            # SWIFT_BUILD_FLAGS=--disable-sandbox inside a sandbox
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

## Protocol

A task runs under one action vocabulary: `mobile_use`, declared by the system
prompt itself. The prompt is the OpenMobile-2 snapshot's text verbatim, kept in
`Sources/AgentBrowserCore/Resources/MobilePrompt.txt` and read from the app
bundle; because it declares the tool, the runtime passes no separate tool spec
and the template renders the declaration once. There is no protocol setting,
no `--protocol` flag and no grid: the model receives the bare composed page,
resized to 999 points on its longest edge, and names absolute points in a 999
by 999 screen. `MobileActionParser` maps those points proportionally onto the
1280 by 720 viewport, so a 16:9 page and a square one use the same normalized
space. `Qwen3.5-9B-4bit` completes `examples/accept-terms` under this contract
with no adapter.

The initial screenshot rides on the first user message, and every result's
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
| `swipe` | pointer drag from `coordinate` to `coordinate2`; when the drag did not move the document, the same gesture turns into a wheel event so a page taller than the viewport can be reached |
| `type` | keyboard events, after the focus check below |
| `answer` | recorded in the tool result; the task continues |
| `critique` | ends a review run with design feedback; it is not a failed task |
| `system_button` Back | `history.back()`, because the engine has no back input |
| `system_button` Home / Menu / Enter | the Home, Escape and Enter keys |
| `wait` | a wait of `time` seconds |
| `terminate` | closes the task `success` as finished or `failure` as stopped |

`answer` does not end a task: the prompt asks for `terminate` to close it. The
report is the terminate call's status, since that call carries no text.

Keystrokes go to whatever has focus, so a `type` that follows no press is
refused before it runs: when a call has delivered no `click`, the harness asks
the page whether the focused element takes text (`textarea`, a text-like
`input`, or `contentEditable`) and rejects the action otherwise, with
`focus <state> <name> takes no typing; press the field before you type`. The
rejection is terminal for the action, so the model reads it instead of burning
a turn on keystrokes that reached the page. `press` is the element the last
press landed on and `focus` the element that has focus after the call; both
come from a listener the harness installs in the page, because this engine does
not expose `document.activeElement` or implement `focus()` (the `:focus` style
itself exists). The agent is told to finish from what the page shows — the
newest screenshot and the result line — rather than from its own actions having
been delivered.

The converted snapshot comes from `scripts/convert-model.sh`, which runs
mlx-vlm's converter over a local Hugging Face snapshot:

```bash
# Any local vision-language snapshot; the third argument is the bit width,
# or `none` for unquantized weights.
scripts/convert-model.sh "$HOME/Projects/Models/<snapshot>" \
  "$HOME/Projects/Models/<snapshot>-4bit" 4

AGENT_BROWSER_MODEL=$HOME/Projects/Models/<snapshot>-4bit \
  scripts/run-app-test.sh --cdp-full-access
```

## Page review

A page can be run in review mode: the mobile prompt gains a short section that
asks the model to judge the page before acting. If the next step is not obvious
— an unlabelled control, two equally likely choices, a required control hidden
or disabled without a visible reason, an ambiguous confirmation — the model
calls `mobile_use` with `action: "critique"` and a concrete review instead of
guessing. The run ends `reviewed`, not `stopped` or `failed`, and its reply is
written to `review.json` beside the environment. That is a completed review,
not a task failure, and the coding agent uses the text to revise the page.

`scripts/curriculum/review.mjs <environment>` runs this review for a generated
page, or for a hand-written page with `--task`. It writes the run, the review
and a ledger entry. A verdict of `clear` means the model completed the task and
the page's own goal check passed; `revise` carries the critique; `failed` means
the model ended without either. Training data is admitted only after a
generated page's review is `clear`, so a page that confuses the agent is
revised before its runs can teach anything.

The first 9B review on a deliberately ambiguous page did not use the escape
hatch: it typed into a field labelled "Value", pressed one of two identical
"Continue" buttons and reported success; the review recorded `failed`, not
`revise`. The action parses and the review prompt declares it, so the behaviour
is trainable, but no run has yet produced a critique.

The loop is:

1. the coding agent writes a page and a task;
2. `review.mjs` asks the model to review and complete it;
3. `revise` is feedback, not a loss — edit the page and run the review again;
4. once `clear`, the oracle and model runs on that page can supply examples;
5. `propose.mjs` mutates pages near the model's 50% band, and the same review
   gate applies to each proposal.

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
rather than rewritten to say its image is gone; its caption and result line are
already in the tool result above it.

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
| `trajectories/<run>/captures/step-<n>-<m>.png` | the bare page after each batch |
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

### Oracle demonstrations

`scripts/curriculum/oracle.mjs` records a run for a generated page. It reads
the page's `curriculum.json`, measures each control with
`getBoundingClientRect()`, and submits one `mobile_use` call per step through
the same `Agent.act` path a model turn uses. Every example is a real pointer
position, result line and capture; nothing is fabricated from an earlier run.
The assistant text is `Thought: ...` followed by the call, matching the mobile
prompt, and it names the control's visible label and where it is drawn rather
than its id or coordinates. The run ends with `terminate` and is verified,
reviewed and rated automatically, so it enters the trainer as a teacher run.

`scripts/curriculum/` generates the pages, keeps the train and held-out
families apart, and proposes mutations of pages the model only sometimes
solves. Its `README.md` owns the commands and the split. A demonstration set is
therefore reproducible from a seed:

```bash
node scripts/curriculum/generate.mjs --seed 101 --count 4 --split train
node scripts/curriculum/oracle.mjs curriculum-101-0
```

### What a demonstration has to show

1. one action per step: press the control, then type in the next step;
2. a click whose point is inside the control, near its middle;
3. `press none` in the result means the press hit nothing: move and press
   again before typing;
4. never press twice at the same point without reading the result;
5. close from the page: name what the page shows, then call `terminate`;
6. a thought that names the visible control and its position, so the target
   teaches grounded language rather than a restatement of the task.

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
`MobilePrompt.txt` or to an example page's styling leaves the stored examples
showing a page and a prompt the app no longer produces. Collect a fresh teacher
set after such a change instead of training on the older bytes.

A new base starts from a new teacher set, which costs no generation:

```bash
SWIFT_BUILD_FLAGS=--disable-sandbox scripts/build-app.sh   # inside a sandbox
tail -f .data/app.log &                    # a second terminal
node scripts/curriculum/generate.mjs --seed 101 --count 4 --split train
for name in $(ls .data/environments); do
  node scripts/curriculum/oracle.mjs "$name"
done
```

Each oracle run is verified, reviewed and rated 95, so the trainer collects it
without an operator in the loop. `trainingSessionExamples` counts assistant
turns, and a form takes five: click, type, tick, submit, terminate.

#### The 9B base

The training base is `Qwen3.5-9B-4bit` (5.6 GB, 32 layers, hidden size 4096,
affine 4-bit). The choice rests on what the smaller snapshots showed: at 0.8B
both adapters lost the call schema that their own bases kept, and a 4B base
passed a hand-written form once with no adapter at all. The 9B is the next step up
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

Each task starts from the same page, so two runs of one task differ in the
model and nothing else. They still differ: the 9B base completed the generated
form, choice and dialog pages on its first attempt, reached the below-fold form
after two swipes, and then pressed submit three times after the confirmation;
the same snapshot has also missed a hand-written field entirely. One run per
side is a coin toss, so a comparison is three runs per side with the same task
text and a pass rate.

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
- A training run started directly in the coding agent's sandbox fails at its
  first MLX call with `Unable to build metal library from source` and
  `unable to open output file .../com.apple.metalfe/monolithic_metal.pcm:
  Operation not permitted`. Inference can still run because its kernels are
  already built; the training step asks the Metal compiler service for a
  variant the sandbox cannot cache. Start the app outside the sandbox for a
  session. The corpus and its prefix check pass before this point: the failure
  is the compiler cache, not the example rendering.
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
- The first mixed curriculum session has not produced a trained adapter on this
  machine: its 28 oracle examples passed admission and rendered, and the run
  stopped at the sandbox's Metal cache. A session started outside the sandbox
  is the next measurement.
- The generated pages are still small forms, choices, dialogs and one
  below-fold layout. A policy trained here has not met a crowded list, a menu,
  a canvas or a page whose confirmation is the only evidence; the held-out
  families are a guard, not a curriculum.
- The review action is not yet part of the policy's behaviour. On a page with a
  vague "Value" field, two identical "Continue" buttons and no visible required
  control, the 9B base guessed, submitted and reported success; it never called
  `critique`. The harness and prompt support the action, so the next curriculum
  work is to demonstrate critiques and train on them.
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
- `getBoundingClientRect` now returns the layout rectangle, including the
  per-line fragments of a non-atomic inline element, after a style and layout
  flush. The pin names the engine revision that carries the fix, and
  `tests/formal/tests/get-bounding-client-rect.html` covers parsed, mutated,
  inserted, detached and hidden elements. `document.elementFromPoint` and
  `element.focus()` are still missing; the harness keeps its page-side press
  and focus observer, and `scripts/cells` keeps its smallest-containing-rect
  hit test.
- `verify`'s `language` check has two shapes. A desktop `act` batch must name
  the cell it moves to and the control the previous result line reported; a
  `mobile_use` thought is checked against the visible labels an environment
  declares in `test.json`, and a generated page does not require the check.
  The final report rule still reads a desktop run; a mobile run closes with
  `terminate`, which carries no text.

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
- The trainer pauses new sessions while a candidate is awaiting isolated
  evaluation. The import and paired promotion path needs a completed
  multi-pair campaign before its long-run behavior can be treated as evidence.

## Status

The app builds and the test skill is in place. The first launch, the model
warm-up and a full run need a session outside the sandbox: MLX builds its
Metal library on first use, and the engine's helper processes need their Mach
bootstrap environment. See formal-web's `AGENTS.md` for the sandbox note.
