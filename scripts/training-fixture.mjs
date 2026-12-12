#!/usr/bin/env node
// Write a scratch data directory whose trajectories are copies of one real
// assistant turn, so a training session can be exercised in a minute.
//
// The fixture runs the trainer, it does not teach anything: every run holds the
// same one-example conversation, so the loss stays flat across steps and one
// step's turn=/peak=/elapsed= reads like the real session's per-step cost. The
// window and the target are a real trajectory's own messages, so the capture,
// the prompt and the target are the harness's, and only the repetition is
// invented.
//
// The copied turn has to continue the session's generation prompt: a session
// with thinking disabled opens an empty <think> block, so a target that carries
// reasoning cannot follow it and the trainer refuses the example. The fixture
// picks a source that matches the settings' thinking flag and refuses a turn
// that does not, rather than write a root that dies at step 0.
//
// It writes to its own data directory. Nothing here may enter the pool a real
// session trains from, and an adapter it produces is a fixture artifact, not a
// candidate: its rating records "synthetic": true, which keeps it out of the
// active/candidate comparison.
//
// Usage:
//   node scripts/training-fixture.mjs [--data-dir <dir>] [--source <trajectory>]
//     [--count N] [--step K] [--settings <settings.json>]
//
// The default source is the first trajectory in the repository's data
// directory whose turn at `--step` continues the generation prompt the given
// settings produce; `--step 1` uses the first assistant turn, whose window is
// just the task and the initial capture.

import { cp, mkdir, readFile, readdir, writeFile } from "node:fs/promises";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const repo = resolve(dirname(fileURLToPath(import.meta.url)), "..");

function parseArgs(argv) {
  const options = new Map();
  for (let index = 0; index < argv.length; index += 1) {
    const argument = argv[index];
    if (!argument.startsWith("--")) continue;
    const name = argument.slice(2);
    const next = argv[index + 1];
    if (next !== undefined && !next.startsWith("--")) {
      options.set(name, next);
      index += 1;
    } else {
      options.set(name, true);
    }
  }
  return options;
}

async function readJSON(path) {
  return JSON.parse(await readFile(path, "utf8"));
}

async function writeJSON(path, value) {
  await mkdir(dirname(path), { recursive: true });
  await writeFile(path, JSON.stringify(value, null, 2) + "\n");
}

async function exists(path) {
  try {
    await readdir(path);
    return true;
  } catch {
    return false;
  }
}

/// The indices of the assistant turns that carry a tool call.
function toolCallTurns(record) {
  const turns = [];
  for (let index = 0; index < record.messages.length; index += 1) {
    const message = record.messages[index];
    if (message.role === "assistant" && (message.toolCalls ?? []).length > 0) {
      turns.push(index);
    }
  }
  return turns;
}

/// The first trajectory with a tool-call turn at `turnIndex`, captures on disk
/// in its window, and a target the session's template can continue.
async function defaultSource(turnIndex, thinkingEnabled) {
  const trajectories = join(repo, ".data/trajectories");
  const names = (await readdir(trajectories, { withFileTypes: true }))
    .filter((entry) => entry.isDirectory())
    .map((entry) => entry.name)
    .sort();
  for (const name of names) {
    const directory = join(trajectories, name);
    let record;
    try {
      record = await readJSON(join(directory, "conversation.json"));
    } catch {
      continue;
    }
    const turns = toolCallTurns(record);
    const turn = turns[turnIndex - 1];
    if (turn === undefined) continue;
    const target = record.messages[turn];
    if (!thinkingEnabled && (target.thinking ?? "").trim() !== "") continue;
    const window = record.messages.slice(0, turn);
    if (!window.some((message) => (message.imagePaths ?? []).length > 0)) continue;
    if (await exists(join(directory, "captures"))) {
      return directory;
    }
  }
  return null;
}

const options = parseArgs(process.argv.slice(2));
const dataDir = resolve(String(options.get("data-dir") ?? join(repo, ".data/smoke-train")));
const count = Math.max(1, Number(options.get("count") ?? 4));
const turnIndex = Math.max(1, Number(options.get("step") ?? 1));
const settingsPath = resolve(String(options.get("settings") ?? join(repo, ".data/settings.json")));
let settings;
try {
  settings = await readJSON(settingsPath);
} catch {
  console.error(`No settings at ${settingsPath}; pass --settings with an app settings.json.`);
  process.exit(2);
}
const thinkingEnabled = settings.thinkingEnabled === true;
const source = options.get("source")
  ? resolve(String(options.get("source")))
  : await defaultSource(turnIndex, thinkingEnabled);

if (!source) {
  console.error(
    "No source trajectory. Pass --source <trajectory directory> holding a conversation.json and captures/, "
      + `with a tool-call turn ${turnIndex} whose window carries a capture${
        thinkingEnabled ? "" : " and whose target carries no reasoning"
      }.`
  );
  process.exit(2);
}

const sourceRecord = await readJSON(join(source, "conversation.json"));

const turns = toolCallTurns(sourceRecord);
const turn = turns[turnIndex - 1];
if (turn === undefined) {
  console.error(`${basename(source)} has ${turns.length} tool-call turns, not ${turnIndex}.`);
  process.exit(2);
}

const window = sourceRecord.messages.slice(0, turn);
const target = sourceRecord.messages[turn];
if (!thinkingEnabled && (target.thinking ?? "").trim() !== "") {
  console.error(
    `The target of turn ${turnIndex} in ${basename(source)} carries a <think> block, and ${settingsPath} `
      + "disables thinking: the generation prompt opens an empty <think> block, so this target does not "
      + "continue it and the trainer would refuse the example. Pass --settings with thinkingEnabled true, "
      + "or a --source and --step naming a turn whose target carries no reasoning."
  );
  process.exit(2);
}
const capturePaths = window.flatMap((message) => message.imagePaths ?? []);
if (capturePaths.length === 0) {
  console.error(`The window before turn ${turnIndex} of ${basename(source)} carries no capture.`);
  process.exit(2);
}

const stamp = new Date().toISOString();
for (let index = 0; index < count; index += 1) {
  const runDir = join(dataDir, "trajectories", `fixture-${stamp.replace(/[:.]/g, "-")}-${index}`);
  const captures = join(runDir, "captures");
  await mkdir(captures, { recursive: true });
  const rewritten = [];
  for (const message of window) {
    const imagePaths = message.imagePaths ?? [];
    const copied = [];
    for (const path of imagePaths) {
      const name = basename(path);
      await cp(path, join(captures, name));
      copied.push(join(captures, name));
    }
    rewritten.push({ ...message, imagePaths: copied });
  }
  const record = {
    ...sourceRecord,
    id: `fixture-${stamp}-${index}`,
    adapterID: null,
    teacher: false,
    status: "finished",
    messages: [...rewritten, target],
    steps: [],
    stepCount: target.step ?? 1,
    turnCount: 1,
    createdAt: stamp,
    updatedAt: stamp,
  };
  await writeJSON(join(runDir, "conversation.json"), record);
  await writeJSON(join(runDir, "rating.json"), {
    schemaVersion: 1,
    ratingVersion: 1,
    evaluatorKind: "fixture",
    score: 100,
    success: true,
    synthetic: true,
    justification: "Training fixture: one real assistant turn, repeated. Not an evaluation.",
    run: runDir,
    ratedAt: stamp,
  });
  await writeJSON(join(runDir, "verify.json"), {
    schemaVersion: 1,
    verifierVersion: 1,
    verdict: "success",
    score: 1,
    requiredFailed: false,
    timedOut: false,
  });
  await writeJSON(join(runDir, "step-reviews.json"), {
    schemaVersion: 1,
    reviewVersion: 1,
    reviewedAt: stamp,
    task: sourceRecord.task,
    steps: [
      {
        step: target.step ?? 1,
        landed: true,
        train: true,
        reason: "Synthetic training fixture copied from a real turn.",
      },
    ],
  });
}

await writeJSON(join(dataDir, "settings.json"), {
  ...settings,
  adapterID: null,
  modelDirectory: null,
  recentCaptures: 1,
  trainingEnabled: true,
  trainingSessionExamples: count,
  checkpointEverySteps: Math.max(1, Math.ceil(count / 2)),
  maxTrainingSteps: Math.max(count * 4, 20),
  // Nothing a task does in this directory should pick the fixture adapter up.
  candidateAssignmentProbability: 0,
});
await mkdir(join(dataDir, "adapters"), { recursive: true });

console.log(
  JSON.stringify(
    {
      dataDir,
      source,
      turn: turnIndex,
      examples: count,
      target: {
        thinkingCharacters: (target.thinking ?? "").length,
        calls: (target.toolCalls ?? []).length,
      },
      launch:
        `AGENT_BROWSER_DATA_DIR=${dataDir} scripts/run-app-test.sh `
        + `--cdp-full-access 2> ${join(dataDir, "training-fixture-stderr.log")}`,
      log: `tail -f ${join(dataDir, "training-fixture-stderr.log")}`,
    },
    null,
    2
  )
);
