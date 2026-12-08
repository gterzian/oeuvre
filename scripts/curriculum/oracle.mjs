#!/usr/bin/env node
// Drive a generated curriculum page with a scripted oracle.
//
// The oracle knows which controls the generator placed and where they are, so
// it can click their visible centres and type their expected values. Every
// action goes through the app's `Agent.act` domain as a `mobile_use` call, so
// the run records the same screenshots, result lines and conversation a model
// turn would produce.
//
// Usage:
//   node scripts/curriculum/oracle.mjs <environment> [--timeout 300]
//
// The environment must carry curriculum.json written by generate.mjs.

import { execFileSync } from "node:child_process";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  buildRunIdentity,
  connectCDP,
  currentRun,
  dataRoot,
  dumpBrowserLog,
  ensureApp,
  environmentDir,
  fileURLFor,
  installTrace,
  newAttemptID,
  setCurrentRun,
  siteDir,
  sleep,
  waitForPageTarget,
  writeImmutableJSON,
  writeJSON,
} from "../../.agents/skills/agent-browser-test/scripts/lib.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const repoRoot = resolve(here, "../..");
const verifyScript = join(
  repoRoot,
  ".agents",
  "skills",
  "agent-browser-test",
  "scripts",
  "verify"
);
const rateScript = join(
  repoRoot,
  ".agents",
  "skills",
  "agent-browser-test",
  "scripts",
  "rate"
);

const args = process.argv.slice(2);
const name = args.find((argument) => !argument.startsWith("--"));
function option(optionName, fallback) {
  const index = args.indexOf(`--${optionName}`);
  return index >= 0 && args[index + 1] ? args[index + 1] : fallback;
}
const timeoutSeconds = Number(option("timeout", 300));
// The app's viewport is fixed by AgentService. The page's window.innerWidth
// getter is not a number in formal-web, so the oracle supplies the size the
// capture and the 999-point map are built from.
const APP_VIEWPORT = { width: 1280, height: 720 };

// Pure planning helpers, exported for the Node test suite.

export function screenPoint(rect, viewport) {
  const x = ((rect.x + rect.width / 2) / viewport.width) * 999;
  const y = ((rect.y + rect.height / 2) / viewport.height) * 999;
  return {
    x: Math.max(0, Math.min(999, Math.round(x))),
    y: Math.max(0, Math.min(999, Math.round(y))),
  };
}

export function positionWords(rect, viewport) {
  const centerX = rect.x + rect.width / 2;
  const centerY = rect.y + rect.height / 2;
  const horizontal = centerX < viewport.width / 3
    ? "left"
    : centerX > (viewport.width * 2) / 3
      ? "right"
      : "middle";
  const vertical = centerY < viewport.height / 3
    ? "top"
    : centerY > (viewport.height * 2) / 3
      ? "bottom"
      : "middle";
  return vertical === "middle" && horizontal === "middle"
    ? "middle of the page"
    : `${vertical}-${horizontal} of the page`;
}

function controlByRole(spec, role) {
  return spec.controls.find((control) => control.role === role);
}

function clickedControl(state, id) {
  return state.controls?.find((control) => control.id === id) ?? null;
}

function think(spec, control, state, action) {
  const visible = clickedControl(state, control.id) ?? control;
  const where = positionWords(visible.rect, state.viewport);
  if (action === "type") {
    return `The ${control.label} field is the box at the ${where}. It is ${
      visible.value ? `showing ${JSON.stringify(visible.value)}` : "empty"
    }, so I'll type ${JSON.stringify(control.expected)}.`;
  }
  if (action === "scroll") {
    return `The ${control.label} control is below the visible part of the page, so I'll swipe up to bring it into view.`;
  }
  if (control.role === "submit") {
    return `The form shows ${state.result || "the fields I filled"}, so I'll click the ${control.label} button at the ${where}.`;
  }
  if (control.kind === "checkbox" || control.kind === "radio") {
    return `The ${control.label} ${
      control.kind === "checkbox" ? "checkbox" : "option"
    } is at the ${where} and is ${
      visible.checked ? "already selected" : "not selected"
    }, so I'll click its centre.`;
  }
  if (control.role === "open") {
    return `The ${control.label} button is at the ${where}. I'll click it to open the notice.`;
  }
  if (control.role === "accept") {
    return `The notice is open and its ${control.label} button is at the ${where}. I'll click it.`;
  }
  return `The ${control.label} control is at the ${where}. I'll click its centre.`;
}

export function nextAction(spec, state, attempts = {}) {
  if (state.done) {
    return {
      kind: "terminate",
      status: "success",
      thinking: `The page shows ${state.result}, so the task is complete.`,
    };
  }

  const visible = (control) => {
    const current = clickedControl(state, control.id);
    return current && current.visible && !current.hidden;
  };
  const onScreen = (control) => {
    const current = clickedControl(state, control.id);
    if (!current?.rect) return true;
    return current.rect.y >= 0
      && current.rect.y + current.rect.height <= state.viewport.height;
  };
  const scroll = (control) => ({
    kind: "swipe",
    control,
    coordinate: [Math.round(state.viewport.width / 2), Math.round(state.viewport.height * 0.82)],
    coordinate2: [Math.round(state.viewport.width / 2), Math.round(state.viewport.height * 0.2)],
    thinking: think(spec, control, state, "scroll"),
  });
  const click = (control) => ({
    kind: "click",
    control,
    coordinate: (() => {
      const point = screenPoint(clickedControl(state, control.id).rect, state.viewport);
      return [point.x, point.y];
    })(),
    thinking: think(spec, control, state, "click"),
  });
  const type = (control) => ({
    kind: "type",
    control,
    text: control.expected,
    thinking: think(spec, control, state, "type"),
  });

  const first = (controls) => controls.find((control) => visible(control));

  if (spec.family === "dialog") {
    const accept = controlByRole(spec, "accept");
    if (accept && visible(accept)) {
      return click(accept);
    }
    const open = controlByRole(spec, "open");
    if (open && visible(open)) {
      return click(open);
    }
    return { kind: "fail", reason: "the notice controls were not visible" };
  }

  const inputs = spec.controls.filter((control) => control.role === "input");
  for (const control of inputs) {
    const current = clickedControl(state, control.id);
    if (!current || current.value === control.expected) continue;
    if (!visible(control)) {
      return { kind: "fail", reason: `${control.label} was not visible` };
    }
    if (!onScreen(control)) return scroll(control);
    if ((attempts[control.id] ?? 0) > 3) {
      return { kind: "fail", reason: `${control.label} did not take the value` };
    }
    // A press and the typing that follows it are two calls; the harness
    // refuses a type that no press in the same batch preceded, so alternate
    // them until the page reports the value.
    return (attempts[control.id] ?? 0) % 2 === 0 ? click(control) : type(control);
  }

  for (const control of spec.controls) {
    if (control.role !== "toggle" && control.role !== "choice") continue;
    if (control.kind !== "checkbox" && control.kind !== "radio") continue;
    const current = clickedControl(state, control.id);
    if (!current || current.checked) continue;
    if (control.role === "choice" && !control.expected) continue;
    if (!visible(control)) return { kind: "fail", reason: `${control.label} was not visible` };
    if (!onScreen(control)) return scroll(control);
    return click(control);
  }

  const submit = controlByRole(spec, "submit");
  if (submit) {
    const current = clickedControl(state, submit.id);
    if (current && !current.disabled) {
      if (!visible(submit)) return { kind: "fail", reason: `${submit.label} was not visible` };
      if (!onScreen(submit)) return scroll(submit);
      return click(submit);
    }
  }

  const remaining = first(spec.controls.filter((control) => !["submit", "toggle", "choice"].includes(control.role)));
  if (remaining) return click(remaining);
  return { kind: "fail", reason: `no action makes progress from ${JSON.stringify(state.result)}` };
}

async function navigate(client, url) {
  for (let attempt = 0; attempt < 40; attempt += 1) {
    try {
      const loaded = new Promise((resolveLoad) => {
        const off = client.onEvent("Page.loadEventFired", () => {
          off();
          resolveLoad();
        });
        setTimeout(() => {
          off();
          resolveLoad();
        }, 3000);
      });
      await client.send("Page.navigate", { url });
      await loaded;
      return;
    } catch (error) {
      if (attempt === 39) throw error;
      await sleep(250);
    }
  }
}

async function waitForState(client, predicate, timeoutMs = 120_000) {
  const deadline = Date.now() + timeoutMs;
  let state = {};
  while (Date.now() < deadline) {
    state = await client.send("Agent.getState");
    if (predicate(state)) return state;
    await sleep(200);
  }
  return state;
}

async function main() {
  if (!name) {
    console.error("Usage: node scripts/curriculum/oracle.mjs <environment> [--timeout 300]");
    process.exit(2);
  }
  const curriculumPath = join(environmentDir(name), "curriculum.json");
  const curriculum = JSON.parse(await readFile(curriculumPath, "utf8"));
  const spec = curriculum.spec;
  const site = siteDir(name);
  await installTrace(site);
  const url = fileURLFor(site);
  const app = await ensureApp();
  if (!(await waitForPageTarget())) {
    throw new Error("The agent tab did not appear. Check the app log.");
  }
  const { client, jsEval } = await connectCDP();
  const runMeta = {
    attemptID: newAttemptID(),
    name,
    site,
    url,
    siteLabel: name,
    launchedAt: new Date().toISOString(),
    appReused: app.reused,
    dataRoot,
  };
  try {
    await navigate(client, url);
    let initialCapture = null;
    const off = client.onEvent("Agent.stepAdded", (params) => {
      if (params.capturePath) initialCapture = params.capturePath;
    });
    const started = await client.send("Agent.startTask", {
      task: curriculum.task,
      url,
      siteLabel: name,
      teacher: true,
      seed: String(curriculum.seed),
    });
    if (started?.error) throw new Error(started.error);
    const running = await waitForState(
      client,
      (state) => state.status === "running" && state.stepCount >= 0 && initialCapture,
      30_000
    );
    off();
    runMeta.runDir = running.trajectoryDirectory;
    await writeJSON(join(environmentDir(name), "last-launch.json"), runMeta);
    await setCurrentRun(runMeta);

    const attempts = {};
    const deadline = Date.now() + timeoutSeconds * 1000;
    for (let step = 0; step < 40; step += 1) {
      if (Date.now() > deadline) throw new Error(`the oracle timed out after ${timeoutSeconds}s`);
      const state = await jsEval(client, "window.__curriculumState ? window.__curriculumState() : null");
      if (!state) throw new Error("the page did not expose __curriculumState");
      state.viewport = APP_VIEWPORT;
      const action = nextAction(spec, state, attempts);
      if (action.kind === "fail") throw new Error(action.reason);
      const before = await client.send("Agent.getState");
      const beforeCount = (before.steps ?? []).length;
      const call = { action: action.kind, thinking: action.thinking };
      if (action.kind === "click" || action.kind === "swipe") {
        call.coordinate = action.coordinate;
      }
      if (action.kind === "swipe") call.coordinate2 = action.coordinate2;
      if (action.kind === "type") call.text = action.text;
      if (action.kind === "terminate") call.status = action.status;
      if (action.control && (action.kind === "click" || action.kind === "type")) {
        attempts[action.control.id] = (attempts[action.control.id] ?? 0) + 1;
      }
      await client.send("Agent.act", call);
      const after = await waitForState(
        client,
        (current) =>
          current.status === "finished"
          || current.status === "stopped"
          || (current.steps ?? []).length > beforeCount,
        180_000
      );
      if (after.status === "finished" || after.status === "stopped") {
        if (action.kind !== "terminate") {
          throw new Error(`the run stopped before the oracle finished: ${after.finalReply}`);
        }
        break;
      }
    }

    const state = await waitForState(
      client,
      (current) => current.status === "finished" || current.status === "stopped",
      60_000
    );
    const browserLog = await dumpBrowserLog(client, jsEval);
    const runDir = state.trajectoryDirectory || runMeta.runDir;
    const logText = browserLog.map((entry) => JSON.stringify(entry)).join("\n")
      + (browserLog.length ? "\n" : "");
    await mkdir(runDir, { recursive: true });
    const conversation = JSON.parse(await readFile(join(runDir, "conversation.json"), "utf8"));
    const record = {
      schemaVersion: 1,
      name,
      siteLabel: name,
      site,
      url,
      task: state.task ?? curriculum.task,
      seed: String(curriculum.seed),
      prompt: state.task ?? curriculum.task,
      startedAt: runMeta.launchedAt,
      finishedAt: new Date().toISOString(),
      timedOut: false,
      status: state.status,
      finalReply: state.finalReply ?? "",
      stepCount: state.stepCount ?? 0,
      turnCount: state.turnCount ?? 0,
      steps: state.steps ?? [],
      conversationPath: state.conversationPath ?? "",
      trajectoryDirectory: runDir,
      logPath: join(runDir, "app-log.jsonl"),
      adapter: state.adapter ?? "base",
      teacher: true,
      oracle: true,
      family: curriculum.family,
      split: curriculum.split,
      curriculum: { seed: curriculum.seed, index: curriculum.index, parent: curriculum.parent },
    };
    record.runID = conversation.id;
    record.attemptID = runMeta.attemptID;
    await writeFile(join(runDir, "app-log.jsonl"), logText);
    await writeJSON(join(runDir, "record.json"), record);
    await writeJSON(join(environmentDir(name), "last-run.json"), record);
    const completedMeta = { ...runMeta, runDir, recordPath: join(runDir, "record.json") };
    const heldout = curriculum.split === "heldout";
    const identity = await buildRunIdentity(completedMeta, {
      split: heldout ? "test" : "teacher",
      trainingAllowed: !heldout,
      cohortID: heldout ? `heldout-${conversation.id}` : `teacher-${conversation.id}`,
    });
    await writeImmutableJSON(join(runDir, "run-identity.json"), identity);
    await setCurrentRun(completedMeta);
    client.close();

    const environment = { ...process.env, AGENT_BROWSER_DATA_DIR: dataRoot };
    const verify = execFileSync(process.execPath, [verifyScript, name], {
      cwd: repoRoot,
      env: environment,
      encoding: "utf8",
    });
    process.stdout.write(verify);
    if (!verify.includes("SUCCESS")) {
      throw new Error(`verify did not report success:\n${verify}`);
    }
    // A held-out run is evidence, not a demonstration: it is never rated into
    // the trainer.
    if (!heldout) {
      execFileSync(
        process.execPath,
        [
          rateScript,
          "95",
          "Every required check passed and the page's own goal line was reached.",
          "--run",
          runDir,
        ],
        { cwd: repoRoot, env: environment, encoding: "utf8" }
      );
    }
    console.log(JSON.stringify({ runDir, family: curriculum.family, steps: record.stepCount }, null, 2));
  } finally {
    client.close();
  }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  main().catch((error) => {
    console.error(error instanceof Error ? error.stack ?? error.message : String(error));
    process.exit(1);
  });
}
