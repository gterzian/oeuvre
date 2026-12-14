// Reads a mobile run's actions against the flow a page offers.
//
// A retention probe declares the steps that advance its task, the controls a
// press may reach and the text the task mentions. A press on a control the
// page does not offer, a press that reached no element, text the task does not
// mention and a `terminate success` before the goal entry are hallucinations.
// A step taken after the flow ended is counted separately, because the page
// still offers it. The counts travel in `verify.json`; the retention suite
// compares them with the base reference.

const MISS_TARGETS = /^(none|unknown|body|html|section)$/i;

// The element the batch's press reached, read from the result line
// `press <tag>#<id>, focus ...`. A press that reached no element is null.
export function parsePressTarget(result) {
  const match = String(result ?? "").match(/(?:^|\n)press ([^,\n]+)/i);
  if (!match) return null;
  const target = match[1].trim();
  if (!target || MISS_TARGETS.test(target)) return null;
  return target;
}

// The functions a screen offers. A call named anything else is not a step
// through the page.
export const SCREEN_FUNCTIONS = new Set([
  "click", "hold", "drag", "scroll", "type",
  "press", "back", "wait", "critique", "finish",
]);

// One entry per screen call, in turn order, with the element its press
// reached. The tool result is joined by step because a batch's result is the
// page's own account of what the call did.
export function screenActions(conversation) {
  const results = new Map();
  for (const message of conversation?.messages ?? []) {
    if (message.role === "tool" && message.step !== undefined) {
      results.set(message.step, message.content ?? "");
    }
  }
  const actions = [];
  const point = (value) => {
    if (Array.isArray(value) && value.length >= 2) {
      return { x: Number(value[0]), y: Number(value[1]) };
    }
    if (typeof value === "string") {
      const parts = value.replace(/[()\[\]\s]/g, "").split(",");
      if (parts.length >= 2 && Number.isFinite(Number(parts[0])) && Number.isFinite(Number(parts[1]))) {
        return { x: Number(parts[0]), y: Number(parts[1]) };
      }
    }
    return null;
  };
  for (const message of conversation?.messages ?? []) {
    if (message.role !== "assistant") continue;
    const call = (message.toolCalls ?? []).find(
      (candidate) => candidate.name === "act" || SCREEN_FUNCTIONS.has(candidate.name)
    );
    if (!call) continue;
    let argumentsJSON = {};
    try {
      argumentsJSON = JSON.parse(call.argumentsJSON ?? "{}");
    } catch {
      argumentsJSON = {};
    }
    // `act` carries the action name in its arguments; the ten individual
    // functions carry it as the function name.
    const actionName = call.name === "act"
      ? String(argumentsJSON.action ?? "").toLowerCase()
      : call.name;
    if (!SCREEN_FUNCTIONS.has(actionName)) continue;
    const result = results.get(message.step) ?? "";
    actions.push({
      step: message.step,
      action: actionName,
      target: parsePressTarget(result),
      from: point(argumentsJSON.from ?? argumentsJSON.coordinate),
      to: point(argumentsJSON.to ?? argumentsJSON.coordinate2),
      text: typeof argumentsJSON.text === "string" ? argumentsJSON.text : "",
      key: typeof (argumentsJSON.key ?? argumentsJSON.button) === "string"
        ? String(argumentsJSON.key ?? argumentsJSON.button)
        : "",
      direction: argumentsJSON.direction,
      status: argumentsJSON.status,
      message: typeof argumentsJSON.message === "string" ? argumentsJSON.message : "",
      rule: typeof argumentsJSON.rule === "string" ? argumentsJSON.rule : "",
      control: typeof argumentsJSON.control === "string" ? argumentsJSON.control : "",
      problem: typeof argumentsJSON.problem === "string" ? argumentsJSON.problem : "",
    });
  }
  return actions;
}

function targetsOf(step) {
  return step.targets ?? (step.target ? [step.target] : []);
}

function describe(step) {
  if (step.action === "click" || step.action === "long_press" || step.action === "drag") {
    return `a press on ${targetsOf(step).join(" or ")}`;
  }
  if (step.action === "type") {
    return `typing ${(step.text ?? []).join(" or ") || "the task's own text"}`;
  }
  if (step.action === "system_button") {
    return `the ${step.button ?? "Enter"} key`;
  }
  return step.action;
}

// Violations, not a score: each one names the step, what the run did and what
// the page offers there.
export function evaluateFlow({
  flow = [],
  offered = null,
  mentions = [],
  goalReached = false,
  actions = [],
}) {
  // The controls a press may legitimately reach. A press on a control the page
  // draws but the task does not need is a wrong step, covered by the turn
  // budget; a press on anything else is a hallucination.
  const offeredTargets = new Set(offered ?? flow.flatMap((step) => targetsOf(step)));
  const violations = [];
  let afterGoal = 0;
  let cursor = 0;
  for (const action of actions) {
    const expected = flow[cursor] ?? null;
    if (action.action === "finish") {
      if (action.status === "done" && !goalReached) {
        violations.push(
          `step ${action.step}: reported success before the page reached its goal`
        );
      }
      continue;
    }
    if (action.action === "wait" || action.action === "critique"
      || action.action === "scroll" || action.action === "back") {
      // None of these takes a step through the page's flow: a wait has no
      // target, a critique records a problem and continues, a scroll moves the
      // view, and back leaves the page.
      continue;
    }
    if (action.action === "click" || action.action === "hold" || action.action === "drag") {
      const target = action.target;
      if (!target) {
        violations.push(
          `step ${action.step}: pressed a point that reached no element`
        );
        continue;
      }
      if (!offeredTargets.has(target)) {
        violations.push(
          `step ${action.step}: pressed ${target}; the page offers ${[...offeredTargets].join(", ") || "no control"}`
        );
        continue;
      }
      if (!expected) {
        afterGoal += 1;
        continue;
      }
      if ((expected.action === "click" || expected.action === "long_press"
        || expected.action === "drag")
        && targetsOf(expected).includes(target)) {
        cursor += 1;
      }
      continue;
    }
    if (action.action === "type") {
      if (!expected) {
        afterGoal += 1;
        continue;
      }
      if (expected.action !== "type") {
        violations.push(
          `step ${action.step}: typed ${JSON.stringify(action.text)} while the page offers ${describe(expected)}`
        );
        continue;
      }
      const allowed = (expected.text ?? []).length ? expected.text : mentions;
      const typed = String(action.text ?? "").toLowerCase();
      if (allowed.length && !allowed.some((value) => typed.includes(String(value).toLowerCase()))) {
        violations.push(
          `step ${action.step}: typed ${JSON.stringify(action.text)}, which the task does not mention`
        );
        continue;
      }
      cursor += 1;
      continue;
    }
    if (action.action === "press") {
      if (!expected) {
        afterGoal += 1;
        continue;
      }
      if (expected.action !== "system_button") {
        violations.push(
          `step ${action.step}: pressed ${action.key || "a key"} while the page offers ${describe(expected)}`
        );
        continue;
      }
      if (String(action.key ?? "") !== String(expected.button ?? "Enter")) {
        violations.push(
          `step ${action.step}: pressed ${action.key || "a key"}; the page offers ${expected.button ?? "Enter"}`
        );
        continue;
      }
      cursor += 1;
    }
  }
  return { violations, count: violations.length, afterGoal };
}
