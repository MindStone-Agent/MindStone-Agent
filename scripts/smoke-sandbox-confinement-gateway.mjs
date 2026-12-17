// The gateway's sandbox tools with a project folder (#613), run by scripts/smoke-sandbox-confinement.sh against its
// real exec server. Tool factories stand in for Pi's (vendor/pi coding-agent core/tools): each resolves its path
// against ctx.cwd and calls the sandbox operations, as Pi's do; what is tested is the gateway's wrapping of them.
//   (C1) write, read and edit land in the project through the built gateway code and plain fetch, and a host-side
//        edit is what the next read sees
//   (G1) `~` is /scratch with a project, /workspace without        (G2) every session key, a delegated child's
//        included, works in /workspace/project; the setting comes from the environment only, never the config
//   (G3) the tools are told the folder is the developer's, shared, its .git read-only, and the rest discarded
//   (G4) the confinement's refusal reaches the tool's result word for word
//   (G5) the gateway's view of the project folder (GET /admin/tools/shell's project) names the hook managers the
//        sandbox found in .git/hooks (pre-commit's, put there for this run), as HOOKS_WANT gives them
// Env: PROJECT, SCRATCH, OUTSIDE, TOKEN_FILE, SANDBOX_URL, HOOKS_WANT. Prints "ok:"/"FAIL:" lines, then "gateway legs
// done".
import { readFileSync, writeFileSync, existsSync } from "node:fs";
import { posix } from "node:path";
import { createSandboxToolDefinitions, gatewaySandboxOptions, projectFolderView, SANDBOX_PROJECT_ROOT } from "../packages/mindstone-gateway/dist/index.js";

const { PROJECT, SCRATCH, OUTSIDE, TOKEN_FILE, SANDBOX_URL } = process.env;
let failed = 0;
const check = (name, ok, detail = "") => {
  console.log(`${ok ? "ok" : "FAIL"}: ${name}${ok || !detail ? "" : ` (${detail})`}`);
  if (!ok) failed += 1;
};

const resolveIn = (ctx, path) => (path.startsWith("/") ? path : posix.join(ctx.cwd, path));
const text = (value) => ({ content: [{ type: "text", text: value }] });
const factories = {
  createBashToolDefinition: (_cwd, { operations }) => ({
    name: "bash", description: "Bash.",
    async execute(_id, params, signal, _onUpdate, ctx) {
      const chunks = [];
      const { exitCode } = await operations.exec(params.command, ctx.cwd, { onData: (data) => chunks.push(data), signal });
      return text(`${Buffer.concat(chunks).toString("utf8")}[exit ${exitCode}]`);
    },
  }),
  createReadToolDefinition: (_cwd, { operations }) => ({
    name: "read", description: "Read.",
    async execute(_id, params, _signal, _onUpdate, ctx) {
      const path = resolveIn(ctx, params.path);
      await operations.access(path);
      return text((await operations.readFile(path)).toString("utf8"));
    },
  }),
  createWriteToolDefinition: (_cwd, { operations }) => ({
    name: "write", description: "Write.",
    async execute(_id, params, _signal, _onUpdate, ctx) {
      const path = resolveIn(ctx, params.path);
      await operations.mkdir(posix.dirname(path));
      await operations.writeFile(path, params.content);
      return text(`wrote ${path}`);
    },
  }),
  createEditToolDefinition: (_cwd, { operations }) => ({
    name: "edit", description: "Edit.",
    async execute(_id, params, _signal, _onUpdate, ctx) {
      const path = resolveIn(ctx, params.path);
      await operations.access(path);
      const before = (await operations.readFile(path)).toString("utf8");
      if (!before.includes(params.oldText)) throw new Error(`oldText not found in ${path}`);
      await operations.writeFile(path, before.replace(params.oldText, params.newText));
      return text(`edited ${path}`);
    },
  }),
};
const byName = (defs) => Object.fromEntries(defs.map((definition) => [definition.name, definition]));
const run = async (tool, params) => {
  try {
    const result = await tool.execute("call", params, undefined, undefined, { cwd: "/gateway/own/cwd" });
    return { ok: true, text: result.content.map((part) => part.text).join("") };
  } catch (error) {
    return { ok: false, text: error instanceof Error ? error.message : String(error) };
  }
};

// --- (C1) through the real exec server, with the server's own folders --------------------------------------------
const real = byName(createSandboxToolDefinitions({
  factories,
  sandbox: { url: SANDBOX_URL, tokenFile: TOKEN_FILE, tools: ["read", "bash", "edit", "write"], project: true },
  sessionKey: "agent:default:main",
  fetchImpl: fetch,
  roots: { project: PROJECT, scratch: SCRATCH },
}));
let result = await run(real.write, { path: "src/agent.py", content: "score = 0\n" });
check("(C1) the write tool writes a file in the project, relative to the project", result.ok && readFileSync(`${PROJECT}/src/agent.py`, "utf8") === "score = 0\n", result.text);
result = await run(real.edit, { path: "src/agent.py", oldText: "score = 0", newText: "score = 1" });
check("(C1) the edit tool edits it in place", result.ok && readFileSync(`${PROJECT}/src/agent.py`, "utf8") === "score = 1\n", result.text);
writeFileSync(`${PROJECT}/src/agent.py`, "score = 42  # the developer's edit\n");
result = await run(real.read, { path: "src/agent.py" });
check("(C1) the next read sees the developer's edit on the host", result.ok && result.text.includes("the developer's edit"), result.text);
result = await run(real.bash, { command: "cat src/agent.py && pwd" });
check("(C1) a command runs in the project and sees the same file", result.ok && result.text.includes("the developer's edit") && result.text.includes(PROJECT) && result.text.endsWith("[exit 0]"), result.text);
result = await run(real.write, { path: "~/notes.md", content: "mine\n" });
check("(C1) `~` lands in scratch, not the project", result.ok && existsSync(`${SCRATCH}/notes.md`) && !existsSync(`${PROJECT}/notes.md`), result.text);

// --- (G4) the refusal reaches the tool's result ---------------------------------------------------------------------
result = await run(real.write, { path: "../escape.txt", content: "x" });
check("(G4) a write outside the project fails with the confinement's message", !result.ok && result.text.includes("sandbox confinement: ") && result.text.includes("outside") && !existsSync(`${PROJECT}/../escape.txt`), result.text);
result = await run(real.write, { path: `${PROJECT}/out/planted.txt`, content: "x" });
check("(G4) a write through a link out of the project fails with the confinement's message", !result.ok && result.text.includes("sandbox confinement: ") && !existsSync(`${OUTSIDE}/planted.txt`), result.text);
result = await run(real.edit, { path: ".git/config", oldText: "[core]", newText: "[core]\n\tfsmonitor = x" });
check("(G4) an edit of .git/config fails with the confinement's message", !result.ok && result.text.includes("is inside .git"), result.text);
result = await run(real.write, { path: ".GIT/hooks/pre-commit", content: "#!/bin/sh\n" });
check("(G4) a write to .GIT/hooks fails with the confinement's message", !result.ok && result.text.includes("is inside .git"), result.text);

// --- (G1) (G2) (G3) the container paths, with a fetch that only records ----------------------------------------------
const seen = [];
const recording = async (url, init) => {
  seen.push({ url: String(url), body: JSON.parse(String(init?.body ?? "{}")) });
  if (String(url).endsWith("/v1/read")) return new Response("x", { status: 200 });
  return new Response(null, { status: 204 });
};
const defsFor = (sessionKey, project, extra = {}) => createSandboxToolDefinitions({
  factories,
  sandbox: { url: "http://sandbox.test:8080", tokenFile: TOKEN_FILE, tools: ["read", "bash", "edit", "write"], ...(project ? { project: true } : {}), ...extra },
  sessionKey,
  fetchImpl: recording,
});
const withProject = byName(defsFor("agent:default:main", true, { shareFile: async ({ stream }) => { for await (const _ of stream) { /* drain */ } return { line: "stored", expiresAt: "x" }; } }));
seen.length = 0;
await run(withProject.write, { path: "~/x.txt", content: "x" });
check("(G1) with a project, `~` in a file tool is /scratch", seen.some((call) => call.body.path === "/scratch/x.txt"), JSON.stringify(seen));
seen.length = 0;
await run(withProject.share_file, { path: "~/report.pdf" });
check("(G1) with a project, share_file's `~` is /scratch", seen.some((call) => call.url.endsWith("/v1/read") && call.body.path === "/scratch/report.pdf"), JSON.stringify(seen));
const legacy = byName(defsFor("agent:default:main", false));
seen.length = 0;
await run(legacy.write, { path: "~/x.txt", content: "x" });
check("(G1) without a project, `~` is /workspace as before", seen.some((call) => call.body.path === "/workspace/x.txt"), JSON.stringify(seen));

const keys = ["agent:default:main", "agent:default:openai-user:alice", "agent:default:main:delegate:reviewer:1"];
const folders = keys.map((key) => /Working folder: ([^ ]+)\.$/m.exec(byName(defsFor(key, true)).bash.description)?.[1]);
check("(G2) every session key, a delegated child's included, works in /workspace/project", folders.every((folder) => folder === SANDBOX_PROJECT_ROOT), folders.join(", "));
seen.length = 0;
await run(byName(defsFor(keys[1], true)).write, { path: "level.tscn", content: "x" });
check("(G2) a relative path lands in /workspace/project", seen.some((call) => call.body.path === "/workspace/project/level.tscn"), JSON.stringify(seen));
const legacyFolders = keys.map((key) => /Working folder: ([^ ]+)\.$/m.exec(byName(defsFor(key, false)).bash.description)?.[1]);
check("(G2) without a project each conversation keeps its own folder", new Set(legacyFolders).size === keys.length && legacyFolders.every((folder) => folder?.startsWith("/workspace/") && folder !== SANDBOX_PROJECT_ROOT), legacyFolders.join(", "));
const on = { sandbox: { enabled: true } };
check("(G2) MINDSTONE_PROJECT_DIR in the environment turns project mode on", gatewaySandboxOptions(on, { MINDSTONE_PROJECT_DIR: "/home/dev/game" }).project === true);
check("(G2) without it there is no project, whatever the config says", gatewaySandboxOptions({ ...on, sandbox: { enabled: true, project: true, projectDir: "/x" }, workspace: { root: "/x" } }, {}).project === undefined && gatewaySandboxOptions(on, { MINDSTONE_PROJECT_DIR: "" }).project === undefined);

const note = byName(defsFor("k", true)).write.description;
check("(G3) the tools are told the folder is the developer's, shared by every conversation", note.includes("/workspace/project is the developer's project folder on their own machine, shared by every conversation"), note);
check("(G3) and that .git is read-only, so changes stay uncommitted", note.includes("Its .git is read-only, so leave your changes uncommitted"), note);
check("(G3) and that /scratch and /tmp are discarded on a restart", note.includes("(/scratch, which is also the home folder, and /tmp) is discarded when the sandbox restarts"), note);
check("(G3) and not that files persist per conversation", !note.includes("this conversation's sandbox") && !note.includes("between turns of this conversation"), note);
const egressNote = byName(defsFor("k", true, { egress: { allow: ["pypi.org"] } })).bash.description;
check("(G3) the network sentences stay as they are", egressNote.includes("Its only network access is HTTP and HTTPS, through a proxy, to the domains the owner has approved (now: pypi.org)") && egressNote.includes("developer's project folder"), egressNote);
const legacyNote = byName(defsFor("k", false)).write.description;
check("(G3) without a project the tools are told what they were before", legacyNote.includes("Files persist there between turns of this conversation.") && !legacyNote.includes("developer's project folder"), legacyNote);

// --- (G5) the project view, asked of the same server ------------------------------------------------------------------
// The gateway's own view code, asking the stand-in with plain fetch, as the doctor smoke's legs do (#665): the stack
// fetch keeps to the stack network and refuses a loopback sandbox when this smoke runs in a container (/.dockerenv).
Object.assign(process.env, { MINDSTONE_SANDBOX_TOKEN_FILE: TOKEN_FILE, MINDSTONE_SANDBOX_URL: SANDBOX_URL, MINDSTONE_PROJECT_DIR: "/home/dev/game" });
const view = await projectFolderView({ fetchImpl: fetch });
check("(G5) the gateway's project view names the hook managers the sandbox found", JSON.stringify(view.hookManagers) === process.env.HOOKS_WANT, JSON.stringify(view));

console.log(failed === 0 ? "gateway legs done" : `gateway legs done, ${failed} failed`);
process.exit(failed === 0 ? 0 : 1);
