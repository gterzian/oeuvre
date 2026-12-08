#!/usr/bin/env node
// Propose the next curriculum pages from the model's own solve rate.
//
// A page solved on every run teaches nothing new, and a page never solved gives
// no partial signal. The proposer samples near the 50% band, mutates the chosen
// page (a distractor, an outcome-only task, or a form moved below the fold), and
// writes the result with generate.mjs's renderer.
//
// Usage:
//   node scripts/curriculum/propose.mjs [--round 1] [--count 2] [--data-dir <root>]

import { mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createSpec, mulberry32, mutatedSpec } from "./pages.mjs";
import { writeEnvironment } from "./generate.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const repoRoot = resolve(here, "../..");

function option(name, fallback) {
  const index = process.argv.indexOf(`--${name}`);
  return index >= 0 && process.argv[index + 1] ? process.argv[index + 1] : fallback;
}

function readJSON(path) {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch {
    return null;
  }
}

export function solveStats(dataRoot) {
  const stats = new Map();
  const environments = join(dataRoot, "environments");
  let names = [];
  try {
    names = readdirSync(environments, { withFileTypes: true })
      .filter((entry) => entry.isDirectory())
      .map((entry) => entry.name);
  } catch {
    return stats;
  }
  for (const name of names) {
    const curriculum = readJSON(join(environments, name, "curriculum.json"));
    if (!curriculum) continue;
    const runs = new Map();
    let trajectories = [];
    try {
      trajectories = readdirSync(join(dataRoot, "trajectories"), { withFileTypes: true })
        .filter((entry) => entry.isDirectory())
        .map((entry) => join(dataRoot, "trajectories", entry.name));
    } catch {
      trajectories = [];
    }
    for (const run of trajectories) {
      const record = readJSON(join(run, "record.json"));
      if (record?.name !== name || record.teacher === true) continue;
      const verify = readJSON(join(run, "verify.json"));
      const rating = readJSON(join(run, "rating.json"));
      const success = verify?.verdict === "success" || (rating?.score ?? 0) >= 50;
      runs.set(record.runID ?? run, success);
    }
    const total = runs.size;
    const solved = [...runs.values()].filter(Boolean).length;
    stats.set(name, {
      name,
      curriculum,
      total,
      solved,
      rate: total ? solved / total : null,
    });
  }
  return stats;
}

export function selectParents(stats, count, random) {
  const candidates = [...stats.values()].filter(
    (entry) => entry.curriculum.split === "train"
  );
  const weighted = candidates.map((entry) => {
    const rate = entry.rate ?? 0.5;
    // Pages in the middle of the band are where the model still has something
    // to learn; always/never solved pages keep a small exploratory share.
    const weight = Math.max(0.05, 1 - Math.abs(rate - 0.5) * 2);
    return { entry, weight };
  });
  const chosen = [];
  let pool = [...weighted];
  while (chosen.length < count && pool.length > 0) {
    const total = pool.reduce((sum, item) => sum + item.weight, 0);
    let target = random() * total;
    let index = 0;
    for (; index < pool.length; index += 1) {
      target -= pool[index].weight;
      if (target <= 0) break;
    }
    const [item] = pool.splice(Math.min(index, pool.length - 1), 1);
    chosen.push(item.entry);
  }
  return chosen;
}

export function chooseMutation(random, parent) {
  const last = parent.curriculum.history?.at(-1) ?? parent.curriculum.spec?.history?.at(-1);
  const options = ["distractor", "outcome-only", "below-fold"]
    .filter((mutation) => mutation !== last);
  return options[Math.floor(random() * options.length)];
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const round = Number(option("round", 1));
  const count = Number(option("count", 2));
  const seed = Number(option("seed", Date.now() % 100000));
  const dataRoot = resolve(
    option("data-dir", process.env.AGENT_BROWSER_DATA_DIR ?? join(repoRoot, ".data"))
  );
  const stats = solveStats(dataRoot);
  const random = mulberry32(seed + round * 104729);
  let parents = selectParents(stats, count, random);
  if (parents.length === 0) {
    // No measured page yet: start from a fresh generated set so round zero has
    // something to demonstrate and score.
    parents = Array.from({ length: count }, (_, index) => ({
      name: `curriculum-${seed}-${index}`,
      curriculum: createSpec(seed, index, { split: "train" }),
    }));
  }
  const proposalsPath = join(dataRoot, "curriculum", "proposals.json");
  const ledger = readJSON(proposalsPath) ?? { schemaVersion: 1, rounds: [] };
  const roundEntries = [];
  for (const [index, parent] of parents.entries()) {
    const mutation = chooseMutation(random, parent);
    const childSeed = seed + round * 1009 + index;
    const spec = mutatedSpec(
      parent.curriculum.spec ?? parent.curriculum,
      childSeed,
      mutation
    );
    spec.index = index;
    const name = `curriculum-${childSeed}-${index}`;
    writeEnvironment(dataRoot, name, spec);
    roundEntries.push({ name, parent: parent.name, mutation, family: spec.family });
  }
  ledger.rounds.push({
    round,
    seed,
    createdAt: new Date().toISOString(),
    proposals: roundEntries,
  });
  mkdirSync(dirname(proposalsPath), { recursive: true });
  writeFileSync(proposalsPath, `${JSON.stringify(ledger, null, 2)}\n`);
  for (const entry of roundEntries) {
    console.log(`${entry.name}\t${entry.family}\t${entry.mutation}\tparent=${entry.parent}`);
  }
}
