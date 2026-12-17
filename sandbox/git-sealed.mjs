// The one way the exec server runs git (#613; scripts/check-git-sink.mjs fails on the other spawn forms it knows,
// listed there). Sealed against the git settings that run programs: no system or user configuration
// (GIT_CONFIG_NOSYSTEM, GIT_CONFIG_GLOBAL=/dev/null), none injected through the environment (GIT_CONFIG_PARAMETERS,
// GIT_CONFIG_COUNT), none of git's location variables (GIT_EXEC_PATH and GIT_COMMON_DIR among them); no fetch of a
// partial clone's missing objects (GIT_NO_LAZY_FETCH, which git 2.45.0 and later honour, and 2.39.4, 2.40.2, 2.41.1,
// 2.42.2, 2.43.4 and 2.44.1 and later in their series); no template folder (GIT_TEMPLATE_DIR empty); no hooks, no
// fsmonitor, no credential helper and no SSH command (core.sshCommand empty: git can't start it; GIT_SSH_COMMAND
// removed); no password program or prompt (GIT_ASKPASS empty, which git takes before core.askPass and SSH_ASKPASS;
// GIT_TERMINAL_PROMPT=0); never the ext:: transport, which runs a command (protocol.ext.allow=never, and
// GIT_ALLOW_PROTOCOL removed, which git would take first). Its output is a pipe, never a terminal, so git starts no
// pager. The caller gives the base environment (PATH, HOME) and
// the working folder; the seal is applied over them and can't be undone by them. A setting a command needs is given in
// ARGS with -c, never one of these. The proof: scripts/smoke-git-seal.sh.
import { spawn } from "node:child_process";

const UNSET = ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_CEILING_DIRECTORIES", "GIT_ALLOW_PROTOCOL", "GIT_COMMON_DIR", "GIT_NAMESPACE", "GIT_EXEC_PATH", "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT"];
const SEAL_ENV = {
  GIT_CONFIG_NOSYSTEM: "1",
  GIT_CONFIG_GLOBAL: "/dev/null",
  GIT_TEMPLATE_DIR: "",
  GIT_TERMINAL_PROMPT: "0",
  GIT_ASKPASS: "",
  GIT_NO_LAZY_FETCH: "1",
};
const SEAL_ARGS = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "credential.helper=", "-c", "core.sshCommand=", "-c", "protocol.ext.allow=never"];

/** The environment a sealed git runs with: BASE without git's location, configuration and SSH variables, then the seal. */
export function sealedEnv(base = {}) {
  const env = { ...base };
  for (const name of UNSET) delete env[name];
  delete env.GIT_SSH_COMMAND;
  delete env.GIT_PROXY_COMMAND;
  return { ...env, ...SEAL_ENV };
}

/** The arguments a sealed git runs with: the seal's settings, then ARGS. */
export function sealedArgs(args) {
  return [...SEAL_ARGS, ...args];
}

/**
 * Runs git sealed: {ok, out} or {ok: false, why}. A failure is never taken for "nothing there". TIMEOUT_MS and MAX_BYTES
 * bound it; CWD is its working folder; ENV its base environment.
 */
export function sealedGit(args, { cwd = "/", env = {}, timeoutMs = 10_000, maxBytes = 256 * 1024 * 1024 } = {}) {
  return new Promise((resolveGit) => {
    let child;
    try {
      child = spawn("git", sealedArgs(args), { cwd, env: sealedEnv(env), stdio: ["ignore", "pipe", "pipe"] });
    } catch (error) {
      resolveGit({ ok: false, why: `git can't be started (${error?.code ?? error?.message ?? "error"})` });
      return;
    }
    const out = [];
    let size = 0;
    let err = "";
    let settled = false;
    const settle = (result) => { if (!settled) { settled = true; clearTimeout(timer); resolveGit(result); } };
    const timer = setTimeout(() => { child.kill("SIGKILL"); settle({ ok: false, why: "git didn't answer in time" }); }, timeoutMs);
    child.stdout.on("data", (chunk) => {
      size += chunk.length;
      if (size > maxBytes) { child.kill("SIGKILL"); settle({ ok: false, why: "git's answer is too large" }); return; }
      out.push(chunk);
    });
    child.stderr.on("data", (chunk) => { if (err.length < 2000) err += chunk.toString("utf8"); });
    child.on("error", (error) => settle({ ok: false, why: `git can't be started (${error?.code ?? error?.message ?? "error"})` }));
    child.on("close", (code) => {
      if (code === 0) settle({ ok: true, out: Buffer.concat(out) });
      else settle({ ok: false, why: `git exited ${code}${err.trim() ? `: ${err.trim().split("\n")[0]}` : ""}` });
    });
  });
}
