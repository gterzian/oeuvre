#!/usr/bin/env node
// Ask the model to complete a page task while reviewing the page's clarity.
//
// The review run uses the same act contract as a task run. When the model
// finds the page unclear it records a critique and declines the task; that
// ends the run `declined` and is a completed review, not a failed task. The
// final reply is written to the environment's review.json and printed for the
// coding agent that wrote the page.
//
// Usage:
//   node scripts/curriculum/review.mjs <environment> [--task "<task>"]
//        [--timeout 300] [--adapter base]
//
// A generated environment carries its task in curriculum.json. A hand-written
// environment passes --task and can be reviewed the same way.

import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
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

const args = process.argv.slice(2);
const name = args.find((argument) => !argument.startsWith("--"));
function option(optionName, fallback) {
  const index = args.indexOf(`--${optionName}`);
  return index >= 0 && args[index + 1] ? args[index + 1] : fallback;
}
const timeoutSeconds = Number(option("timeout", 300));
const adapter = option("adapter", "base");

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

async function waitForState(client, predicate, timeoutMs = 180_000) {
  const deadline = Date.now() + timeoutMs;
  let state = {};
  while (Date.now() < deadline) {
    state = await client.send("Agent.getState");
    if (predicate(state)) return state;
    await sleep(250);
  }
  return state;
}

function appendReviewLedger(entry) {
  const path = join(dataRoot, "curriculum", "reviews.json");
  const ledger = readJSONSync(path) ?? { schemaVersion: 1, reviews: [] };
  ledger.reviews.push(entry);
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, `${JSON.stringify(ledger, null, 2)}\n`);
}

// Small synchronous helpers keep the ledger append atomic enough for one
// operator at a time without pulling a dependency into the skill.
function readJSONSync(path) {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch {
    return null;
  }
}

async function main() {
  if (!name) {
    console.error("Usage: node scripts/curriculum/review.mjs <environment> [--task <text>]");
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
      review: true,
      adapter,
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

    const deadline = Date.now() + timeoutSeconds * 1000;
    let state = await client.send("Agent.getState");
    while (state.status === "running" && Date.now() < deadline) {
      await sleep(250);
      state = await client.send("Agent.getState");
    }
    if (state.status === "running") {
      await client.send("Agent.stopTask").catch(() => {});
      state = await waitForState(
        client,
        (current) => current.status !== "running",
        30_000
      );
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
      timedOut: state.status === "running",
      status: state.status,
      finalReply: state.finalReply ?? "",
      stepCount: state.stepCount ?? 0,
      turnCount: state.turnCount ?? 0,
      steps: state.steps ?? [],
      conversationPath: state.conversationPath ?? "",
      trajectoryDirectory: runDir,
      logPath: join(runDir, "app-log.jsonl"),
      adapter: state.adapter ?? adapter,
      teacher: false,
      review: true,
    };
    record.runID = conversation.id;
    record.attemptID = runMeta.attemptID;
    await writeFile(join(runDir, "app-log.jsonl"), logText);
    await writeJSON(join(runDir, "record.json"), record);
    await writeJSON(join(environment, "last-run.json"), record);
    const completedMeta = { ...runMeta, runDir, recordPath: join(runDir, "record.json") };
    const identity = await buildRunIdentity(completedMeta, {
      split: "review",
      trainingAllowed: false,
      cohortID: `review-${conversation.id}`,
    });
    await writeImmutableJSON(join(runDir, "run-identity.json"), identity);
    await setCurrentRun(completedMeta);
    client.close();

    let verdict = "failed";
    let critique = "";
    let verify = null;
    // A declined finish is the model reporting a page problem: a request to
    // the coding agent, not a failed run. A completed run is judged by the
    // page's own checks, which is what makes the page training-eligible.
    if (state.status === "declined") {
      verdict = "revise";
      critique = state.finalReply ?? "";
    } else if (state.status === "finished") {
      try {
        verify = execFileSync(process.execPath, [verifyScript, name], {
          cwd: repoRoot,
          env: { ...process.env, AGENT_BROWSER_DATA_DIR: dataRoot },
          encoding: "utf8",
        });
        verdict = verify.includes("SUCCESS") ? "clear" : "failed";
      } catch (error) {
        verify = `${error.stdout ?? ""}${error.stderr ?? ""}`;
        verdict = "failed";
      }
    }

    const review = {
      schemaVersion: 1,
      rubricVersion: RUBRIC_VERSION,
      name,
      task,
      runDir,
      runID: record.runID,
      attemptID: record.attemptID,
      identityHash: identity.identityHash,
      verdict,
      critique,
      finalReply: record.finalReply,
      status: record.status,
      family: curriculum?.family ?? null,
      split: curriculum?.split ?? null,
      adapter: record.adapter,
      reviewedAt: new Date().toISOString(),
      verify: verify ? verify.split("\n").slice(0, 12) : null,
    };
    await writeJSON(join(environment, "review.json"), review);
    appendReviewLedger(review);

    if (verdict === "revise") {
      process.stdout.write(`REVISE ${name}\n${critique}\n`);
    } else if (verdict === "clear") {
      process.stdout.write(`CLEAR ${name}\n${record.finalReply}\n`);
    } else {
      process.stdout.write(`FAILED ${name}\n${record.finalReply}\n`);
    }
    process.stdout.write(`run: ${runDir}\n`);
    process.stdout.write(`review: ${join(environment, "review.json")}\n`);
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
