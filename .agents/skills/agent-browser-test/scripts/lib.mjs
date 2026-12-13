import { execFileSync, spawn } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { closeSync, existsSync, openSync } from "node:fs";
import {
  copyFile,
  mkdir,
  readFile,
  readdir,
  writeFile,
} from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
export const skillRoot = resolve(here, "..");
export const repoRoot = resolve(skillRoot, "../../..");
export const dataRoot = process.env.AGENT_BROWSER_DATA_DIR
  ? resolve(process.env.AGENT_BROWSER_DATA_DIR)
  : join(repoRoot, ".data");
export const environmentsRoot = join(dataRoot, "environments");
export const trajectoriesRoot = join(dataRoot, "trajectories");
export const currentFile = join(dataRoot, "current-run.json");
export const cdpAuthFile = join(dataRoot, "cdp-auth.json");
export const cdpPort = Number(process.env.AGENT_BROWSER_CDP_PORT ?? 9222);
export const cdpClientPath = join(here, "cdp.mjs");

export function environmentDir(name) {
  const value = String(name);
  if (!/^[A-Za-z0-9][A-Za-z0-9_-]*$/.test(value)) {
    throw new Error(`Invalid environment name: ${value}`);
  }
  return join(environmentsRoot, value);
}

export function siteDir(name) {
  return join(environmentDir(name), "site");
}

export async function readJSON(path, fallback = null) {
  try {
    return JSON.parse(await readFile(path, "utf8"));
  } catch {
    return fallback;
  }
}

export async function writeJSON(path, value) {
  await mkdir(dirname(path), { recursive: true });
  await writeFile(path, JSON.stringify(value, null, 2));
}

function canonicalValue(value) {
  if (Array.isArray(value)) return value.map(canonicalValue);
  if (value && typeof value === "object") {
    return Object.fromEntries(
      Object.entries(value)
        .sort(([left], [right]) => left.localeCompare(right))
        .map(([key, child]) => [key, canonicalValue(child)])
    );
  }
  return value;
}

export function canonicalJSON(value) {
  return JSON.stringify(canonicalValue(value));
}

export function sha256(value) {
  const bytes = value instanceof Uint8Array ? value : Buffer.from(String(value), "utf8");
  return `sha256:${createHash("sha256").update(bytes).digest("hex")}`;
}

export function stableHash(value) {
  return sha256(canonicalJSON(value));
}

export async function fileHash(path) {
  return sha256(await readFile(path));
}

export async function directoryHash(path) {
  const hash = createHash("sha256");
  async function visit(relative) {
    const absolute = join(path, relative);
    const entries = (await readdir(absolute, { withFileTypes: true })).sort((left, right) =>
      left.name.localeCompare(right.name)
    );
    for (const entry of entries) {
      const child = join(relative, entry.name);
      if (entry.isDirectory()) {
        await visit(child);
      } else if (entry.isFile()) {
        hash.update(child).update("\0").update(await readFile(join(path, child)));
      }
    }
  }
  await visit("");
  return `sha256:${hash.digest("hex")}`;
}

export async function writeImmutableJSON(path, value) {
  const data = `${JSON.stringify(value, null, 2)}\n`;
  try {
    const existing = await readFile(path, "utf8");
    if (existing !== data) {
      throw new Error(`Refusing to replace immutable record ${path}`);
    }
  } catch (error) {
    if (error?.code !== "ENOENT") throw error;
    await mkdir(dirname(path), { recursive: true });
    await writeFile(path, data, { flag: "wx" });
  }
}

export function newAttemptID() {
  return randomUUID();
}

export function pathWithin(parent, child) {
  return resolve(child) === resolve(parent)
    || resolve(child).startsWith(`${resolve(parent)}/`);
}

async function adapterHash(adapter) {
  if (adapter === "base") return stableHash({ id: "base" });
  const directory = join(dataRoot, "adapters", adapter);
  return directoryHash(directory);
}

async function environmentHash(name) {
  const directory = environmentDir(name);
  return stableHash({
    site: await directoryHash(join(directory, "site")),
    test: await fileHash(join(directory, "test.json")),
  });
}

export async function buildRunIdentity(runMeta, overrides = {}) {
  if (!runMeta?.runDir) throw new Error("The completed run has no runDir.");
  const runDirectory = resolve(runMeta.runDir);
  if (!pathWithin(trajectoriesRoot, runDirectory)) {
    throw new Error(`Run ${runDirectory} is outside ${trajectoriesRoot}.`);
  }
  const record = await readJSON(join(runDirectory, "record.json"));
  const conversation = await readJSON(join(runDirectory, "conversation.json"));
  if (!record || !conversation) {
    throw new Error(`Run ${runDirectory} lacks record.json or conversation.json.`);
  }
  const task = String(record.task ?? conversation.task ?? "");
  const siteLabel = String(
    record.siteLabel ?? conversation.siteLabel ?? runMeta.siteLabel ?? runMeta.name ?? ""
  );
  const adapter = String(conversation.adapterID ?? record.adapter ?? "base");
  // A generated page declares its split. A held-out family is never training
  // data, even when the run came from a model rather than the oracle.
  const curriculum = await readJSON(join(environmentDir(runMeta.name), "curriculum.json"));
  const review = await readJSON(join(environmentDir(runMeta.name), "review.json"));
  const reviewClear = review?.verdict === "clear";
  const critiqueDemo = record.critiqueDemo === true;
  const heldout = curriculum?.split === "heldout";
  const evaluation = overrides.evaluation
    ?? (heldout || process.env.AGENT_BROWSER_EVALUATION === "1");
  let split = overrides.split
    ?? (heldout ? "test" : evaluation ? "test" : "development");
  let trainingAllowed = overrides.trainingAllowed ?? !evaluation;
  // A generated page is training data only after a page review says it is
  // clear. A hand-written page with a review file follows the same rule.
  if ((curriculum && !reviewClear) || (review && !reviewClear)) {
    trainingAllowed = critiqueDemo;
  }
  let cohortID = overrides.cohortID
    ?? process.env.AGENT_BROWSER_EVALUATION_COHORT
    ?? (heldout ? `heldout-${conversation.id}` : evaluation ? null : `development-${conversation.id}`);
  if (heldout) {
    split = "test";
    trainingAllowed = false;
    cohortID = cohortID ?? `heldout-${conversation.id}`;
  }
  if (evaluation && !cohortID) {
    throw new Error("Evaluation runs require AGENT_BROWSER_EVALUATION_COHORT.");
  }
  const identity = {
    schemaVersion: 1,
    attemptID: runMeta.attemptID ?? newAttemptID(),
    runID: conversation.id,
    runDir: runDirectory,
    name: runMeta.name,
    siteLabel,
    task,
    taskHash: stableHash({ task, siteLabel }),
    environmentHash: await environmentHash(runMeta.name),
    adapter,
    adapterHash: await adapterHash(adapter),
    suiteRunID: overrides.suiteRunID ?? process.env.AGENT_BROWSER_SUITE_RUN_ID ?? null,
    suiteTaskID: overrides.suiteTaskID ?? process.env.AGENT_BROWSER_SUITE_TASK_ID ?? null,
    cohortID,
    split,
    trainingAllowed,
    recordHash: await fileHash(join(runDirectory, "record.json")),
    conversationHash: await fileHash(join(runDirectory, "conversation.json")),
  };
  return { ...identity, identityHash: stableHash(identity) };
}

export async function validateRunIdentity(
  runDirectory,
  expected = {},
  { requireSuiteCohort = true } = {}
) {
  const identity = await readJSON(join(runDirectory, "run-identity.json"));
  if (!identity) throw new Error(`No run-identity.json in ${runDirectory}`);
  const { identityHash, ...body } = identity;
  if (identityHash !== stableHash(body)) {
    throw new Error(`Identity hash mismatch for ${runDirectory}`);
  }
  if (resolve(identity.runDir) !== resolve(runDirectory)) {
    throw new Error(`Identity run directory mismatch for ${runDirectory}`);
  }
  if (!pathWithin(trajectoriesRoot, runDirectory)) {
    throw new Error(`Identity run is outside ${trajectoriesRoot}: ${runDirectory}`);
  }
  const record = await readJSON(join(runDirectory, "record.json"));
  const conversation = await readJSON(join(runDirectory, "conversation.json"));
  if (!record || !conversation) throw new Error(`Run ${runDirectory} is incomplete.`);
  if (identity.recordHash !== await fileHash(join(runDirectory, "record.json"))
    || identity.conversationHash !== await fileHash(join(runDirectory, "conversation.json"))
  ) {
    throw new Error(`Run record hash mismatch for ${runDirectory}`);
  }
  if (identity.runID !== conversation.id
    || identity.task !== record.task
    || identity.siteLabel !== (record.siteLabel ?? conversation.siteLabel)
    || identity.adapter !== (conversation.adapterID ?? record.adapter ?? "base")
    || identity.adapterHash !== await adapterHash(identity.adapter)
    || identity.taskHash !== stableHash({
      task: record.task,
      siteLabel: record.siteLabel ?? conversation.siteLabel,
    })
    || identity.environmentHash !== await environmentHash(identity.name)
  ) {
    throw new Error(`Run identity no longer matches ${runDirectory}`);
  }
  if (identity.split === "test" && requireSuiteCohort) {
    if (!identity.suiteRunID || !identity.suiteTaskID) {
      throw new Error(`Test run ${runDirectory} is not bound to a suite task.`);
    }
    const suiteCohortPath = join(
      dataRoot,
      "evaluation-cohorts",
      identity.suiteRunID,
      "evaluation-cohort.json"
    );
    const suiteCohort = await readJSON(suiteCohortPath);
    if (!suiteCohort) {
      throw new Error(`Test run ${runDirectory} lacks its completed suite cohort.`);
    }
    const { cohortHash, ...cohortBody } = suiteCohort;
    const member = suiteCohort.runs?.some((run) => (
      run.runID === identity.runID
      && run.identityHash === identity.identityHash
      && run.taskID === identity.suiteTaskID
      && run.taskHash === identity.taskHash
      && run.environmentHash === identity.environmentHash
      && run.adapterHash === identity.adapterHash
    ));
    if (cohortHash !== stableHash(cohortBody)
      || suiteCohort.cohortID !== identity.cohortID
      || suiteCohort.trainingAllowed !== false
      || suiteCohort.split !== "test"
      || !member
    ) {
      throw new Error(`Test run ${runDirectory} is not in its immutable suite cohort.`);
    }
  }
  for (const [key, value] of Object.entries(expected)) {
    if (value !== undefined && identity[key] !== value) {
      throw new Error(`Expected ${key}=${String(value)}, got ${String(identity[key])}`);
    }
  }
  return identity;
}

export function validatePairBinding(first, second) {
  if (first.trainingAllowed || second.trainingAllowed || first.split !== "test" || second.split !== "test") {
    throw new Error("Paired evaluation requires two trainer-isolated test runs.");
  }
  if (first.runID === second.runID) throw new Error("A pair cannot compare a run with itself.");
  if (first.cohortID !== second.cohortID) {
    throw new Error("The paired runs carry different evaluation cohort IDs.");
  }
  if (first.taskHash !== second.taskHash || first.task !== second.task) {
    throw new Error("The paired runs have different tasks.");
  }
  if (first.environmentHash !== second.environmentHash) {
    throw new Error("The paired runs have different environment hashes.");
  }
  if (first.suiteTaskID !== second.suiteTaskID) {
    throw new Error("The paired runs have different suite task IDs.");
  }
  if (first.adapter === second.adapter) {
    throw new Error("The paired runs must use different adapters.");
  }
  return stableHash({
    cohortID: first.cohortID,
    a: {
      runID: first.runID,
      recordHash: first.recordHash,
      conversationHash: first.conversationHash,
      adapterHash: first.adapterHash,
    },
    b: {
      runID: second.runID,
      recordHash: second.recordHash,
      conversationHash: second.conversationHash,
      adapterHash: second.adapterHash,
    },
    taskHash: first.taskHash,
    environmentHash: first.environmentHash,
  });
}

export async function currentRun() {
  return await readJSON(currentFile);
}

export async function setCurrentRun(value) {
  await mkdir(dataRoot, { recursive: true });
  await writeFile(currentFile, JSON.stringify(value, null, 2));
}

// The app's endpoint lives in the root it is working in, and that root moves
// when a client asks it to. These helpers find the running app and point it at
// the root the script wants, so a suite or a fixture needs no relaunch.
const authFileFor = (root) => join(root, "cdp-auth.json");

/// Every root under the repository's data directory, at the depth the roots
/// actually sit: a fit root is `.data/fit-sweep/<name>`, an evaluation root is
/// `.data/<name>`. A shallower search missed a running app in a sweep root and
/// started a second one instead of moving the first.
async function knownRoots(depth = 3) {
  const roots = new Set([dataRoot]);
  const walk = async (directory, remaining) => {
    if (remaining < 0) return;
    roots.add(directory);
    let entries;
    try {
      entries = await readdir(directory, { withFileTypes: true });
    } catch {
      return;
    }
    for (const entry of entries) {
      if (!entry.isDirectory()) continue;
      if (entry.name.startsWith(".")) continue;
      // environments/ and trajectories/ hold pages and runs, never a root.
      if (entry.name === "environments" || entry.name === "trajectories") continue;
      await walk(join(directory, entry.name), remaining - 1);
    }
  };
  await walk(join(repoRoot, ".data"), depth);
  return [...roots];
}

async function appAnswers(metadata) {
  if (metadata?.port !== cdpPort || typeof metadata.token !== "string") return false;
  try {
    const response = await fetch(`http://127.0.0.1:${cdpPort}/json/version`);
    return response.ok;
  } catch {
    return false;
  }
}

/// The file the app announces its endpoint in whatever data root it started
/// in. A client reads it to find the app and then asks the app to move, so the
/// root never has to be named on the app's launch line.
const rendezvousFile = "/tmp/agent-browser-cdp.json";

async function readMetadata(path) {
  try {
    return await readJSON(path);
  } catch {
    return null;
  }
}

/// Returns the metadata of the app now working in this script's root, asking a
/// running app to move there when it is working somewhere else. A root the app
/// cannot enter — a task running, a training step in flight — is an error
/// rather than a silent relaunch.
async function ensureRoot() {
  const wanted = await readMetadata(cdpAuthFile);
  if (await appAnswers(wanted)) return wanted;
  const announced = await readMetadata(rendezvousFile);
  const candidates = [];
  if (announced) candidates.push(announced);
  for (const root of await knownRoots()) {
    if (authFileFor(root) === cdpAuthFile) continue;
    const metadata = await readMetadata(authFileFor(root));
    if (metadata) candidates.push(metadata);
  }
  for (const metadata of candidates) {
    if (!(await appAnswers(metadata))) continue;
    const module = await import(cdpClientPath);
    const client = await module.connect(cdpPort);
    try {
      const result = await client.send("Agent.setDataDirectory", {
        path: dataRoot,
        authToken: metadata.token,
      });
      if (result?.error) throw new Error(result.error);
    } catch (error) {
      // A stale file from an earlier launch carries an old token and the app
      // rejects it; that route to the app is simply not the running one.
      if (String(error.message).includes("authentication")) continue;
      throw error;
    } finally {
      client.close();
    }
    const refreshed = await readMetadata(cdpAuthFile);
    if (await appAnswers(refreshed)) return refreshed;
    throw new Error(`The app did not publish CDP metadata in ${dataRoot}.`);
  }
  return null;
}

export async function connectCDP() {
  const module = await import(cdpClientPath);
  const metadata = await ensureRoot();
  const client = await module.connect(cdpPort);
  if (!metadata || metadata.port !== cdpPort || typeof metadata.token !== "string"
    || metadata.fullAccess !== true
    || metadata.unfusedGDN !== true
  ) {
    client.close();
    throw new Error(
      `No valid full-access CDP auth metadata at ${cdpAuthFile}. Launch with --cdp-full-access.`
    );
  }
  const send = client.send.bind(client);
  client.send = (method, params = {}) =>
    send(
      method,
      method.startsWith("Agent.")
        ? { ...params, authToken: metadata.token }
        : params
    );
  return { ...module, client };
}

export async function waitForCDP(timeoutMs = 15000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const response = await fetch(`http://127.0.0.1:${cdpPort}/json/version`);
      if (response.ok) return true;
    } catch {
      // not up yet
    }
    await sleep(250);
  }
  return false;
}

export async function waitForPageTarget(timeoutMs = 15000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const response = await fetch(`http://127.0.0.1:${cdpPort}/json/list`);
      if (response.ok) {
        const targets = await response.json();
        if (targets.some((target) => target.type === "page")) return true;
      }
    } catch {
      // not up yet
    }
    await sleep(250);
  }
  return false;
}

function stopExistingApps() {
  for (const pattern of [
    "Agent Browser.app/Contents/MacOS/agent-browser",
    ".build/out/Products/Debug/agent-browser",
    ".build/out/Products/Release/agent-browser",
    ".build/debug/agent-browser",
    ".build/release/agent-browser",
    "formal-web-content",
    "formal-web-net",
    "formal-web-graphics",
    "formal-web-media",
  ]) {
    try {
      execFileSync("pkill", ["-f", pattern], { stdio: "ignore" });
    } catch {
      // No matching process.
    }
  }
}

export async function ensureApp() {
  if (await waitForCDP(800)) {
    const metadata = await ensureRoot();
    if (metadata?.port === cdpPort
      && typeof metadata.token === "string"
      && metadata.fullAccess === true
      && metadata.unfusedGDN === true
    ) {
      return { reused: true, process: null };
    }
  }
  // A stale window without the requested CDP port must not leave two apps
  // running. Stop every known agent-browser binary before starting one.
  stopExistingApps();
  await sleep(300);
  const appBundle = join(repoRoot, "dist", "Agent Browser.app");
  const candidates = [
    join(appBundle, "Contents", "MacOS", "agent-browser"),
    join(repoRoot, ".build", "out", "Products", "Debug", "agent-browser"),
    join(repoRoot, ".build", "debug", "agent-browser"),
  ];
  const binary = candidates.find((candidate) => existsSync(candidate));
  if (!binary) {
    throw new Error("The agent browser binary is missing. Run scripts/build-app.sh first.");
  }
  const log = join(dataRoot, "app.log");
  await mkdir(dataRoot, { recursive: true });
  const model = process.env.AGENT_BROWSER_MODEL
    || join(homedir(), "Projects", "Models", "Qwen3.5-9B-4bit");
  const training = Boolean(process.env.AGENT_BROWSER_TRAINING);

  // LaunchServices starts the app outside this sandbox. That matters for
  // MLX: Metal's kernel cache and the model snapshot live outside the
  // directories the coding agent's sandbox can reach. The app writes its own
  // app.log under the data directory, which the skill reads. Fall back to a
  // direct spawn when the bundle is not available.
  if (existsSync(appBundle)) {
    const openArgs = [
      "-n", appBundle, "--args",
      "--cdp-port", String(cdpPort),
      "--cdp-full-access",
      "--unfused-gdn",
      "--data-dir", dataRoot,
      "--model", model,
    ];
    if (training) openArgs.push("--training");
    try {
      execFileSync("open", openArgs, { stdio: "ignore" });
    } catch {
      // Fall through to the direct spawn below.
    }
    if (await waitForCDP()) {
      return { reused: false, process: null, log, launchedWithOpen: true };
    }
  }

  const logFD = openSync(log, "a");
  const args = [
    "--cdp-port", String(cdpPort),
    "--cdp-full-access",
    "--unfused-gdn",
    "--data-dir", dataRoot,
    "--model", model,
  ];
  if (training) args.push("--training");
  const appEnvironment = { ...process.env };
  const developmentExtensions = join(repoRoot, ".build", "formal-web", "bin");
  if (!appEnvironment.AGENT_BROWSER_EXTENSIONS && existsSync(developmentExtensions)) {
    appEnvironment.AGENT_BROWSER_EXTENSIONS = developmentExtensions;
  }
  const child = spawn(binary, args, {
    env: appEnvironment,
    detached: true,
    stdio: ["ignore", logFD, logFD],
  });
  closeSync(logFD);
  child.unref();
  const up = await waitForCDP();
  if (!up) throw new Error(`The agent browser did not start. See ${log}`);
  return { reused: false, process: child, log };
}

export function fileURLFor(site) {
  return pathToFileURL(join(site, "index.html")).href;
}

export async function installTrace(site) {
  await copyFile(join(skillRoot, "trace.js"), join(site, "trace.js"));
}

export async function dumpBrowserLog(client, jsEval) {
  try {
    const entries = await jsEval(client, "window.__agentBrowserLog || []");
    return Array.isArray(entries) ? entries : [];
  } catch {
    return [];
  }
}

export function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

export function parseArgs(argv) {
  const positional = [];
  const options = new Map();
  for (let index = 0; index < argv.length; index += 1) {
    const argument = argv[index];
    if (argument.startsWith("--")) {
      const name = argument.slice(2);
      const next = argv[index + 1];
      if (next !== undefined && !next.startsWith("--")) {
        options.set(name, next);
        index += 1;
      } else {
        options.set(name, true);
      }
    } else {
      positional.push(argument);
    }
  }
  return { positional, options };
}
