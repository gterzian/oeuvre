# Engine binding

The Rust crate that owns `WebviewProvider`, implements formal-web's `Embedder`
trait by forwarding callbacks into Swift, runs the CDP server, and exposes a C
ABI in `Sources/CEngine/include/agent_browser_engine.h`.

The API is asynchronous. `agentbrowser_start` asks the engine to start and
returns; `new_webview` names the tab, `navigation_completed` names the URL and
`layers` delivers pixels. Swift stores the webview key and passes it back to
every action entry point. The automation controller and host are owned by one
dedicated automation thread; commands reach it over a channel, and navigation
callbacks arrive as commands too. Do not add a blocking wait or a shared
mutable struct to this crate.

The crate depends on the `webview`, `automation` and `ipc_messages` packages of
the formal-web revision in `formal-web.pin`, taken as git dependencies through
the URL in `Cargo.toml`. The app links the release static library; the helpers
`scripts/setup.sh` installs from the same revision are copied into the bundle
by `scripts/build-app.sh`. `Cargo.lock` is what holds the transitive git
dependencies — the engine declares blitz as a branch — so builds pass
`--locked` and a pin move refreshes the lock with the rev.

The crate owns the browser policy that gates what the harness may reach. It
reads `AGENT_BROWSER_DATA_DIR`, `AGENT_BROWSER_ALLOWED_FILE_ROOTS`,
`AGENT_BROWSER_ALLOWED_ORIGINS` and `AGENT_BROWSER_CDP_FULL_ACCESS` once at
`agentbrowser_create`, and rejects a malformed value by failing creation rather
than starting with a wider policy. Navigation is limited to `about:blank`, file
URLs under an allowed root and the configured network origins; the standard
`Page`, `Runtime`, `Input`, `DOM` and `Accessibility` automation operations are
off unless full access is enabled. `navigation_requested` returns a veto: Swift
answers it from the running task's scope, and a `false` answer makes the
navigate call fail with `navigation rejected by task policy` and a log line
naming the URL. The task-level veto has no end-to-end test yet; README's Known
limits says what it needs.
