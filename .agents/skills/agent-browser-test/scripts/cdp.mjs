// The CDP client the test skill drives the app's endpoint with.
//
// Vendored from formal-web's `browser-debug` skill (`scripts/cdp.mjs`) at the
// revision in `formal-web.pin`, keeping the surface this repository calls:
// `connect`, `send`, `onEvent` and `close`. The transport is Node's built-in
// `WebSocket` instead of the `ws` package, so the skill needs no installed
// dependency. Nothing else in the skill imports `formal-web/`.

const defaultTimeoutMs = 15000;

export class CDPClient {
  constructor(wsUrl) {
    this.wsUrl = wsUrl;
    this.socket = null;
    this.pending = new Map();
    this.eventHandlers = new Map();
    this.messageId = 0;
    this.isClosed = false;
    this.readyPromise = new Promise((resolve, reject) => {
      this.resolveReady = resolve;
      this.rejectReady = reject;
    });
    this.connect();
  }

  connect() {
    this.isClosed = false;
    const socket = new WebSocket(this.wsUrl);
    this.socket = socket;

    socket.addEventListener("open", () => {
      this.resolveReady?.();
      this.resolveReady = null;
      this.rejectReady = null;
    });

    socket.addEventListener("error", (event) => {
      const error = new Error(
        `CDP socket error: ${event?.message ?? event?.error?.message ?? "unknown"}`
      );
      this.rejectReady?.(error);
      this.resolveReady = null;
      this.rejectReady = null;
    });

    socket.addEventListener("message", (event) => {
      let message;
      try {
        message = JSON.parse(String(event.data));
      } catch {
        return;
      }
      if (message.id != null && this.pending.has(message.id)) {
        const pending = this.pending.get(message.id);
        this.pending.delete(message.id);
        if (message.error) {
          pending.reject(new Error(message.error.message));
        } else {
          pending.resolve(message.result ?? {});
        }
        return;
      }
      if (message.method) {
        for (const handler of this.eventHandlers.get(message.method) ?? []) {
          handler(message.params);
        }
      }
    });

    socket.addEventListener("close", () => {
      this.isClosed = true;
      const error = new Error("CDP socket closed");
      for (const pending of this.pending.values()) {
        pending.reject(error);
      }
      this.pending.clear();
      this.rejectReady?.(error);
      this.resolveReady = null;
      this.rejectReady = null;
    });
  }

  get ready() {
    return this.readyPromise;
  }

  get closed() {
    return this.isClosed;
  }

  async send(method, params = {}) {
    if (this.isClosed || !this.socket) {
      throw new Error("CDP socket closed");
    }
    const id = ++this.messageId;
    const response = new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
    });
    try {
      this.socket.send(JSON.stringify({ id, method, params }));
    } catch (error) {
      this.pending.delete(id);
      throw error;
    }
    return response;
  }

  onEvent(method, handler) {
    if (!this.eventHandlers.has(method)) {
      this.eventHandlers.set(method, []);
    }
    this.eventHandlers.get(method).push(handler);
    return () => {
      const handlers = this.eventHandlers.get(method);
      if (!handlers) return;
      const index = handlers.indexOf(handler);
      if (index !== -1) {
        handlers.splice(index, 1);
      }
    };
  }

  close() {
    this.isClosed = true;
    if (this.socket) {
      this.socket.close();
      this.socket = null;
    }
  }
}

/** Evaluate an expression in the page and return its value. */
export async function jsEval(client, expression) {
  const { result, exceptionDetails } = await client.send("Runtime.evaluate", {
    expression,
    returnByValue: true,
    awaitPromise: true,
  });
  if (exceptionDetails) {
    throw new Error(
      exceptionDetails.exception?.description ?? exceptionDetails.text
    );
  }
  return result.value;
}

export async function listTargets(port) {
  const response = await fetch(`http://localhost:${port}/json/list`);
  if (!response.ok) {
    throw new Error(`CDP list failed: ${response.status}`);
  }
  return await response.json();
}

async function resolvePageWsUrl(port) {
  const targets = await listTargets(port);
  const page = targets.find(
    (target) => target.type === "page" && target.webSocketDebuggerUrl
  );
  if (!page?.webSocketDebuggerUrl) {
    throw new Error(`No page target found on port ${port}`);
  }
  return page.webSocketDebuggerUrl;
}

export async function connect(port) {
  const client = new CDPClient(await resolvePageWsUrl(port));
  await Promise.race([
    client.ready,
    new Promise((_, reject) =>
      setTimeout(() => reject(new Error("CDP socket connect timed out")), defaultTimeoutMs)
    ),
  ]);

  await client.send("Page.enable");
  await client.send("Runtime.enable");
  await client.send("DOM.enable").catch(() => undefined);
  await client.send("Log.enable").catch(() => undefined);

  return client;
}
