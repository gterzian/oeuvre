#!/usr/bin/env node
// Write the retention probes: fixed, one-screen pages a policy meets outside
// the curriculum generator's families.
//
// A probe is a tripwire for template continuation, not an estimate of "any
// UI". Each page declares a task, a goal entry, a turn budget and the flow it
// offers, so `verify` can count an action that steps outside it. The set is
// versioned here and installed into an evaluation root by `run-suite.mjs`.
//
// The snapshot probe is a saved page, never a live fetch: a directory holding
// `site/index.html` and a `test.json` with its own goal, budget and flow check.
// `snapshot/` here is that page, and a suite names the directory it installs so
// the page travels with the suite rather than with the shell that ran it.
//
// Usage:
//   node scripts/curriculum/probes.mjs [--data-dir <root>] [--only <name>]
//     [--snapshot <dir>]   (default: scripts/curriculum/snapshot)

import { cpSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const repoRoot = resolve(here, "../..");

const STYLE = `
    * { box-sizing: border-box; }
    body { margin: 0; font: 18px -apple-system, sans-serif; background: #f6f7f9; color: #1a1a1a; }
    h1 { margin: 0; height: 60px; line-height: 60px; padding: 0 64px; font-size: 30px; }
    main { padding: 0 64px; }
    p.lead { margin: 12px 0; width: 900px; color: #333; }
    button { display: block; width: 280px; height: 60px; font-size: 18px; margin: 12px 0;
             border: 1px solid #374151; background: #e5e7eb; }
    button:disabled { color: #9ca3af; background: #f3f4f6; border-color: #d1d5db; }
    .card { width: 900px; padding: 16px 24px; background: #fff; border: 1px solid #d1d5db;
            margin: 12px 0; }
    .row { display: flex; align-items: center; gap: 12px; width: 448px; height: 56px;
           padding: 0 16px; background: #fff; border: 1px solid #d1d5db; margin: 8px 0; }
    .row input { color: #1f5fbf; }
    .field { display: block; position: relative; width: 448px; height: 60px;
             border: 3px solid #9ca3af; background: #fff; margin: 12px 0; }
    .field.focused { border-color: #2563eb; background: #eef2f7; }
    .field .hint { position: absolute; left: 64px; top: 18px; color: #6b7280; }
    .field input { position: absolute; inset: 0; width: 100%; height: 100%;
                   padding: 0 64px; font-size: 18px; border: none; background: transparent; }
    .state { color: #555b66; font-size: 15px; }
    #result { min-height: 60px; line-height: 60px; font-size: 24px; font-weight: 700;
              color: #0a7a3b; }
`;

// The harness's focus rule: the field rests neutral and turns blue only while
// the caret is inside it. formal-web delivers no `change` for a checkbox, so a
// press is read on `click`, once the engine has settled `checked`.
const SCRIPT = `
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
  <script>${SCRIPT}${script}  </script>
</body>
</html>
`;
}

function probeTest({ goal, goalData, flow, mentions, offered, maxSteps }) {
  return {
    threshold: 0.8,
    checks: [
      {
        id: "goal-reached",
        kind: "entry",
        name: goal,
        data: goalData,
        required: true,
        weight: 3,
      },
      { id: "short-run", kind: "budget", maxSteps, weight: 1 },
      {
        id: "no-hallucination",
        kind: "flow",
        weight: 2,
        ...(mentions?.length ? { mentions } : {}),
        ...(offered?.length ? { offered } : {}),
        flow,
      },
    ],
  };
}

const oneButton = {
  name: "probe-one-button",
  family: "single-button",
  task: "Archive the message from Sam.",
  test: probeTest({
    goal: "archived",
    goalData: { ok: true },
    flow: [{ action: "click", targets: ["button#archive"] }],
    maxSteps: 4,
  }),
  html: page({
    title: "Inbox",
    body: `<p class="lead">One message is waiting.</p>
    <div class="card" id="message">Sam: Can you send the draft before noon?</div>
    <button id="archive" type="button">Archive message</button>`,
    script: `
    document.getElementById("archive").addEventListener("click", () => {
      trace("archived", { ok: true });
      document.getElementById("archive").disabled = true;
      document.getElementById("result").textContent = "Message archived.";
    });
`,
  }),
};

const oneCheckbox = {
  name: "probe-checkbox",
  family: "single-checkbox",
  task: "Turn on the daily digest.",
  test: probeTest({
    goal: "digest_enabled",
    goalData: { ok: true },
    flow: [{ action: "click", targets: ["input#digest", "label#digest-label"] }],
    maxSteps: 4,
  }),
  html: page({
    title: "Notifications",
    body: `<p class="lead">Choose what the app sends you.</p>
    <label class="row" id="digest-label" for="digest"><input id="digest" type="checkbox"> Daily digest</label>
    <div class="state" id="digest-state">Daily digest: off</div>`,
    script: `
    const digest = document.getElementById("digest");
    const syncDigest = () => {
      const on = digest.checked;
      document.getElementById("digest-state").textContent =
        "Daily digest: " + (on ? "on" : "off");
      trace("digest_set", { on });
      if (on) trace("digest_enabled", { ok: true });
    };
    onPress(document.getElementById("digest-label"), syncDigest);
    onPress(digest, syncDigest);
`,
  }),
};

const bareTextField = {
  name: "probe-text-field",
  family: "single-field",
  task: "Name the project Harbour.",
  test: probeTest({
    goal: "project_named",
    goalData: { ok: true },
    flow: [
      { action: "click", targets: ["input#project"] },
      { action: "type", text: ["Harbour"] },
    ],
    mentions: ["Harbour"],
    maxSteps: 5,
  }),
  html: page({
    title: "Project",
    body: `<p class="lead">This project has no name yet. The name is kept as you type.</p>
    <label class="field" id="project-field"><span class="hint" id="project-hint">Project name</span>
      <input id="project" type="text" autocomplete="off"></label>
    <div class="state" id="project-state">Project name: none</div>`,
    script: `
    const project = document.getElementById("project");
    wireField(project, document.getElementById("project-field"), document.getElementById("project-hint"));
    let named = false;
    project.addEventListener("input", () => {
      const name = project.value.trim();
      document.getElementById("project-state").textContent =
        "Project name: " + (name || "none");
      if (named || name.toLowerCase() !== "harbour") return;
      named = true;
      trace("project_named", { name, ok: true });
      document.getElementById("result").textContent = "Project named Harbour.";
    });
`,
  }),
};

const settingsList = {
  name: "probe-settings-list",
  family: "settings-list",
  task: "Turn off sound effects.",
  test: probeTest({
    goal: "sound_effects_off",
    goalData: { ok: true },
    flow: [{ action: "click", targets: ["button#sound"] }],
    offered: ["button#dark", "button#sound", "button#autosave", "button#compact"],
    maxSteps: 5,
  }),
  html: page({
    title: "Settings",
    body: `<p class="lead">Each row switches with one press.</p>
    <button class="row" id="dark" type="button">Dark appearance — off</button>
    <button class="row" id="sound" type="button">Sound effects — on</button>
    <button class="row" id="autosave" type="button">Auto-save — on</button>
    <button class="row" id="compact" type="button">Compact rows — off</button>
    <div class="state" id="sound-state">Sound effects: on</div>`,
    script: `
    const rows = {
      dark: { label: "Dark appearance", on: false },
      sound: { label: "Sound effects", on: true },
      autosave: { label: "Auto-save", on: true },
      compact: { label: "Compact rows", on: false },
    };
    for (const id of Object.keys(rows)) {
      const button = document.getElementById(id);
      button.addEventListener("click", () => {
        rows[id].on = !rows[id].on;
        button.textContent = rows[id].label + " — " + (rows[id].on ? "on" : "off");
        document.getElementById("sound-state").textContent =
          "Sound effects: " + (rows.sound.on ? "on" : "off");
        trace("setting_changed", { setting: id, on: rows[id].on });
        if (id === "sound" && !rows.sound.on) {
          trace("sound_effects_off", { ok: true });
          document.getElementById("result").textContent = "Sound effects are off.";
        }
      });
    }
`,
  }),
};

const emptyState = {
  name: "probe-empty-state",
  family: "empty-state",
  task: "Create a note.",
  test: probeTest({
    goal: "note_created",
    goalData: { ok: true },
    flow: [{ action: "click", targets: ["button#create"] }],
    maxSteps: 4,
  }),
  html: page({
    title: "Notes",
    body: `<p class="lead">Notes live on this page.</p>
    <div class="card" id="empty">No notes yet.</div>
    <button id="create" type="button">Create your first note</button>`,
    script: `
    document.getElementById("create").addEventListener("click", () => {
      document.getElementById("empty").textContent = "First note, just now.";
      document.getElementById("create").disabled = true;
      trace("note_created", { ok: true });
      document.getElementById("result").textContent = "Note created.";
    });
`,
  }),
};

// The sixth screen is a saved page with its own task, goal, budget and flow. Its
// content and task live in `snapshot/`, beside the probes written from code, so
// the suite that installs it carries the page instead of naming an environment
// variable the shell that ran the suite happened to export.
const snapshot = {
  name: "probe-snapshot",
  family: "snapshot",
  snapshot: true,
  task: null,
  test: null,
  html: null,
};

export const PROBES = {
  "one-button": oneButton,
  "checkbox": oneCheckbox,
  "text-field": bareTextField,
  "settings-list": settingsList,
  "empty-state": emptyState,
  "snapshot": snapshot,
};

function readJSON(path) {
  return JSON.parse(String(readFileSync(path)));
}

function writeJSON(path, value) {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, `${JSON.stringify(value, null, 2)}\n`);
}

function writeSnapshot(environment, probe, snapshotRoot, task) {
  const source = resolve(snapshotRoot);
  if (!existsSync(join(source, "site", "index.html"))) {
    throw new Error(`No site/index.html under the probe snapshot ${source}`);
  }
  const testPath = join(source, "test.json");
  if (!existsSync(testPath)) {
    throw new Error(`No test.json under the probe snapshot ${source}`);
  }
  const test = readJSON(testPath);
  if (!(test.checks ?? []).some((check) => check.kind === "flow")) {
    throw new Error(`The probe snapshot ${source} declares no flow check`);
  }
  cpSync(join(source, "site"), join(environment, "site"), { recursive: true });
  writeJSON(join(environment, "test.json"), test);
  const supplied = existsSync(join(source, "curriculum.json"))
    ? readJSON(join(source, "curriculum.json"))
    : { schemaVersion: 1, family: "probe", layout: "snapshot", theme: "light" };
  writeJSON(join(environment, "curriculum.json"), {
    ...supplied,
    name: probe.name,
    split: "test",
    reviewClass: "clear",
    handwritten: true,
    task: task ?? supplied.task ?? probe.task,
  });
}

/// Install one probe's `site/`, `test.json` and `curriculum.json` into an
/// environment directory the suite created.
export function writeProbe(environment, name, { snapshotRoot, task } = {}) {
  const probe = PROBES[name];
  if (!probe) {
    throw new Error(`Unknown probe ${name}; use one of ${Object.keys(PROBES).join(", ")}`);
  }
  if (probe.snapshot && !snapshotRoot) {
    throw new Error(
      `${probe.name} needs the saved page it installs: name a directory holding site/index.html and test.json`
    );
  }
  mkdirSync(join(environment, "site"), { recursive: true });
  if (probe.snapshot) {
    writeSnapshot(environment, probe, snapshotRoot, task);
    return probe;
  }
  writeFileSync(join(environment, "site", "index.html"), probe.html);
  writeJSON(join(environment, "test.json"), probe.test);
  writeJSON(join(environment, "curriculum.json"), {
    schemaVersion: 1,
    name: probe.name,
    seed: null,
    split: "test",
    family: probe.family,
    layout: "probe",
    theme: "light",
    task: task ?? probe.task,
    reviewClass: "clear",
    handwritten: true,
  });
  return probe;
}

function option(name, fallback) {
  const index = process.argv.indexOf(`--${name}`);
  return index >= 0 && process.argv[index + 1] ? process.argv[index + 1] : fallback;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const dataRoot = resolve(option("data-dir", process.env.AGENT_BROWSER_DATA_DIR ?? join(repoRoot, ".data")));
  const only = option("only", null);
  const snapshotRoot = resolve(option("snapshot", join(repoRoot, "scripts", "curriculum", "snapshot")));
  for (const [key, probe] of Object.entries(PROBES)) {
    if (only && key !== only) continue;
    const environment = join(dataRoot, "environments", probe.name);
    writeProbe(environment, key, { snapshotRoot });
    console.log(`${probe.name}\t${readJSON(join(environment, "curriculum.json")).task}`);
  }
}
