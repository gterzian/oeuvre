#!/usr/bin/env node
// Drive a teacher run through the app's Agent domain.
//
// The teacher is the coding agent, not the model. Each `act` batch runs through
// the same ActionPlayer/CaptureService path the model's `act` tool uses, so the
// conversation records the real pointer, result line and capture. The thinking
// text is the grounded reasoning that goes into the `<think>` block before the
// tool call, which is what the training target learns.
//
// Usage:
//   scripts/teacher.mjs start <name> "<task>"
//   scripts/teacher.mjs act --file <call.json>
//   scripts/teacher.mjs act --call '<json>' --thinking '<text>'
//   scripts/teacher.mjs state
//   scripts/teacher.mjs finish "<reply>"
//   scripts/teacher.mjs stop
//
// A call file is one act call plus its reasoning, for example
// {"action":"click","coordinate":[163,718],"thinking":"..."}.

import { existsSync } from "node:fs";
import { readFile, writeFile } from "node:fs/promises";
import { join } from "node:path";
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
  parseArgs,
  setCurrentRun,
  siteDir,
  sleep,
  waitForPageTarget,
  writeImmutableJSON,
  writeJSON,
} from "../.agents/skills/agent-browser-test/scripts/lib.mjs";

const parsed = parseArgs(process.argv.slice(2));
const command = parsed.positional[0];

function usage() {
  console.error(
    "Usage: scripts/teacher.mjs start <name> \"<task>\" | act --file <call.json> | state | finish \"<reply>\" | stop"
  );
  process.exit(2);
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

async function navigate(client, url) {
  let loaded = false;
  for (let attempt = 0; attempt < 40 && !loaded; attempt += 1) {
    try {
      const load = new Promise((resolve) => {
        const off = client.onEvent("Page.loadEventFired", () => {
          off();
          resolve();
        });
        setTimeout(() => {
          off();
          resolve();
        }, 3000);
      });
      await client.send("Page.navigate", { url });
      await load;
      loaded = true;
    } catch (error) {
      if (attempt === 39) throw error;
      await sleep(250);
    }
  }
}

async function reload(client) {
  const loaded = new Promise((resolve) => {
    const off = client.onEvent("Page.loadEventFired", () => {
      off();
      resolve();
    });
    setTimeout(() => {
      off();
      resolve();
    }, 3000);
  });
  await client.send("Page.reload", { ignoreCache: true });
  await loaded;
}

async function start() {
  const name = parsed.positional[1];
  const task = parsed.positional.slice(2).join(" ").trim();
  if (!name || !task) usage();
  const site = siteDir(name);
  await installTrace(site);
  const url = fileURLFor(site);
  const runURL = `${url}${url.includes("?") ? "&" : "?"}teacher=${Date.now()}`;
  const app = await ensureApp();
  if (!(await waitForPageTarget())) {
    console.error("The agent tab did not appear. Check the app log.");
    process.exit(1);
  }
  const { client } = await connectCDP();
  try {
    await navigate(client, runURL);
    await reload(client);
    let initialCapture = null;
    const off = client.onEvent("Agent.stepAdded", (params) => {
      if (params.capturePath) initialCapture = params.capturePath;
    });
    await client.send("Agent.startTask", {
      task,
      url: runURL,
      siteLabel: name,
      teacher: true,
    });
    const state = await waitForState(
      client,
      (current) => current.status === "running" && initialCapture,
      30_000
    );
    off();
    const runDir = state.trajectoryDirectory ?? "";
    const meta = {
      attemptID: newAttemptID(),
      name,
      site,
      url: runURL,
      siteLabel: name,
      launchedAt: new Date().toISOString(),
      appReused: app.reused,
      dataRoot,
      runDir,
      recordPath: join(runDir, "record.json"),
    };
    await writeJSON(join(environmentDir(name), "last-launch.json"), meta);
    await setCurrentRun(meta);
    console.log(
      JSON.stringify(
        {
          runDir,
          status: state.status,
          initialCapture,
        },
        null,
        2
      )
    );
  } finally {
    client.close();
  }
}

async function act() {
  let call = null;
  const file = parsed.options.get("file");
  if (typeof file === "string") {
    call = JSON.parse(await readFile(file, "utf8"));
  } else {
    const callText = parsed.options.get("call");
    if (typeof callText !== "string") usage();
    call = { ...JSON.parse(callText), thinking: parsed.options.get("thinking") ?? "" };
  }
  if (!call || typeof call.action !== "string") {
    console.error("A call needs an action name.");
    process.exit(2);
  }
  const runMeta = await currentRun();
  if (!runMeta?.runDir) {
    console.error("No teacher run. Run `start` first.");
    process.exit(2);
  }
  const { client, jsEval } = await connectCDP();
  try {
    const before = await client.send("Agent.getState");
    const beforeCount = (before.steps ?? []).length;
    await client.send("Agent.act", call);
    const state = await waitForState(
      client,
      (current) =>
        (current.steps ?? []).length > beforeCount
        || current.status === "stopped"
        || current.status === "finished"
    );
    const step = (state.steps ?? [])[state.steps.length - 1];
    console.log(
      JSON.stringify(
        {
          status: state.status,
          stepCount: state.stepCount,
          results: step?.results ?? [],
          captures: step?.captures ?? [],
        },
        null,
        2
      )
    );
    // A call that ends the task ends the run: the record is written here, so an
    // `act` sequence needs no separate `finish` to be verifiable.
    if (TERMINAL.has(state.status)) {
      await finalize(state, state.finalReply ?? "", runMeta, client, jsEval);
    }
  } finally {
    client.close();
  }
}

async function state() {
  const { client } = await connectCDP();
  try {
    console.log(JSON.stringify(await client.send("Agent.getState"), null, 2));
  } finally {
    client.close();
  }
}

const TERMINAL = new Set(["finished", "stopped", "declined"]);

/// Writes the run's record, its page log and its identity. Both ways of ending
/// a teacher run come through here: `finish`, and an `act` whose call was itself
/// the end of the task. A run whose record is missing cannot be verified, and
/// every verify reads it.
async function finalize(state, reply, runMeta, client, jsEval) {
  const runDir = state.trajectoryDirectory || runMeta.runDir;
  if (existsSync(join(runDir, "record.json"))) {
    console.log(JSON.stringify({ status: state.status, runDir, finalReply: state.finalReply ?? reply }, null, 2));
    return;
  }
    const browserLog = await dumpBrowserLog(client, jsEval);
    const logText =
      browserLog.map((entry) => JSON.stringify(entry)).join("\n") +
      (browserLog.length ? "\n" : "");
    const record = {
      schemaVersion: 1,
      name: runMeta.name,
      siteLabel: state.siteLabel ?? runMeta.siteLabel ?? runMeta.name,
      site: runMeta.site,
      url: runMeta.url,
      task: state.task ?? "",
      seed: state.seed ?? null,
      prompt: state.task ?? "",
      startedAt: runMeta.launchedAt,
      finishedAt: new Date().toISOString(),
      timedOut: false,
      status: state.status,
      finalReply: state.finalReply ?? reply,
      stepCount: state.stepCount ?? 0,
      turnCount: state.turnCount ?? 0,
      steps: state.steps ?? [],
      conversationPath: state.conversationPath ?? "",
      trajectoryDirectory: runDir,
      logPath: join(runDir, "app-log.jsonl"),
      adapter: state.adapter ?? "base",
      teacher: true,
    };
    const conversation = JSON.parse(
      await readFile(join(runDir, "conversation.json"), "utf8")
    );
    record.runID = conversation.id;
    record.attemptID = runMeta.attemptID ?? null;
    await writeJSON(join(runDir, "record.json"), record);
    await writeJSON(join(environmentDir(runMeta.name), "last-run.json"), record);
    await writeFile(join(runDir, "app-log.jsonl"), logText);
    const completedMeta = {
      ...runMeta,
      runDir,
      recordPath: join(runDir, "record.json"),
    };
    const identity = await buildRunIdentity(completedMeta, {
      split: "teacher",
      trainingAllowed: true,
      cohortID: `teacher-${conversation.id}`,
    });
    await writeImmutableJSON(join(runDir, "run-identity.json"), identity);
    await setCurrentRun(completedMeta);
    console.log(JSON.stringify({ status: state.status, runDir, finalReply: state.finalReply }, null, 2));
}

async function finish() {
  const reply = parsed.positional.slice(1).join(" ").trim();
  if (!reply) usage();
  const runMeta = await currentRun();
  if (!runMeta?.runDir) {
    console.error("No teacher run. Run `start` first.");
    process.exit(2);
  }
  const { client, jsEval } = await connectCDP();
  try {
    await client.send("Agent.finishTask", { reply });
    const state = await waitForState(
      client,
      (current) => TERMINAL.has(current.status),
      60_000
    );
    await finalize(state, reply, runMeta, client, jsEval);
  } finally {
    client.close();
  }
}

async function stop() {
  const { client } = await connectCDP();
  try {
    await client.send("Agent.stopTask");
    console.log("stopped");
  } finally {
    client.close();
  }
}

switch (command) {
  case "start":
    await start();
    break;
  case "act":
    await act();
    break;
  case "state":
    await state();
    break;
  case "finish":
    await finish();
    break;
  case "stop":
    await stop();
    break;
  default:
    usage();
}
