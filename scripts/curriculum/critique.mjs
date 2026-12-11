#!/usr/bin/env node
// Record a scripted critique demonstration on an unclear page.
//
// The teacher run uses review mode, so a mobile_use critique call ends the run
// `reviewed`. The critique is the training target: it teaches the policy to
// report a page problem instead of guessing. The environment's review.json is
// marked `revise`, and the coding agent uses the text to change the page.
//
// Usage:
//   node scripts/curriculum/critique.mjs <environment> \
//     --review "<what is unclear and the smallest fix>" \
//     --thinking "<why the page is unclear>" \
//     [--task "<task>"] [--timeout 180]

import { execFileSync } from "node:child_process";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  buildRunIdentity,
  connectCDP,
  dataRoot,
  dumpBrowserLog,
  ensureApp,
  environmentDir,
  fileURLFor,
  installTrace,
  newAttemptID,
  readJSON,
  setCurrentRun,
  siteDir,
  sleep,
  waitForPageTarget,
  writeImmutableJSON,
  writeJSON,
} from "../../.agents/skills/agent-browser-test/scripts/lib.mjs";
import { RUBRIC_VERSION } from "./rubric.mjs";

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
const timeoutSeconds = Number(option("timeout", 180));
const review = option("review", "");
const thinking = option("thinking", review);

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

async function waitForState(client, predicate, timeoutMs = 60_000) {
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
  if (!name || !review) {
    console.error(
      "Usage: node scripts/curriculum/critique.mjs <environment> --review \"<critique>\" [--thinking \"<thought>\"]"
    );
    process.exit(2);
  }
  const environment = environmentDir(name);
  const curriculum = await readJSON(join(environment, "curriculum.json"));
  const task = option("task", curriculum?.task ?? "");
  if (!task) {
    console.error("No task. Pass --task for a hand-written environment.");
    process.exit(2);
  }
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
      task,
      url,
      siteLabel: name,
      seed: curriculum ? String(curriculum.seed) : null,
      teacher: true,
      review: true,
    });
    if (started?.error) throw new Error(started.error);
    const running = await waitForState(
      client,
      (state) => state.status === "running" && initialCapture,
      30_000
    );
    off();
    runMeta.runDir = running.trajectoryDirectory;
    await writeJSON(join(environment, "last-launch.json"), runMeta);
    await setCurrentRun(runMeta);

    await client.send("Agent.act", {
      action: "critique",
      text: review,
      thinking,
    });
    const state = await waitForState(
      client,
      (current) =>
        current.status === "reviewed"
        || current.status === "finished"
        || current.status === "stopped",
      60_000
    );
    if (state.status !== "reviewed") {
      throw new Error(`the critique ended as ${state.status}: ${state.finalReply}`);
    }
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
      task,
      seed: curriculum ? String(curriculum.seed) : null,
      prompt: task,
      startedAt: runMeta.launchedAt,
      finishedAt: new Date().toISOString(),
      timedOut: false,
      status: state.status,
      finalReply: state.finalReply ?? review,
      stepCount: state.stepCount ?? 0,
      turnCount: state.turnCount ?? 0,
      steps: state.steps ?? [],
      conversationPath: state.conversationPath ?? "",
      trajectoryDirectory: runDir,
      logPath: join(runDir, "app-log.jsonl"),
      adapter: state.adapter ?? "base",
      teacher: true,
      review: true,
      critiqueDemo: true,
    };
    record.runID = conversation.id;
    record.attemptID = runMeta.attemptID;
    await writeFile(join(runDir, "app-log.jsonl"), logText);
    await writeJSON(join(runDir, "record.json"), record);
    await writeJSON(join(environment, "last-run.json"), record);
    const completedMeta = { ...runMeta, runDir, recordPath: join(runDir, "record.json") };
    const identity = await buildRunIdentity(completedMeta, {
      split: "teacher",
      trainingAllowed: true,
      cohortID: `teacher-${conversation.id}`,
    });
    await writeImmutableJSON(join(runDir, "run-identity.json"), identity);
    await setCurrentRun(completedMeta);
    client.close();

    const childEnvironment = { ...process.env, AGENT_BROWSER_DATA_DIR: dataRoot };
    const verify = execFileSync(process.execPath, [verifyScript, name], {
      cwd: repoRoot,
      env: childEnvironment,
      encoding: "utf8",
    });
    process.stdout.write(verify);
    execFileSync(
      process.execPath,
      [
        rateScript,
        "95",
        "Scripted design review demonstrating the critique target.",
        "--run",
        runDir,
      ],
      { cwd: repoRoot, env: childEnvironment, encoding: "utf8" }
    );
    const pageReview = {
      schemaVersion: 1,
      rubricVersion: RUBRIC_VERSION,
      name,
      task,
      runDir,
      runID: record.runID,
      attemptID: record.attemptID,
      identityHash: identity.identityHash,
      verdict: "revise",
      critique: review,
      finalReply: record.finalReply,
      status: record.status,
      family: curriculum?.family ?? null,
      split: curriculum?.split ?? null,
      source: "scripted-critique",
      reviewedAt: new Date().toISOString(),
    };
    await writeJSON(join(environment, "review.json"), pageReview);
    console.log(JSON.stringify({ name, verdict: "revise", runDir, critique: review }, null, 2));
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
