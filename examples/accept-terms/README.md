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
to the button, and the page's own confirmation is the evidence. The recording
was made against the page before the `disabled` dependency below was removed;
the button painted itself disabled while still accepting the click.

A separate question episode on the order-form page,
`20261208-001235-order-form-6FCBE6`, asked for the page heading. The model
called `answer` with `Order an item` and then `terminate success`, which shows
the screenshot reaches the model and `answer`/`terminate` parse correctly. On
the same page the order task `Order a blue item under the name Ada...` produced
a fictional shopping walkthrough (`Add to Cart`, `Blue balloon`, `Checkout`)
with no click on the real form, so the policy's prior overrides the page when
the task sounds like a store app. Keep mobile tasks literal.

## Page constraints found here

- formal-web delivers a checkbox click but not a `change` event. The page reads
  `terms.checked` in the submit handler and traces the state from the `click`
  listener; it never gates the button on `disabled`.
- The capture is the bare page: no grid or pointer, resized to 999 points on
  its longest edge. The 999 by 999 model space maps proportionally to the
  1280 by 720 viewport.
- The tool message carries the screenshot, and the task message is pinned, so
  the first screenshot survives the capture window's trimming.

## Remaining work

- A clean run after the page fix, ended by the model's own `terminate`, has not
  been recorded. The last client was stopped mid-task.
- `verify`'s `language` check is desktop-only: it looks for `act`, `cell` and
  `note`. Mobile runs need either that check skipped or a mobile equivalent
  that names the control the result line reported.
- The trainer and teacher paths still speak the desktop protocol
  (`BrowserPrompt.tools`, `act`). A mobile trajectory must not enter a desktop
  training session.
- `run-app-test.sh` forces `--unfused-gdn` and decode runs at about 17 tokens a
  second. The skill's `ensureApp`/`connectCDP` also require the metadata flag,
  so a fused base run cannot be reused by the skill.
- The app viewport is fixed at 1280 by 720 landscape. A portrait or narrower
  viewport is the untested variable for a policy trained on phone screenshots.
- The snapshot's system prompt is OpenMobile-2's, under Apache-2.0; the
  repository `LICENSE` records that file.
