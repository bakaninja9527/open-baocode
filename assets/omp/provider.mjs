// One Bun process per conversation. Only the desktop proxy knows the real
// providers. The registry stores a placeholder, never a real or local key.
import { AsyncLocalStorage } from "node:async_hooks";

const invocation = new AsyncLocalStorage();

export function virtualProvider(config, streamAnthropic) {
  const { url, grants } = config;
  const provider = "open-baocode";
  const api = "anthropic-messages";
  const byRole = new Map(grants.map(grant => [grant.role, grant]));
  const byId = new Map(grants.map(grant => [grant.id, grant]));
  const endpoint = new URL(url);
  if (!byRole.has("main") || byId.size !== grants.length ||
      endpoint.protocol !== "http:" || endpoint.hostname !== "127.0.0.1") {
    throw new Error("Invalid desktop connection.");
  }
  const binding = model => {
    const grant = byId.get(model?.id);
    if (!grant || model.provider !== provider || model.api !== api || model.baseUrl !== url) {
      throw new Error("No authorized route for this model.");
    }
    return grant;
  };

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
    if (!options.onPayload && role !== "helper") {
      throw new Error("No background route for this role.");
    }
    return streamAnthropic(model, context, {
      ...options,
      apiKey: "open-bao-local",
      onPayload: async (payload, target, signal) => {
        call.agent = undefined;
        return invocation.run(call, async () =>
          (await options.onPayload?.(payload, target, signal)) ?? payload);
      },
      async fetch(input, init) {
        const target = new URL(typeof input === "string" ? input : input.url ?? input);
        const actor = call.agent;
        const child = actor?.kind === "sub";
        const main = actor?.kind === "main";
        const isReview = ["reviewer", "security-reviewer"].includes(actor?.name);
        const permitted =
          role === "main" ? main :
          role === "task" ? child && !isReview :
          role === "review" ? child && (isReview || actor.name === "scout") :
          role === "advisor" ? main || actor?.kind === "advisor" :
          role === "helper" && !actor && !options.onPayload;
        if (!permitted || sent || target.origin !== endpoint.origin ||
            target.pathname !== endpoint.pathname + "/v1/messages" ||
            init?.method !== "POST" || typeof init.body !== "string" ||
            JSON.parse(init.body).model !== id) {
          throw new Error("Oh My Pi request has no matching desktop role.");
        }
        sent = true;
        const headers = new Headers(init.headers);
        headers.delete("x-api-key");
        headers.set("authorization", "Bearer " + grant.token);
        if (config.session) headers.set("x-baocode-session", config.session);
        headers.set("x-claude-code-request-class", child ? "subagent" :
          role === "main" ? "main" : "auxiliary");
        if (child) {
          headers.set("x-claude-code-agent-id", encodeURIComponent(actor.id).slice(0, 240));
          headers.set("x-claude-code-agent-type", actor.name);
        }
        // Let the desktop exhaust this one logical model's eligible channels.
        // OMP cannot reissue a transport attempt after a failure or tool delta.
        return fetch(target, { ...init, headers, redirect: "error" });
      },
    });
  }

  function selector(role) {
    const grant = byRole.get(role);
    return grant && provider + "/" + grant.id;
  }
  const models = grants.map(({ id, window }) => ({
    id, name: id, contextWindow: window, maxTokens: Math.max(1024, Math.min(32768, Math.floor(window / 4))),
    input: ["text", "image"], reasoning: true,
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
  }));
  return {
    provider, identify, selector, binding,
    config: { baseUrl: url, api, apiKey: "open-bao-local", models, stream },
  };
}
