# Sources

- `CEngine/` is the C header and module map for the Rust binding.
- `AgentBrowserModel/` is the only MLX target: model loading, chat generation,
  LoRA loading and the training step. `Qwen35PreparedInputSplitting.swift` is a
  conformance the package cannot ship itself: the carriage that lets a warm cache
  be extended by a turn whose suffix carries a capture.
- `AgentBrowserCore/` is the harness: the engine bridge, the layer store and
  capture service, actions, the loop, the conversation file, the CDP `Agent`
  domain, the trainer, and the AppKit window. `ScreenProtocol.swift` holds the
  screen contract: `ScreenPrompt` renders the one `act` function declaration
  into the prompt from `ScreenCallParser.specs` and fingerprints prompt plus
  declarations, and the parser reads each action into a `ScreenCall` in the
  999-point screen space. `Resources/SystemPrompt.txt` is the prose part of
  the prompt, copied into the app bundle as a resource.
- `AgentBrowser/` is the executable entry point.

The main window shows the agent's frames and the session transcript, and has no
controls of its own: a task arrives over the `Agent` CDP domain and settings come
from `settings.json`, so the window is a view and not an input. The transcript
prints what each entry carries — the system prompt, the reasoning, the output, the
calls, the results — with a request listing only the messages its turn added. The
capture service is the only place that grants rendering opportunities while a
task runs.
