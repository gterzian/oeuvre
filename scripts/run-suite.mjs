#!/usr/bin/env node
// Run one suite of tasks for one adapter and write a pass-rate report.
//
// Usage:
//   scripts/run-suite.mjs <suite.json> [--adapter <id|base>] [--runs N] [--timeout S]
//
// The app must already be running on the same AGENT_BROWSER_DATA_DIR. The
// runner installs each task's source under environments/, launches it, prompts
// it, verifies it, and reads verify.json. It never rates a run, so a held-out
// suite does not enter the training pool.

import { execFileSync } from "node:child_process";
import { cpSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const repoRoot = resolve(here, "..");
const launch = join(repoRoot, ".agents", "skills", "agent-browser-test", "scripts", "launch");
const prompt = join(repoRoot, ".agents", "skills", "agent-browser-test", "scripts", "prompt");
const verify = join(repoRoot, ".agents", "skills", "agent-browser-test", "scripts", "verify");

const args = process.argv.slice(2);
const suitePath = args.find((argument) => !argument.startsWith("--"));
if (!suitePath) {
  console.error("Usage: scripts/run-suite.mjs <suite.json> [--adapter <id|base>] [--runs N] [--timeout S]");
  process.exit(2);
}

function option(name, fallback) {
  const index = args.indexOf(`--${name}`);
  return index >= 0 && args[index + 1] ? args[index + 1] : fallback;
}

const dataRoot = resolve(process.env.AGENT_BROWSER_DATA_DIR ?? join(repoRoot, ".data"));
const adapter = option("adapter", "base");
const suite = JSON.parse(readFileSync(resolve(suitePath), "utf8"));
const runs = Number(option("runs", suite.runs ?? 3));
const timeout = Number(option("timeout", suite.timeout ?? 240));

function install(task) {
  const source = resolve(repoRoot, task.source);
  const environment = join(dataRoot, "environments", task.environment);
  mkdirSync(join(environment, "site"), { recursive: true });
  cpSync(join(source, "site"), join(environment, "site"), { recursive: true });
  const test = task.test ?? {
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
      { id: "grounded-language", kind: "language", required: true, weight: 2 },
      { id: "short-run", kind: "budget", maxSteps: task.maxSteps ?? 10, weight: 1 },
    ],
  };
  writeFileSync(join(environment, "test.json"), JSON.stringify(test, null, 2) + "\n");
}

function run(script, scriptArgs) {
  try {
    const output = execFileSync(process.execPath, [script, ...scriptArgs], {
      cwd: repoRoot,
      env: { ...process.env, AGENT_BROWSER_DATA_DIR: dataRoot },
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
    return JSON.parse(readFileSync(join(dataRoot, "current-run.json"), "utf8"));
  } catch {
    return null;
  }
}

const results = [];
for (const task of suite.tasks ?? []) {
  install(task);
  const taskRuns = [];
  for (let attempt = 1; attempt <= runs; attempt += 1) {
    process.stdout.write(`[${task.environment} ${attempt}/${runs}] `);
    const launched = run(launch, [task.environment]);
    if (launched.status !== 0) {
      console.log(`launch failed\n${launched.output}`);
      taskRuns.push({ attempt, verdict: "failure", score: 0, reason: "launch failed" });
      continue;
    }
    const prompted = run(prompt, [task.task, "--timeout", String(timeout), "--adapter", adapter]);
    const verified = run(verify, [task.environment]);
    const runMeta = currentRun();
    let report = null;
    if (runMeta?.runDir) {
      try {
        report = JSON.parse(
          readFileSync(join(runMeta.runDir, "verify.json"), "utf8")
        );
      } catch {
        report = null;
      }
    }    const record = report?.record ?? {};
    const verdict = report?.verdict ?? (prompted.status === 0 ? "unknown" : "failure");
    console.log(`${verdict} score=${report ? (report.score * 100).toFixed(1) : "?"}% turns=${report?.turnCount ?? record.turnCount ?? "?"}`);
    taskRuns.push({
      attempt,
      verdict,
      score: report?.score ?? 0,
      requiredFailed: Boolean(report?.requiredFailed),
      turnCount: report?.turnCount ?? record.turnCount ?? 0,
      timedOut: Boolean(report?.timedOut),
      runDir: runMeta?.runDir ?? null,
      promptStatus: prompted.status,
      verifyStatus: verified.status,
    });
  }
  const passed = taskRuns.filter((entry) => entry.verdict === "success").length;
  results.push({ environment: task.environment, task: task.task, runs: taskRuns, passed, total: runs });
}

const totalPassed = results.reduce((sum, result) => sum + result.passed, 0);
const totalRuns = results.reduce((sum, result) => sum + result.total, 0);
const summary = {
  suite: suite.name ?? suitePath,
  adapter,
  dataRoot,
  ranAt: new Date().toISOString(),
  runsPerTask: runs,
  timeout,
  totalPassed,
  totalRuns,
  passRate: totalRuns ? totalPassed / totalRuns : 0,
  tasks: results,
};
const outputPath = join(dataRoot, `suite-${suite.name ?? "suite"}-${adapter}-${Date.now()}.json`);
writeFileSync(outputPath, JSON.stringify(summary, null, 2) + "\n");

console.log("");
for (const result of results) {
  console.log(`${result.environment}: ${result.passed}/${result.total}`);
}
console.log(`total: ${totalPassed}/${totalRuns} (${(summary.passRate * 100).toFixed(1)}%) adapter=${adapter}`);
console.log(`report: ${outputPath}`);
