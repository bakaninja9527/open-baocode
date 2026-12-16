// Loaded into its own Bun process, using the user's compatible OMP install.
// There is one RPC reader. The first line configures this process; afterwards
// the OMP SDK owns all input, output, scheduling and task lifecycles.
import path from "node:path";
import { pathToFileURL } from "node:url";
import { virtualProvider } from "./provider.mjs";
import { integrations } from "./integrations.mjs";
import { observeChanges } from "./changes.mjs";
import { nativeConsole } from "./console.mjs";

async function bootstrap() {
  const reader = Bun.stdin.stream().getReader();
  const decoder = new TextDecoder("utf-8", { fatal: true });
  let text = "";
  let rest;
  while (true) {
    const chunk = await reader.read();
    if (chunk.done) throw new Error("No desktop connection.");
    const i = chunk.value.indexOf(10);
    text += decoder.decode(i < 0 ? chunk.value : chunk.value.subarray(0, i), { stream: i < 0 });
    if (text.length > 1024 * 1024) throw new Error("Invalid desktop profile.");
    if (i >= 0) {
      rest = chunk.value.slice(i + 1);
      break;
    }
  }
  const config = JSON.parse(text);
  if (config.type !== "open_bao_init" || !config.gate) throw new Error("Missing policy.");
  const input = new ReadableStream({
    start(controller) {
      if (rest.length) controller.enqueue(rest);
    },
    async pull(controller) {
      const next = await reader.read();
      if (next.done) controller.close();
      else controller.enqueue(next.value);
    },
    cancel() { return reader.cancel(); },
  });
  return { config, input };
}

const { config, input } = await bootstrap();
const { cwd, history, restricted, root } = config;
process.env.PI_NO_TITLE = "1";
process.env.PI_NOTIFICATIONS = "off";
if (restricted || !config.terminal) process.env.PI_NO_PTY = "1";
const dir = process.env.PI_CODING_AGENT_DIR;
const sdk = file => import(pathToFileURL(path.join(root, "src", file + ".ts")).href);
const ai = name => import(pathToFileURL(Bun.resolveSync("@oh-my-pi/pi-ai" + (name ? "/" + name : ""), root)).href);
const [
  { createAgentSession, Settings }, { AuthStorage }, { ModelRegistry },
  { SessionManager }, { runRpcMode }, { EventBus }, { loadBundledAgents },
  { createAssistantMessageEventStream }, { streamAnthropic }, { streamOpenAICompletions }, { streamOpenAIResponses }, { streamGoogle },
] = await Promise.all([
  sdk("sdk"), sdk("session/auth-storage"), sdk("config/model-registry"),
  sdk("session/session-manager"), sdk("modes/rpc/rpc-mode"), sdk("utils/event-bus"),
  sdk("task/agents"), ai(), ai("providers/anthropic"), ai("providers/openai-completions"),
  ai("providers/openai-responses"), ai("providers/google"),
]);

const route = virtualProvider(config, new Map([
  ["anthropic-messages", { stream: streamAnthropic, createStream: createAssistantMessageEventStream, path: "/v1/messages", local: "messages" }],
  ["openai-completions", { stream: streamOpenAICompletions, path: "/chat/completions", local: "chat" }],
  ["openai-responses", { stream: streamOpenAIResponses, path: "/responses", local: "responses" }],
  ["google-generative-ai", { stream: streamGoogle, local: "generate" }],
]));
const extras = await integrations(config, sdk);
const lsp = !restricted && !config.delegated && config.languageServers === true;
const { selector } = route;
const roleFor = name => ["reviewer", "security-reviewer"].includes(name) ? "review" : "task";
const allowTask = Boolean(selector("task") || selector("review"));
const read = ["read", "glob", "grep", "find", "ast_grep"];
const tools = [...read, "edit", "write", "todo", "wait"];
if (!restricted) tools.push("bash");
if (lsp) tools.push("lsp");
if (allowTask) tools.push("task");

// Restricted tool lists are also inherited by workers. The stock generic
// task has no tool list, which under restrictToolNames means *zero* tools.
// OMP keeps these definitions in this process alone. Narrow built-in lists
// (especially the read-only reviewer) are never expanded into the main list.
const agents = new Map();
for (const agent of loadBundledAgents()) {
  const role = roleFor(agent.name);
  if (role === "review" || agent.name === "scout") {
    agent.tools = read.filter(name => !agent.tools || agent.tools.includes(name));
  } else {
    agent.tools = tools.filter(name => name !== "lsp" && (name !== "task" || Boolean(agent.spawns)));
  }
  if (agent.thinkingLevel === "auto") agent.thinkingLevel = "medium";
  agents.set(agent.name, agent);
}

const settings = Settings.isolated({
  "models.offline": true,
  "retry.enabled": false, "retry.modelFallback": false,
  "providers.cacheWarming": "off",
  // Translated API channels have no shared provider-side conversation.
  // Use OMP's portable summary on the current model, never a helper or
  // a server-native /compact call bound to the previous physical channel.
  "compaction.methodOrder": ["soft"],
  "task.perCallModel": "off", "task.speculativeLaunch": false,
  "task.crossInstance": false, "task.peerMessaging": false,
  // Keep the policy closures and the desktop approval channel in this VM.
  "task.workerThreads": 0, "task.maxConcurrency": 3, "task.maxRecursionDepth": 2,
  "task.agentIdleTtlMs": 60000, "task.maxIdleAgents": 2,
  "task.isolation.enabled": false,
  "task.agentModelOverrides": Object.fromEntries([...agents.keys()]
    .filter(name => selector(roleFor(name)))
    .map(name => [name, selector(roleFor(name))])),
  "task.disabledAgents": [...agents.keys()].filter(name => !selector(roleFor(name))),
  "tools.approvalMode": "always-ask", "tools.commands": false,
  "pty.notify": "off",
  "skills.enableSkillCommands": true,
  "lsp.enabled": lsp, "lsp.lazy": true, "lsp.shared": false,
  "lsp.projectConfig": false, "lsp.localBinaries": false, "lsp.diagnosticsOnWrite": false,
  "fetch.enabled": false,
  "read.summarize.enabled": false, "secrets.enabled": false,
  "mcp.enableProjectConfig": false, "mcp.shared": false,
  "extensionHandlers.toolCallTimeoutMs": 900000,
  "advisor.enabled": Boolean(selector("advisor")),
  modelRoles: {
    default: selector("main"),
    ...(selector("task") && { task: selector("task") }),
    ...(selector("advisor") && { advisor: selector("advisor") }),
    ...(selector("helper") && { tiny: selector("helper") }),
  },
});
const auth = await AuthStorage.create(path.join(dir, "local.db"));
const registry = new ModelRegistry(auth, undefined, {
  ignoreLocalModelConfig: true, settings,
  fetch: () => Promise.reject(new Error("Model discovery is managed by Open-BaoCode.")),
});
registry.registerProvider(route.provider, route.config);
const model = registry.find(route.provider, config.grants[0].id);
if (route.binding(model).role !== "main") throw new Error("Missing conversation model.");
const sessionManager = !history ? SessionManager.inMemory(cwd) :
  history.file ? await SessionManager.open(history.file, history.dir, undefined,
    { initialCwd: cwd, suppressBreadcrumb: true, throwIfMissing: true }) :
  SessionManager.create(cwd, history.dir, undefined, { sessionId: history.id });
if (history && (sessionManager.getSessionId() !== history.id ||
    path.resolve(sessionManager.getCwd()) !== path.resolve(cwd))) {
  throw new Error("Oh My Pi opened a different conversation.");
}

const denied = { block: true, reason: "This operation was not approved by Open-BaoCode." };
let desktop;
const { ChangeJournal } = await sdk("commit/selective/journal");
const directory = sessionManager.getArtifactsDir();
const notify = event => desktop?.notify(config.gate + "\n" + JSON.stringify(event), "info");
const terminal = await nativeConsole(config, notify);
const journal = observeChanges(directory ? ChangeJournal.at(directory) : undefined, config, notify);
function guard(pi) {
  journal.observe(pi);
  pi.on("tool_result", (event, ctx) => {
    if (ctx.agent.kind === "main" && event.toolName === "bash") terminal?.retire(event.toolCallId);
  });
  pi.on("session_start", (_event, ctx) => {
    if (ctx.agent.kind === "main" && ctx.hasUI) {
      desktop = ctx.ui;
      if (extras.warnings.size) desktop.notify("Open-BaoCode: " + [...extras.warnings].join(", "), "warning");
    }
  });
  pi.on("session_shutdown", async (_event, ctx) => {
    if (ctx.agent.kind === "main") await extras.close();
  });
  route.observe(pi);
  pi.on("before_subagent_spawn", (event, ctx) => {
    if (!agents.has(event.agent) || event.invocationKind !== "task" || ctx.agent.depth >= 2) return denied;
    const parent = route.binding(ctx.model).role;
    const requested = roleFor(event.agent);
    // Native descendants can narrow their tools but cannot promote themselves
    // to another model. A reviewer may only spawn a read-only scout.
    if (ctx.agent.kind !== "main" &&
        !(parent === "task" && requested === "task") &&
        !(parent === "review" && event.agent === "scout")) return denied;
    const selected = selector(parent === "review" ? parent : requested);
    if (!selected) return denied;
    route.allowLabel(event.spawnKey);
    return { model: selected };
  });
  pi.on("tool_call", async (event, ctx) => {
    const { toolCallId, toolName, input } = event;
    const actor = ctx.agent;
    const main = actor.kind === "main";
    if (actor.kind === "sub" && actor.depth === 0 && actor.id === "advisor" &&
        actor.name === "advisor" && actor.parentId === "Main") {
      const advisor = config.grants.find(grant => grant.role === "advisor");
      if (!desktop || !advisor || !read.includes(toolName)) return denied;
      const ok = await desktop.confirm(config.gate, JSON.stringify({
        toolCallId, toolName, input, actor, model: advisor.id,
      }), { signal: ctx.signal, timeout: 890000 });
      if (!ok) return denied;
      return;
    }
    const allowed = main ? tools : agents.get(actor.name)?.tools ?? [];
    const spawn = toolName === "task" && actor.depth < 2 &&
      (main || agents.get(actor.name)?.spawns);
    const pty = toolName === "bash" && input?.pty === true;
    if (pty && (!terminal || !main)) return denied;
    const host = main && toolName.startsWith("session_");
    const source = main && !restricted ? extras.external.get(toolName) : undefined;
    if (!host && !source && !spawn && !allowed.includes(toolName) && toolName !== "yield") return denied;
    if (toolName === "task" && !spawn) return denied;
    if (actor.kind !== "sub" && !main) return denied;
    if (main && ctx.hasUI) desktop = ctx.ui;
    if (!desktop || !toolCallId) return denied;
    // A task grant alone does not authorize the child to edit or run anything.
    // Ask the main RPC UI on the child's behalf, with its exact call identity.
    const confirmed = await desktop.confirm(config.gate, JSON.stringify({
      toolCallId, toolName, input, actor, model: ctx.model.id, source,
    }), { signal: ctx.signal, timeout: 890000 });
    if (!confirmed || (pty && !terminal.arm(toolCallId))) return denied;
    await journal.begin(event, ctx);
  });
}

const bus = new EventBus();
const result = await createAgentSession({
  cwd, agentDir: dir, settings, model, authStorage: auth, modelRegistry: registry, sessionManager,
  ...(config.effort && { thinkingLevel: config.effort }),
  disableExtensionDiscovery: true, enableMCP: false, enableLsp: lsp, lspReadOnly: true,
  enableIrc: false, skipPythonPreflight: true, noContextFiles: true,
  disableModelFallback: true, disableServerSideFallback: true, cacheWarming: "off",
  skills: extras.skills, contextFiles: [], rules: extras.rules, promptTemplates: [], slashCommands: [],
  allowRestrictedCustomTools: extras.customTools.length > 0, customTools: extras.customTools,
  allowRestrictedExtensionTools: extras.extensions.length > 0,
  preloadedCustomToolPaths: [], hasUI: true, restrictToolNames: true, toolNames: tools,
  preloadedPreparedExtensions: [...extras.extensions, { path: "<desktop>", resolvedPath: "<desktop>", factory: guard, error: null }],
  subagentEventBus: bus,
  assertDispatchModel(m) {
    if (route.binding(m).role !== "main") throw new Error("Invalid conversation model.");
  },
});
if (extras.external.size) {
  await result.session.setActiveToolsByName([...new Set([
    ...result.session.getActiveToolNames(), ...extras.external.keys(),
  ])]);
}
await runRpcMode(result.session, {
  subagentEventBus: bus, input: journal.attach(result.session, input, terminal),
  ...(terminal && { setToolUIContext(ui, enabled) {
    result.setToolUIContext(terminal.toolUI(ui), enabled);
  } }),
});
