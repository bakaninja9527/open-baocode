// Translate native evidence without modifying the OMP session, the checkout
// or the index. A native record names the agent, but not the tool call id.
// Pair it only with one unambiguous operation inside two journal cursors.
import path from "node:path";
import { lstat } from "node:fs/promises";
import { randomUUID } from "node:crypto";

const watched = new Set(["edit", "write", "bash"]);
const operationKey = (event, ctx) => JSON.stringify([ctx.agent.id, event.toolCallId]);

async function validBlob(folder, value) {
  if (typeof value !== "string") return true;
  if (!/^[0-9a-z]+-[0-9a-z]+$/.test(value)) return false;
  const stat = await lstat(path.join(folder, "blobs", value)).catch(() => null);
  return stat?.isFile() && stat.size < 4 * 1024 * 1024;
}

export function observeChanges(journal, config, notify) {
  const calls = new Map();
  const jobs = new Map();
  let root;
  let watcher;
  const base = path.resolve(config.cwd);

  async function records() {
    if (!journal) return [];
    await journal.flush();
    const dir = await lstat(journal.dir).catch(() => null);
    if (!dir) return [];
    if (!dir.isDirectory()) throw new Error("Invalid journal");
    const file = await lstat(path.join(journal.dir, "changes.jsonl")).catch(() => null);
    if (!file) return [];
    const blobs = await lstat(path.join(journal.dir, "blobs")).catch(() => null);
    if (!file.isFile() || file.size > 16 * 1024 * 1024 ||
        (blobs && !blobs.isDirectory())) throw new Error("Journal not replayable");
    return journal.read();
  }

  async function begin(event, ctx) {
    if (!watched.has(event.toolName)) return;
    const file = event.input?.path;
    const op = {
      tool: event.toolName, actor: ctx.agent.id, call: event.toolCallId,
      file: typeof file === "string" ? path.resolve(base, file) : undefined,
      thread: ctx.sessionManager.getSessionId(), offset: -1,
    };
    for (const other of calls.values()) {
      if (other.actor === op.actor && other.tool === op.tool &&
          (!op.file || !other.file || op.file === other.file)) {
        other.ambiguous = op.ambiguous = true;
      }
    }
    op.key = operationKey(event, ctx);
    calls.set(op.key, op);
    try {
      const entries = ctx.sessionManager.getBranch();
      op.turn = entries.findLast(e => e.type === "message" && e.message.role === "user")?.id;
      op.offset = (await records()).length;
    } catch { /* Keep the desktop observation as the fallback. */ }
  }

  async function evidence(op) {
    const changes = [];
    const result = { changes };
    if (!journal) return result;
    if (op.ambiguous || op.offset < 0) return { changes, partial: true };
    const rows = await records();
    if (rows.length < op.offset || rows.length - op.offset > 128) return { changes, partial: true };
    let budget = 240 * 1024;
    for (let i = op.offset; i < rows.length; i++) {
      const row = rows[i];
      if (row.agent !== op.actor || row.tool !== op.tool || !path.isAbsolute(row.path)) continue;
      const resolved = path.resolve(row.path);
      if (op.file && op.file !== resolved) continue;
      const name = path.relative(base, resolved);
      if (!name || name === ".." || name.startsWith(".." + path.sep) ||
          path.isAbsolute(name) || changes.length >= 48) {
        result.partial = true;
        continue;
      }
      const chain = [];
      for (let j = i; j >= 0 && chain.length < 256; j--) {
        if (rows[j].path !== row.path) continue;
        chain.push(rows[j]);
        if (rows[j].base !== undefined) break;
      }
      const keys = chain.flatMap(r => [r.base, r.gap, r.edit]);
      if (!(await Promise.all(keys.map(key => validBlob(journal.dir, key)))).every(Boolean)) {
        result.partial = true;
        continue;
      }
      const write = (await journal.snapshots(chain.reverse()))?.at(-1);
      if (!write || write.agent !== op.actor) {
        result.partial = true;
        continue;
      }
      const change = { path: resolved, before: write.before, after: write.after, gap: row.gap !== undefined };
      budget -= Buffer.byteLength(JSON.stringify(change));
      if (budget < 0) {
        result.partial = true;
        break;
      }
      changes.push(change);
    }
    return result;
  }

  function send(op, data) {
    notify({
      actor: op.actor, tool: op.tool, call: op.call, handle: op.handle,
      thread: op.thread, nativeTurn: op.turn, ...data,
    });
  }

  async function finish(op, status) {
    if (op.done) return;
    op.done = true;
    if (op.handle) jobs.delete(op.handle);
    const report = await evidence(op).catch(() => ({ changes: [], partial: true }));
    if (calls.get(op.key) === op) calls.delete(op.key);
    if (op.ambiguous) {
      report.partial = true;
      report.changes.length = 0;
    }
    if (op.handle || report.partial || report.changes.length) send(op, { status, ...report });
    if (jobs.size === 0 && watcher) {
      clearInterval(watcher);
      watcher = undefined;
    }
  }

  async function checkJobs() {
    if (!jobs.size) return;
    const tree = root?.getAsyncJobTree({ recentLimit: 100 });
    if (!tree) return;
    for (const op of jobs.values()) {
      const match = tree.recent.find(item => item.id === op.job && item.type === "bash");
      if (match && match.status !== "running") await finish(op, match.status);
    }
  }

  function observe(pi) {
    pi.on("tool_result", async (event, ctx) => {
      const op = calls.get(operationKey(event, ctx));
      if (!op || event.toolName !== op.tool) return;
      const detail = event.details?.async;
      if (op.tool === "bash" && detail?.state === "running" && detail.type === "bash" &&
          typeof detail.jobId === "string") {
        op.job = detail.jobId;
        op.handle = randomUUID();
        op.ownerCancel = () => ctx.cancelAsyncJob(op.job);
        jobs.set(op.handle, op);
        send(op, { status: "running" });
        watcher ??= setInterval(() => { void checkJobs().catch(() => {}); }, 250);
        watcher.unref?.();
      } else {
        await finish(op, event.isError ? "failed" : "completed");
      }
    });
    pi.on("message_end", async (event) => {
      if (event.message?.customType === "async-result") await checkJobs();
    });
    pi.on("agent_end", checkJobs);
    pi.on("session_shutdown", async (_event, ctx) => {
      if (ctx.agent.kind !== "main") return;
      await checkJobs();
      clearInterval(watcher);
    });
  }

  // Consume only our own cancellation frames. Do not accept a native id, a
  // path or another conversation's job. Pass standard RPC frames unchanged.
  function attach(session, input, terminal) {
    root = session;
    let text = "";
    return input.pipeThrough(new TextDecoderStream("utf-8", { fatal: true }))
      .pipeThrough(new TransformStream({
        transform(chunk, controller) {
          text += chunk;
          let end;
          while ((end = text.indexOf("\n")) >= 0) {
            const line = text.slice(0, end);
            text = text.slice(end + 1);
            if (/^\{"type":\s*"open_bao_terminal",/.test(line)) {
              terminal?.command(JSON.parse(line));
              continue;
            }
            if (!line.startsWith('{"type":"open_bao_cancel_job",')) {
              controller.enqueue(line + "\n");
              continue;
            }
            const request = JSON.parse(line);
            const op = jobs.get(request.handle);
            if (op && request.gate === config.gate) {
              try {
                if (!op.ownerCancel()) root.cancelAsyncJob(op.job);
              } catch { /* The owning worker may already have finished. */ }
              void checkJobs().catch(() => {});
            }
          }
          if (text.length > 1024 * 1024) throw new Error("Invalid desktop command");
        },
      })).pipeThrough(new TextEncoderStream());
  }

  return { observe, begin, attach };
}
