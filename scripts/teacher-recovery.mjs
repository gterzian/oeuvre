#!/usr/bin/env node
// Stage one recovery teacher run: press a cell that is not the control, read
// the page's own miss, then move to the control and finish. The failed batch
// stays in the trajectory as context; the correction is the training target.
//
// Usage:
//   scripts/teacher-recovery.mjs [--name Grace] [--environment hello-grace] [--wrong E7]

import { execFileSync } from "node:child_process";
import { cpSync, mkdirSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { dataRoot } from "../.agents/skills/agent-browser-test/scripts/lib.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const repoRoot = resolve(here, "..");
const teacher = join(here, "teacher.mjs");
const verify = join(repoRoot, ".agents", "skills", "agent-browser-test", "scripts", "verify");
const rate = join(repoRoot, ".agents", "skills", "agent-browser-test", "scripts", "rate");
const node = process.execPath;

const args = process.argv.slice(2);
let name = "Grace";
let environment = "hello-grace";
let wrongCell = "E7";
for (let index = 0; index < args.length; index += 1) {
  if (args[index] === "--name") name = args[index + 1];
  if (args[index] === "--environment") environment = args[index + 1];
  if (args[index] === "--wrong") wrongCell = args[index + 1];
}

function runTeacher(...commandArgs) {
  return JSON.parse(execFileSync(node, [teacher, ...commandArgs], { encoding: "utf8" }));
}

function requireLine(results, needle, label) {
  const line = results.find((entry) => entry.includes(needle));
  if (!line) {
    console.error(`  expected ${label} (${needle}); got:\n    ${results.join("\n    ")}`);
    process.exit(1);
  }
  return line;
}

const directory = join(dataRoot, "environments", environment);
mkdirSync(join(directory, "site"), { recursive: true });
cpSync(join(repoRoot, "examples/hello/site"), join(directory, "site"), { recursive: true });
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
        { id: "short-run", kind: "budget", maxSteps: 10, weight: 1 },
      ],
    },
    null,
    2
  )
);

const task = `Fill in ${name} as the name, check the agreement, and submit the form.`;
const started = runTeacher("start", environment, task);
console.log(`run ${started.runDir}`);
const scratch = join(dataRoot, "scratch", `teacher-recovery-${Date.now()}-${process.pid}`);
mkdirSync(scratch, { recursive: true });
function batchFile(index, batch) {
  const path = join(scratch, `batch-${index}.json`);
  writeFileSync(path, JSON.stringify(batch, null, 2));
  return path;
}

const wrong = {
  actions: [{ type: "move", cell: wrongCell }, { type: "click" }],
  note: `${wrongCell} is outside the row-3 name field, so I'll press it and read whether the press reached anything before moving on.`,
  thinking: `The task is to fill the name field. The field is the row-3 box that spans columns A to E; ${wrongCell} lies below it, in the empty area, so this press should miss. I'll press ${wrongCell}, read the press and focus line, and use a different cell if it did not focus the field.`,
};
const wrongStep = runTeacher("act", "--file", batchFile(1, wrong));
const missed = wrongStep.results.find((line) => line.includes("press ")) ?? "";
if (wrongStep.results.some((line) => line.includes("focus current input#name"))) {
  console.error(`  the intentional miss focused the name field:\n    ${wrongStep.results.join("\n    ")}`);
  process.exit(1);
}
console.log(`  step 1 (miss): ${missed}`);

const correction = {
  actions: [{ type: "move", cell: "B3" }, { type: "click" }],
  note: `The result line reported ${missed}, so the press did not reach the name field. The field is the row-3 box and B3 is inside it; I'll move to B3 and press, then read the focus line.`,
  thinking: `The previous result line reported ${missed}. The press landed on nothing that takes focus, and the capture still shows an empty name field. The field is the row-3 box; B3 is inside it, so I'll move the pointer there and press, then read the result line and the next capture to confirm the caret moved into the field.`,
};
const correctionStep = runTeacher("act", "--file", batchFile(2, correction));
const afterClick = requireLine(correctionStep.results, "focus current input#name", "the name field focus");
console.log(`  step 2 (correction): ${afterClick}`);

const typed = {
  actions: [{ type: "type", text: name }],
  note: `${afterClick} confirms the caret is in the name field. I'll type ${name} and check the value in the next result line.`,
  thinking: `The previous result line reported ${afterClick}, and the capture shows the name field focused with the pointer in B3. The caret is in the field, so I'll type ${name} and read the value the page reports.`,
};
const typedStep = runTeacher("act", "--file", batchFile(3, typed));
const afterType = requireLine(typedStep.results, `value "${name}"`, "the typed value");
console.log(`  step 3: ${afterType}`);

const agreed = {
  actions: [{ type: "move", cell: "B4" }, { type: "click" }],
  note: `${afterType} confirms ${name} is in the field. The agreement row is row 4 and B4 is on the checkbox label, so I'll move to B4 and press.`,
  thinking: `The previous result line reported ${afterType}, and the capture shows ${name} in the focused name field. The agreement checkbox is in row 4; B4 is on its label, so I'll move there and press, then read the focus and checked state.`,
};
const agreedStep = runTeacher("act", "--file", batchFile(4, agreed));
const afterAgree = requireLine(agreedStep.results, "focus current input#agree", "the agreement focus");
console.log(`  step 4: ${afterAgree}`);

const submitted = {
  actions: [{ type: "move", cell: "A5" }, { type: "click" }],
  note: `${afterAgree} reports the agreement press and focus, and the capture shows the box ticked. The Submit button spans rows 5 and 6; A5 is inside it, so I'll move to A5 and press.`,
  thinking: `The previous result line reported ${afterAgree}, and the capture shows ${name} in the name field and the agreement box ticked. The Submit button covers rows 5 and 6 from A to D; A5 is inside it and clear of the label, so I'll move to A5 and press, then read the result line and the capture for the page's own confirmation.`,
};
const submittedStep = runTeacher("act", "--file", batchFile(5, submitted));
const afterSubmit = requireLine(submittedStep.results, "press button#submit", "the submit press");
console.log(`  step 5: ${afterSubmit}`);

runTeacher(
  "finish",
  `The page shows "Hello ${name}!": the name field holds ${name}, the agreement box is ticked, and the form submitted.`
);

try {
  const report = execFileSync(node, [verify, environment], { encoding: "utf8" });
  console.log(`  verify: ${report.split("\n")[0]}`);
  execFileSync(
    node,
    [
      rate,
      "100",
      `Teacher recovery run: one intentional miss, the page's miss line, and a correction that completed the form.`,
    ],
    { encoding: "utf8" }
  );
  console.log("  rated 100");
} catch (error) {
  console.error(`  verify or rate failed: ${error.stdout ?? error.message}`);
  process.exit(1);
}
