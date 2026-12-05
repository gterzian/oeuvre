---
name: agent-browser-rate
description: Rate a finished run on a web page from its task and its first and
  last captures, in a fresh context that never sees the app log, the trajectory
  or the previous rating. Use when a run needs a rating the policy itself could
  have made, or when an existing rating should be checked by a second, blind
  reading.
---

# agent-browser-rate

A rating made while reading the app log knows things the policy could not see.
This skill rates the run from two frames instead: the page before the agent
acted and the page after its last batch. The rater is a Pi sub-agent in a new
context with no tools, given the task text and those two images and nothing
else.

## 1. Stage the task

```bash
node .agents/skills/agent-browser-rate/scripts/prepare <run directory>
```

Writes into the run directory: `frame-rating/prompt.md`, `task.json` and the
two frames, each resized to the session's `imageDimension` (`--dimension`
overrides it). The prompt is the rater's only instruction: the task text and
the two images, no score bands and no description of the run. `prepare` prints
the command that runs it.

## 2. Launch the rater

```bash
pi --print --no-session --no-tools --model "$PI_PROVIDER/$PI_MODEL" \
  "@.../frame-initial.png" "@.../frame-final.png" \
  "$(cat .../prompt.md)" > .../answer.txt
```

What each flag buys:

- `--no-session` — a new context, so the rater does not inherit this
  conversation or its knowledge of the run.
- `--no-tools` — no `read`, so it cannot open the log, the trajectory, the page
  source or an earlier rating. Blindness is the point: a rater that can look is
  rating the log again.
- `--model "$PI_PROVIDER/$PI_MODEL"` — the same model this agent runs.

## 3. Record it

```bash
node .agents/skills/agent-browser-rate/scripts/record <answer file> --run <run directory>
```

Validates the answer and writes `frame-rating.json` beside `rating.json`:
score, reason, and the rater's provider, model, prompt version and frame size.
It refuses a score of 50 or more when `verify` reports a failed required check,
for the same reason `scripts/rate` does.

## Compare two runs

A free 0-100 drifts high and clusters, so two runs a few points apart cannot be
told apart — which is exactly what a promotion margin has to do. For that, ask
for a preference instead:

```bash
node .agents/skills/agent-browser-rate/scripts/prepare <run A> --compare <run B>
```

Both runs must be trainer-isolated test runs of the same task from one suite
cohort — `scripts/run-suite.mjs` writes what binds them, and `prepare` refuses
a pair it cannot bind. The rater gets four frames — A's first and last, then
B's — and answers A, B or same, with slight or clear as the margin.
`record --compare` writes `frame-comparison.json` with a signed delta in rating
points (A minus B: `same` 0, `slight` 3, `clear` 10). The magnitudes are the
skill's convention, not the rater's, so the number means the same everywhere.

A is the run whose adapter is on trial and B the reference; the record names
both adapters and both identity hashes. A comparison carries no success rule —
it says which is better, not whether either succeeded — so `verify` refusal
does not apply to it.

Put the candidate first. Recording with `AGENT_BROWSER_PROMOTION_DATA_DIR`
pointing at the trainer's own root writes a versioned import into
`adapters/evaluation-imports/`; the run directory lives in the isolated root
and the trainer never trains from it. Each comparison is imported once, and
`candidateEvaluationRuns` accepted pairs decide the promotion margin. README's
"A paired evaluation" section holds the whole campaign.

## What the number means

Completion only, from what the page shows. A frame has no path: the turn count,
an unnecessary press, a press that hit nothing are not in an image. Those stay
with `verify` — the `budget` check, `pointerMissShare`, the result lines — and
are read as facts rather than judged.

## Reading a disagreement

- **Frame below 50, `verify` success**: the checks are not measuring what the
  page shows. Fix the checks before more runs are rated against them.
- **Frame 50 or more, `verify` failure**: refused by `record`; fix the run, or
  fix the check that is wrong.
- **Frame and `rating.json` disagree**: both are kept. The disagreement means
  the in-context rating used evidence the policy could not see, which is the
  case worth handing to a person in the calibration sample.

## Independence

A fresh context is independent of this run, not of the author: the agent that
writes a page also writes the task. Only a different model family, or a person,
supplies that separation — which is why a small human-rated sample stays the
yardstick for both numbers.
