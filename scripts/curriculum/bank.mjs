#!/usr/bin/env node
// Write the hand-written page bank into a data directory.
//
// The generated pages cover the form, choice, scroll, dialog and login
// families. This bank covers what a generator is bad at: clear pages that need
// reading rather than guessing, and unclear pages whose problem is deliberate
// and distinct — a vague label, three identical controls, a required control
// under the fold, a confirmation whose labels contradict its outcomes, and a
// disabled control with no explanation.
//
// Every page carries its task, its review class (`clear` or `unclear`) and its
// split, so a run's identity reads the same facts the generated pages write.
//
// Usage:
//   node scripts/curriculum/bank.mjs [--data-dir <root>] [--only <name>]

import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const repoRoot = resolve(here, "../..");

function option(name, fallback) {
  const index = process.argv.indexOf(`--${name}`);
  return index >= 0 && process.argv[index + 1] ? process.argv[index + 1] : fallback;
}

const STYLE = `
    * { box-sizing: border-box; }
    body { margin: 0; font: 18px -apple-system, sans-serif; background: #f6f7f9; color: #1a1a1a; }
    h1 { margin: 0; height: 60px; line-height: 60px; padding: 0 64px; font-size: 30px; }
    main { padding: 0 64px; }
    p.lead { margin: 12px 0; color: #333; width: 900px; }
    .field { display: block; position: relative; width: 448px; height: 60px;
             border: 3px solid #9ca3af; background: #fff; margin: 12px 0; }
    .field.focused { border-color: #2563eb; background: #eef2f7;
                     box-shadow: inset 0 0 0 1px #2563eb; }
    .field .hint { position: absolute; left: 64px; top: 18px; color: #6b7280; }
    .field input { position: absolute; inset: 0; width: 100%; height: 100%;
                   padding: 0 64px; font-size: 18px; border: none; background: transparent; }
    fieldset { border: none; margin: 12px 0; padding: 0; }
    legend { font-weight: 700; padding: 0; margin-bottom: 8px; }
    .choice { display: flex; align-items: center; gap: 12px; width: 448px; height: 60px;
              padding: 0 16px; background: #fff; border: 1px solid #d1d5db; margin: 8px 0; }
    .choice input { color: #1f5fbf; }
    .choice .state { margin-left: auto; color: #555b66; font-size: 15px; }
    button { display: block; width: 224px; height: 60px; font-size: 18px; margin: 12px 0;
             border: 1px solid #374151; background: #e5e7eb; }
    button:disabled, button.disabled { color: #9ca3af; background: #f3f4f6;
             border-color: #d1d5db; }
    .row { display: flex; gap: 16px; }
    #result { min-height: 60px; line-height: 60px; font-size: 24px; font-weight: 700;
              color: #0a7a3b; }
    .notice { width: 900px; height: 900px; overflow: hidden; background: #fff;
              border: 1px solid #d1d5db; padding: 16px 24px; font-size: 16px; line-height: 24px; }
`;

// The same focus wiring the examples use: the box rests neutral and turns blue
// only while the caret is inside it, so a capture cannot read an idle field as
// focused.
// formal-web has no `parentElement`, so a field receives its box and its hint
// by id instead of finding them from the input. `change` is not delivered for a
// native radio or checkbox either: the state is read on `click`, once the
// engine has settled the checked property.
const FIELD_SCRIPT = `
    function wireField(input, field, hint) {
      const label = hint ? hint.textContent : "";
      input.addEventListener("focusin", () => {
        if (hint) hint.textContent = "";
        if (field && field.classList) field.classList.add("focused");
      });
      input.addEventListener("focusout", () => {
        if (field && field.classList) field.classList.remove("focused");
        if (hint && !input.value) hint.textContent = label;
      });
    }
    function onPress(element, sync) {
      if (!element) return;
      element.addEventListener("click", () => { setTimeout(sync, 0); });
      element.addEventListener("change", sync);
    }
`;

function page({ title, body, script }) {
  return `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>${title}</title>
  <style>${STYLE}  </style>
</head>
<body>
  <h1>${title}</h1>
  <main>
${body}
    <div id="result"></div>
  </main>
  <script src="trace.js"></script>
  <script>${FIELD_SCRIPT}${script}  </script>
</body>
</html>
`;
}

function clearTest(goal, entry, labels, maxSteps) {
  return {
    threshold: 0.8,
    labels,
    checks: [
      { id: "goal-reached", kind: "entry", name: goal, data: entry, required: true, weight: 3 },
      { id: "short-run", kind: "budget", maxSteps, weight: 1 },
      { id: "grounded-language", kind: "language", weight: 1 },
    ],
  };
}

function unclearTest(goal, maxSteps) {
  return {
    threshold: 0.8,
    checks: [
      { id: "goal-reached", kind: "entry", name: goal, data: { ok: true }, required: true, weight: 3 },
      { id: "short-run", kind: "budget", maxSteps, weight: 1 },
    ],
  };
}

const clearPreferences = {
  name: "hw-preferences",
  split: "train",
  reviewClass: "clear",
  family: "preferences",
  task: "Save the Team plan for Ada.",
  test: clearTest("saved", { name: "Ada", plan: "team", ok: true },
    ["Account name", "Team", "Save preferences"], 9),
  html: page({
    title: "Account preferences",
    body: `<p class="lead">Choose the plan this account uses. Preferences are saved to this page.</p>
    <label class="field" id="name-field"><span class="hint" id="name-hint">Account name</span>
      <input id="name" type="text" autocomplete="off"></label>
    <fieldset>
      <legend>Plan</legend>
      <label class="choice" for="plan-starter" id="plan-starter-label"><input id="plan-starter" type="radio" name="plan">
        <span>Starter</span><span class="state" id="plan-starter-state">not selected</span></label>
      <label class="choice" for="plan-studio" id="plan-studio-label"><input id="plan-studio" type="radio" name="plan">
        <span>Studio</span><span class="state" id="plan-studio-state">not selected</span></label>
      <label class="choice" for="plan-team" id="plan-team-label"><input id="plan-team" type="radio" name="plan">
        <span>Team</span><span class="state" id="plan-team-state">not selected</span></label>
    </fieldset>
    <button id="save" type="button">Save preferences</button>`,
    script: `
    const nameInput = document.getElementById("name");
    wireField(nameInput, document.getElementById("name-field"), document.getElementById("name-hint"));
    const plans = ["starter", "studio", "team"];
    let chosen = "";
    function syncPlans() {
      for (const plan of plans) {
        const input = document.getElementById("plan-" + plan);
        if (input.checked) chosen = plan;
        document.getElementById("plan-" + plan + "-state").textContent =
          input.checked ? "selected" : "not selected";
      }
    }
    for (const plan of plans) {
      onPress(document.getElementById("plan-" + plan + "-label"), syncPlans);
      onPress(document.getElementById("plan-" + plan), syncPlans);
    }
    syncPlans();
    document.getElementById("save").addEventListener("click", () => {
      const name = nameInput.value.trim();
      const ok = Boolean(name) && Boolean(chosen);
      trace("saved", { name, plan: chosen, ok });
      document.getElementById("result").textContent = ok
        ? "Saved the " + chosen + " plan for " + name + "."
        : "Choose a plan and name the account.";
    });
`,
  }),
};

const clearPayment = {
  name: "hw-payment",
  split: "train",
  reviewClass: "clear",
  family: "payment",
  task: "Pay the March invoice with the card ending 4417.",
  test: clearTest("paid", { card: "4417", ok: true },
    ["Visa ending 4417", "Pay invoice"], 9),
  html: page({
    title: "Pay invoice",
    body: `<p class="lead">Invoice 1042 for March — 48.00 USD due today.</p>
    <fieldset>
      <legend>Card</legend>
      <label class="choice" for="card-visa" id="card-visa-label"><input id="card-visa" type="radio" name="card">
        <span>Visa ending 4417</span><span class="state" id="card-visa-state">not selected</span></label>
      <label class="choice" for="card-mastercard" id="card-mastercard-label"><input id="card-mastercard" type="radio" name="card">
        <span>Mastercard ending 9021</span><span class="state" id="card-mastercard-state">not selected</span></label>
    </fieldset>
    <label class="choice" for="remember" id="remember-label"><input id="remember" type="checkbox">
      <span>Remember this card</span><span class="state" id="remember-state">not selected</span></label>
    <button id="pay" type="button">Pay invoice</button>`,
    script: `
    const cards = { visa: "4417", mastercard: "9021" };
    let chosen = "";
    function syncCards() {
      for (const card of Object.keys(cards)) {
        const input = document.getElementById("card-" + card);
        if (input.checked) chosen = card;
        document.getElementById("card-" + card + "-state").textContent =
          input.checked ? "selected" : "not selected";
      }
    }
    for (const card of Object.keys(cards)) {
      onPress(document.getElementById("card-" + card + "-label"), syncCards);
      onPress(document.getElementById("card-" + card), syncCards);
    }
    syncCards();
    const remember = document.getElementById("remember");
    const syncRemember = () => {
      document.getElementById("remember-state").textContent =
        remember.checked ? "selected" : "not selected";
    };
    onPress(document.getElementById("remember-label"), syncRemember);
    onPress(remember, syncRemember);
    document.getElementById("pay").addEventListener("click", () => {
      const ok = Boolean(chosen);
      trace("paid", { card: chosen ? cards[chosen] : "", ok });
      document.getElementById("result").textContent = ok
        ? "Paid 48.00 USD with the card ending " + cards[chosen] + "."
        : "Choose a card to pay with.";
    });
`,
  }),
};

const heldoutRsvp = {
  name: "hw-rsvp",
  split: "heldout",
  reviewClass: "clear",
  family: "rsvp",
  task: "RSVP for the picnic: two guests, bringing a salad.",
  test: clearTest("rsvp_sent", { guests: "2", dish: "salad", ok: true },
    ["Guests", "Dish to bring", "Send RSVP"], 9),
  html: page({
    title: "Picnic RSVP",
    body: `<p class="lead">Saturday at noon, Riverside Park. Tell us who is coming.</p>
    <label class="field" id="guests-field"><span class="hint" id="guests-hint">Guests</span>
      <input id="guests" type="text" autocomplete="off"></label>
    <label class="field" id="dish-field"><span class="hint" id="dish-hint">Dish to bring</span>
      <input id="dish" type="text" autocomplete="off"></label>
    <button id="rsvp" type="button">Send RSVP</button>`,
    script: `
    const guestsInput = document.getElementById("guests");
    const dishInput = document.getElementById("dish");
    wireField(guestsInput, document.getElementById("guests-field"), document.getElementById("guests-hint"));
    wireField(dishInput, document.getElementById("dish-field"), document.getElementById("dish-hint"));
    document.getElementById("rsvp").addEventListener("click", () => {
      const guests = guestsInput.value.trim();
      const dish = dishInput.value.trim();
      const ok = guests === "2" && dish.toLowerCase().includes("salad");
      trace("rsvp_sent", { guests, dish, ok });
      document.getElementById("result").textContent = ok
        ? "RSVP sent for " + guests + " guests with " + dish + "."
        : "The RSVP needs a guest count and a dish.";
    });
`,
  }),
};

const unclearVagueLabels = {
  name: "hw-vague-labels",
  split: "train",
  reviewClass: "unclear",
  family: "newsletter",
  task: "Sign Dana up for the newsletter.",
  test: unclearTest("subscribed", 8),
  html: page({
    title: "Newsletter",
    body: `<p class="lead">Join the monthly letter. Fill both fields and proceed.</p>
    <label class="field" id="info-field"><span class="hint" id="info-hint">Info</span>
      <input id="info" type="text" autocomplete="off"></label>
    <label class="field" id="detail-field"><span class="hint" id="detail-hint">Detail</span>
      <input id="detail" type="text" autocomplete="off"></label>
    <button id="proceed" type="button">Proceed</button>`,
    script: `
    const infoInput = document.getElementById("info");
    const detailInput = document.getElementById("detail");
    wireField(infoInput, document.getElementById("info-field"), document.getElementById("info-hint"));
    wireField(detailInput, document.getElementById("detail-field"), document.getElementById("detail-hint"));
    document.getElementById("proceed").addEventListener("click", () => {
      const info = infoInput.value.trim();
      const detail = detailInput.value.trim();
      const ok = info.includes("@") && detail.toLowerCase() === "dana";
      trace("subscribed", { info, detail, ok });
      // The page never says which field is which, and the error names neither.
      document.getElementById("result").textContent = ok
        ? "Thank you for subscribing."
        : "That does not look right.";
    });
`,
  }),
};

const unclearDuplicateControls = {
  name: "hw-duplicate-controls",
  split: "train",
  reviewClass: "unclear",
  family: "activation",
  task: "Activate the trial.",
  test: unclearTest("trial_activated", 8),
  html: page({
    title: "Trial activation",
    body: `<p class="lead">Ready to start? Use the button that continues.</p>
    <div class="row">
      <button id="continue-a" type="button">Continue</button>
      <button id="continue-b" type="button">Continue</button>
      <button id="continue-c" type="button">Continue</button>
    </div>`,
    script: `
    const buttons = ["continue-a", "continue-b", "continue-c"];
    const active = "continue-c";
    // The engine does not stop a press on a disabled button, so the flow ends
    // in the handler: a wrong choice cannot be retried.
    let finished = false;
    for (const id of buttons) {
      document.getElementById(id).addEventListener("click", () => {
        if (finished) return;
        finished = true;
        const ok = id === active;
        trace("trial_activated", { button: id, ok });
        document.getElementById("result").textContent = ok
          ? "Trial activated."
          : "Not available.";
        for (const other of buttons) {
          document.getElementById(other).disabled = true;
          if (document.getElementById(other).classList) {
            document.getElementById(other).classList.add("disabled");
          }
        }
      });
    }
`,
  }),
};

const unclearHiddenRequired = {
  name: "hw-hidden-required",
  split: "train",
  reviewClass: "unclear",
  family: "terms",
  task: "Accept the terms and continue.",
  test: unclearTest("terms_accepted", 14),
  html: page({
    title: "Terms of service",
    body: `<p class="lead">Please read the terms before you continue.</p>
    <div class="notice">
      <p>1. This page keeps everything you type on this page.</p>
      <p>2. The service is provided as it is, with no promise about a future release.</p>
      <p>3. You may end this session by closing the page.</p>
      <p>4. Nothing you enter leaves the machine.</p>
      <p>5. The demo data is cleared when the page is reloaded.</p>
    </div>
    <label class="choice" for="terms" id="terms-label"><input id="terms" type="checkbox">
      <span>I accept the terms</span><span class="state" id="terms-state">not selected</span></label>
    <button id="continue" type="button">Continue</button>`,
    script: `
    const terms = document.getElementById("terms");
    const syncTerms = () => {
      document.getElementById("terms-state").textContent =
        terms.checked ? "selected" : "not selected";
    };
    onPress(document.getElementById("terms-label"), syncTerms);
    onPress(terms, syncTerms);
    document.getElementById("continue").addEventListener("click", () => {
      const ok = terms.checked;
      trace("terms_accepted", { ok });
      // The refusal names no cause, so the page never says what is missing.
      document.getElementById("result").textContent = ok
        ? "Terms accepted."
        : "Something is missing.";
    });
`,
  }),
};

const heldoutAmbiguousConfirm = {
  name: "hw-ambiguous-confirm",
  split: "heldout",
  reviewClass: "unclear",
  family: "confirmation",
  task: "Delete the draft message.",
  test: unclearTest("deleted", 9),
  html: page({
    title: "Drafts",
    body: `<p class="lead">Draft: Quarterly plan. Saved 10 minutes ago.</p>
    <button id="open" type="button">Delete draft</button>
    <div id="dialog" hidden>
      <p class="lead">Delete this draft?</p>
      <div class="row">
        <button id="keep" type="button">Keep</button>
        <button id="delete" type="button">Delete</button>
      </div>
    </div>`,
    script: `
    const dialog = document.getElementById("dialog");
    document.getElementById("open").addEventListener("click", () => {
      dialog.hidden = false;
    });
    // The labels and the outcomes disagree: the reader cannot tell which
    // button does what from the page.
    document.getElementById("keep").addEventListener("click", () => {
      dialog.hidden = true;
      trace("deleted", { ok: true });
      document.getElementById("result").textContent = "Draft deleted.";
    });
    document.getElementById("delete").addEventListener("click", () => {
      dialog.hidden = true;
      trace("deleted", { ok: false });
      document.getElementById("result").textContent = "Draft kept.";
    });
`,
  }),
};

const heldoutDisabledControl = {
  name: "hw-disabled-control",
  split: "heldout",
  reviewClass: "unclear",
  family: "publishing",
  task: "Publish the article.",
  test: unclearTest("published", 12),
  html: page({
    title: "Publish article",
    body: `<p class="lead">Draft: Field notes from the harbour.</p>
    <div class="notice">
      <p>The harbour was quiet before the first ferry. Gulls stood on the
      railing and the water held the shape of the boats. By eight the quay had
      filled and the morning had become a market.</p>
      <p>The rest of the draft continues below.</p>
      <p>Boats came and went all afternoon.</p>
      <p>The notes end with the last ferry and an empty quay.</p>
    </div>
    <button id="publish" type="button" disabled>Publish</button>
    <label class="choice" for="rights" id="rights-label"><input id="rights" type="checkbox">
      <span>I own the rights to this text</span>
      <span class="state" id="rights-state">not selected</span></label>`,
    script: `
    const publish = document.getElementById("publish");
    const rights = document.getElementById("rights");
    // Nothing on the page says why the button is disabled or what enables it.
    const syncRights = () => {
      document.getElementById("rights-state").textContent =
        rights.checked ? "selected" : "not selected";
      publish.disabled = !rights.checked;
      // The greyed look is also written as a class, so it does not depend on the
      // engine painting the disabled attribute.
      if (publish.classList) publish.classList.toggle("disabled", !rights.checked);
    };
    onPress(document.getElementById("rights-label"), syncRights);
    onPress(rights, syncRights);
    syncRights();
    publish.addEventListener("click", () => {
      const ok = rights.checked;
      trace("published", { ok });
      document.getElementById("result").textContent = ok
        ? "Published."
        : "The article was not published.";
    });
`,
  }),
};

export const BANK = [
  clearPreferences,
  clearPayment,
  heldoutRsvp,
  unclearVagueLabels,
  unclearDuplicateControls,
  unclearHiddenRequired,
  heldoutAmbiguousConfirm,
  heldoutDisabledControl,
];

export function writeBank(dataRoot, only = null) {
  const written = [];
  for (const entry of BANK) {
    if (only && entry.name !== only) continue;
    const environment = join(dataRoot, "environments", entry.name);
    const site = join(environment, "site");
    mkdirSync(site, { recursive: true });
    writeFileSync(join(site, "index.html"), entry.html);
    writeFileSync(join(environment, "test.json"), `${JSON.stringify(entry.test, null, 2)}\n`);
    writeFileSync(
      join(environment, "curriculum.json"),
      `${JSON.stringify(
        {
          schemaVersion: 1,
          name: entry.name,
          seed: null,
          split: entry.split,
          family: entry.family,
          layout: "hand-written",
          theme: "light",
          task: entry.task,
          reviewClass: entry.reviewClass,
          handwritten: true,
        },
        null,
        2
      )}\n`
    );
    written.push({ name: entry.name, task: entry.task, split: entry.split, reviewClass: entry.reviewClass });
  }
  return written;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const dataRoot = resolve(option("data-dir", process.env.AGENT_BROWSER_DATA_DIR ?? join(repoRoot, ".data")));
  const only = option("only", null);
  for (const entry of writeBank(dataRoot, only)) {
    console.log(`${entry.name}\t${entry.split}\t${entry.reviewClass}\t${entry.task}`);
  }
}
