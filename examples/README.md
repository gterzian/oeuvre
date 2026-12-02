# Examples

`hello/` is a small test environment for a quick inference run: one text
field, one checkbox and a submit button. Its app log records a `submitted`
entry with the typed name and the checkbox state.

## Design rules

A page is written to Krug's *Don't Make Me Think*, because the rating is
calibrated against the page, not only against the task:

- one obvious next action per screen, named as the action it performs;
- the words that name a text field sit inside the field's own box, not in a
  row above it: a model presses the text it can read, and text outside the box
  reaches nothing;
- a label beside every other control, and one control does one thing;
- no two controls that would both satisfy the task;
- state is visible — a ticked box, a focused field, a disabled button and an
  error look different from their counterparts;
- every press is answered in the page's own words: a result line, an error
  that says what to do next, never a dead end;
- the task's completion is visible on the screen, not only in the log: a rating
  made from the last capture alone has to be able to see it;
- targets align with the grid, so a cell centre reaches the control. `scripts/cells`
  reports the element each cell centre reaches and `--expect <cell>=<fragment>`
  fails on a mismatch, but this engine returns a zero `getBoundingClientRect`
  for every element, so the tool reports nothing; confirm cell centres by
  pressing them in a teacher batch (README, known limits).

A page that fails a rule is fixed before it is used: its runs are neither
rated nor trained on. `hello/` is the reference.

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
