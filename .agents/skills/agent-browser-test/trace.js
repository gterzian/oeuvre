(() => {
  if (window.__agentBrowserTraceInstalled) return;
  window.__agentBrowserTraceInstalled = true;
  window.__agentBrowserTraceVersion = 2;
  window.__agentBrowserLog = window.__agentBrowserLog || [];

  const send = (entry) => {
    try {
      window.__agentBrowserLog.push({ time: Date.now(), ...entry });
    } catch {
      // Logging never breaks the app.
    }
  };

  const selector = (target) => {
    // A trusted click in this engine can target a text node; the harness's own
    // observer walks up to the element, so the trace must too or a real press
    // on an id-less element is recorded as a miss.
    let element = target;
    while (element && element.nodeType !== 1) element = element.parentNode;
    if (!(element instanceof Element)) return null;
    if (element.id) return `#${element.id}`;
    const tag = element.localName;
    const name = element.getAttribute("name");
    return name ? `${tag}[name="${name}"]` : tag;
  };

  window.trace = (name, data = {}) => send({ kind: "app", name, data });

  for (const type of [
    "pointerdown",
    "pointerup",
    "click",
    "keydown",
    "keyup",
    "scroll",
    "focusin",
    "input",
    "submit",
  ]) {
    document.addEventListener(
      type,
      (event) => {
        const target = event.target;
        send({
          kind: "event",
          event: type,
          target: selector(target),
          key: event.key ?? null,
          value: typeof target?.value === "string" ? target.value : null,
          scrollX: window.scrollX,
          scrollY: window.scrollY,
        });
      },
      { capture: true, passive: true }
    );
  }
})();
