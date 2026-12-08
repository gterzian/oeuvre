# Curriculum

The seeded pages, the scripted oracle and the proposer that make the training
set without hand-building every app.

- `pages.mjs` renders a spec into `index.html`, `test.json` and
  `curriculum.json`. A page carries its goal in code: it writes
  `goal_reached` only when the goal state is actually reached, so `verify`
  scores the page's own log. `window.__curriculumState()` exposes each
  control's role, label, value, checked state and `getBoundingClientRect()`
  for the oracle and the proposer.
- `generate.mjs` writes a deterministic slice of pages under
  `<data dir>/environments/`. `--split train` uses the form, choice and scroll
  families with the card and stack layouts; `--split heldout` uses the dialog
  and login families with the split and wide layouts. The two sets share no
  family or layout, so an adapter cannot be scored only on what it trained on.
- `oracle.mjs` reads `curriculum.json`, measures each control through the
  page, and drives it with `mobile_use` calls through `Agent.act`. Its thought
  text names the control's visible label and where it is drawn, never its id
  or coordinates. The app's `getBoundingClientRect` implementation provides
  the rect; the 1280 by 720 app viewport maps proportionally into the 999
  point screen.
- `review.mjs` runs a page in review mode. The model may complete it, or it may
  call `mobile_use action=critique` when the page makes the next step unclear.
  That ends the run `reviewed`, writes `review.json` beside the environment,
  and prints `REVISE` with the feedback. A page is training-eligible only after
  a review records `clear`; a `revise` is a request to the coding agent that
  wrote the page, not a failed task.
- `critique.mjs` records a scripted critique demonstration on an unclear page.
  It starts a teacher run in review mode and submits a `mobile_use` critique,
  so the run ends `reviewed` and its target is the critique turn. The page's
  `review.json` becomes `revise`.
- `propose.mjs` counts only model runs (teacher and oracle runs are excluded),
  samples pages whose solve rate is near the middle of the band, and writes a
  mutation: `distractor` adds a control that does not advance the goal,
  `outcome-only` restates the task without naming the controls, and
  `below-fold` moves the form under a tall notice. A page that is always or
  never solved keeps a small exploratory share.

## Run a round

```bash
export AGENT_BROWSER_DATA_DIR=$PWD/.data/curriculum
node scripts/curriculum/generate.mjs --seed 101 --count 4 --split train
node scripts/curriculum/generate.mjs --seed 303 --count 2 --split heldout
for name in $(ls .data/curriculum/environments); do
  node scripts/curriculum/review.mjs "$name"
done
# Revise every page whose review printed REVISE, then review it again.
# Once every clear train page is measured, record completion demonstrations:
for name in <clear-mid-band-pages>; do
  node scripts/curriculum/oracle.mjs "$name"
done
# Record critique demonstrations on the unclear pages:
node scripts/curriculum/critique.mjs design-review \
  --review "..." --thinking "..."
# Run the model on the same pages with the agent-browser-test skill, then:
node scripts/curriculum/propose.mjs --round 1 --count 2
```

The oracle run is a teacher run: it records a real conversation, a bound
identity, a verifier report, a step review and a rating, so it enters the
trainer without a hand-written trajectory. Its `Thought:` text is the target
the mobile prompt asks for, and every action is a real `mobile_use` call. A
held-out environment is the exception: its identity is `split: test` with
`trainingAllowed: false`, and the oracle does not rate it, so a run on the
guard set is evidence and never a demonstration.

The proposer reads `<data dir>/curriculum/proposals.json` for its history; it
never rewrites a page that already exists. Each proposed page starts with no
review, so it must pass `review.mjs` before its runs can train.

A page that fails review is not a training failure. The critique names what
costs the person thought, why it is ambiguous and the smallest fix; the coding
agent edits the page or the generator spec and runs the review again. The
review is the gate for the curriculum, and the agent's feedback is an input to
the code that writes the next page.

The first 9B review on a deliberately ambiguous page completed the task and
reported success instead of critiquing it. The `critique` action and its prompt
declaration work; the behaviour does not, which makes the critique a training
target rather than a finished policy.

## Page styling

formal-web paints a checked checkbox or radio with the input's computed
`color`; a dark theme that leaves the input inheriting white draws a white tick
on a white box. The generator sets the control's color to the theme accent and
also writes a visible `selected`/`not selected` line, so the checked state is
readable even if the native mark is missed.

## Scrolling

A page taller than the viewport is reached with `mobile_use swipe`. The
harness delivers the drag first; when the document's scroll offset did not
move, it turns the same gesture into a wheel event, because formal-web's
pointer path does not scroll a document by itself. The result line still names
one swipe.
