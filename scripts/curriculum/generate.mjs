#!/usr/bin/env node
// Write generated curriculum pages into a data directory.
//
// Usage:
//   node scripts/curriculum/generate.mjs --seed 7 --count 4 [--split train|heldout]
//        [--prefix curriculum] [--data-dir <root>]
//
// The environment name, page, test and curriculum spec are all derived from the
// seed, so the same command writes the same page again.

import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createSpec, renderEnvironment } from "./pages.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const repoRoot = resolve(here, "../..");

function option(name, fallback) {
  const index = process.argv.indexOf(`--${name}`);
  return index >= 0 && process.argv[index + 1] ? process.argv[index + 1] : fallback;
}

export function writeEnvironment(dataRootPath, name, spec) {
  const environment = join(dataRootPath, "environments", name);
  const site = join(environment, "site");
  mkdirSync(site, { recursive: true });
  const rendered = renderEnvironment(spec);
  writeFileSync(join(site, "index.html"), rendered.html);
  writeFileSync(join(environment, "test.json"), `${JSON.stringify(rendered.test, null, 2)}\n`);
  writeFileSync(
    join(environment, "curriculum.json"),
    `${JSON.stringify(
      {
        schemaVersion: 1,
        name,
        seed: spec.seed,
        index: spec.index,
        split: spec.split,
        family: spec.family,
        layout: spec.layout,
        theme: spec.theme,
        task: spec.task,
        parent: spec.parent ?? null,
        history: spec.history ?? [],
        spec,
      },
      null,
      2
    )}\n`
  );
  return { environment, site };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const seed = Number(option("seed", Date.now() % 100000));
  const count = Number(option("count", 1));
  const split = option("split", "train");
  const prefix = option("prefix", "curriculum");
  const dataRoot = resolve(
    option("data-dir", process.env.AGENT_BROWSER_DATA_DIR ?? join(repoRoot, ".data"))
  );
  if (!Number.isInteger(seed) || !Number.isInteger(count) || count < 1) {
    console.error("--seed and --count must be integers, and --count at least 1.");
    process.exit(2);
  }
  if (split !== "train" && split !== "heldout") {
    console.error("--split must be train or heldout.");
    process.exit(2);
  }
  if (!/^[a-z][a-z0-9-]*$/.test(prefix)) {
    console.error("--prefix must be lowercase letters, digits and hyphens.");
    process.exit(2);
  }
  const written = [];
  for (let offset = 0; offset < count; offset += 1) {
    const spec = createSpec(seed, offset, { split });
    const environmentName = `${prefix}-${seed}-${offset}`;
    const result = writeEnvironment(dataRoot, environmentName, spec);
    written.push({ name: environmentName, ...result, task: spec.task, family: spec.family });
  }
  for (const entry of written) {
    console.log(`${entry.name}\t${entry.family}\t${entry.task}`);
  }
}
