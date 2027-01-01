// The exec server's per-agent mode (#396): rows EX1 to EX4 and PJL2, against the real sandbox/server.mjs run with node
// on this machine, in the environment the engine guard's own template (sandbox/control/guard.mjs buildContainerBody)
// gives each kind of sandbox, with the container's paths pointed at folders of its own. PJL1 (#618's confinement
// smoke in per-agent mode) is scripts/smoke-sandbox-confinement.sh with SANDBOX_PER_AGENT=1.
// A server that doesn't log "reaping off" is sent no command, so no process of this machine's is ever stopped (#848).
// Run by scripts/smoke-sandbox-exec-agent.sh (npm run smoke:sandbox-exec-agent). Ports: MINDSTONE_SMOKE_PORT_BASE + 94.
import { spawn, execFileSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, symlinkSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { configuredAgentSandboxId } from "../sandbox/control/contract.mjs";
import { buildContainerBody, loadGuardConfig } from "../sandbox/control/guard.mjs";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const SERVER = process.env.SERVER || join(ROOT, "sandbox/server.mjs");
const WORK = mkdtempSync(join(process.env.TMPDIR || tmpdir(), "mindstone-exec-agent-"));
const PORT = Number(process.env.MINDSTONE_SMOKE_PORT_BASE || 45800) + 94;
let failed = 0;
let rows = 0;
const ok = (row, what) => { rows += 1; console.log(`ok ${row} ${what}`); };
const fail = (row, what, detail) => { rows += 1; failed += 1; console.log(`FAIL ${row} ${what}${detail ? `: ${detail}` : ""}`); };
const check = (row, what, cond, detail) => (cond ? ok(row, what) : fail(row, what, detail));
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const sha = (value) => createHash("sha256").update(value).digest("hex");

const TOKEN = randomBytes(32).toString("hex");
const OTHER_TOKEN = randomBytes(32).toString("hex");
const SHARED_TOKEN = randomBytes(32).toString("hex");
const CRED = "q1w2e3r4t5y6u7i8o9p0a1s2d3f4g5h6j7k8l9z0x1c";
const UA = "ua-k3x9q2m8p1z7";
const PA = configuredAgentSandboxId("default");
const CA = configuredAgentSandboxId("helper");

// --- The folders: a workspace, a project with its read-only .git, /scratch, /tmp, another folder. ---
const WS = join(WORK, "workspace");
const PROJECT = join(WS, "project");
const SCRATCH = join(WORK, "scratch");
const TMPD = join(WORK, "tmp");
const ELSEWHERE = join(WORK, "elsewhere");
for (const dir of [join(PROJECT, "src"), SCRATCH, TMPD, ELSEWHERE]) mkdirSync(dir, { recursive: true });
execFileSync("git", ["-C", PROJECT, "-c", "init.defaultBranch=main", "init", "-q"]);
writeFileSync(join(PROJECT, "src/main.py"), "print('hello')\n");
execFileSync("git", ["-C", PROJECT, "add", "src/main.py"]);
execFileSync("git", ["-C", PROJECT, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "init"]);
execFileSync("chmod", ["-R", "a-w", join(PROJECT, ".git")]);
const SHARED_FILE = join(WORK, "shared-token");
writeFileSync(SHARED_FILE, `${SHARED_TOKEN}\n`, { mode: 0o600 });
const MOUNTS = join(WORK, "mountinfo");
writeFileSync(MOUNTS, [`/ ro,relatime`, `${WS} rw,nosuid,nodev`, `${PROJECT} rw,relatime`, `${PROJECT}/.git ro,relatime`, `${SCRATCH} rw,nosuid,nodev`]
  .map((row, i) => `${30 + i} 1 0:${30 + i} / ${row.split(" ")[0]} ${row.split(" ")[1]} - ext4 /dev/x rw`).join("\n") + "\n");
const identity = (path) => { const s = statSync(path, { bigint: true }); return `${s.dev}:${s.ino}`; };

// The engine guard's own template for each kind, as the environment the server would get in its container.
const { config: guardConfig } = loadGuardConfig({
  MINDSTONE_SANDBOX_MEMORY: "2g", MINDSTONE_SANDBOX_CPUS: "2", MINDSTONE_SANDBOX_PIDS: "512", MINDSTONE_SANDBOX_WORKSPACE_SIZE: "1g",
  MINDSTONE_SANDBOX_SCRATCH_SIZE: "1g", MINDSTONE_PROJECT_DIR: "/srv/project", MINDSTONE_PROJECT_ID: `native-linux:${identity(PROJECT)}`,
  MINDSTONE_PROJECT_AGENT: "default", MINDSTONE_COMPOSE_PROJECT: "mindstone",
});
const templateEnv = (id, commandTimeoutSeconds, project = false) => {
  const limits = { memoryMb: 2048, cpus: 1, pids: 256, workspaceMb: project ? 64 : 1024, commandTimeoutSeconds };
  const body = buildContainerBody(guardConfig, id, { limits, tokenSha256: sha(TOKEN), egressCredential: CRED, project }, `sha256:${"a".repeat(64)}`);
  return Object.fromEntries(body.Env.map((line) => [line.slice(0, line.indexOf("=")), line.slice(line.indexOf("=") + 1)]));
};

// --- The server. ---
let child;
let log = "";
async function start(env, { expectExit = false } = {}) {
  await stop();
  log = "";
  child = spawn(process.execPath, [SERVER], {
    env: { PATH: process.env.PATH, SANDBOX_PORT: String(PORT), SANDBOX_TOKEN_FILE: SHARED_FILE, SANDBOX_WORKSPACE: WS, ...env },
    stdio: ["ignore", "pipe", "pipe"],
  });
  child.stdout.on("data", (d) => { log += d; });
  child.stderr.on("data", (d) => { log += d; });
  const exited = new Promise((resolve) => child.once("exit", (code) => resolve(code)));
  if (expectExit) {
    const code = await Promise.race([exited, sleep(15000).then(() => "running")]);
    return { code, log };
  }
  for (let i = 0; i < 600; i += 1) {
    if (child.exitCode !== null) throw new Error(`the exec server exited before it answered: ${log}`);
    try {
      const r = await fetch(`http://127.0.0.1:${PORT}/health`);
      if (r.status === 200) {
        if (/^\[mindstone-sandbox\] reaping off: /m.test(log) && !/^\[mindstone-sandbox\] reaping on/m.test(log)) return { code: null, log };
        throw new Error(`the exec server didn't log "reaping off", so nothing was sent to it: ${log}`);
      }
    } catch (error) {
      if (/reaping off/.test(String(error.message))) throw error;
    }
    await sleep(50);
  }
  throw new Error(`the exec server didn't answer within 30 s: ${log}`);
}
async function stop() {
  if (!child || child.exitCode !== null) return;
  const gone = new Promise((resolve) => child.once("exit", resolve));
  child.kill("SIGTERM");
  await Promise.race([gone, sleep(5000)]);
  if (child.exitCode === null) child.kill("SIGKILL");
  for (let i = 0; i < 200; i += 1) {
    try { await fetch(`http://127.0.0.1:${PORT}/health`); await sleep(50); } catch { return; }
  }
}
async function call(path, body, token = TOKEN, method = "POST") {
  const headers = { "content-type": "application/json" };
  if (token !== null) headers.authorization = `Bearer ${token}`;
  const r = await fetch(`http://127.0.0.1:${PORT}${path}`, { method, headers, ...(method === "GET" ? {} : { body: JSON.stringify(body ?? {}) }) });
  const text = await r.text();
  let json;
  try { json = JSON.parse(text); } catch { json = undefined; }
  return { status: r.status, text, json };
}
/** A command's output and its last line ({exit}, {timeout} or {error}). */
async function run(command, cwd = WS, timeoutSeconds, token = TOKEN) {
  const r = await call("/v1/exec", { command, cwd, ...(timeoutSeconds === undefined ? {} : { timeoutSeconds }) }, token);
  if (r.status !== 200) return { status: r.status, json: r.json, out: "", end: undefined };
  const lines = r.text.split("\n").filter(Boolean).map((l) => JSON.parse(l));
  const out = lines.filter((l) => l.o).map((l) => Buffer.from(l.o, "base64").toString("utf8")).join("");
  return { status: 200, out, end: lines.at(-1) };
}

try {
  // --- EX1, EX2: the token by its hash; another sandbox's, and the shared file's, refused. ---
  const uaEnv = templateEnv(UA, 300);
  await start(uaEnv);
  check("EX1", "the server says it is in per-agent mode, for its own id", log.includes(`per-agent mode: ${UA}`), log.split("\n")[0]);
  let r = await run("echo ok");
  check("EX1", "the right token is accepted (its hash is the one in the environment)", r.status === 200 && r.out === "ok\n" && r.end?.exit === 0, JSON.stringify(r));
  r = await call("/v1/access", { path: WS });
  check("EX1", "the right token opens the file tools too", r.status === 204, `${r.status}`);
  r = await call("/v1/access", { path: WS }, OTHER_TOKEN);
  check("EX2", "another sandbox's token is refused (401)", r.status === 401, `${r.status}`);
  r = await call("/v1/access", { path: WS }, SHARED_TOKEN);
  check("EX2", "the shared token file's token is refused: the file isn't read in per-agent mode", r.status === 401, `${r.status}`);
  r = await call("/v1/access", { path: WS }, sha(TOKEN));
  check("EX2", "the hash itself, sent as the token, is refused", r.status === 401, `${r.status}`);
  r = await call("/v1/access", { path: WS }, null);
  check("EX2", "no token is refused (401)", r.status === 401, `${r.status}`);
  r = await call("/health", undefined, null, "GET");
  check("EX2", "GET /health needs no token", r.status === 200, `${r.status}`);
  // A token shorter than 32 characters is refused even when its hash is the one the server has (an empty one, say).
  await start({ ...uaEnv, SANDBOX_TOKEN_SHA256: sha("") });
  r = await call("/v1/access", { path: WS }, "");
  check("EX2", "an empty token is refused, even with its hash in the environment", r.status === 401, `${r.status}`);
  await start({ ...uaEnv, SANDBOX_TOKEN_SHA256: sha("a".repeat(31)) });
  r = await call("/v1/access", { path: WS }, "a".repeat(31));
  check("EX2", "a 31-character token is refused, even with its hash in the environment", r.status === 401, `${r.status}`);
  await start(uaEnv);

  // --- R28 and the proxy: this sandbox, its credential, and no gateway in NO_PROXY. ---
  r = await run("printf '%s|%s|%s' \"$HTTP_PROXY\" \"$https_proxy\" \"$NO_PROXY\"");
  check("EX2", "commands reach egress as this sandbox with its credential, and NO_PROXY doesn't name the gateway", r.out === `http://${UA}:${CRED}@egress:3128|http://${UA}:${CRED}@egress:3128|localhost,127.0.0.1`, r.out);
  r = await run("env | grep -c -e SANDBOX_TOKEN -e EGRESS_CREDENTIAL -e MINDSTONE_SANDBOX_ID || true");
  check("EX2", "no command sees the server's token hash, credential variable or id variable", r.out.trim() === "0", r.out);

  // --- EX4: each command's shell raises its own OOM score; the server's stays as it was. ---
  r = await run("cat /proc/self/oom_score_adj; sh -c 'cat /proc/self/oom_score_adj'");
  check("EX4", "a command, and what it starts, run with an OOM score of 1000", r.out === "1000\n1000\n", JSON.stringify(r.out));
  const serverScore = readFileSync(`/proc/${child.pid}/oom_score_adj`, "utf8").trim();
  check("EX4", "the server's own OOM score isn't raised", serverScore !== "1000", serverScore);
  r = await run("exit 3");
  check("EX4", "a command's exit code is its own", r.end?.exit === 3, JSON.stringify(r.end));
  r = await run("printf '%s|%s|%s' \"$0\" \"$#\" \"$SHLVL\"");
  const perAgentShell = r.out;
  check("EX4", "a command's shell has the same $0, $# and SHLVL as in shared mode (/bin/bash, 0, 1)", perAgentShell === "/bin/bash|0|1", perAgentShell);
  r = await run("echo out; echo err >&2");
  check("EX4", "the OOM score's write adds nothing to a command's output", r.out === "out\nerr\n", JSON.stringify(r.out));
  r = await run("echo \"$0 $#\"; (");
  check("EX4", "a command with a syntax error fails as before (exit 2)", r.end?.exit === 2, JSON.stringify(r));

  // --- EX3: the timeouts, from the guard's template, per kind. ---
  check("EX3", "a ua- sandbox's default and maximum are both the policy's value", uaEnv.SANDBOX_DEFAULT_TIMEOUT_SECONDS === "300" && uaEnv.SANDBOX_MAX_TIMEOUT_SECONDS === "300", `${uaEnv.SANDBOX_DEFAULT_TIMEOUT_SECONDS}/${uaEnv.SANDBOX_MAX_TIMEOUT_SECONDS}`);
  const caEnv = templateEnv(CA, 1800);
  check("EX3", "a ca- sandbox keeps today's default 300 and maximum 1800", caEnv.SANDBOX_DEFAULT_TIMEOUT_SECONDS === "300" && caEnv.SANDBOX_MAX_TIMEOUT_SECONDS === "1800", `${caEnv.SANDBOX_DEFAULT_TIMEOUT_SECONDS}/${caEnv.SANDBOX_MAX_TIMEOUT_SECONDS}`);
  await start(templateEnv(UA, 2));
  r = await run("sleep 30", WS, 1800);
  check("EX3", "a ua- sandbox asked for 1800 s gets the policy's value (here 2 s)", r.end?.timeout === 2, JSON.stringify(r.end));
  await start(templateEnv(CA, 2));
  r = await run("sleep 30");
  check("EX3", "a ca- sandbox asked for nothing gets the default (the smaller of 300 and its maximum, here 2 s)", r.end?.timeout === 2, JSON.stringify(r.end));
  r = await run("sleep 30", WS, 1);
  check("EX3", "a ca- sandbox asked for less than its maximum gets what it asked", r.end?.timeout === 1, JSON.stringify(r.end));

  // --- EX2: a server in per-agent mode with its environment incomplete doesn't start. ---
  for (const [what, over] of [
    ["a token hash that isn't 64 lower-case hex", { SANDBOX_TOKEN_SHA256: sha(TOKEN).toUpperCase() }],
    ["no sandbox id", { MINDSTONE_SANDBOX_ID: "" }],
    ["an id that isn't a sandbox id", { MINDSTONE_SANDBOX_ID: "default" }],
    ["no credential", { MINDSTONE_SANDBOX_EGRESS_CREDENTIAL: "" }],
  ]) {
    const s = await start({ ...uaEnv, ...over }, { expectExit: true });
    check("EX2", `per-agent mode with ${what} refuses to start`, s.code === 1 && s.log.includes("refusing to start in per-agent mode"), `${s.code} ${s.log.slice(0, 200)}`);
  }

  // --- Shared mode is unchanged: the token file, the gateway in NO_PROXY, no OOM score. ---
  await start({ MINDSTONE_SANDBOX_EGRESS_PROXY: "http://egress:3128" });
  r = await call("/v1/access", { path: WS }, SHARED_TOKEN);
  check("EX2", "shared mode still reads the token file", r.status === 204, `${r.status}`);
  r = await run("printf '%s|%s' \"$HTTP_PROXY\" \"$NO_PROXY\"; echo; cat /proc/self/oom_score_adj", WS, undefined, SHARED_TOKEN);
  check("EX2", "shared mode keeps today's proxy and NO_PROXY, and raises no OOM score", r.out.startsWith("http://egress:3128|gateway,localhost,127.0.0.1\n") && !r.out.endsWith("\n1000\n"), JSON.stringify(r.out));
  r = await run("printf '%s|%s|%s' \"$0\" \"$#\" \"$SHLVL\"", WS, undefined, SHARED_TOKEN);
  check("EX4", "shared mode's command shell is the one the per-agent rows compare with (/bin/bash, 0, 1)", r.out === "/bin/bash|0|1", r.out);

  // --- PJL2: the project folder's identity, checked before every request but /health and /v1/project. ---
  const projectEnv = (expect, dir = PROJECT) => ({
    ...templateEnv(PA, 1800, true),
    SANDBOX_PROJECT_DIR: dir, SANDBOX_SCRATCH_DIR: SCRATCH, SANDBOX_TMP_DIR: TMPD, SANDBOX_MOUNTINFO: MOUNTS, SANDBOX_PROJECT_HOST_DIR: "/srv/project",
    SANDBOX_PROJECT_EXPECT: expect,
  });
  const [dev, ino] = identity(PROJECT).split(":");
  const requests = [
    ["a read of a file in the project", "/v1/read", { path: join(PROJECT, "src/main.py") }],
    ["a read of a file outside the project", "/v1/read", { path: SHARED_FILE }],
    ["a MIME probe", "/v1/mime", { path: join(PROJECT, "src/main.py") }],
    ["an access check for reading", "/v1/access", { path: join(PROJECT, "src") }],
    ["an access check for writing", "/v1/access", { path: join(PROJECT, "src"), write: true }],
    ["a write to /tmp", "/v1/write", { path: join(TMPD, "x.txt"), content: "x" }],
    ["a mkdir in the project", "/v1/mkdir", { path: join(PROJECT, "new") }],
    ["a command whose working folder is /tmp", "/v1/exec", { command: "echo hi", cwd: TMPD }],
    ["a command in the project", "/v1/exec", { command: "ls", cwd: PROJECT }],
  ];
  await start(projectEnv(`native-linux:${dev}:${BigInt(ino) + 1n}`));
  for (const [what, path, body] of requests) {
    r = await call(path, body);
    check("PJL2", `another inode than the host approved: ${what} answers ENOPROJECT`, r.status === 503 && r.json?.code === "ENOPROJECT" && /changed since it was approved/.test(r.json?.error ?? ""), `${r.status} ${r.text.slice(0, 160)}`);
  }
  r = await call("/v1/project", {});
  check("PJL2", "/v1/project still answers, and names the problem", r.status === 200 && /changed since it was approved/.test(r.json?.problem ?? ""), `${r.status} ${r.text.slice(0, 200)}`);
  r = await call("/health", undefined, null, "GET");
  check("PJL2", "/health still answers", r.status === 200, `${r.status}`);
  r = await call("/v1/read", { path: join(PROJECT, "src/main.py") }, OTHER_TOKEN);
  check("PJL2", "a wrong token is still 401, before the folder is looked at", r.status === 401, `${r.status}`);
  await start(projectEnv(`native-linux:${BigInt(dev) + 1n}:${ino}`));
  r = await call("/v1/read", { path: join(PROJECT, "src/main.py") });
  check("PJL2", "another device than the host approved: a read answers ENOPROJECT", r.status === 503 && r.json?.code === "ENOPROJECT", `${r.status}`);
  // Positive control: the folder the host approved lets every one of them through.
  await start(projectEnv(`native-linux:${dev}:${ino}`));
  const passing = [];
  for (const [what, path, body] of requests) {
    r = await call(path, body);
    if (r.status >= 400 || r.json?.code === "ENOPROJECT") passing.push(`${what}: ${r.status} ${r.text.slice(0, 120)}`);
  }
  check("PJL2", "the folder the host approved: every one of them goes through (positive control)", passing.length === 0, passing.join("; "));
  r = await call("/v1/project", {});
  check("PJL2", "the folder the host approved: /v1/project names no problem", r.status === 200 && !("problem" in (r.json ?? {})), r.text.slice(0, 200));
  // A link in the folder's place: the check follows it, and another folder is another identity.
  const LINK = join(WORK, "project-link");
  symlinkSync(PROJECT, LINK);
  await start(projectEnv(`native-linux:${dev}:${ino}`, LINK));
  r = await call("/v1/read", { path: join(LINK, "src/main.py") });
  check("PJL2", "a link to the approved folder is the approved folder", r.status === 200, `${r.status} ${r.text.slice(0, 120)}`);
  unlinkSync(LINK);
  symlinkSync(ELSEWHERE, LINK);
  r = await call("/v1/read", { path: SHARED_FILE });
  check("PJL2", "the link turned to another folder while the server runs: the next request answers ENOPROJECT", r.status === 503 && r.json?.code === "ENOPROJECT", `${r.status}`);
  // A VM-backed engine: the numbers differ by design, and the host's check is the one that runs.
  await start(projectEnv(`vm:${BigInt(dev) + 7n}:${BigInt(ino) + 7n}`));
  r = await call("/v1/read", { path: join(PROJECT, "src/main.py") });
  check("PJL2", "on a VM-backed engine the numbers aren't compared (the host's check runs instead)", r.status === 200, `${r.status}`);
  const bad = await start({ ...projectEnv("linux:1:2") }, { expectExit: true });
  check("PJL2", "a project folder with a malformed identity refuses to start", bad.code === 1 && bad.log.includes("SANDBOX_PROJECT_EXPECT"), `${bad.code} ${bad.log.slice(0, 200)}`);
  const none = await start({ ...projectEnv(""), SANDBOX_PROJECT_EXPECT: "" }, { expectExit: true });
  check("PJL2", "a project folder with no identity refuses to start", none.code === 1 && none.log.includes("SANDBOX_PROJECT_EXPECT"), `${none.code} ${none.log.slice(0, 200)}`);
} catch (error) {
  fail("EX", "the smoke stopped on an error", error.stack);
} finally {
  await stop();
  try { execFileSync("chmod", ["-R", "u+w", WORK]); } catch { /* best effort */ }
  chmodSync(WORK, 0o700);
  rmSync(WORK, { recursive: true, force: true });
}

console.log(`${rows} rows, ${failed} failed`);
if (failed > 0) process.exit(1);
console.log("PASS: the exec server's per-agent mode checks its token by hash, names its sandbox to egress, aims the OOM killer at commands and checks the project folder's identity first (#396)");
