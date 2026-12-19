// OMP's RPC UI leaves custom() unimplemented. Drive its built-in console
// sheet through the public UiNode handlers. OMP still owns the PTY, shell,
// capture, cancellation and final tool result. Never forward stdin as chat.
import { randomUUID } from "node:crypto";
import { pathToFileURL } from "node:url";

export async function nativeConsole(config, notify) {
  if (!config.terminal || config.restricted || config.delegated) return;
  const { createRoot, signal, effect, nativeRendering } = await import(
    pathToFileURL(Bun.resolveSync("@oh-my-pi/pi-tui", config.root)).href
  );

  let active;
  function arm(call) {
    if (active) return false;
    active = { call, handle: randomUUID() };
    return true;
  }
  function report(job, data) {
    if (job === active) notify({
      type: "terminal", call: job.call, handle: job.handle, ...data,
    });
  }
  function release(job) {
    if (active !== job) return;
    clearTimeout(job.timer);
    job.dispose?.();
    if (job.panel) report(job, { status: "closed" });
    active = undefined;
  }
  function grid(columns, rows) {
    return { columns: columns + (nativeRendering() ? 8 : 2), rows: Math.ceil((rows + 4) / 0.8) };
  }

  async function custom(factory) {
    const job = active;
    if (!job || job.panel || job.starting) throw new Error("The terminal is not available.");
    job.starting = true;
    try {
      return await new Promise((resolve, reject) => {
        createRoot(dispose => {
          job.dispose = dispose;
          job.size = signal(grid(96, 16));
          const view = factory({ size: job.size }, undefined, undefined, resolve);
          const panel = view.kind === "overlay" ? view.children()[0] : view;
          if (!panel?.handlers?.onKey || !panel.handlers.onPaste || !panel.props()?.term) {
            panel?.handlers?.onKey?.({ id: "escape", kind: "press", raw: "\x1b" });
            reject(new Error("Unsupported terminal view."));
            return;
          }
          job.panel = panel;
          effect(() => {
            const term = panel.props().term;
            if (!Array.isArray(term?.screen) || job.timer) return;
            job.timer = setTimeout(() => {
              job.timer = undefined;
              if (job !== active) return;
              const frame = panel.props().term;
              const screen = frame.screen.slice(0, 100).map(row => row.slice(0, 1800));
              report(job, { status: "screen", screen });
            }, 36);
          });
        });
      });
    } finally {
      release(job);
    }
  }

  function command(request) {
    const job = active;
    if (!job?.panel || job.handle !== request.handle || request.gate !== config.gate) return;
    const { onKey, onPaste } = job.panel.handlers;
    const { action, value } = request;
    if (action === "stop") onKey({ id: "escape", kind: "press", raw: "\x1b" });
    if (action === "resize" && Number.isInteger(request.columns) && Number.isInteger(request.rows)) {
      job.size.set(grid(Math.min(320, Math.max(20, request.columns)), Math.min(100, Math.max(2, request.rows))));
    }
    if (typeof value !== "string" || !value.length || value.length > 8192) return;
    if (action === "input") onPaste({ text: value });
    if (action === "key" && value.length <= 32) onKey({ id: value, kind: "press", raw: "" });
  }
  return {
    arm,
    command,
    toolUI(ui) { return Object.create(ui, { custom: { value: custom, configurable: true } }); },
    retire(call) {
      if (active?.call === call && !active.starting) release(active);
    },
  };
}
