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
- `bank.mjs` writes the hand-written page bank: what a generator is bad at. It
  holds clear pages that need reading (a plan chosen by radio, a payment by
  card, an RSVP with two fields), unclear pages whose problem is deliberate
  and distinct — two fields labelled `Info` and `Detail`, three identical
  `Continue` buttons, a required checkbox under a tall notice, a confirmation
  whose labels contradict its outcomes, a `Publish` button disabled with no
  explanation — and it marks each page `train` or `heldout` and `clear` or
  `unclear`. Every page carries `curriculum.json`, so `review.mjs` needs no
  `--task`, and the split reaches the run identity the same way a generated
  page's does. The pages are written, not committed: the bank is code, the
  environment is a round artifact.
- `oracle.mjs` reads `curriculum.json`, measures each control through the
  page, and drives it with `act` calls through `Agent.act`. Its thought
  text names the control's visible label and where it is drawn, never its id
  or coordinates. The app's `getBoundingClientRect` implementation provides
  the rect; the 1280 by 720 app viewport maps proportionally into the 999
  point screen.
- `review.mjs` runs a page with `review: true` on the run. A `finish` with
  status `declined` is the model reporting that the page is unclear: the reply
  is written to `review.json` beside the environment with verdict `revise` and
  printed as `REVISE`. A run that ends `done` and passes the page's checks is
  `CLEAR`; anything else is `FAILED`. A page is training-eligible only after a
  review records `clear`; a `revise` is a request to the coding agent that
  wrote the page, not a failed task.
- `critique.mjs` records a scripted critique demonstration on an unclear page:
  `--rule`, `--control` and `--problem` are the critique call, then a `finish`
  with status `declined` closes the task. The run is marked `critiqueDemo`, the
  one route that admits a run from a page whose review is not `clear`, and the
  page's `review.json` becomes `revise`.
- `propose.mjs` counts only model runs (teacher and oracle runs are excluded),
  samples pages whose solve rate is near the middle of the band, and writes a
  mutation: `distractor` adds a control that does not advance the goal,
  `outcome-only` restates the task without naming the controls, and
  `below-fold` moves the form under a tall notice. A page that is always or
  never solved keeps a small exploratory share.
- `probes.mjs` writes the retention probes: one button, one checkbox, a bare
  text field, a settings list, an empty state, and a saved page the person
  supplies. Each is one screen with a goal entry, a turn budget and a `flow`
  check; the pages live in code and the suite installs them by name.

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
  --rule label --control "Info" --problem "..." --thinking "..."
# Run the model on the same pages with the agent-browser-test skill, then:
node scripts/curriculum/propose.mjs --round 1 --count 2
```

The oracle run is a teacher run: it records a real conversation, a bound
identity, a verifier report, a step review and a rating, so it enters the
trainer without a hand-written trajectory. Its `Thought:` text is the target
the mobile prompt asks for, and every action is a real `act` call. A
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

## Retention probes

A probe is a tripwire for template continuation, not an estimate of "any UI"
(`DESIGN.md`). `scripts/suites/retention-1.json` runs the six probes against an
adapter, and `run-suite.mjs` compares each one with the base numbers in
`scripts/suites/retention-reference.json`. A probe holds when no run has more
hallucinations than the base maximum, no run adds more than the suite's
`maxExtraTurns` turns, and a probe the base completed is not failed outright.

`verify` counts a hallucination when a run acts on what the probe does not
offer: a press on a control outside the declared `offered` set, a press that
reached no element, typing the task does not mention, or a `terminate success`
before the page's goal entry. The count is written to `verify.json` as
`hallucinationCount`, with the violations in the `flow` check's evidence. A
step taken after the flow ended is a separate `afterGoalCount`, because the
page still offers it; the turn budget is what scores the extra step.

Record the base reference from a fresh isolated root before measuring a
candidate:

```bash
AGENT_BROWSER_DATA_DIR=$PWD/.data/eval-open-ended-2 \
  node scripts/run-suite.mjs scripts/suites/retention-1.json --adapter base --runs 4
```

Then copy each probe's pass rate and its worst turn and hallucination counts
into the reference table. The table is versioned with the suite: a new probe
set is `retention-2`, and the reference is re-recorded rather than edited in
place.

The saved-page probe is a page this directory ships, never a fetch: `snapshot/`
holds its `site/index.html`, a `test.json` with a goal, a budget and a flow, and
its `curriculum.json`. A suite names the directory it installs
(`"snapshot": "scripts/curriculum/snapshot"`), so the page is part of the suite
hash rather than of the shell that ran it, and a suite whose snapshot probe
names no page fails at install instead of reporting a probe it never ran. The
page sits outside every data root, so the trainer cannot collect it: it stays
the one page a policy meets for the first time in the probe.

## First mixed session

Round 0 (`open-ended-1`) trained 47 turns: 38 completion turns from five clear
pages and 9 critique turns from three unclear pages, three passes, rank 8, at a
learning rate of 1e-5. On the paired held-out evaluation, two runs per task:

| | base | candidate |
|---|---|---|
| completion on clear pages | 2/6 | 3/6 |
| critique on unclear pages | 0/4 | 0/4 |
| false critique on clear pages | 0/4 | 0/4 |

The adapter moved completion (it added one login-page run) and did not start
critiquing clear pages, but it did not learn the critique at all: on
`hw-ambiguous-confirm` it pressed the button labelled `Delete` three times, and
on `hw-disabled-control` it clicked the publish control and then reported
success. The critique turn's own loss never fell below 1.2 nats across three
passes, while the action turns reached about 0.00 in the first pass: the
demonstrations were not learned, so the policy had nothing to select.

The critique was not fit, so it was never available to be selected. The order of
work that follows:

- **Fit first, on the frozen dataset.** `scripts/fit-sweep.mjs` prepares a
  fresh root per setting: it copies the frozen Round 0 dataset and points
  `trainingDataset` at it, then writes the rank, learning rate, passes and
  critique oversample. Copying the run directories instead does not work: a run
  identity binds the absolute run directory, so a copied run is rejected. Gate
  on the critique turn's loss, read from the `type=critique` steps, not on
  behaviour: a mixture with no negative example cannot demonstrate restraint,
  only whether the decision can be fit at all.
- **Split the loss by turn type**, and by decision and prose within a turn.
  The step log carries `decision=` and `prose=`, each the mean of its own
  tokens, with the token counts beside them. Prose has an entropy floor, so a
  turn mean that stays up after `decision=` has fallen is the text floor, not
  an unlearned decision. A turn whose renders share no boundary is logged
  whole: the split is skipped rather than guessed. A target with no prose logs
  `decision=` alone, without `prose=`: 25 of the frozen set's 47 examples are
  that shape, and all 9 critique examples are among the 22 that split both ways.
- **Terminate is scarce, so it repeats.** Every turn that ends a task is
  presented twice in the mixture. The empty-state probe reached its goal and
  then pressed an inert element instead of stopping; a premature terminate
  fails the probe, so repeating the ending cannot buy an unearned success.
- **Terminate closes a task, answer does not.** The mixture carries no
  `answer` target: a policy trained on answer turns answers instead of
  terminating once the task is done, which is what the empty-state probe
  measured. The run may still answer on the way; it does not learn it as the
  last move.
- **Two-sided supervision.** A review-mode run that *completes* a clear page is
  the negative half of the critique decision. `review.mjs` writes it
  `trainingAllowed: false` as test evidence today, so the mixture contains only
  critiques under the review prompt.
- **The protocol change comes before the next demonstration set.** A critique
  that ends the run teaches a page gate; the intended contract is a report that
  does not end the task (`DESIGN.md`). Round 0's critique runs end `reviewed`,
  so they are re-recorded once the action is non-terminal.
- **The bank is too small to move an action prior**: 9 turns against 38 action
  turns, all from three pages. Aim for 15–30 critique turns from at least five
  unclear pages, and add injected-defect ground truth so a critique can be
  scored against the rubric item the page violates.
- **Evaluation power.** Four runs per arm separate nothing, and the completion
  difference above is one task moving from 0 of 2 to 1 of 2. Fix the sample
  size before the run: more runs per task and more unclear held-out pages.
- **Retention probes come before the fit sweep.** A policy trained on generated
  pages can learn their templates, so a fixed set of simple and unfamiliar
  screens has to run against base and against every fit setting. Three checks
  exist already — the page's own goal entry, `pointerMissShare` in
  `verify.json`, and the `budget` check for turns; the new work is the probe
  pages and a hallucination check that reads a run's actions against the flow
  the probe offers. A real page enters as a snapshot under the environment's
  `site/`, never as a live fetch.
- Keep the completion pages as the guard, and keep evaluating both directions;
  the run above is the evidence that a one-sided mixture only moves completion.

## Page styling

formal-web paints a checked checkbox or radio with the input's computed
`color`; a dark theme that leaves the input inheriting white draws a white tick
on a white box. The generator sets the control's color to the theme accent and
also writes a visible `selected`/`not-selected` line, so the checked state is
readable even if the native mark is missed.

A hand-written page in this engine reads the checked state on `click`, not on
`change`, and passes a field's box and hint by id rather than walking to them
with `parentElement`; a flow that has to stop cannot rely on `disabled` to
swallow the next press. `ENGINE-GAPS.md` records the evidence for all three.

## Scrolling

A page taller than the viewport is reached with `act swipe`. The
harness delivers the drag first; when the document's scroll offset did not
move, it turns the same gesture into a wheel event, because formal-web's
pointer path does not scroll a document by itself. The result line still names
one swipe.
