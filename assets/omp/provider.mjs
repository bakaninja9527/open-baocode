// One Bun process per conversation. Only the desktop proxy knows the real
// providers. The registry stores a placeholder, never a real or local key.
import { createHash } from "node:crypto";
import { AsyncLocalStorage } from "node:async_hooks";

const invocation = new AsyncLocalStorage();

export function virtualProvider(config, protocols) {
  const { url, grants } = config;
  const provider = "open-baocode";
  const api = grants[0]?.api;
  const byRole = new Map(grants.map(grant => [grant.role, grant]));
  const byId = new Map(grants.map(grant => [grant.id, grant]));
  const endpoint = new URL(url);
  if (!byRole.has("main") || byId.size !== grants.length ||
      endpoint.protocol !== "http:" || endpoint.hostname !== "127.0.0.1") {
    throw new Error("Invalid desktop connection.");
  }
  const binding = model => {
    const grant = byId.get(model?.id);
    if (!grant || !protocols.has(grant.api) || model.provider !== provider || model.api !== grant.api || model.baseUrl !== url) {
      throw new Error("No authorized route for this model.");
    }
    return grant;
  };

  // A Task label has a single-use grant keyed by OMP's reserved spawn
  // identity. Merely setting the tiny role must never authorize sending
  // transcript compaction, warmups or arbitrary helper traffic to it.
  const labels = new Set();
  function allowLabel(spawn) {
    if (byRole.has("helper") && typeof spawn === "string" && labels.size < 128) {
      labels.add(spawn);
    }
  }

  // OMP 19.6's summary side stream can bypass before_provider_request.
  // Bind that short interval to its own SDK session, actor and model. The
  // agent, other children and the advisor may all be active concurrently.
  const summaries = new Map();
  function observe(pi) {
    const clear = (_event, ctx) => { summaries.delete(ctx.sessionManager.getSessionId()); };
    pi.on("session_before_compact", (event, ctx) => {
      const key = ctx.sessionManager.getSessionId();
      if (!key || !ctx.model || event.signal?.aborted) return;
      summaries.set(key, { id: ctx.model.id, actor: ctx.agent, signal: event.signal });
    });
    for (const event of ["session_compact", "auto_compaction_end", "session_shutdown",
      "agent_start", "input"]) pi.on(event, clear);
    pi.on("before_provider_request", identify);
  }

  // This runs inside the actual model's agent, including a nested child.
  // The role is never derived from prompt text, request JSON or a tool argument.
  function identify(_event, ctx) {
    const current = invocation.getStore();
    if (current && ctx.model?.id === current.id) current.agent = ctx.agent;
  }

  function stream(model, context, options) {
    const grant = binding(model);
    const { role, id } = grant;
    const call = { id };
    let sent = false;
    // A label can be attempted even with --no-title. Auxiliary calls must
    // resolve their own opted-in role. Do not let a model fallback re-enter
    // the parent under a guessed name.
    const summary = summaries.get(options.sessionId);
    const compact = summary?.id === id && !summary.signal?.aborted &&
      !context.tools?.length && role !== "advisor" && role !== "helper";
    const label = role === "helper" && !options.onPayload && !context.tools?.length &&
      context.messages.length === 1 && options.maxTokens <= 1024 && labels.delete(options.sessionId);
    if ((role === "helper" && !label) || (!options.onPayload && !compact && !label)) {
      throw new Error("No background route for this role.");
    }
    const adapter = protocols.get(grant.api);
    const google = grant.api === "google-generative-ai";
    const local = new URL(endpoint);
    local.pathname = endpoint.pathname + "/v1/" + adapter.local;
    // Register the native API on the actual role model. Its own encoder
    // and parser own the full request/response including opaque items.
    const owner = adapter.createStream && hash([id, options.sessionId]);
    const native = owner ? restoreOpaque(context, owner) : context;
    const result = adapter.stream(model, native, {
      ...options,
      apiKey: "open-bao-local",
      maxHttpAttempts: 1,
      preferWebsockets: false,
      statefulResponses: false,
      ...(grant.api === "openai-responses" && {
        includeEncryptedReasoning: true, filterReasoningHistory: false, store: false,
      }),
      onPayload: async (payload, target, signal) => {
        call.agent = undefined;
        return invocation.run(call, async () =>
          (await options.onPayload?.(payload, target, signal)) ?? payload);
      },
      async fetch(input, init) {
        const target = new URL(typeof input === "string" ? input : input.url ?? input);
        const actor = compact ? summary.actor : call.agent;
        if (compact && (summary.signal?.aborted || summaries.get(options.sessionId) !== summary)) {
          throw new Error("This summary request is no longer active.");
        }
        const child = actor?.kind === "sub";
        const main = actor?.kind === "main";
        const isReview = ["reviewer", "security-reviewer"].includes(actor?.name);
        const permitted =
          role === "main" ? main :
          role === "task" ? child && !isReview :
          role === "review" ? child && (isReview || actor.name === "scout") :
          role === "advisor" ? main :
          label && !actor;
        const path = google ? "/models/" + id + ":streamGenerateContent" : adapter.path;
        if (!permitted || sent || target.origin !== endpoint.origin ||
            target.pathname !== new URL(url + path).pathname ||
            (google ? target.search !== "?alt=sse" : target.search !== "") ||
            init?.method !== "POST" || typeof init.body !== "string") {
          throw new Error("Oh My Pi request has no matching desktop role.");
        }
        const payload = JSON.parse(init.body);
        if (google && payload.model === undefined) payload.model = id;
        if (payload.model !== id) throw new Error("Unexpected Oh My Pi model.");
        sent = true;
        // Never forward the SDK's key or device and account headers.
        const headers = new Headers({
          "content-type": "application/json", accept: "text/event-stream",
          authorization: "Bearer " + grant.token,
        });
        if (grant.api === "anthropic-messages") {
          const original = new Headers(init.headers);
          for (const key of ["anthropic-version", "anthropic-beta"]) {
            if (original.has(key)) headers.set(key, original.get(key));
          }
        }
        if (config.session) headers.set("x-baocode-session", config.session);
        headers.set("x-claude-code-request-class", compact ? "compaction" : child ? "subagent" :
          role === "main" ? "main" : "auxiliary");
        if (child) {
          headers.set("x-claude-code-agent-id", encodeURIComponent(actor.id).slice(0, 240));
          headers.set("x-claude-code-agent-type", actor.name);
        }
        // Let the desktop exhaust this one logical model's eligible channels.
        // OMP cannot reissue a transport attempt after a failure or tool delta.
        return fetch(local, { method: "POST", headers, body: JSON.stringify(payload),
          signal: init.signal, redirect: "error", timeout: false });
      },
    });
    return owner ? retainOpaque(result, adapter.createStream, owner) : result;
  }

  function selector(role) {
    const grant = byRole.get(role);
    return grant && provider + "/" + grant.id;
  }
  const models = grants.map(({ id, window, api, deepSeek, preserveThinking }) => ({
    api,
    ...(api === "openai-completions" && { compat: {
      supportsStore: false,
      ...(deepSeek && { supportsDeveloperRole: false, maxTokensField: "max_tokens" }),
      ...((deepSeek || preserveThinking) && {
        requiresThinkingAsText: false,
        requiresReasoningContentForToolCalls: true,
        requiresReasoningContentForAllAssistantTurns: deepSeek,
        allowsSyntheticReasoningContentForToolCalls: false,
        reasoningContentField: "reasoning_content",
        filterReasoningHistory: false,
      }),
    } }),
    id, name: id, contextWindow: window, maxTokens: Math.max(1024, Math.min(32768, Math.floor(window / 4))),
    input: ["text", "image"], reasoning: true,
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
  }));
  return {
    provider, observe, allowLabel, selector, binding,
    config: {
      baseUrl: url, api, apiKey: "open-bao-local", models, stream,
      // OMP's native no-reasoning view for summaries and interrupted turns.
      // Tool continuations still use the provider's structured fields.
      rules: { "classifier-cot-extraction": true },
    },
  };
}

// OMP 19.6's leaked-tag projector recreates blocks from text, thinking
// and tool deltas. Encrypted Messages blocks have no deltas. Preserve
// their exact position on the *same* native message, never as model text,
// a tool, or a session-global cache. No extra HTTP request or SSE parser.
function retainOpaque(inner, createStream, owner) {
  const output = createStream();
  (async () => {
    for await (const event of inner) {
      if (event.type === "done") {
        const message = event.message;
        const slots = [];
        for (const [i, block] of message.content.entries()) {
          if (block.type === "redactedThinking" && block.data) {
            slots.push({ i, block: { type: block.type, data: block.data } });
          }
        }
        if (slots.length) {
          const openBaoOpaque = { owner, slots, shape: shape(message.content) };
          output.push({ ...event, message: { ...message, openBaoOpaque } });
          continue;
        }
      }
      output.push(event);
    }
    if (!output.done) output.end(await inner.result());
  })().catch(error => output.fail(error));
  return output;
}

function hash(value) {
  return createHash("sha256").update(JSON.stringify(value)).digest("hex");
}

function shape(content) {
  return hash(content.map(block => [block.type, block.id, block.thinkingSignature, block.data]));
}

function restoreOpaque(context, owner) {
  const messages = context.messages.map(message => {
    if (message.role !== "assistant" || !message.openBaoOpaque) return message;
    const { openBaoOpaque, ...native } = message;
    const { slots, shape: expected } = openBaoOpaque;
    if (openBaoOpaque.owner !== owner) throw new Error("This continuation belongs to another agent.");
    // Leave the SDK's own complete projection intact when it supports this.
    if (shape(native.content) === expected) return native;
    const content = [...native.content];
    for (const { i, block } of slots) {
      if (block.type !== "redactedThinking" || typeof block.data !== "string" ||
          !Number.isInteger(i) || i < 0 || i > content.length) {
        throw new Error("Invalid encrypted response block.");
      }
      content.splice(i, 0, { type: "redactedThinking", data: block.data });
    }
    if (shape(content) !== expected) throw new Error("The signed turn changed. Cannot replay it safely.");
    return { ...native, content };
  });
  return { ...context, messages };
}
