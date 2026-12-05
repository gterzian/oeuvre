# Scripts

- `setup.sh` checks that formal-web is a clean checkout at the revision in
  `formal-web.pin`, builds the three helper executables and the binding crate,
  and installs the CDP client's `ws` dependency in the formal-web clone.
- `build-app.sh` builds the Swift app and assembles `dist/Agent Browser.app`,
  including the helper executables and the MLX resource bundles.
- `run-app.sh` runs the development bundle with the model and extension
  directories filled in.
- `stop-app.sh` stops every known Agent Browser binary so a test run starts
  from one instance.
- `smoke-test.sh` installs `examples/hello` into the data directory, stops any
  old app, and runs one inference task through `launch`, `prompt` and
  `verify`. It does not enable training.
- `training-fixture.mjs` writes a scratch data directory whose trajectories are
  copies of one real assistant turn, so a change to the training step can be
  exercised on a few examples before a teacher set. Every step then presents
  the same window and target, which makes the loss and `peak=` comparable
  across steps; its ratings record `"synthetic": true` and it never writes
  into the pool a real session trains from.
- `teacher-session.mjs` drives `teacher.mjs` over a list of names: it stages one
  environment per name, runs the same four batches through the app, quotes each
  step's real result line into the next step's thinking, verifies the run and
  leaves it unrated so nothing trains until an operator rates it. The task is
  asked in rotating paraphrases, so the set carries more than one instruction
  shape, and the environment's checks include the required `language` check.
  The name list and batch texts live in the script; `--count` and
  `--start-index` pick the slice.
- `teacher-recovery.mjs` stages one run that presses a cell outside the name
  field, quotes the page's miss line, then moves to the control and completes
  the form. It verifies and rates the run. The miss stays in the trajectory as
  context; `verify` writes the step review and the critic marks it
  `train: false`, so the correction is the example.
- `run-suite.mjs` requires a separate, trainer-disabled data directory. It
  binds every attempt to an immutable run identity, verifies each completed
  run and writes an incremental report and cohort manifest. It never rates a
  run and rejects the trainer's primary `.data/` root. `heldout-v1.json`
  covers form, credential and search task families.
- `teacher.mjs` records a teacher run through the app's `Agent` domain. `start`
  creates the task, `act --file <batch.json>` submits one batch of `actions`,
  a `note` and a grounded `thinking` trace through the same pointer, result-line
  and capture path the model uses, and `finish` closes the run. The examples
  are real observations, so the trainer learns the harness's own formats.

## Suites

A suite is a list of environments and tasks run for one adapter. Use an
isolated root whose `settings.json` has training disabled:

```bash
AGENT_BROWSER_DATA_DIR=$PWD/.data/evaluation-v1 \
  node scripts/run-suite.mjs scripts/suites/heldout-v1.json --adapter base
```

The runner installs each task's `source`, writes its `test.json`, runs
`launch`, `prompt` and `verify` for every attempt, and writes a
`suite-<name>-<adapter>-<suite-run-id>.json` report under the data directory.
Each attempt, report and final cohort records run, environment, task and
adapter hashes. Manual rating is refused for trainer-isolated runs.
