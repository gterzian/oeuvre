import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { readFile } from "node:fs/promises";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { dirname, join, resolve } from "node:path";
import {
  canonicalJSON,
  stableHash,
  validatePairBinding,
} from "../.agents/skills/agent-browser-test/scripts/lib.mjs";

const repo = resolve(dirname(fileURLToPath(import.meta.url)), "..");

test("canonical hashes ignore object insertion order", () => {
  assert.equal(canonicalJSON({ b: 2, a: { d: 4, c: 3 } }), '{"a":{"c":3,"d":4},"b":2}');
  assert.equal(stableHash({ b: 2, a: 1 }), stableHash({ a: 1, b: 2 }));
});

function side(overrides = {}) {
  return {
    runID: "run-a",
    recordHash: "sha256:record-a",
    conversationHash: "sha256:conversation-a",
    adapterHash: "sha256:adapter-a",
    adapter: "candidate",
    task: "Find Dune.",
    taskHash: "sha256:task",
    environmentHash: "sha256:environment",
    cohortID: "cohort",
    suiteTaskID: "search",
    split: "test",
    trainingAllowed: false,
    ...overrides,
  };
}

test("paired comparisons bind both run records and their cohort", () => {
  const hash = validatePairBinding(
    side(),
    side({
      runID: "run-b",
      recordHash: "sha256:record-b",
      conversationHash: "sha256:conversation-b",
      adapterHash: "sha256:adapter-base",
      adapter: "base",
    })
  );
  assert.match(hash, /^sha256:[0-9a-f]{64}$/);
  assert.throws(
    () =>
      validatePairBinding(
        side(),
        side({
          runID: "run-b",
          adapter: "base",
          cohortID: "other",
        })
      ),
    /cohort/
  );
  assert.throws(
    () =>
      validatePairBinding(
        side(),
        side({
          runID: "run-b",
          adapter: "base",
          environmentHash: "sha256:other-environment",
        })
      ),
    /environment/
  );
});

test("held-out suite spans distinct task families and environments", async () => {
  const suite = JSON.parse(
    await readFile(join(repo, "scripts", "suites", "heldout-v1.json"), "utf8")
  );
  assert.equal(suite.cohort, "test");
  assert.ok(new Set(suite.tasks.map((task) => task.source)).size >= 3);
  assert.ok(new Set(suite.tasks.map((task) => task.family)).size >= 3);
});

test("suite runner refuses the primary trainer root", () => {
  const result = spawnSync(
    process.execPath,
    [join(repo, "scripts", "run-suite.mjs"), join(repo, "scripts", "suites", "heldout-v1.json")],
    {
      cwd: repo,
      env: { ...process.env, AGENT_BROWSER_DATA_DIR: join(repo, ".data") },
      encoding: "utf8",
    }
  );
  assert.notEqual(result.status, 0);
  assert.match(`${result.stdout}${result.stderr}`, /primary data root/);
});
