# Accept terms

The mobile-protocol reference environment. One checkbox and one submit button;
the page keeps its own confirmation so a run can be read from the capture.

- Site: `site/index.html`
- Checks: `test.json` (`task_completed` with `accepted: true`, then a 10-turn budget)
- Protocol: `mobile` (`mobile_use`, 999 by 999 screen coordinates)

Install and run it:

```bash
NAME=accept-terms
DATA_DIR="${AGENT_BROWSER_DATA_DIR:-$PWD/.data/mobile}"
DEST="$DATA_DIR/environments/$NAME"
mkdir -p "$DEST/site"
cp -R examples/accept-terms/site/. "$DEST/site/"
cp examples/accept-terms/test.json "$DEST/test.json"

export AGENT_BROWSER_DATA_DIR="$DATA_DIR"
.agents/skills/agent-browser-test/scripts/launch "$NAME"
.agents/skills/agent-browser-test/scripts/prompt \
  "Accept the terms on the page and submit." --timeout 300
.agents/skills/agent-browser-test/scripts/verify "$NAME"
```

The task sentence is deliberately literal: it names the checkbox and the
submit, not a shopping flow. The mobile snapshot invents store-app flows from
an "order an item" task, and the order-form page that hosted that task is not
part of this example.

## Recorded episode

Run `20261208-001411-accept-terms-9DD7D3`, snapshot
`~/Projects/Models/OpenMobile-2-9B-4bit`, app viewport 1280 by 720, unquantized
prompt cache (`cached=0`), unfused GDN.

Task: `Accept the terms on the page and submit.`

| step | `mobile_use` | viewport point | page result |
| --- | --- | --- | --- |
| 1 | `click [225, 308]` | `(288, 222)` | `press input#terms, focus current input#terms ... checked true` |
| 2 | `click [509, 422]` | `(652, 304)` | `press button#submit`; capture reads `Terms accepted. Confirmation ACCEPT-7.` |
| 3 | (none recorded) | | the prompt client was stopped before the model called `terminate` |

The two clicks are the whole task: the first maps to the checkbox, the second
to the button, and the page's own confirmation is the evidence. The button is
`disabled`, and painted grey, until the checkbox is checked, so the only
visible way forward is the checkbox.

A separate question episode on the order-form page,
`20261208-001235-order-form-6FCBE6`, asked for the page heading. The model
called `answer` with `Order an item` and then `terminate success`, which shows
the screenshot reaches the model and `answer`/`terminate` parse correctly. On
the same page the order task `Order a blue item under the name Ada...` produced
a fictional shopping walkthrough (`Add to Cart`, `Blue balloon`, `Checkout`)
with no click on the real form, so the policy's prior overrides the page when
the task sounds like a store app. Keep mobile tasks literal.

## Page constraints found here

- A press on the checkbox arrives as a `click`, and the engine's activation
  step has already set `checked` when the listener runs, so the gate is synced
  from `click` and mirrored on `change`. The button stays `disabled` until the
  checkbox is checked.
- The capture is the bare page: no grid or pointer, resized to 999 points on
  its longest edge. The 999 by 999 model space maps proportionally to the
  1280 by 720 viewport.
- The tool message carries the screenshot, and the task message is pinned, so
  the first screenshot survives the capture window's trimming.

## The snapshot's prior, not the page

Four runs on 2026-12-08, same page, same prompt, same 999-point contract, and
only the weights changed:

| weights | run | first two `mobile_use` clicks | outcome |
| --- | --- | --- | --- |
| `Qwen3.5-9B-4bit` (stock) | `20261208-182011-accept-terms-124D51` | `[290, 222]`, `[646, 304]` | `input#terms` then `button#submit`, `answer "Terms accepted. Confirmation ACCEPT-7."`, `terminate success`; `verify` 100% |
| `OpenMobile-2-9B-4bit` | `20261208-171443-accept-terms-780DF8` | `[160, 631]`, `[641, 649]` | `press html`, `confidence=low`, checkbox never checked |
| `OpenMobile-2-9B-8bit` | `20261208-183849-accept-terms-731583` | `[641, 577]`, `[1089, 577]` | `press html`, `confidence=low`, checkbox never checked |

The 8-bit first click is the same point as the 4-bit one in
`20261208-170731-accept-terms-54DA40` (`[641, 577]`), so the quantisation is not
the variable: the stock model at 4 bits passes on this page, and two different
quantisations of the fine-tune fail the same way, while the fine-tune also
narrates a phone Chrome it is not in ("I opened the Chrome app", "showing the
'New tab' screen", "click the tab switcher at the top left"). Its training
environment is reproduced from the task's wording rather than read off the
screenshot. The 00:14 episode above shows the same weights can do the page, so
the prior is not absolute — but it dominates.

A bf16 snapshot (18 GB of weights) does not fit the 16 GB machine this was
measured on, so the unquantised control is unmeasured.

The OpenMobile-2 snapshots were deleted after these runs, the 18 GB source
included: this repository does not use that policy, and the runs above record
what it did. Reproducing one needs the source downloaded again from Hugging
Face, then `scripts/convert-model.sh` with the bit width as its third argument.

## Remaining work

- A clean OpenMobile-2 episode on the gated page, ended by the model's own
  `terminate`, has not been recorded. The clean episode that exists
  (`20261208-182011-accept-terms-124D51`, `verify` 100%) is the stock
  `Qwen3.5-9B-4bit` under the same mobile protocol.
- `verify`'s `language` check has a mobile branch only when an environment
  declares visible labels in `test.json`; this page declares none, so its runs
  are scored by the goal check alone.
- The trainer speaks `mobile_use`. A mobile trajectory now enters a mobile
  training session; the desktop `act` path and its prompt are gone.
- `run-app-test.sh` forces `--unfused-gdn` and decode runs at about 17 tokens a
  second. The skill's `ensureApp`/`connectCDP` also require the metadata flag,
  so a fused base run cannot be reused by the skill.
- The app viewport is fixed at 1280 by 720 landscape. A portrait or narrower
  viewport is the untested variable for a policy trained on phone screenshots.
- `getBoundingClientRect` now returns current layout rects, so a page can
  measure its own controls; `document.elementFromPoint` and `element.focus()`
  remain missing.
- The snapshot's system prompt is OpenMobile-2's, under Apache-2.0; the
  repository `LICENSE` records that file.
