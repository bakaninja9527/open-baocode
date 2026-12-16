import { createHash } from "node:crypto";
import { readFile, readdir, lstat } from "node:fs/promises";
import path from "node:path";

const validLine = value => typeof value === "string" && !value.includes("\0");
const stdioName = /^[a-zA-Z0-9][a-zA-Z0-9_-]{0,60}$/;
const localFile = file => validLine(file) && path.isAbsolute(file) && !/^[/\\]{2}/.test(file);

async function verified(entry) {
  if (!localFile(entry.path) || !/^[0-9a-f]{64}$/.test(entry.hash)) return;
  const stat = await lstat(entry.path);
  if (!stat.isFile() || stat.size > 4 * 1024 * 1024) return;
  const file = await readFile(entry.path);
  if (createHash("sha256").update(file).digest("hex") === entry.hash) return file;
}

async function rulesFor(cwd, sdk) {
  const folder = path.join(cwd, ".omp");
  const dir = path.join(folder, "rules");
  const rules = [];
  if (!(await lstat(folder).catch(() => null))?.isDirectory() ||
      !(await lstat(dir).catch(() => null))?.isDirectory()) return rules;
  const { createSourceMeta, discoverRuleFromMarkdown } = await sdk("discovery/helpers");
  let budget = 512 * 1024;
  for (const name of (await readdir(dir)).sort()) {
    if (!/\.mdc?$/i.test(name)) continue;
    const file = path.join(dir, name);
    const stat = await lstat(file);
    if (!stat.isFile() || stat.size > budget) continue;
    budget -= stat.size;
    const rule = discoverRuleFromMarkdown(name, await readFile(file, "utf8"), file,
      createSourceMeta("omp", file, "project"));
    if (rule) rules.push(rule);
  }
  return rules;
}

async function explicitSkills(paths, sdk, cwd) {
  const { loadSkillPath, withExplicitSkills } = await sdk("extensibility/skills");
  let skills = [];
  for (const file of paths) {
    if (!localFile(file) || path.basename(file) !== "SKILL.md" ||
        !(await lstat(file).catch(() => null))?.isFile()) continue;
    const result = await loadSkillPath(file, cwd);
    skills = withExplicitSkills(skills, result.skills.filter(s =>
      path.resolve(s.filePath) === path.resolve(file)));
  }
  return skills;
}

// No ambient discovery, OAuth flows, environment interpolation, or shared
// daemon leases. Commands and remote headers come solely from the approved
// file. These servers run in the main SDK process's private profile.
function serverConfig(data) {
  if (!data || data.enabled === false || data.auth || data.oauth) return;
  if (data.type === "http" || data.type === "sse") {
    const url = new URL(data.url);
    if (url.username || url.password ||
        (url.protocol !== "https:" && !(url.protocol === "http:" &&
          ["127.0.0.1", "[::1]", "localhost"].includes(url.hostname)))) return;
    if (data.headers && !Object.values(data.headers).every(validLine)) return;
    return { type: data.type, url: url.href, headers: data.headers, headerPolicy: "origin-locked" };
  }
  if ((data.type && data.type !== "stdio") || !validLine(data.command) ||
      (!localFile(data.command) && !/^[\w.-]+$/.test(data.command)) ||
      !Array.isArray(data.args ?? []) || !data.args?.every(validLine) && data.args !== undefined ||
      data.env && !Object.values(data.env).every(validLine)) return;
  return { type: "stdio", command: data.command, args: data.args ?? [],
    env: data.env, envPolicy: "literal" };
}

async function explicitMcp(file, sdk, cwd, warn) {
  const content = await verified(file);
  if (!content) throw new Error("MCP approval changed");
  const data = JSON.parse(content.toString("utf8"));
  const [{ MCPManager }, { localMcpHost }] = await Promise.all([sdk("mcp/manager"), sdk("mcp/host/local")]);
  const manager = new MCPManager(cwd, undefined, 0, localMcpHost());
  const disabled = new Set(data.disabledServers ?? []);
  const deadline = AbortSignal.timeout(12000);
  await Promise.all(Object.entries(data.mcpServers ?? {}).map(async ([name, def]) => {
    if (disabled.has(name) || def.enabled === false) return;
    try {
      const server = serverConfig(def);
      if (!stdioName.test(name) || !server) throw new Error("Invalid MCP entry");
      await manager.mountServer(name, server, { signal: deadline });
    } catch {
      warn("MCP");
    }
  }));
  return manager;
}

export async function integrations(config, sdk) {
  const { cwd, restricted } = config;
  const warnings = new Set();
  const warn = what => warnings.add(what);
  const external = new Map();
  const extensions = [];
  const skills = await explicitSkills(config.skills ?? [], sdk, cwd).catch(() => []);
  if (skills.length !== (config.skills?.length ?? 0)) warn("Skills");
  const rules = await rulesFor(cwd, sdk).catch(() => { warn(".omp/rules"); return []; });
  const optional = !restricted && !config.delegated;
  let manager;
  if (optional && config.mcp) {
    manager = await explicitMcp(config.mcp, sdk, cwd, warn).catch(() => { warn("MCP"); });
    for (const tool of manager?.getTools() ?? []) external.set(tool.name, "mcp");
  }
  // Only register trusted tools. Do not import provider overrides, slash
  // commands, arbitrary host hooks or project plugins via the normal loader.
  // File trust is a local-code decision, not an OS sandbox.
  for (const entry of optional ? config.extensions ?? [] : []) {
    try {
      if (!await verified(entry)) throw new Error("Extension approval changed");
      const { importExtensionModule } = await sdk("extensibility/extensions/loader");
      const prepared = await importExtensionModule(entry.path, cwd);
      if (!prepared.factory) throw new Error("Invalid extension");
      let bound = false;
      const factory = async pi => {
        // A native Task binds inherited extension factories again. It may not
        // inherit the main session's tools, runtime state or MCP connections.
        if (bound) return;
        bound = true;
        const tools = [];
        try {
          await prepared.factory({
            registerTool(tool) {
              const name = tool.name;
              if (!/^[\w-]{1,64}$/.test(name) || external.has(name) ||
                  /^(session_|mcp__|open_bao)/.test(name)) throw new Error("Reserved tool");
              tools.push(tool);
            },
          });
          for (const tool of tools) {
            // Namespace desktop extensions so no native tool is replaced.
            const name = "ext_" + tool.name;
            if (external.has(name)) throw new Error("Duplicate tool");
            pi.registerTool({ ...tool, name });
            external.set(name, "extension");
          }
        } catch { warn("Extensions"); }
      };
      extensions.push({ ...prepared, factory });
    } catch { warn("Extensions"); }
  }
  return {
    external, warnings, skills, rules, extensions,
    customTools: manager?.getTools() ?? [],
    close: async () => { await manager?.disconnectAll(); },
  };
}
