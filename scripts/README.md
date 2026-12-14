# Scripts

- `setup.sh` reads the revision in `formal-web.pin`, checks that
  `Engine/Cargo.toml` depends on that same revision, builds the binding crate
  and installs the three helper executables from it into `.build/formal-web/`.
  It needs the network the first time and nothing else: there is no local
  formal-web checkout to keep clean or to patch.
- `convert-model.sh` converts a local Hugging Face vision-language snapshot to
  an MLX snapshot the app loads; it takes the source and the destination as its
  first two arguments. It keeps its mlx-vlm environment in
  `.build/mlx-vlm-venv`, refuses to overwrite an existing destination, and
  never writes into the source. The third argument is the bit width: `4` by
  default, `8`, or `none` for unquantized bf16 weights. A bf16 9B snapshot is
  18 GB of weights, which does not fit the 16 GB machine this repository is
  developed on; conversion still works, but the app cannot load it there. The
  source snapshot is read only.
- `build-app.sh` builds the Swift app and assembles `dist/Agent Browser.app`,
  including the helper executables and the MLX resource bundles. It stops every
  running app first: the bundle it deletes is the one a live process is
  executing, and the app must be relaunched after a build. Set
  `SWIFT_BUILD_FLAGS=--disable-sandbox` when the build runs inside another
  sandbox, where SwiftPM cannot apply its own.
- `run-app.sh` runs the development bundle with the model and extension
  directories filled in.
- `run-app-test.sh` runs the bundle outside the coding agent's sandbox, which
  MLX needs for its Metal kernels. It opens in `.data/session` with training
  off unless `AGENT_BROWSER_DATA_DIR` names another root; the root it opens in
  is only a starting point, since the skills ask the running app to move with
  `Agent.setDataDirectory`. It also sets `AGENT_BROWSER_ALLOWED_FILE_ROOTS` to
  the repository's `.data`, because the engine builds its file-navigation
  policy at start and a root the app moves to has to be reachable without
  restarting the engine.
- `stop-app.sh` stops every known Agent Browser binary so a test run starts
  from one instance.
- `smoke-test.sh` installs `examples/hello` into the data directory, stops any
  old app, and runs one inference task through `launch`, `prompt` and
  `verify`. It does not enable training, and it pins the smallest snapshot
  (Qwen3.5-2B-6bit) on purpose: it checks the harness, and the training base
  costs minutes a turn.
- `training-fixture.mjs` writes a scratch data directory whose trajectories are
  copies of one real assistant turn, so a change to the training step can be
  exercised on a few examples before a teacher set. Every step then presents
  the same window and target, which makes the loss and `peak=` comparable
  across steps. The copied turn has to continue the session's generation
  prompt: the settings' `thinkingEnabled` decides whether the template opens a
  `<think>` block, so the fixture takes a target matching that flag and refuses
  a source whose target does not. Its ratings record `"synthetic": true` and it
  never writes into the pool a real session trains from.
- `run-suite.mjs` requires a separate, trainer-disabled data directory. It
  binds every attempt to an immutable run identity, publishes the cohort
  manifest as each run earns an identity — `verify --strict` checks a run's
  membership, so a cohort written only after the last task would refuse every
  run in it — and verifies each completed run, writing an incremental report. It
  never rates a run and rejects the trainer's primary `.data/` root.
  `heldout-v1.json` covers form, credential and search task families; a suite for
  one family can live in the data directory, where both legs of a comparison can
  read it.
  A task installs its page from a repository `source` or from `environmentsFrom`,
  a completed round's `environments/` directory, so a generated held-out page is
  evaluated where it was authored. A task with `"mode": "review"` runs the page
  in review mode; the report counts completion on the completion tasks,
  critiques on the unclear review tasks and false critiques on the clear review
  tasks, and each run records its verdict, critique text and page hash. A task
  may name a `probe` instead of a source: `curriculum/probes.mjs` writes the
  page, and the run's hallucinations and turns are compared with
  `scripts/suites/retention-reference.json` as a separate retention row. A task
  that installs the `snapshot` probe names the saved page it installs
  (`"snapshot": "scripts/curriculum/snapshot"`), so the page is part of the
  suite hash and a suite that names none fails instead of skipping the probe.
- `fit-sweep.mjs` prepares one fit-experiment root: it copies the frozen Round 0
  dataset into a fresh data directory, sets `trainingDataset` and the
  `trainingRank`, `trainingLearningRate`, `trainingPasses` and
  `trainingCritiqueOversample` under test, then prints the launch command. The
  render configuration is part of a frozen example's content hash, so it keeps
  `thinkingEnabled: false`, matching the frozen Round 0 set; a dataset that
  carries reasoning is frozen by a session that runs with the block open. One
  root per setting; a trained root holds a candidate and is never reused.
- `teacher.mjs` records a teacher run through the app's `Agent` domain.
  `start` creates the task, `act --file <call.json>` submits one `act` call
  with its grounded reasoning through the same pointer, result-line and capture
  path the model uses, and an `act` that ends the task (a `finish`) writes the
  record and run identity in place of a separate `finish`. A teacher run is
  rated like any other before the trainer admits it. The examples are real
  observations, so the trainer learns the harness's own formats.
- `curriculum/` generates seeded pages, demonstrates them with a scripted
  oracle and proposes mutations of the pages the model only sometimes solves.
  Its `README.md` owns the commands, the train/held-out split and the
  scrolling rule.

## Suites

A suite is a list of environments and tasks run for one adapter. Use an
isolated root whose `settings.json` has training disabled. The scripts ask a
running app to work in `AGENT_BROWSER_DATA_DIR` over `Agent.setDataDirectory`
instead of requiring a relaunch; the app refuses while a task runs or a
training step is in flight, and it moves its `cdp-auth.json` to the new root,
which is where the scripts look next.

```bash
AGENT_BROWSER_DATA_DIR=$PWD/.data/evaluation-v1 \
  node scripts/run-suite.mjs scripts/suites/heldout-v1.json --adapter base
```

The runner installs each task's page, writes its `test.json`, runs `launch`,
`prompt` and `verify` for every attempt, and writes a
`suite-<name>-<adapter>-<suite-run-id>.json` report under the data directory.
Each attempt, report and final cohort records run, environment, task and
adapter hashes. Manual rating is refused for trainer-isolated runs.

`scripts/suites/open-ended-1.json` evaluates a round: completion tasks on
held-out clear pages, review tasks on unclear pages and review tasks on clear
pages for the false-critique count.

```bash
AGENT_BROWSER_DATA_DIR=$PWD/.data/eval-open-ended-1 \
  node scripts/run-suite.mjs scripts/suites/open-ended-1.json --adapter base --runs 2
```

`scripts/suites/retention-1.json` is the breadth guard: it installs the six
probes from `curriculum/probes.mjs` and compares them with the base numbers in
`retention-reference.json`. A probe fails when its pass rate falls below base,
when a run times out, or when a run's turns or hallucinations exceed the base
maxima. A timed-out run reports no turn count, so the timeout is checked
separately rather than read from the turn threshold. Its commands are in
`curriculum/README.md`.
