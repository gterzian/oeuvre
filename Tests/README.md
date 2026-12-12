# Tests

Two suites, both runnable without a browser, a model or a data directory. They
check the contracts the loop and the trainer depend on, not a run's outcome; the
end-to-end checks are the skills in `.agents/skills/`.

- `AgentBrowserModelTrainingTests/` is the Swift test target declared in
  `Package.swift`. `BrowserContractTests.swift` covers the pointer, grid,
  navigation scope, budget and adapter contracts; `MobileContractTests.swift`
  covers the `mobile_use` argument reader, the 999-point map, and the
  screenshot-on-the-tool-message window rule; `TrainingTests.swift` covers
  dataset hashing, training target boundaries and the decision/prose span, and
  the Adam and MLX random state a resume restores; `PreparedInputSplittingTests.swift` covers the carve that
  decides whether a warm prompt cache can be extended, including every boundary
  it has to refuse.
- `TrainingEvaluationTests.mjs` covers the script side with the Node test
  runner: canonical hashing, pair and cohort binding, the held-out suite's task
  families, the suite runner's refusal of the trainer's primary root, the
  curriculum generator, oracle planner and train/held-out split, and the
  retention probes with the flow check's hallucination count.

```bash
swift test --disable-automatic-resolution
node --test Tests/TrainingEvaluationTests.mjs
```

The Swift suite links `Engine/target/release/libagent_browser_engine.a`, so
`scripts/setup.sh` has to have built the binding first. Add `--disable-sandbox`
when the tests run inside another sandbox, where SwiftPM cannot apply its own.

A test that touches an MLX array has to run on the CPU device
(`Device.withDefaultDevice(.init(.cpu))`): the first GPU operation builds a Metal
library, and a process inside another sandbox cannot write the frontend cache it
needs, so it traps with `Unable to build metal library from source`.
