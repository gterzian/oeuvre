#!/usr/bin/env node
// Prepare one fit-sweep root: the frozen Round 0 examples, with the rank,
// learning rate and critique oversample under test.
//
// Copying run directories does not work: a run identity binds the absolute run
// directory, so a copied run is rejected as a mismatched identity. The frozen
// dataset is the path-independent form of the same 47 examples, and the
// trainer starts a session from it when `trainingDataset` names it. The copy's
// manifest keeps its image paths in the source dataset directory, so that
// directory has to stay in place for the session to read and freeze them.
//
// One root per setting, never reused: a trained root has a candidate awaiting
// evaluation, and the trainer will not start a second session in it.
//
// Usage:
//   node scripts/fit-sweep.mjs --rank 16 --lr 3e-5 --oversample 4 \
//     [--passes 3] [--dataset <frozen dataset directory>] \
//     [--root .data/fit-sweep] [--name <setting>]

import {
  cpSync,
  existsSync,
  mkdirSync,
  readFileSync,
  writeFileSync,
} from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const repoRoot = resolve(here, "..");

function option(name, fallback) {
  const index = process.argv.indexOf(`--${name}`);
  return index >= 0 && process.argv[index + 1] ? process.argv[index + 1] : fallback;
}

const rank = Number(option("rank", 8));
const learningRateText = option("lr", "1e-5");
const learningRate = Number(learningRateText);
const oversample = Number(option("oversample", 1));
const passes = Number(option("passes", 3));
if (!Number.isInteger(rank) || rank < 1 || rank > 64) {
  console.error("--rank must be an integer between 1 and 64.");
  process.exit(2);
}
if (!Number.isInteger(oversample) || oversample < 1 || oversample > 16) {
  console.error("--oversample must be an integer between 1 and 16.");
  process.exit(2);
}
if (!Number.isFinite(learningRate) || learningRate <= 0) {
  console.error("--lr must be a finite positive number.");
  process.exit(2);
}
if (!Number.isInteger(passes) || passes < 1) {
  console.error("--passes must be a positive integer.");
  process.exit(2);
}

const dataset = resolve(
  repoRoot,
  option(
    "dataset",
    ".data/open-ended-1/adapters/candidate-1796825951/dataset"
  )
);
const sweepRoot = resolve(repoRoot, option("root", ".data/fit-sweep"));
const name = option(
  "name",
  `r${rank}-lr${learningRateText}-x${oversample}`
);
const root = join(sweepRoot, name);

if (!existsSync(join(dataset, "manifest.json"))) {
  console.error(`No frozen dataset manifest at ${join(dataset, "manifest.json")}.`);
  process.exit(2);
}
if (existsSync(join(root, "dataset")) || existsSync(join(root, "adapters"))) {
  console.error(`${root} already holds a session; use a fresh root per setting.`);
  process.exit(2);
}

mkdirSync(root, { recursive: true });
cpSync(dataset, join(root, "dataset"), { recursive: true });
let exampleCount = 0;
try {
  const manifest = JSON.parse(readFileSync(join(root, "dataset", "manifest.json"), "utf8"));
  exampleCount = (manifest.examples ?? []).length;
} catch (error) {
  console.error(`The copied dataset manifest does not parse: ${error.message}`);
  process.exit(2);
}

// The examples are already rated and reviewed in the source root; the ledger
// that marked them consumed stayed there. The threshold only gates the first
// session, and the first session then takes every example collected.
writeFileSync(
  join(root, "settings.json"),
  `${JSON.stringify({
    adapterID: null,
    candidateAssignmentProbability: 0,
    candidateEvaluationRuns: 3,
    candidateMargin: 0.05,
    cellSizePoints: 64,
    checkpointEverySteps: 10,
    keepLowScoreCapturesDays: 7,
    maxConsecutiveDiscards: 3,
    maxDataDirectoryMegabytes: 4096,
    maxTrainingSteps: 600,
    modelDirectory: `${process.env.HOME}/Projects/Models/Qwen3.5-9B-4bit`,
    recentCaptures: 1,
    // The render configuration is part of a frozen example's content hash, so
    // a root has to render with the setting its dataset was frozen under. The
    // frozen Round 0 set was extracted with thinking closed; a dataset that
    // carries reasoning is frozen by a session that runs with the block open,
    // and copying it here would need this value to move with it.
    thinkingEnabled: false,
    trainingBatchSize: 1,
    trainingCritiqueOversample: oversample,
    trainingEnabled: true,
    trainingLearningRate: learningRate,
    trainingPasses: passes,
    trainingRank: rank,
    trainingSessionExamples: 1,
    trainingDataset: join(root, "dataset"),
  }, null, 2)}\n`
);

console.log(`root: ${root}`);
console.log(`copied ${exampleCount} frozen examples from ${dataset}`);
console.log(`setting: rank=${rank} lr=${learningRate} oversample=${oversample} passes=${passes}`);
console.log("");
console.log("Launch outside the coding agent's sandbox:");
console.log("");
console.log(`  cd ${repoRoot}`);
console.log("  scripts/stop-app.sh");
console.log(`  AGENT_BROWSER_DATA_DIR=${root} \\`);
console.log("  AGENT_BROWSER_MODEL=$HOME/Projects/Models/Qwen3.5-9B-4bit \\");
console.log("    scripts/run-app-test.sh --cdp-full-access");
console.log("");
console.log(`Watch ${join(root, "app.log")} for "step=", "type=", "step_loss=", "decision=" and`);
console.log('"Candidate adapter ready for evaluation."');
