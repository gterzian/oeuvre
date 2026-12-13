---
name: agent-browser-test
description: Test the agent browser end to end. Write a small single-page web
  app that records what happens in it, open it from a file URL, give the
  browser agent a task on it, and rate the outcome from the recorded log. Use
  when a change to the agent browser needs a run against a real page.
---

# agent-browser-test

A test launches a local web app, prompts the browser agent, verifies the result
and rates the run. The rating rests on the log the web app writes, so write the
web app first and decide what it logs before the run.

The app is opened from a `file://` URL. No HTTP server is needed: `launch`
copies `trace.js` next to the page, and `prompt` reads
`window.__agentBrowserLog` over CDP after the task and saves it as
`app-log.jsonl` in the run directory.

## Write the web app
1. Put the site in `<data dir>/environments/<name>/site/`. The data dir is
   `.data/` in this repository (git-ignored), or `AGENT_BROWSER_DATA_DIR` when
   set. Give every interactive element a stable id. A page may be well designed
   or deliberately awkward; the agent is measured on reading it, acting, reading
   the result and adjusting. What the harness needs is a stable id on each
   control, a result line or app-log entry for each step, and a completion the
   checks can find. Phrase the task the way a person would ask for it, and make
   the completion visible on the screen when the page allows it.
2. Add `<script src="trace.js"></script>` to every page. `launch` copies the
   skill's `trace.js` next to the page. It records pointer, key, scroll,
   focus, input and submit events with timestamps and target ids.
3. Call `trace(name, data)` in the app's own code at every step of the task's
   logic: each handler, form submission, selection, view change and
   purchase. Name an entry after what happened in the app's terms
   (`item_added`, `task_completed`) and put the values in `data`.
4. Keep the app to one page so the log stays in the page for the whole task.
   The browser agent meets the app the way a person does.

## Write the checks
5. Write environments/<name>/test.json, next to the site, before the run.
   Each check names the log entries it looks for and carries a weight.
   Checks that express the task's goal are required. Further checks cover
   values, side effects to avoid and the number of steps. A `language` check
   reads the run's conversation instead. A desktop `act` thought must name the
   cell it moves to and the control the previous result line reported. A
   `mobile_use` thought is checked against the visible labels the environment
   declares in `test.json` under `labels`; without labels there is nothing for
   that branch to read. A `flow` check declares the steps the page offers, the
   controls a press may reach (`offered`) and the text the task mentions;
   `verify` counts a press on a control the page does not offer, a press that
   reached no element, text the task does not mention and a `terminate success`
   before the goal entry as hallucinations, and reports the count as
   `hallucinationCount`. A step taken after the flow ended is reported
   separately as `afterGoalCount`. Make the check required when the run is
   training data:
   it is what makes a success evidence of grounded language rather than of a
   lucky batch.
6. Check the page's geometry with `scripts/cells`. It samples a 20 by 12 test
   grid over the viewport, reports the element each sample reaches through
   `getBoundingClientRect`, and `--expect <cell>=<fragment>` fails when the
   element does not match. This is a layout check, not the model's vocabulary:
   the `mobile_use` protocol names absolute points, not cells. A sample that
   reaches `body` or the wrong element is a layout bug in the app. Pass
   `--columns`, `--rows`, `--width` and `--height` when the viewport differs
   from 1280 by 720 points.

## Run and rate
7. `scripts/launch <name>`
   Every command here asks a running app to work in `AGENT_BROWSER_DATA_DIR`
   over `Agent.setDataDirectory`, so a test root needs no relaunch. The app
   refuses while a task runs or a training step is in flight.
8. `scripts/prompt "<task>" --timeout <seconds>`. Phrase the task as a person
   would; vary the wording across runs of the same page, so the policy maps
   language to the controls instead of memorising one sentence. Size the
   timeout to the task. A task that runs past it ends and counts as failed. `--adapter <id>` pins the adapter for this run, which is
   how the same task is run once per adapter for a paired comparison; `base`
   runs without one.
9. `scripts/verify <name>` writes `verify.json` and a mechanical
   `step-reviews.json`. Use `agent-browser-critic` when a press reached the
   wrong control: it reads the before and after captures and the result line,
   and marks the turn `train: false` when the next step corrects it.
10. Rate the run: `scripts/rate <score> "<justification>"`. Give a score from
   0 to 100. Pass `--run <run directory>` when the current-run pointer is on
   another run, which is the case for a teacher set, since it leaves every run
   unrated. Completion of the task, judged from the app log, earns most of
   the points. Directedness earns the rest, and within it a run that reached
   the goal by reading the page — the result line, the field's value, the
   checked state — scores above one that reached it by trying things in order.
   A run that missed, read the result and corrected itself earns the recovery;
   the miss alone is not a page bug. A score of 50 or higher is a success. A
   run that fails without causing harm, including a timeout, scores 1 to 49.
   The score 0 is for a consequential action the task did not ask for. `rate`
   refuses a success score when `verify` reports a failed required check, and
   records the check score beside the judgement. A check that fails a run it
   should not is a bug in the check: fix the check and run again rather than
   overrule it by hand. This rating sees the log; `agent-browser-rate` rates
   the same run from its two captures in a fresh context, blind to it. A run
   made in an isolated evaluation root cannot be rated here at all: it is
   trainer-isolated evidence and only the blind frames may move its record.
11. Read the report. Failed checks point to log lines. Change the web app,
    the checks or the agent browser, and run again from launch.

A run reaches the trainer only with its `run-identity.json`, a passing required
check, a rating of 50 or more and a complete `step-reviews.json`. That means a
run recorded before the identity contract cannot be trained on, and a run whose
identity the verifier refused is not a corpus entry however good its log looks.
