# Scripts

- `setup.sh` ensures formal-web exists at the pin, applies the patch, builds
  the three helper executables and the binding crate, and installs the CDP
  client's `ws` dependency in the formal-web clone.
- `build-app.sh` builds the Swift app and assembles `dist/Agent Browser.app`,
  including the helper executables and the MLX resource bundles.
- `run-app.sh` runs the development bundle with the model and extension
  directories filled in.
- `stop-app.sh` stops every known Agent Browser binary so a test run starts
  from one instance.
- `smoke-test.sh` installs `examples/hello` into the data directory, stops any
  old app, and runs one inference task through `launch`, `prompt` and
  `verify`. It does not enable training.
- `generate-synthetic-data.mjs` writes teacher trajectories for the hello form
  from one rated run: the run's captures, the correct action sequence in place
  of what the source run did. It writes `rating.json` marked
  `"synthetic": true`, which the trainer uses to keep the rating out of an
  adapter's evaluation statistics. Its result lines carry the same pointer,
  press and focus lines the harness emits, so the teacher text matches what the
  model will see. It emits four examples per run, so pick a `--count` whose
  product with four is what the session should take steps on.
