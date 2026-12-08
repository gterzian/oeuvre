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

test("the page generator is deterministic and keeps held-out families apart", async () => {
  const { createSpec, renderPage, TRAIN_FAMILIES, HELDOUT_FAMILIES,
    TRAIN_LAYOUTS, HELDOUT_LAYOUTS } = await import(
    "../scripts/curriculum/pages.mjs"
  );
  const first = createSpec(41, 2, { split: "train" });
  const second = createSpec(41, 2, { split: "train" });
  assert.deepEqual(first, second);
  assert.equal(renderPage(first), renderPage(second));
  assert.ok(TRAIN_FAMILIES.includes(first.family));
  assert.ok(TRAIN_LAYOUTS.includes(first.layout));
  assert.ok(TRAIN_FAMILIES.every((family) => !HELDOUT_FAMILIES.includes(family)));
  assert.ok(TRAIN_LAYOUTS.every((layout) => !HELDOUT_LAYOUTS.includes(layout)));
  const heldout = createSpec(41, 2, { split: "heldout" });
  assert.ok(HELDOUT_FAMILIES.includes(heldout.family));
  assert.ok(HELDOUT_LAYOUTS.includes(heldout.layout));
});

test("a generated page carries its goal and the controls its oracle needs", async () => {
  const { createSpec, renderPage } = await import("../scripts/curriculum/pages.mjs");
  for (let index = 0; index < 12; index += 1) {
    const spec = createSpec(9, index, { split: "train" });
    const html = renderPage(spec);
    assert.match(html, /trace\("goal_reached"/);
    assert.match(html, /window\.__curriculumState/);
    for (const control of spec.controls) {
      assert.ok(html.includes(`id="${control.id}"`), control.id);
      assert.ok(html.includes(control.label), control.label);
    }
    assert.ok(spec.task.length > 0);
  }
});

test("the oracle maps a visible control centre into the 999-point screen", async () => {
  const { screenPoint, positionWords, nextAction } = await import(
    "../scripts/curriculum/oracle.mjs"
  );
  const viewport = { width: 1280, height: 720 };
  assert.deepEqual(
    screenPoint({ x: 0, y: 0, width: 128, height: 72 }, viewport),
    { x: 50, y: 50 }
  );
  assert.deepEqual(
    screenPoint({ x: 1152, y: 648, width: 128, height: 72 }, viewport),
    { x: 949, y: 949 }
  );
  assert.equal(positionWords({ x: 0, y: 0, width: 100, height: 50 }, viewport), "top-left of the page");
  assert.equal(positionWords({ x: 600, y: 340, width: 80, height: 40 }, viewport), "middle of the page");

  const spec = {
    family: "form",
    controls: [
      { role: "input", id: "name", kind: "text", label: "Full name", expected: "Ada" },
      { role: "toggle", id: "agree", kind: "checkbox", label: "I accept", expected: true },
      { role: "submit", id: "submit", kind: "button", label: "Create account" },
    ],
    goal: { ok: true, name: "Ada" },
  };
  const state = {
    done: false,
    result: "",
    viewport,
    controls: [
      { id: "name", role: "input", kind: "text", label: "Full name", value: "", checked: null,
        disabled: false, hidden: false, visible: true, rect: { x: 40, y: 100, width: 600, height: 54 } },
      { id: "agree", role: "toggle", kind: "checkbox", label: "I accept", value: "on", checked: false,
        disabled: false, hidden: false, visible: true, rect: { x: 40, y: 180, width: 600, height: 52 } },
      { id: "submit", role: "submit", kind: "button", label: "Create account", value: "",
        checked: null, disabled: true, hidden: false, visible: true,
        rect: { x: 40, y: 250, width: 600, height: 54 } },
    ],
  };
  const click = nextAction(spec, state, {});
  assert.equal(click.kind, "click");
  assert.equal(click.control.id, "name");
  const typing = nextAction(spec, state, { name: 1 });
  assert.equal(typing.kind, "type");
  assert.equal(typing.text, "Ada");
  assert.ok(!typing.thinking.includes("#name"), "the thought names the label, not the id");
});
