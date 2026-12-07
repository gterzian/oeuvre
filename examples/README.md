# Examples

`hello/` is a small test environment for a quick inference run: one text
field, one checkbox and a submit button. Its app log records a `submitted`
entry with the typed name and the checkbox state.

`accept-terms/` is the mobile-protocol reference: one checkbox and one submit
button, run with `mobile_use` in 999-point screen coordinates. Its `README.md`
records the exact task sentence and the episode that completed it. The desktop
examples below use the grid-and-pointer protocol and do not apply to a mobile
run.

## Test pages

A page may be well designed or deliberately awkward. The agent is measured on
whether it can act, read the result and adjust; a wrong press that the next
step corrects is training data, not a page bug. The harness needs only:

- stable ids on the controls and on the completion state, so the app log and
  the checks can name them;
- `trace.js` on every page, so `launch` records the pointer and page events;
- a result line or app-log entry the agent's step can be judged against;
- a completion the checks can find, either on the page or in the log;
- no control painted as focused while it is not. A field that rests blue, or that
  has no focus style at all, is read as focused from the capture and the agent
  types into the page instead of the field. Rest the field neutral and mark focus
  on the box — `examples/*/site` toggles a `focused` class on `focusin`/`focusout`
  rather than relying on `:focus-within`, since the engine's selector support is
  the riskier dependency;
- targets that align with the grid, so a cell centre reaches the control. The
  grid is the harness's pointer model, not a page-design rule. `scripts/cells`
  reports the element each cell centre reaches, and `--expect <cell>=<fragment>`
  fails on a mismatch — the fragment is part of the hit's own description, so the
  hello form checks `C3=#name D4=label.agree B6=#submit`. Run it against the
  installed environment, not the source file.

A page with no stable ids or no completion cannot be checked; fix those facts
before using it. `hello/` is the desktop reference and `accept-terms/` is the
mobile one.

Install it into the data directory (`.data/` in the repository by default):

```bash
NAME=hello
DATA_DIR="${AGENT_BROWSER_DATA_DIR:-$PWD/.data}"
DEST="$DATA_DIR/environments/$NAME"
mkdir -p "$DEST/site"
cp -R examples/hello/site/. "$DEST/site/"
cp examples/hello/test.json "$DEST/test.json"
export AGENT_BROWSER_DATA_DIR="$DATA_DIR"
```

Then run the test skill. The page is opened from a `file://` URL; no server
is started:

```bash
.agents/skills/agent-browser-test/scripts/launch hello
.agents/skills/agent-browser-test/scripts/prompt \
  "Type Ada into the name field, tick the agree checkbox, then click Submit." \
  --timeout 90
.agents/skills/agent-browser-test/scripts/verify hello
```

`verify` exits 0 for success, 2 for partial and 1 for failure. The report
shows the log lines behind every check.
