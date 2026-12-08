// A seeded generator for the curriculum pages the oracle demonstrates and the
// model is measured on. A page carries its goal in code, so a run's success is
// read from the log rather than judged by hand, and every control the oracle
// needs is named in the spec the page was rendered from.

export const TRAIN_FAMILIES = ["form", "choice", "scroll"];
export const HELDOUT_FAMILIES = ["dialog", "login"];
export const TRAIN_LAYOUTS = ["card", "stack"];
export const HELDOUT_LAYOUTS = ["split", "wide"];

const NAMES = ["Ada", "Grace", "Alan", "Linus", "Margaret", "Katherine", "Edsger", "Radia"];
const PLANS = [
  { id: "starter", label: "Starter" },
  { id: "studio", label: "Studio" },
  { id: "team", label: "Team" },
];
const THEMES = {
  light: {
    page: "#f6f7f9",
    surface: "#ffffff",
    ink: "#1a1a1a",
    muted: "#555b66",
    line: "#d9dde3",
    accent: "#1f5fbf",
    accentInk: "#ffffff",
    good: "#146c2e",
  },
  dark: {
    page: "#12151b",
    surface: "#1d222b",
    ink: "#f2f5f9",
    muted: "#b7bfcc",
    line: "#394250",
    accent: "#6aa7ff",
    accentInk: "#08111f",
    good: "#67d891",
  },
  paper: {
    page: "#f3ecdf",
    surface: "#fffaf0",
    ink: "#2a2118",
    muted: "#6b5b48",
    line: "#d8cbb8",
    accent: "#8a4b12",
    accentInk: "#fff9ef",
    good: "#2f6b34",
  },
};

export function mulberry32(seed) {
  let value = seed >>> 0;
  return () => {
    value += 0x6d2b79f5;
    let mixed = value;
    mixed = Math.imul(mixed ^ (mixed >>> 15), mixed | 1);
    mixed ^= mixed + Math.imul(mixed ^ (mixed >>> 7), mixed | 61);
    return ((mixed ^ (mixed >>> 14)) >>> 0) / 4294967296;
  };
}

function pick(random, values) {
  return values[Math.floor(random() * values.length)];
}

function shuffled(random, values) {
  const copy = [...values];
  for (let index = copy.length - 1; index > 0; index -= 1) {
    const other = Math.floor(random() * (index + 1));
    [copy[index], copy[other]] = [copy[other], copy[index]];
  }
  return copy;
}

function slug(value) {
  return String(value).toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "");
}

function escapeHTML(value) {
  return String(value)
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");
}

export function createSpec(seed, index, { split = "train" } = {}) {
  const random = mulberry32((Number(seed) >>> 0) + index * 7919);
  const families = split === "heldout" ? HELDOUT_FAMILIES : TRAIN_FAMILIES;
  const layouts = split === "heldout" ? HELDOUT_LAYOUTS : TRAIN_LAYOUTS;
  const family = pick(random, families);
  const layout = pick(random, layouts);
  const themeName = pick(random, Object.keys(THEMES));
  const name = pick(random, NAMES);
  const spec = {
    schemaVersion: 1,
    seed: Number(seed),
    index,
    split,
    family,
    layout,
    theme: themeName,
    title: "Demo page",
    task: "",
    controls: [],
    distractors: [],
    belowFold: false,
    goal: { ok: true },
  };

  if (family === "form" || family === "scroll") {
    spec.title = "Create an account";
    spec.belowFold = family === "scroll" || random() < 0.35;
    spec.task =
      random() < 0.5
        ? `Register ${name} for the demo account.`
        : `Create the demo account for ${name}.`;
    spec.controls = [
      { role: "input", id: "name", kind: "text", label: "Full name", expected: name },
      {
        role: "toggle",
        id: "agree",
        kind: "checkbox",
        label: "I accept the demo terms",
        expected: true,
      },
      { role: "submit", id: "submit", kind: "button", label: "Create account" },
    ];
    spec.goal = { ok: true, family, name };
  } else if (family === "choice") {
    spec.title = "Choose a plan";
    spec.belowFold = random() < 0.25;
    const chosen = pick(random, PLANS);
    spec.task = random() < 0.5
      ? `Pick the ${chosen.label} plan and continue.`
      : `Continue on the ${chosen.label} plan.`;
    spec.controls = PLANS.map((plan) => ({
      role: "choice",
      id: `plan-${plan.id}`,
      kind: "radio",
      label: plan.label,
      expected: plan.id === chosen.id,
    }));
    spec.controls.push({ role: "submit", id: "submit", kind: "button", label: "Continue" });
    spec.goal = { ok: true, family, plan: chosen.id };
  } else if (family === "dialog") {
    spec.title = "Service notice";
    spec.task = "Open the service notice and accept it.";
    spec.controls = [
      { role: "open", id: "open", kind: "button", label: "Open the notice" },
      { role: "accept", id: "accept", kind: "button", label: "Accept the notice", hidden: true },
    ];
    spec.goal = { ok: true, family };
  } else if (family === "login") {
    spec.title = "Sign in";
    const password = pick(random, ["wonderland", "tumbleweed", "starlight"]);
    spec.task = `Sign in as ${name}; the password is ${password}.`;
    spec.controls = [
      { role: "input", id: "user", kind: "text", label: "Username", expected: name },
      { role: "input", id: "password", kind: "password", label: "Password", expected: password },
      { role: "submit", id: "signin", kind: "button", label: "Sign in" },
    ];
    spec.goal = { ok: true, family, user: name };
  }

  if (random() < 0.55) {
    spec.distractors.push({
      id: "newsletter",
      kind: "checkbox",
      label: "Send me product news",
    });
  }
  if (random() < 0.45) {
    spec.distractors.push({
      id: "help",
      kind: "button",
      label: "Need help?",
    });
  }
  spec.controls.forEach((control) => {
    control.id = `${control.id}-${spec.seed}-${index}`;
  });
  spec.distractors.forEach((control) => {
    control.id = `${control.id}-${spec.seed}-${index}`;
  });
  spec.seedString = `${seed}-${index}`;
  return spec;
}

export function mutatedSpec(parent, seed, mutation) {
  const spec = structuredClone(parent);
  spec.schemaVersion = 1;
  spec.seed = Number(seed);
  spec.index = 0;
  spec.split = "train";
  spec.parent = { seed: parent.seed, index: parent.index, family: parent.family };
  spec.history = [...(parent.history ?? []), mutation];
  const random = mulberry32((Number(seed) >>> 0) + 17);
  spec.seedString = `${seed}-${spec.index}`;

  if (mutation === "distractor" || random() < 0.5) {
    spec.distractors.push({
      id: `banner-${seed}`,
      kind: "button",
      label: pick(random, ["View offers", "Read more", "Skip for now"]),
    });
  }
  if (mutation === "outcome-only") {
    if (spec.family === "form" || spec.family === "scroll") {
      spec.task = spec.task.replace(/^Register .*? for /, "Set up ");
      spec.task = `Set up a demo account for ${spec.goal.name}.`;
    } else if (spec.family === "choice") {
      spec.task = `Continue with the ${spec.goal.plan} option.`;
    }
  }
  if (mutation === "below-fold") {
    spec.belowFold = true;
  }
  if (mutation === "bigger-labels") {
    spec.labels = "larger";
  }
  for (const control of [...spec.controls, ...spec.distractors]) {
    if (!String(control.id).endsWith(String(spec.seed))) {
      const base = String(control.id).replace(new RegExp(`-${parent.seed}-\\d+$`), "");
      control.id = `${base}-${spec.seed}-${spec.index}`;
    }
  }
  return spec;
}

function controlHTML(control, spec) {
  const id = escapeHTML(control.id);
  const label = escapeHTML(control.label);
  if (control.kind === "checkbox" || control.kind === "radio") {
    return `<label class="choice" for="${id}"><input id="${id}" type="${control.kind}" name="choice"> <span>${label}</span><span class="choice-state" id="${id}-state">not selected</span></label>`;
  }
  if (control.role === "input") {
    return `<label class="field" for="${id}"><span class="legend">${label}</span><input id="${id}" type="${control.kind}" autocomplete="off"></label>`;
  }
  const hidden = control.hidden ? " hidden" : "";
  return `<button id="${id}" type="button"${hidden}>${label}</button>`;
}

function dialogHTML(spec) {
  const accept = spec.controls.find((control) => control.role === "accept");
  if (!accept) return "";
  return `<div class="dialog" id="notice" hidden>
    <div class="dialog-body">
      <h2>Service notice</h2>
      <p>All demo data is kept on this page and nothing leaves it.</p>
      <button id="${escapeHTML(accept.id)}" type="button">${escapeHTML(accept.label)}</button>
    </div>
  </div>`;
}

export function renderPage(spec) {
  const theme = THEMES[spec.theme] ?? THEMES.light;
  const controls = spec.controls.filter((control) => control.role !== "accept");
  const visibleControls = controls.map((control) => controlHTML(control, spec)).join("\n");
  const distractorHTML = spec.distractors
    .map((control) => controlHTML(control, spec))
    .join("\n");
  const filler = spec.belowFold
    ? `<section class="filler" style="min-height: 940px"><h2>Before you begin</h2>${Array.from(
        { length: 7 },
        (_, index) => `<p>Step ${index + 1}: read this line of the demo notice before the form appears below.</p>`
      ).join("\n")}</section>`
    : "";
  const radius = spec.layout === "stack" ? "0" : "14px";
  const width =
    spec.layout === "split" ? "960px" : spec.layout === "wide" ? "1040px" : spec.layout === "stack" ? "100%" : "760px";
  const fontScale = spec.labels === "larger" ? 1.18 : 1;

  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>${escapeHTML(spec.title)}</title>
<style>
  * { box-sizing: border-box; }
  body { margin: 0; padding: 28px; font-family: -apple-system, Helvetica, Arial, sans-serif;
         color: ${theme.ink}; background: ${theme.page}; font-size: ${Math.round(18 * fontScale)}px; }
  main { max-width: ${width}; margin: 0 auto; background: ${theme.surface};
         border: 1px solid ${theme.line}; border-radius: ${radius}; padding: 30px; }
  h1 { font-size: ${Math.round(30 * fontScale)}px; margin: 0 0 10px; }
  h2 { font-size: ${Math.round(22 * fontScale)}px; margin: 0 0 10px; }
  p { color: ${theme.muted}; line-height: 1.45; margin: 0 0 18px; }
  .field { display: block; margin: 0 0 16px; }
  .legend { display: block; margin: 0 0 6px; color: ${theme.muted}; }
  input[type="text"], input[type="password"] { display: block; width: 100%; height: 54px;
    padding: 0 14px; font-size: ${Math.round(19 * fontScale)}px; color: ${theme.ink};
    background: ${theme.surface}; border: 2px solid ${theme.line}; border-radius: 8px; }
  .choice { display: flex; align-items: center; gap: 12px; padding: 14px;
    border: 1px solid ${theme.line}; border-radius: 9px; margin: 0 0 12px; }
  .choice input { width: 24px; height: 24px; color: ${theme.accent}; }
  .choice-state { margin-left: auto; color: ${theme.muted}; font-size: ${Math.round(15 * fontScale)}px; }
  input[type="checkbox"]:checked, input[type="radio"]:checked {
    outline: 2px solid ${theme.accent}; outline-offset: 2px; background: ${theme.accent};
  }
  button { display: block; width: 100%; min-height: 54px; padding: 14px 18px; margin: 0 0 12px;
    font-size: ${Math.round(20 * fontScale)}px; border: 0; border-radius: 9px;
    background: ${theme.accent}; color: ${theme.accentInk}; cursor: pointer; }
  button:disabled { background: ${theme.line}; color: ${theme.muted}; cursor: default; }
  .distractor { background: transparent; color: ${theme.accent}; border: 1px solid ${theme.line}; }
  .filler { padding: 10px 0 24px; }
  .filler p { margin: 0 0 14px; }
  #result { min-height: 28px; margin-top: 16px; font-size: ${Math.round(20 * fontScale)}px; color: ${theme.good}; }
  .dialog { position: fixed; inset: 0; background: rgba(0,0,0,0.45); display: grid; place-items: center; }
  .dialog[hidden] { display: none; }
  .dialog-body { width: min(560px, 90vw); background: ${theme.surface}; border-radius: 14px;
    padding: 26px; border: 1px solid ${theme.line}; }
</style>
</head>
<body>
<main>
  <h1>${escapeHTML(spec.title)}</h1>
  ${filler}
  <form id="goal-form" onsubmit="return false">
    ${visibleControls}
    ${distractorHTML}
    <div id="result"></div>
  </form>
</main>
${dialogHTML(spec)}
<script src="trace.js"></script>
<script>
(() => {
  const spec = ${JSON.stringify(spec)};
  const result = document.getElementById("result");
  const form = document.getElementById("goal-form");
  const byId = (id) => document.getElementById(id);
  const accepted = { value: false };

  const syncGate = () => {
    for (const control of spec.controls) {
      if (control.kind !== "checkbox" && control.kind !== "radio") continue;
      const state = byId(control.id + "-state");
      if (state) {
        state.textContent = byId(control.id)?.checked ? "selected" : "not selected";
      }
    }
    const submit = spec.controls.find((control) => control.role === "submit");
    if (!submit) return;
    const button = byId(submit.id);
    if (!button) return;
    if (spec.family === "form" || spec.family === "scroll") {
      const agree = spec.controls.find((control) => control.role === "toggle");
      button.disabled = !(agree && byId(agree.id)?.checked);
    }
    if (spec.family === "choice") {
      const choices = spec.controls.filter((control) => control.role === "choice");
      button.disabled = !choices.some((choice) => byId(choice.id)?.checked);
    }
  };

  for (const control of [...spec.controls, ...spec.distractors]) {
    const element = byId(control.id);
    if (!element) continue;
    element.addEventListener("click", () => {
      trace("control_pressed", { id: control.id, role: control.role ?? "distractor" });
      if (control.role === "open") {
        const dialog = document.getElementById("notice");
        dialog.hidden = false;
        trace("notice_opened");
      }
      if (control.role === "accept") {
        accepted.value = true;
        document.getElementById("notice").hidden = true;
        trace("notice_accepted");
        finish();
      }
      syncGate();
      // A radio's checked state can settle after the click listener runs, so
      // sync the gate once more on the next task.
      setTimeout(syncGate, 0);
    });
  }

  const valueOf = (role) => {
    const control = spec.controls.find((item) => item.role === role);
    return control ? byId(control.id)?.value ?? "" : "";
  };
  const checkedOf = (role) => {
    const control = spec.controls.find((item) => item.role === role);
    return control ? Boolean(byId(control.id)?.checked) : false;
  };

  function finish() {
    let ok = false;
    const data = { ok: true, family: spec.family };
    if (spec.family === "form" || spec.family === "scroll") {
      ok = valueOf("input") === spec.goal.name && checkedOf("toggle");
      data.name = valueOf("input");
    } else if (spec.family === "choice") {
      const chosen = spec.controls.find((control) => control.role === "choice" && byId(control.id)?.checked);
      ok = Boolean(chosen) && chosen.expected;
      data.plan = chosen ? chosen.id : null;
    } else if (spec.family === "dialog") {
      ok = accepted.value;
    } else if (spec.family === "login") {
      const inputs = spec.controls.filter((control) => control.role === "input");
      ok = inputs.every((control) => byId(control.id)?.value === control.expected);
      data.user = inputs[0] ? byId(inputs[0].id)?.value ?? "" : "";
    }
    if (!ok) {
      data.ok = false;
      trace("goal_missed", data);
      result.textContent = "Something is still missing. Check the form and try again.";
      result.setAttribute("data-done", "false");
      return;
    }
    result.setAttribute("data-done", "true");
    result.textContent = "Confirmation CURRICULUM-" + spec.seed + "-" + spec.index + ".";
    trace("goal_reached", data);
    syncGate();
  }

  const submit = spec.controls.find((control) => control.role === "submit");
  if (submit) byId(submit.id)?.addEventListener("click", finish);
  for (const control of spec.controls) {
    if (control.kind === "checkbox" || control.kind === "radio") {
      byId(control.id)?.addEventListener("change", syncGate);
    }
  }
  syncGate();

  const rectFor = (element) => {
    const rect = element.getBoundingClientRect();
    return { x: rect.x, y: rect.y, width: rect.width, height: rect.height };
  };
  window.__curriculum = spec;
  window.__curriculumState = () => ({
    title: document.title,
    done: document.getElementById("result")?.getAttribute("data-done") === "true",
    result: document.getElementById("result")?.textContent ?? "",
    scrollY: window.scrollY,
    focused: document.activeElement && document.activeElement.id
      ? { id: document.activeElement.id }
      : null,
    viewport: { width: window.innerWidth, height: window.innerHeight },
    controls: [...spec.controls, ...spec.distractors].map((control) => {
      const element = byId(control.id);
      if (!element) return { ...control, visible: false };
      const rect = rectFor(element);
      return {
        id: control.id,
        role: control.role ?? "distractor",
        kind: control.kind,
        label: control.label,
        expected: control.expected ?? null,
        checked: typeof element.checked === "boolean" ? element.checked : null,
        value: typeof element.value === "string" ? element.value : null,
        disabled: Boolean(element.disabled),
        hidden: Boolean(element.hidden),
        visible: rect.width > 0 && rect.height > 0,
        rect,
      };
    }),
  });
})();
</script>
</body>
</html>
`;
}

export function testFor(spec) {
  return {
    threshold: 0.8,
    checks: [
      {
        id: "goal-reached",
        kind: "entry",
        name: "goal_reached",
        data: { ok: true },
        required: true,
        weight: 3,
      },
      {
        id: "short-run",
        kind: "budget",
        maxSteps: spec.family === "scroll" ? 12 : 9,
        weight: 1,
      },
    ],
  };
}

export function renderEnvironment(spec) {
  return { html: renderPage(spec), test: testFor(spec), spec };
}
