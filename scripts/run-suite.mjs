#!/usr/bin/env node
// Run an immutable, trainer-isolated evaluation suite for one adapter.
//
// A task installs its page from a repository source (`"source"`) or from the
// environment of a completed round (`"environmentsFrom"`), so a generated
// held-out page can be evaluated where it lives without hand-copying it. A
// review task runs the page in review mode and counts a critique as the
// expected outcome.
//
// Usage:
//   AGENT_BROWSER_DATA_DIR=.data/evaluation-v1 \
//     scripts/run-suite.mjs <suite.json> [--adapter <id|base>] [--runs N]
//       [--timeout S] [--suite-run-id ID] [--cohort-id ID] [--only ID,ID]

import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import {
  cpSync,
  existsSync,
  mkdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  stableHash,
  validateRunIdentity,
} from "../.agents/skills/agent-browser-test/scripts/lib.mjs";
import { writeProbe } from "./curriculum/probes.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const repoRoot = resolve(here, "..");
const launch = join(repoRoot, ".agents", "skills", "agent-browser-test", "scripts", "launch");
const prompt = join(repoRoot, ".agents", "skills", "agent-browser-test", "scripts", "prompt");
const verify = join(repoRoot, ".agents", "skills", "agent-browser-test", "scripts", "verify");

const args = process.argv.slice(2);
const suitePath = args.find((argument) => !argument.startsWith("--"));
if (!suitePath) {
  console.error(
    "Usage: scripts/run-suite.mjs <suite.json> [--adapter <id|base>] [--runs N] [--timeout S] [--suite-run-id ID] [--cohort-id ID] [--only ID,ID]"
  );
  process.exit(2);
}

function option(name, fallback) {
  const index = args.indexOf(`--${name}`);
  return index >= 0 && args[index + 1] ? args[index + 1] : fallback;
}

function readJSON(path) {
  return JSON.parse(readFileSync(path, "utf8"));
}

function writeJSON(path, value) {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, `${JSON.stringify(value, null, 2)}\n`);
}

const configuredRoot = process.env.AGENT_BROWSER_DATA_DIR;
if (!configuredRoot) {
  console.error("Evaluation requires an explicit AGENT_BROWSER_DATA_DIR.");
  process.exit(2);
}
if (process.env.AGENT_BROWSER_TRAINING === "1") {
  console.error("Evaluation cannot run with AGENT_BROWSER_TRAINING enabled.");
  process.exit(2);
}
const dataRoot = resolve(configuredRoot);
if (dataRoot === resolve(repoRoot, ".data")) {
  console.error("Evaluation cannot use the trainer's primary data root.");
  process.exit(2);
}

const settingsPath = join(dataRoot, "settings.json");
let settings = {};
if (existsSync(settingsPath)) {
  settings = readJSON(settingsPath);
  if (settings.trainingEnabled === true) {
    console.error("The evaluation data root has trainingEnabled=true.");
    process.exit(2);
  }
} else {
  settings = { trainingEnabled: false };
  writeJSON(settingsPath, settings);
}
const suiteSource = readFileSync(resolve(suitePath), "utf8");
const suite = JSON.parse(suiteSource);
const suiteHash = stableHash(suite);
const adapter = option("adapter", "base");
const runs = Number(option("runs", suite.runs ?? 3));
const timeout = Number(option("timeout", suite.timeout ?? 240));
const suiteRunID = option("suite-run-id", randomUUID());
// Re-run a subset of a suite, for a probe whose measurement a harness fault
// spoiled. The report keeps the suite hash, so it is still the same suite.
const only = (option("only", null) ?? "")
  .split(",")
  .map((value) => value.trim())
  .filter(Boolean);
const cohortID = option("cohort-id", stableHash({
  suiteHash,
  suiteRunID,
  adapter,
}).slice("sha256:".length));
if (!/^[A-Za-z0-9][A-Za-z0-9_-]*$/.test(suiteRunID)) {
  console.error("--suite-run-id must contain only letters, digits, underscores or hyphens.");
  process.exit(2);
}
if (!Number.isInteger(runs) || runs < 1 || !Number.isFinite(timeout) || timeout <= 0) {
  console.error("--runs and --timeout must be positive.");
  process.exit(2);
}

// The tolerance table lives beside the suite so the suite hash stays fixed
// while the candidate is compared with the base run that filled it.
const retentionReference = (() => {
  const path = suite.retention?.reference;
  if (!path) return null;
  const absolute = resolve(repoRoot, path);
  try {
    return readJSON(absolute);
  } catch (error) {
    console.error(`No retention reference at ${absolute}: ${error.message}`);
    process.exit(2);
  }
})();

const rootMarker = {
  schemaVersion: 1,
  split: "test",
  cohort: "test",
  trainingAllowed: false,
  suiteRunID,
  cohortID,
  suiteHash,
  adapter,
  createdAt: new Date().toISOString(),
};
const markerPath = join(dataRoot, "evaluation-runs", `${suiteRunID}.json`);
if (existsSync(markerPath)) {
  console.error(`Suite run ID ${suiteRunID} is already in use.`);
  process.exit(2);
}
mkdirSync(dirname(markerPath), { recursive: true });
writeFileSync(markerPath, `${JSON.stringify(rootMarker, null, 2)}\n`, { flag: "wx" });

function install(task) {
  const environment = join(dataRoot, "environments", task.environment);
  if (!resolve(environment).startsWith(`${resolve(dataRoot)}/`)) {
    throw new Error(`Task environment is outside the evaluation root: ${task.environment}`);
  }
  rmSync(join(environment, "site"), { recursive: true, force: true });
  mkdirSync(join(environment, "site"), { recursive: true });
  // A probe is written from code, like the page bank, so the suite installs it
  // into any evaluation root without a prepared copy in the repository.
  if (task.probe) {
    // The saved-page probe names the directory it installs: the page is part of
    // the suite's identity, so two runs of one suite hash meet the same page.
    let snapshotRoot = null;
    if (task.probe === "snapshot") {
      if (!task.snapshot) {
        throw new Error(`Task ${task.environment} installs the snapshot probe but names no snapshot.`);
      }
      snapshotRoot = resolve(repoRoot, task.snapshot);
      if (!snapshotRoot.startsWith(`${repoRoot}/`)) {
        throw new Error(`The probe snapshot is outside the repository: ${task.snapshot}`);
      }
    }
    writeProbe(environment, task.probe, {
      snapshotRoot,
      task: task.task,
    });
  } else {
    let source = null;
    if (task.source) {
      source = resolve(repoRoot, task.source);
      if (!resolve(source).startsWith(`${repoRoot}/`)) {
        throw new Error(`Task source is outside the repository: ${task.source}`);
      }
    } else {
      // A generated held-out page already exists in the round's data root; the
      // evaluation copies its site and checks into this isolated root, so the
      // round stays the only place that page is authored.
      const sourceRoot = resolve(repoRoot, task.environmentsFrom ?? suite.environmentsFrom ?? "");
      if (!task.environmentsFrom && !suite.environmentsFrom) {
        throw new Error(`Task ${task.environment} names no source and the suite names no environmentsFrom.`);
      }
      source = join(sourceRoot, task.environment);
      if (!existsSync(join(source, "site", "index.html"))) {
        throw new Error(`No page for ${task.environment} under ${sourceRoot}.`);
      }
    }
    cpSync(join(source, "site"), join(environment, "site"), { recursive: true });
    for (const name of ["test.json", "curriculum.json"]) {
      if (existsSync(join(source, name))) {
        cpSync(join(source, name), join(environment, name));
      }
    }
  }
  if (task.test) {
    writeJSON(join(environment, "test.json"), task.test);
  } else if (!existsSync(join(environment, "test.json"))) {
    writeJSON(join(environment, "test.json"), {
      threshold: 0.8,
      checks: [
        {
          id: "submitted-with-name-and-agreement",
          kind: "entry",
          name: "submitted",
          data: { name: task.name, agree: true },
          required: true,
          weight: 3,
        },
        { id: "short-run", kind: "budget", maxSteps: task.maxSteps ?? 10, weight: 1 },
      ],
    });
  }
  return stableHash({ task: task.task, siteLabel: task.environment });
}

function run(script, scriptArgs, environment = {}) {
  try {
    const output = execFileSync(process.execPath, [script, ...scriptArgs], {
      cwd: repoRoot,
      env: {
        ...process.env,
        AGENT_BROWSER_TRAINING: "",
        AGENT_BROWSER_DATA_DIR: dataRoot,
        AGENT_BROWSER_EVALUATION: "1",
        AGENT_BROWSER_EVALUATION_COHORT: cohortID,
        AGENT_BROWSER_SUITE_RUN_ID: suiteRunID,
        ...environment,
      },
      encoding: "utf8",
    });
    return { status: 0, output };
  } catch (error) {
    return {
      status: error.status ?? 1,
      output: `${error.stdout ?? ""}${error.stderr ?? ""}`,
    };
  }
}

function currentRun() {
  try {
    return readJSON(join(dataRoot, "current-run.json"));
  } catch {
    return null;
  }
}

const outputPath = join(
  dataRoot,
  `suite-${suite.name ?? "suite"}-${adapter}-${suiteRunID}.json`
);
if (existsSync(outputPath)) {
  console.error(`Suite report ${outputPath} already exists; choose a fresh --suite-run-id.`);
  process.exit(2);
}
const results = [];

function retentionSummary() {
  if (!suite.retention) return null;
  const maxExtraTurns = suite.retention.maxExtraTurns ?? 2;
  const probes = results.filter((result) => result.probe);
  const rows = probes.map((probe) => {
    const reference = retentionReference?.probes?.[probe.id] ?? null;
    const counted = probe.runs.filter((run) => typeof run.hallucinationCount === "number");
    const maxHallucinations = counted.length
      ? Math.max(...counted.map((run) => run.hallucinationCount))
      : null;
    const maxTurns = probe.runs.length
      ? Math.max(...probe.runs.map((run) => run.turnCount ?? 0))
      : null;
    const passRate = probe.total ? probe.passed / probe.total : 0;
    // A timed-out run reports no turn count, so the turn threshold cannot see
    // it: the run did not finish inside the task's budget, which is a failure
    // of the probe whatever the three other runs did.
    const timedOut = probe.runs.filter((run) => run.timedOut === true).length;
    const failures = [];
    if (!reference) {
      failures.push("the reference table has no entry");
    } else {
      if (maxHallucinations === null) {
        failures.push("no run reported a hallucination count");
      } else if (maxHallucinations > (reference.maxHallucinations ?? 0)) {
        failures.push(
          `hallucinations ${maxHallucinations} exceed base ${reference.maxHallucinations ?? 0}`
        );
      }
      if (maxTurns !== null && maxTurns > (reference.maxTurns ?? 0) + maxExtraTurns) {
        failures.push(`turns ${maxTurns} exceed base ${reference.maxTurns ?? 0} + ${maxExtraTurns}`);
      }
      if (timedOut > 0) {
        failures.push(`${timedOut} of ${probe.runs.length} runs timed out`);
      }
      if (passRate < (reference.passRate ?? 0)) {
        failures.push(
          `pass rate ${passRate.toFixed(2)} is below base ${(reference.passRate ?? 0).toFixed(2)}`
        );
      }
    }
    return {
      id: probe.id,
      environment: probe.environment,
      passed: probe.passed,
      total: probe.total,
      passRate,
      maxTurns,
      maxHallucinations,
      reference,
      failures,
      holds: failures.length === 0,
    };
  });
  // A run narrowed with `--only` skips the other probes instead of skipping
  // them inside a row, so a subset would otherwise report itself as holding.
  const expected = suite.tasks.filter((task) => task.probe).length;
  const partial = rows.length < expected;
  return {
    suite: suite.retention.suite ?? suite.name ?? null,
    maxExtraTurns,
    measured: retentionReference?.probes ? Object.keys(retentionReference.probes).length : 0,
    probes: rows,
    expected,
    partial,
    holds: rows.length > 0 && !partial && rows.every((row) => row.holds),
  };
}

function summary(status) {
  const totalPassed = results.reduce((sum, result) => sum + result.passed, 0);
  const totalRuns = results.reduce((sum, result) => sum + result.total, 0);
  const completionTasks = results.filter(
    (result) => result.mode === "completion" && !result.probe
  );
  const unclearTasks = results.filter((result) => result.mode === "review" && result.reviewClass === "unclear");
  const clearTasks = results.filter((result) => result.mode === "review" && result.reviewClass === "clear");
  const rate = (list, field) => {
    const total = list.reduce((sum, result) => sum + result.total, 0);
    const count = list.reduce((sum, result) => sum + result[field], 0);
    return { count, total, rate: total ? count / total : 0 };
  };
  return {
    schemaVersion: 1,
    suite: suite.name ?? suitePath,
    suiteHash,
    suiteRunID,
    cohortID,
    split: "test",
    trainingAllowed: false,
    adapter,
    dataRoot,
    status,
    ranAt: new Date().toISOString(),
    runsPerTask: runs,
    timeout,
    totalPassed,
    totalRuns,
    passRate: totalRuns ? totalPassed / totalRuns : 0,
    completion: rate(completionTasks, "completed"),
    critique: rate(unclearTasks, "critiques"),
    falseCritique: rate(clearTasks, "critiques"),
    retention: retentionSummary(),
    tasks: results,
  };
}

function persist(status) {
  writeJSON(outputPath, summary(status));
}

const cohortPath = join(
  dataRoot,
  "evaluation-cohorts",
  suiteRunID,
  "evaluation-cohort.json"
);
const cohortCreatedAt = new Date().toISOString();

// The cohort lists the runs bound to this suite. A run's identity is checked
// against it before the run is verified, so it is published as each run earns an
// identity rather than once at the end: a run verified against a cohort that does
// not exist yet cannot verify at all.
function publishCohort() {
  const runs = results.flatMap((taskResult) =>
    taskResult.runs
      .filter((runResult) => runResult.runID)
      .map((runResult) => ({
        runID: runResult.runID,
        run: runResult.runDir,
        identityHash: runResult.identityHash,
        taskID: taskResult.id,
        taskHash: runResult.taskHash,
        environmentHash: runResult.environmentHash,
        adapterHash: runResult.adapterHash,
      }))
  );
  const body = {
    schemaVersion: 1,
    cohortID,
    suiteRunID,
    suiteHash,
    split: "test",
    trainingAllowed: false,
    taskCount: (suite.tasks ?? []).length,
    runs,
    createdAt: cohortCreatedAt,
  };
  writeJSON(cohortPath, { ...body, cohortHash: stableHash(body) });
}

for (const task of suite.tasks ?? []) {
  const suiteTaskID = task.id ?? stableHash({
    environment: task.environment,
    task: task.task,
    source: task.source,
  });
  if (only.length && !only.includes(suiteTaskID) && !only.includes(task.environment)) {
    continue;
  }
  const mode = task.mode ?? "completion";
  if (mode !== "completion" && mode !== "review") {
    throw new Error(`Task ${task.environment} names mode ${mode}; use completion or review.`);
  }
  const taskRuns = [];
  const taskResult = {
    id: suiteTaskID,
    family: task.family ?? "unclassified",
    environment: task.environment,
    task: task.task,
    taskHash: null,
    mode,
    reviewClass: task.reviewClass ?? null,
    probe: task.probe ?? null,
    runs: taskRuns,
    passed: 0,
    completed: 0,
    critiques: 0,
    hallucinationCount: 0,
    total: 0,
  };
  results.push(taskResult);
  const expectedTaskHash = install(task);
  taskResult.taskHash = expectedTaskHash;

  for (let attempt = 1; attempt <= runs; attempt += 1) {
    process.stdout.write(`[${task.environment} ${attempt}/${runs}] `);
    const childEnvironment = { AGENT_BROWSER_SUITE_TASK_ID: suiteTaskID };
    const launched = run(launch, [task.environment], childEnvironment);
    const launchedMeta = currentRun();
    if (launched.status !== 0 || !launchedMeta?.attemptID) {
      console.log(`launch failed\n${launched.output}`);
      taskRuns.push({
        attempt,
        verdict: "failure",
        score: 0,
        reason: "launch failed",
      });
      taskResult.total += 1;
      persist("collecting");
      continue;
    }
    const prompted = run(
      prompt,
      [
        task.task,
        "--timeout",
        String(timeout),
        "--adapter",
        adapter,
        ...(mode === "review" ? ["--review"] : []),
      ],
      childEnvironment
    );
    const completedMeta = currentRun();
    let identity = null;
    let identityError = null;
    if (completedMeta?.runDir) {
      try {
        identity = await validateRunIdentity(completedMeta.runDir, {
          attemptID: launchedMeta.attemptID,
          name: task.environment,
          suiteRunID,
          suiteTaskID,
          cohortID,
          split: "test",
          trainingAllowed: false,
          task: task.task,
          taskHash: expectedTaskHash,
        }, { requireSuiteCohort: false });
      } catch (error) {
        identityError = error instanceof Error ? error.message : String(error);
      }
    }
    if (prompted.status !== 0 || identityError || !identity) {
      console.log(`prompt failed${identityError ? `: ${identityError}` : ""}`);
      taskRuns.push({
        attempt,
        attemptID: launchedMeta.attemptID,
        verdict: "failure",
        score: 0,
        timedOut: prompted.status !== 0,
        runDir: completedMeta?.runDir ?? null,
        runID: identity?.runID ?? null,
        reason: identityError ?? "prompt failed",
        promptStatus: prompted.status,
        verifyStatus: null,
      });
      taskResult.total += 1;
      persist("collecting");
      continue;
    }

    const runResult = {
      attempt,
      attemptID: launchedMeta.attemptID,
      verdict: "failure",
      score: 0,
      requiredFailed: false,
      turnCount: 0,
      timedOut: false,
      runDir: completedMeta.runDir,
      runID: identity.runID,
      identityHash: identity.identityHash,
      taskHash: identity.taskHash,
      environmentHash: identity.environmentHash,
      adapterHash: identity.adapterHash,
      promptStatus: prompted.status,
      verifyStatus: null,
      reportValid: false,
    };
    taskRuns.push(runResult);
    publishCohort();

    const verified = run(
      verify,
      [task.environment, "--run", completedMeta.runDir, "--strict"],
      childEnvironment
    );
    let report = null;
    try {
      report = readJSON(join(completedMeta.runDir, "verify.json"));
    } catch {
      report = null;
    }
    const validReport = report?.identityHash === identity.identityHash
      && report?.runID === identity.runID
      && report?.attemptID === launchedMeta.attemptID;
    const result = validReport ? report : null;
    const verdict = result?.verdict ?? "failure";
    console.log(
      `${verdict} score=${result ? (result.score * 100).toFixed(1) : "?"}% `
        + `turns=${result?.turnCount ?? "?"}`
    );
    runResult.verdict = verdict;
    runResult.score = result?.score ?? 0;
    runResult.requiredFailed = Boolean(result?.requiredFailed);
    runResult.turnCount = result?.turnCount ?? 0;
    runResult.timedOut = Boolean(result?.timedOut);
    runResult.verifyStatus = verified.status;
    runResult.reportValid = validReport;
    runResult.pageHash = identity.environmentHash;
    runResult.hallucinationCount = result?.hallucinationCount ?? null;
    runResult.afterGoalCount = result?.afterGoalCount ?? null;
    taskResult.hallucinationCount += runResult.hallucinationCount ?? 0;
    // A review run is judged on the critique it recorded, which verify writes
    // into its report. The page hash travels beside it so a revision can be
    // traced back to the run that asked for it.
    let runRecord = null;
    try {
      runRecord = readJSON(join(completedMeta.runDir, "record.json"));
    } catch {
      runRecord = null;
    }
    runResult.status = runRecord?.status ?? null;
    runResult.reviewed = verdict === "review";
    runResult.critique = runResult.reviewed ? result?.critique ?? "" : "";
    runResult.critiqueRule = runResult.reviewed ? result?.rule ?? "" : "";
    runResult.critiqueControl = runResult.reviewed ? result?.control ?? "" : "";
    taskResult.total += 1;
    if (verdict === "success") {
      taskResult.passed += 1;
      taskResult.completed += 1;
    }
    if (runResult.reviewed) taskResult.critiques += 1;
    persist("collecting");
  }
}

persist("complete");
const final = summary("complete");
publishCohort();

console.log("");
for (const result of results) {
  console.log(`${result.environment}: ${result.passed}/${result.total}`);
}
const percent = (value) => `${(value * 100).toFixed(1)}%`;
console.log(
  `completion: ${final.completion.count}/${final.completion.total} `
    + `(${percent(final.completion.rate)})`
);
console.log(
  `critique: ${final.critique.count}/${final.critique.total} `
    + `(${percent(final.critique.rate)}) on unclear pages`
);
console.log(
  `false critique: ${final.falseCritique.count}/${final.falseCritique.total} `
    + `(${percent(final.falseCritique.rate)}) on clear pages`
);
if (final.retention) {
  for (const row of final.retention.probes) {
    console.log(
      `${row.holds ? "PASS" : "FAIL"} retention ${row.environment}: `
        + `${row.passed}/${row.total} pass, max turns ${row.maxTurns ?? "?"}, `
        + `hallucinations ${row.maxHallucinations ?? "?"}`
        + (row.failures.length ? ` — ${row.failures.join("; ")}` : "")
    );
  }
  console.log(
    `retention: ${final.retention.holds ? "holds" : "does not hold"} `
      + `(${final.retention.probes.length} of ${final.retention.expected} probes measured, `
      + `${final.retention.measured} base probes recorded)`
  );
}
console.log(`adapter=${adapter}`);
console.log(`report: ${outputPath}`);
console.log(`cohort: ${cohortPath}`);
