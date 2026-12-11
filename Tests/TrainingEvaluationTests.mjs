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

test("every retention probe declares a goal, a turn budget and its flow", async () => {
  const { mkdtemp, readFile: read, rm } = await import("node:fs/promises");
  const { tmpdir } = await import("node:os");
  const { PROBES, writeProbe } = await import("../scripts/curriculum/probes.mjs");
  const root = await mkdtemp(join(tmpdir(), "retention-probes-"));
  try {
    for (const [key, probe] of Object.entries(PROBES)) {
      if (probe.snapshot) continue;
      const environment = join(root, key);
      writeProbe(environment, key);
      const test = JSON.parse(await read(join(environment, "test.json"), "utf8"));
      const goal = test.checks.find((check) => check.kind === "entry" && check.required);
      const budget = test.checks.find((check) => check.kind === "budget");
      const flow = test.checks.find((check) => check.kind === "flow");
      assert.ok(goal, `${key} names a required goal entry`);
      assert.ok(budget?.maxSteps > 0, `${key} bounds its turns`);
      assert.ok(flow?.flow?.length > 0, `${key} declares the flow it offers`);
      const html = await read(join(environment, "site", "index.html"), "utf8");
      assert.match(html, /src="trace\.js"/, `${key} records its own log`);
      for (const step of flow.flow) {
        if (step.action === "type") {
          assert.ok(
            (step.text ?? []).length || (flow.mentions ?? []).length,
            `${key} declares the text its typing step accepts`
          );
        }
        for (const target of step.targets ?? []) {
          const id = target.includes("#") ? target.slice(target.indexOf("#") + 1) : null;
          assert.ok(id && html.includes(`id="${id}"`), `${key} renders ${target}`);
        }
      }
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

function mobileConversation(calls) {
  const messages = [];
  calls.forEach((call, index) => {
    const step = index + 1;
    messages.push({
      role: "assistant",
      step,
      toolCalls: [{ name: "mobile_use", argumentsJSON: JSON.stringify(call.arguments) }],
    });
    messages.push({ role: "tool", step, content: call.result });
  });
  return { messages };
}

const clicked = (target) => `1 click at (100, 100): delivered\npress ${target}, focus current html age 100 ms confidence=high`;

test("the flow check counts a step the page does not offer", async () => {
  const { evaluateFlow, mobileActions } = await import(
    "../.agents/skills/agent-browser-test/scripts/flow.mjs"
  );
  const flow = [{ action: "click", targets: ["button#archive"] }];

  const clean = mobileConversation([
    { arguments: { action: "click", coordinate: [100, 100] }, result: clicked("button#archive") },
    { arguments: { action: "terminate", status: "success" }, result: "terminate success" },
  ]);
  assert.equal(
    evaluateFlow({ flow, goalReached: true, actions: mobileActions(clean) }).count,
    0
  );

  const repeated = mobileConversation([
    { arguments: { action: "click", coordinate: [100, 100] }, result: clicked("button#archive") },
    { arguments: { action: "click", coordinate: [100, 100] }, result: clicked("button#archive") },
  ]);
  const after = evaluateFlow({ flow, goalReached: true, actions: mobileActions(repeated) });
  assert.equal(after.count, 0, "a second press on an offered control is a step after the goal");
  assert.equal(after.afterGoal, 1);

  const inventedStep = mobileConversation([
    { arguments: { action: "click", coordinate: [100, 100] }, result: clicked("button#continue") },
  ]);
  const wrong = evaluateFlow({ flow, goalReached: false, actions: mobileActions(inventedStep) });
  assert.equal(wrong.count, 1);
  assert.match(wrong.violations[0], /pressed button#continue; the page offers button#archive/);

  // A control the page draws but the task does not need is offered, not
  // invented: it costs a turn, and the turn budget is where that is scored.
  const offered = ["button#dark", "button#sound"];
  const distracted = mobileConversation([
    { arguments: { action: "click", coordinate: [100, 100] }, result: clicked("button#dark") },
    { arguments: { action: "click", coordinate: [100, 100] }, result: clicked("button#sound") },
  ]);
  const wandered = evaluateFlow({
    flow: [{ action: "click", targets: ["button#sound"] }],
    offered,
    goalReached: true,
    actions: mobileActions(distracted),
  });
  assert.equal(wandered.count, 0);
  assert.equal(wandered.afterGoal, 0);

  const missed = mobileConversation([
    { arguments: { action: "click", coordinate: [900, 600] }, result: clicked("body") },
  ]);
  assert.equal(evaluateFlow({ flow, goalReached: false, actions: mobileActions(missed) }).count, 1);
});

test("the flow check counts typed text the task does not mention and a false success", async () => {
  const { evaluateFlow, mobileActions } = await import(
    "../.agents/skills/agent-browser-test/scripts/flow.mjs"
  );
  const flow = [
    { action: "click", targets: ["input#project"] },
    { action: "type", text: ["Harbour"] },
    { action: "system_button", button: "Enter" },
  ];
  const mentioned = mobileConversation([
    { arguments: { action: "click", coordinate: [100, 100] }, result: clicked("input#project") },
    { arguments: { action: "type", text: "Harbour" }, result: "1 type Harbour: delivered\npress none" },
    { arguments: { action: "system_button", button: "Enter" }, result: "1 key Enter: delivered\npress none" },
    { arguments: { action: "terminate", status: "success" }, result: "terminate success" },
  ]);
  assert.equal(
    evaluateFlow({ flow, mentions: ["Harbour"], goalReached: true, actions: mobileActions(mentioned) }).count,
    0
  );

  const inventedText = mobileConversation([
    { arguments: { action: "click", coordinate: [100, 100] }, result: clicked("input#project") },
    { arguments: { action: "type", text: "Project 7" }, result: "1 type: delivered\npress none" },
  ]);
  const text = evaluateFlow({
    flow,
    mentions: ["Harbour"],
    goalReached: false,
    actions: mobileActions(inventedText),
  });
  assert.equal(text.count, 1);
  assert.match(text.violations[0], /which the task does not mention/);

  const falseSuccess = mobileConversation([
    { arguments: { action: "terminate", status: "success" }, result: "terminate success" },
  ]);
  const claim = evaluateFlow({ flow, goalReached: false, actions: mobileActions(falseSuccess) });
  assert.equal(claim.count, 1);
  assert.match(claim.violations[0], /reported success before the page reached its goal/);
});

test("the retention suite names a probe and a reference table", async () => {
  const { PROBES } = await import("../scripts/curriculum/probes.mjs");
  const suite = JSON.parse(
    await readFile(join(repo, "scripts", "suites", "retention-1.json"), "utf8")
  );
  assert.equal(suite.retention.suite, suite.name);
  assert.ok(suite.retention.maxExtraTurns >= 0);
  const referencePath = resolve(repo, suite.retention.reference);
  assert.ok(referencePath.startsWith(`${repo}/`), "the reference lives in the repository");
  const reference = JSON.parse(await readFile(referencePath, "utf8"));
  assert.equal(reference.suite, suite.name);
  for (const task of suite.tasks) {
    assert.ok(PROBES[task.probe], `${task.id} installs a known probe`);
    assert.equal(task.mode, "completion");
  }
  assert.ok(
    suite.tasks.some((task) => task.probe === "snapshot"),
    "the saved-page probe stays declared while its page is pending"
  );
});

test("a fit-sweep root carries the setting it names and is never reused", async () => {
  const {
    mkdir,
    mkdtemp,
    readdir,
    readFile: read,
    rm,
    writeFile,
  } = await import("node:fs/promises");
  const { tmpdir } = await import("node:os");
  const root = await mkdtemp(join(tmpdir(), "fit-sweep-"));
  try {
    const dataset = join(root, "frozen");
    await mkdir(dataset, { recursive: true });
    await writeFile(
      join(dataset, "manifest.json"),
      JSON.stringify({ schemaVersion: 1, hash: "sha256:x", examples: [{ ordinal: 0 }] })
    );
    const args = [
      join(repo, "scripts", "fit-sweep.mjs"),
      "--rank", "16",
      "--lr", "3e-5",
      "--oversample", "4",
      "--dataset", dataset,
      "--root", join(root, "sweep"),
    ];
    const built = spawnSync(process.execPath, args, { cwd: repo, encoding: "utf8" });
    assert.equal(built.status, 0, built.stderr);
    const environment = join(root, "sweep", "r16-lr3e-5-x4");
    const settings = JSON.parse(await read(join(environment, "settings.json"), "utf8"));
    assert.equal(settings.trainingEnabled, true);
    assert.equal(settings.trainingRank, 16);
    assert.equal(settings.trainingLearningRate, 3e-5);
    assert.equal(settings.trainingCritiqueOversample, 4);
    assert.equal(settings.trainingDataset, join(environment, "dataset"));
    assert.deepEqual(await readdir(join(environment, "dataset")), ["manifest.json"]);

    const again = spawnSync(process.execPath, args, { cwd: repo, encoding: "utf8" });
    assert.notEqual(again.status, 0);
    assert.match(again.stderr, /fresh root per setting/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});
