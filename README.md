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

The base 9B review on a deliberately ambiguous page did not use the escape
hatch: it typed into a field labelled "Value", pressed one of two identical
"Continue" buttons and reported success; the review recorded `failed`, not
`revise`. The action parses and the review prompt declares it, so the behaviour
is trainable; nine scripted critique demonstrations were recorded and the first
mixed adapter still produced none on held-out pages (see below).

A critique currently ends the run. The intended contract makes it a report
that rides alongside the task — recorded, non-terminal, several per run — with
a decline reserved for irreversible or misleading outcomes and always carrying
a reason. `DESIGN.md` states the change, the three outcomes, and the evidence
that produced it.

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
snapshot's weight cost can be compared without the prefill in the number.

`maxTokens` in `settings.json` or `--max-tokens` on the launch sets what one turn
may generate, thinking block included; absent means 8192. An evaluation root
should set it near 1024: an action batch is a few hundred tokens, and a turn that
runs to 8192 spends minutes. A turn that spends the budget inside its
reason has nothing left for the call it was reasoning towards, and the run ends
there. A turn that spends the budget in its reason can be generated again
without thinking, which costs a second generation. A task timeout has to cover
that possibility.

Tasks also have persistent turn, action, batch, elapsed-time and repeated-state
budgets, set in `settings.json`. They stop a model that repeats a batch or
continues past the configured scope; `verify`'s `budget` check remains a score
signal rather than the safety boundary. An evaluation root wants them tight —
`maxTaskTurns` 12, `maxTaskSeconds` 240, `maxRepeatedStates` 2 — because a run
that wanders costs the whole suite rather than one sample.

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

`thinkingEnabled` (default false) primes the reasoning block. With it on, a
turn may spend minutes restating its own result lines, so a turn that may think
is a turn that may spend the whole generation budget saying nothing. Reasoning
still appears in the transcript whenever a model produces it.

## Open-ended training

The target is a "don't make me think" GUI agent: it completes a task when the
page makes the next step obvious, and it reviews the page instead of guessing
when it does not. A critique is a successful review; completing a task on an
unclear page is not.

Pages are classified by their review:

- `clear` — the page makes the next step obvious and the model completed the
  task. Only clear pages may supply completion examples.
- `revise` — the review found a clarity problem and carries a concrete
  critique. A revise page may supply critique examples, never completion
  examples.
- held-out — generated dialog/login pages with the split/wide layouts, plus
  hand-written pages. Never training data.

### The loop

1. The coding agent writes a page and task, by generator or by hand.
2. `review.mjs` runs the page in review mode. The model either completes it or
   calls `mobile_use action=critique`.
3. A `revise` verdict is feedback, not a loss: edit the page or the generator
   spec, then review again. A `clear` verdict makes the page eligible for
   completion demonstrations.
4. Run the base model on clear pages 3–5 times. Keep the pages whose pass rate
   is strictly between 0 and 1; always-solved pages are format repetition and
   never-solved pages give no partial signal.
5. `oracle.mjs` records completion demonstrations on clear mid-band pages.
   `critique.mjs` records scripted critique demonstrations on unclear pages.
6. Train one adapter on both targets: completion turns from clear pages,
   critique turns from unclear pages. Never train a completion turn from a
   revise page.
7. Evaluate base and candidate on held-out clear pages, hand-written clear
   pages, unclear pages and risk-flagged pages, with more runs per arm than
   Round 0 used. Completion, defect reporting and justified decline are
   reported and promoted separately of each other, and each together with the
   retention probes that keep the agent general.
8. Use the adapter that won defect reporting as the reviewer for the next set
   of pages — the base policy until an adapter wins it. Its critiques drive the
   revisions; a page revised from a critique sits near the edge of what the
   policy handles, which is where the mid-band pages come from. `propose.mjs`
   mutates mid-band pages; repeat.

### Data

One data directory per round, for example `.data/open-ended-1`. It holds the
environments, the review files, the demonstrations, the experience ledger and
the candidate adapter. Keep each round separate; do not continue an old static
run.

Each environment carries:

- `site/`, `test.json`, and optionally `curriculum.json`;
- `review.json` with `verdict` (`clear`, `revise`, `failed`) and `critique`;
- run directories under `trajectories/` with `conversation.json`, captures,
  `verify.json`, `step-reviews.json`, `rating.json` and `run-identity.json`.

A run enters training only with a bound identity, a passing required check, a
rating of at least 50, a complete step review, and the page's review class
matching its target: completion from `clear`, critique from `revise`. That
split holds while a critique ends the run; under the pending protocol a doable
unclear page yields both, because its run completes and reports (`DESIGN.md`).

### Training mechanics

The trainer freezes a session's examples before it starts. One example is one
assistant turn: the window is prefilled as context and the loss covers only
that turn. A session hashes its dataset, records the seed, optimizer and step
shape, and resumes only when they match.

The base snapshot is read only. A LoRA adapter is a few megabytes beside the
trajectories. `trainingBatchSize` remains 1 until real gradient accumulation
lands. Training must run outside the coding agent's sandbox because the Metal
compiler cache cannot be written there.

### Promotion

Promotion is from isolated test runs only. A candidate must beat the active
adapter over the configured paired runs, on held-out families and hand-written
pages the generator never produced. One run is one sample: compare several
runs per side and a pass rate.

## Status

The app builds and the mobile protocol runs. Round 0 of the open-ended loop is
complete: a page bank, review, difficulty measurement, completion and critique
demonstrations, one mixed training session, and an isolated paired evaluation.

The first adapter completed 3 of 6 held-out completion runs against 2 of 6 for
base, and produced no critiques (0 of 4, as base). It was not promoted; base
remains the active policy and the adapter is kept as an extra baseline. The
critique turn's loss never fell below 1.2 nats, so the demonstrations were not
fit — a fit experiment on the frozen Round 0 data comes before any new pages,
and the protocol change in `DESIGN.md` comes before the next demonstration set.
See `scripts/curriculum/README.md` for the commands and the measurements.

The agent is meant to stay a general UI agent, so breadth is a measured row
rather than an assumption: a fixed probe set of simple and unfamiliar screens
runs against base and every candidate, and a capability is only promoted with
retention. `DESIGN.md` records the mechanisms and what a probe measures;
`scripts/suites/retention-1.json` holds the probe set, its base numbers go into
`retention-reference.json` beside it, and `scripts/curriculum/README.md` owns
the commands.
