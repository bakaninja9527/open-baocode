// Run outside the exited RPC process. A private desktop runtime is the
// sole owner of this daemon. Never connect to a default or global daemon.
import path from "node:path";
import { lstat } from "node:fs/promises";
import { pathToFileURL } from "node:url";

async function retire() {
  const root = process.env.OPEN_BAO_SDK_ROOT;
  const owner = process.env.OPEN_BAO_OWNER;
  const home = process.env.HOME;
  const dir = process.env.OMP_DAEMON_DIR;
  if (!root || !home || !path.isAbsolute(root) || !path.isAbsolute(home) ||
      !owner || !/^\.desktop-[a-f0-9-]{36}$/.test(owner) ||
      process.env.OMP_DAEMON_TCP || dir !== path.join(home, "daemon") ||
      process.env.PI_CODING_AGENT_DIR !== path.join(home, "agent")) return false;
  async function ownsDirectory() {
    for (const location of [home, dir]) {
      const stat = await lstat(location);
      if (!stat.isDirectory() || stat.isSymbolicLink()) return false;
    }
    return (await lstat(path.join(dir, owner))).isFile();
  }
  if (!await ownsDirectory()) return false;
  const sdk = part => import(pathToFileURL(path.join(root, "src", "daemon", part + ".ts")).href);
  const { daemonDir } = await sdk("paths");
  const { probeDaemon } = await sdk("client");
  if (daemonDir() !== dir || process.env.OMP_DAEMON_TCP) return false;
  // probeDaemon() without a capability only attaches. It will not launch
  // or upgrade a daemon. Do not read pid files or signal a process tree.
  // The store opens before the IPC listener. A cold machine can be in
  // this interval even after the owning client has exited. Retry only
  // attachment, never a shutdown that was already sent.
  for (const delay of [0, 180, 360, 720]) {
    if (delay) await Bun.sleep(delay);
    if (!await ownsDirectory()) return false;
    const client = await probeDaemon();
    if (!client) continue;
    try {
      if (!await ownsDirectory()) return false;
      await client.request({ op: "shutdown" });
      return true;
    } finally {
      client.close();
    }
  }
  return false;
}
process.exit((await retire().catch(() => false)) ? 0 : 1);
