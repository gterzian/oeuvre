# Agent Browser

An embodied browser use proof of concept: a small local model looks at a page
as an image, acts through pointer and keyboard input, and the app shows the
person the same frames. The harness is Swift with AppKit; formal-web is the
engine, and MLX Swift runs Qwen3.5-4B-MLX-4bit on the Mac.

## Build

The repository expects the formal-web clone beside it (`../formal-web`) and
the model snapshots in `../Models/`. `scripts/setup.sh` accepts that layout or
clones formal-web at `formal-web.pin` and applies `patches/formal-web.patch`.

```bash
scripts/setup.sh
scripts/build-app.sh
open "dist/Agent Browser.app"
```

The app needs `AGENT_BROWSER_MODEL` (a local snapshot directory) and
`AGENT_BROWSER_EXTENSIONS` (the directory holding `formal-web-content`,
`formal-web-net` and `formal-web-graphics`) when it runs outside the bundle.
`scripts/run-app.sh` fills both for the development layout.

## Run and test

The coding agent uses the `agent-browser-test` skill in
`.agents/skills/agent-browser-test/`. It writes a web app in the data
directory, launches it, prompts the browser agent, verifies the app's log and
rates the run. The CDP endpoint is off unless `--cdp-port` is passed; the test
skill starts a launch with it on.

The design document is `DESIGN.md`. The data directory is `.data/` in this
repository: git-ignored, holding environments, trajectories, adapters and the
app log. `scripts/run-app.sh` and `scripts/run-app-test.sh` point the app at
it, and the test skill defaults to it. The app falls back to
`~/Library/Application Support/agent-browser/` when nothing sets a data
directory.

## The pointer

The agent has one pointer, and it is the body it moves around the page. It has
a position in viewport points, it survives between batches, and every capture
draws it: a red crosshair with its cell name beside it. A batch can move it to
a cell (`{"type":"move","cell":"C3"}`), nudge it by points
(`{"type":"move","dx":8,"dy":-6}`), and then press where it is
(`{"type":"click"}` with no cell), so one turn both aims and acts and the
capture that comes back shows where it landed.

Every `act` result ends with the pointer's cell and point and with the focused
element, for example:

```
1 move C3: delivered
2 click at pointer: delivered
pointer at C3 (160, 150)
focus input#name value ""
```

That last line is how a batch that pressed on nothing, or typed into nothing,
becomes visible: `focus none` means the keyboard went nowhere. The agent is told
to finish from what the page shows — the newest capture, the pointer line and
the focus line — rather than from its own actions having been delivered.

## Training

The app trains a LoRA adapter from rated trajectories while no task runs. The
base snapshot is only read; a checkpoint is a few megabytes and lives beside
the trajectories, never in the model directory. The data directory is
git-ignored, so neither the weights nor the runs reach the repository.

| file | holds |
| --- | --- |
| `.data/adapters/<id>/adapters.safetensors` | the LoRA weights |
| `.data/adapters/<id>/checkpoint.json` | `{"step": N}` for those weights |
| `.data/adapters/<id>/adapter_config.json` | fine-tune type, layers, rank, scale |
| `.data/adapters/<id>/manifest.json` | base model, parent, hyperparameters, status |
| `.data/adapters/state.json` | active and candidate adapter, ratings, step budget |
| `.data/adapters/experience.json` | trajectories already turned into examples |

Training is off unless `trainingEnabled` is true in the data directory's
`settings.json` or the app is started with `--training`. A session starts when
the trainer finds at least `trainingSessionExamples` new examples and no task
is running. One example is one step.

### Synthetic teacher data

`scripts/generate-synthetic-data.mjs` writes teacher trajectories for the hello
form from one rated run: that run's captures, the correct action sequence in
place of what the source run did, and a `rating.json` marked
`"synthetic": true` so its rating stays out of adapter statistics. Each step
of the teacher sequence moves the pointer and presses where it is, and the
fabricated result lines carry the pointer and focus lines the harness now
produces, so what the model learns is the look, move, press, look loop rather
than a sequence of blind clicks. Each run is four examples, so the example
count is four times `--count`.

```bash
node scripts/generate-synthetic-data.mjs \
  --source .data/trajectories/<rated-run> \
  --data-dir .data \
  --count 10
```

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

The first step's `elapsed=` is measured from the start of the session and
includes Metal kernel compilation, so take the difference between two
`elapsed=` values as the cost of one example.

### Evaluate the candidate

A finished session leaves its last checkpoint as the candidate, and a task
uses it while `candidateAssignmentProbability` is above zero.

```bash
.agents/skills/agent-browser-test/scripts/launch hello
.agents/skills/agent-browser-test/scripts/prompt \
  "Type Ada into the name field, tick the agree checkbox, then click Submit." --timeout 300
.agents/skills/agent-browser-test/scripts/verify hello
.agents/skills/agent-browser-test/scripts/cells \
  --expect C3=name --expect C4=agree --expect B5=submit
.agents/skills/agent-browser-test/scripts/rate 85 "Reason from the app log."
```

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

- A session is one pass over the examples, one at a time: 40 examples is 40
  sequential steps, and no batching.
- The chat template always appends a generation prompt, so an example that ends
  with the assistant turn is rendered with `<|im_start|>assistant\n<think>\n`
  after its last `<|im_end|>\n`. The loss covers those trailing tokens: the
  example ends by asking for a next turn rather than with the reply.
- A task that starts mid-session stops the trainer at the step boundary and
  the session is not continued afterwards; the checkpoint it wrote is not
  promoted to candidate.
- A click that lands on text produces pointer events with no element target in
  the page's trace, so a click on a label's words counts as a pointer miss in
  `verify` even though it toggled the control. Give a target text an id, or read
  the click as a hit only when the trace names an element.
- `scripts/cells` reports elements by `getBoundingClientRect`, and this engine
  reports the wrong `y` for `<input>` and `<button>` (it lays them out with
  `display: inline`): on the hello page it puts the name input in row 2 and the
  button in row 2, while the painted page and the pointer hit test put them in
  rows 3 and 5. The tool needs to hit-test with a pointer event before its
  answers can be trusted for those elements.

## Status

The app builds and the test skill is in place. The first launch, the model
warm-up and a full run need a session outside the sandbox: MLX builds its
Metal library on first use, and the formal-web helper processes need their
Mach bootstrap environment. See `formal-web/AGENTS.md` for the sandbox note.
