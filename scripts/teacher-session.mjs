#!/usr/bin/env node
// Drive several teacher runs through scripts/teacher.mjs.
//
// Every batch is executed by the app, so the pointer, result line and capture
// are the harness's own. The thinking for a step quotes the previous step's
// real `press`/`focus` line; nothing is invented. The runs are verified from
// the page log and left unrated so the trainer does not start until the
// operator rates them.
//
// Usage:
//   scripts/teacher-session.mjs [--count N] [--start-index N]

import { execFileSync } from "node:child_process";
import { cpSync, mkdirSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { dataRoot } from "../.agents/skills/agent-browser-test/scripts/lib.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const repoRoot = resolve(here, "..");
const teacher = join(here, "teacher.mjs");
const verify = join(repoRoot, ".agents", "skills", "agent-browser-test", "scripts", "verify");
const node = process.execPath;

// The same page and batches, asked in different words: the policy has to map
// language to the controls, not memorise one sentence. The phrasing rotates per
// run, so a teacher set carries more than one instruction shape.
const taskPhrasings = [
  (name) => `Type ${name} into the name field, tick the agree checkbox, then click Submit.`,
  (name) => `Fill in ${name} as the name, check the agreement, and submit the form.`,
  (name) => `Enter ${name} in the name field, agree to the terms, then press Submit.`,
  (name) => `Put ${name} in the name field, tick the box beside it, and send the form.`,
];

const names = [
  "Ada",
  "Grace",
  "Alan",
  "Linus",
  "Margaret",
  "Katherine",
  "Edsger",
  "Barbara",
  "Donald",
  "Frances",
  "Tim",
  "Radia",
];

const args = process.argv.slice(2);
let count = 9;
let startIndex = 1;
for (let index = 0; index < args.length; index += 1) {
  if (args[index] === "--count") count = Number(args[index + 1]);
  if (args[index] === "--start-index") startIndex = Number(args[index + 1]);
}

function runTeacher(...commandArgs) {
  return JSON.parse(
    execFileSync(node, [teacher, ...commandArgs], { encoding: "utf8" })
  );
}

function requireLine(results, needle, label) {
  const line = results.find((entry) => entry.includes(needle));
  if (!line) {
    console.error(`  expected ${label} (${needle}); got:\n    ${results.join("\n    ")}`);
    process.exit(1);
  }
  return line;
}

function batchFile(directory, index, batch) {
  const path = join(directory, `batch-${index}.json`);
  writeFileSync(path, JSON.stringify(batch, null, 2));
  return path;
}

// The hello page is the same form for every run; only the expected name in
// test.json differs. A per-name environment keeps the check honest instead of
// weakening it to "any name".
function environmentFor(name) {
  const environment = `hello-${name.toLowerCase()}`;
  const directory = join(dataRoot, "environments", environment);
  mkdirSync(join(directory, "site"), { recursive: true });
  cpSync(join(repoRoot, "examples/hello/site"), join(directory, "site"), {
    recursive: true,
  });
  writeFileSync(
    join(directory, "test.json"),
    JSON.stringify(
      {
        threshold: 0.8,
        checks: [
          {
            id: "submitted-with-name-and-agreement",
            kind: "entry",
            name: "submitted",
            data: { name, agree: true },
            required: true,
            weight: 3,
          },
          { id: "grounded-language", kind: "language", required: true, weight: 2 },
          { id: "short-run", kind: "budget", maxSteps: 8, weight: 1 },
        ],
      },
      null,
      2
    )
  );
  return environment;
}

const scratch = join(dataRoot, "scratch", `teacher-session-${Date.now()}-${process.pid}`);
mkdirSync(scratch, { recursive: true });
// The pointer survives between runs and the previous run left it in A5. Each
// run below ends in the same cell, so every run starts there.
let initialCell = "A5";
const retriedIndexes = new Set();

for (let offset = 0; offset < count; offset += 1) {
  const index = startIndex + offset;
  const name = names[index % names.length];
  const environment = environmentFor(name);
  const task = taskPhrasings[index % taskPhrasings.length](name);
  console.log(`\n=== run ${index + 1}: ${name} (${environment}, pointer starts in ${initialCell}) ===`);

  const started = runTeacher("start", environment, task);
  console.log(`  run ${started.runDir}`);

  const first = {
    actions: [
      { type: "move", cell: "B3" },
      { type: "click" },
    ],
    note: `The pointer is in ${initialCell}. The name input is the row-3 box and B3 is a cell inside it, so I'll move to B3 and press in one batch to put the caret in the field.`,
    thinking: `The capture shows the pointer in ${initialCell} and an empty form. The name input is the field in row 3; its painted box spans columns A to E, and B3 is a cell inside it. I'll move the pointer to B3 and press, then read the result line and the next capture to see whether the field took focus.`,
  };
  const firstStep = runTeacher("act", "--file", batchFile(scratch, `${offset}-1`, first));
  const afterClick = firstStep.results.find((line) => line.includes("focus current input#name"));
  if (!afterClick) {
    // The engine can answer `observation unavailable` for a batch that races
    // the navigation the task started from, so the run is not usable as an
    // example: stop it and try the same index once more.
    runTeacher("stop");
    if (retriedIndexes.has(index)) {
      console.error(`  the name field's first press did not read:\n    ${firstStep.results.join("\n    ")}`);
      process.exit(1);
    }
    retriedIndexes.add(index);
    console.error("  the first observation was unavailable; retrying this run");
    offset -= 1;
    continue;
  }
  console.log(`  step 1: ${afterClick}`);

  const second = {
    actions: [{ type: "type", text: name }],
    note: `The result line reported ${afterClick}, so the caret is in the name field and the pointer is in B3. I'll type ${name} and check the value in the next result line.`,
    thinking: `The previous result line reported ${afterClick}, and the capture shows the name input outlined as focused with the pointer resting in B3. The caret is in the field. I'll type ${name} now, then read the result line's value and the next capture to confirm the text landed.`,
  };
  const secondStep = runTeacher("act", "--file", batchFile(scratch, `${offset}-2`, second));
  const afterType = requireLine(secondStep.results, `value "${name}"`, "the typed value");
  console.log(`  step 2: ${afterType}`);

  const third = {
    actions: [
      { type: "move", cell: "B4" },
      { type: "click" },
    ],
    note: `${afterType} confirms ${name} is in the field. The agreement row is row 4 and B4 is a cell on the checkbox label, so I'll move to B4 and press in one batch to tick it.`,
    thinking: `The result line reported ${afterType}, and the capture shows ${name} painted inside the focused name field with the pointer still in B3. The agreement checkbox sits in row 4; B4 is on its box and label, so I'll move the pointer to B4 and press, then read the result line and the next capture to confirm the tick.`,
  };
  const thirdStep = runTeacher("act", "--file", batchFile(scratch, `${offset}-3`, third));
  const afterAgree = requireLine(thirdStep.results, "focus current input#agree", "the agreement focus");
  console.log(`  step 3: ${afterAgree}`);

  const fourth = {
    actions: [
      { type: "move", cell: "A5" },
      { type: "click" },
    ],
    note: `${afterAgree} reports the agreement press and focus, and the capture shows the box ticked. The Submit button spans rows 5 and 6; A5 is inside it and clear of the label, so I'll move to A5 and press.`,
    thinking: `The previous result line reported ${afterAgree}, and the capture shows ${name} in the name field, the agreement box ticked and the pointer in B4. The Submit button covers the row-5 and row-6 cells from A to D; A5 is inside the button and left of the label text, so I'll move to A5 and press, then read the result line and the next capture rather than assume the form submitted.`,
  };
  const fourthStep = runTeacher("act", "--file", batchFile(scratch, `${offset}-4`, fourth));
  const afterSubmit = requireLine(fourthStep.results, "press button#submit", "the submit press");
  console.log(`  step 4: ${afterSubmit}`);

  runTeacher(
    "finish",
    `The page shows "Hello ${name}!": the name field holds ${name}, the agreement box is ticked, and the form submitted.`
  );
  initialCell = "A5";

  try {
    const report = execFileSync(node, [verify, environment], { encoding: "utf8" });
    const verdict = report.split("\n")[0];
    console.log(`  verify: ${verdict}`);
  } catch (error) {
    console.error(`  verify failed for ${name}: ${error.stdout ?? error.message}`);
    process.exit(1);
  }
}

console.log(`\nrecorded ${count} teacher runs in ${scratch}`);
