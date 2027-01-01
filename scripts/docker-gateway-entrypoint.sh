#!/usr/bin/env bash
# The gateway container's entrypoint in the Docker stack (deploy/docker/compose.yml, #171).
#
# On every start:
#   1. init-runtime.sh --if-no-config: a first start gets the runtime config
#      with safe defaults (not onboarded); an existing one is left as it is.
#   2. The Console's gateway settings are merged into config.json, keeping
#      everything else: token auth (the token from MINDSTONE_AGENT_GATEWAY_TOKEN,
#      written to secrets/gateway-token, 600), chat completions on, and
#      gateway.admin.tokenSha256 from MINDSTONE_ADMIN_TOKEN_SHA256. `routing` is
#      never touched: onboarding in the Console sets it.
#      The Console's public key for signed identity (#394, docs/gateway/SIGNED_IDENTITY.md):
#      gateway.consoleIdentity.publicKeys from MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS (one or
#      two ed25519:<base64> keys, comma-separated), which the installer writes to gateway.env.
#      Empty: gateway.consoleIdentity is removed (the Console doesn't sign, so nothing would
#      verify). Not in the environment at all: gateway.consoleIdentity is left as it is.
#   3. The gateway runs in the foreground (exec), so the container's restart
#      policy brings it back after a restart from the Console (exit 75).
#
# With arguments, the same setup runs and then the arguments are exec'd instead
# of the gateway (for example `mindstone status`).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/env.sh"

CONFIG_PATH="${MINDSTONE_AGENT_CONFIG:-${MINDSTONE_AGENT_DATA_DIR}/config.json}"
export CONFIG_PATH
# The image puts the data dir beside the runtime dir, not in it; the runtime dir
# (where env.local goes) still has to exist, or `mindstone doctor` fails it.
mkdir -p "${MINDSTONE_AGENT_RUNTIME_DIR}"

"${SCRIPT_DIR}/init-runtime.sh" --if-no-config >/dev/null

# Secrets reach node through the environment only, and are never printed.
umask 077
node - <<'NODE'
const fs = require("fs");
const path = require("path");
const crypto = require("crypto");

const fail = (message) => {
  console.error(`[docker-gateway-entrypoint] ${message}`);
  process.exit(1);
};
const configPath = process.env.CONFIG_PATH;
const token = (process.env.MINDSTONE_AGENT_GATEWAY_TOKEN || "").trim();
const digest = (process.env.MINDSTONE_ADMIN_TOKEN_SHA256 || "").trim().toLowerCase();
const sha256 = (value) => crypto.createHash("sha256").update(value).digest("hex");

if (token.length < 16) fail("MINDSTONE_AGENT_GATEWAY_TOKEN is not set (or shorter than 16 characters): the gateway won't start without token auth. Check gateway.env.");
if (!/^[0-9a-f]{64}$/.test(digest) || digest === sha256("")) fail("MINDSTONE_ADMIN_TOKEN_SHA256 must be the sha256 (64 hex characters) of the admin credential. Check gateway.env.");
if (digest === sha256(token)) fail("the admin credential must differ from the gateway token, or the admin API stays off.");

// The Console's public keys (#394), checked before anything is written. A value that isn't one or two distinct
// ed25519:<base64 of 32 bytes> keys stops the start, and is never shown: it could be the Console's private key.
const consoleKeysVar = process.env.MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS;
let consoleKeys; // undefined: leave the setting as it is; []: remove it; otherwise: set it.
if (consoleKeysVar !== undefined) {
  // Only an empty value means no key. An empty item (a lone comma, spaces only, a trailing comma) is malformed.
  const entries = consoleKeysVar === "" ? [] : consoleKeysVar.split(",").map((entry) => entry.trim());
  const publicKey = (entry) => {
    const match = /^ed25519:([A-Za-z0-9+/]{43}=)$/.exec(entry);
    if (!match) return false;
    const raw = Buffer.from(match[1], "base64");
    return raw.length === 32 && raw.toString("base64") === match[1];
  };
  if (entries.length > 2 || entries.some((entry) => entry === "") || new Set(entries).size !== entries.length || !entries.every(publicKey)) {
    fail("MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS must be one or two different ed25519:<base64> public keys, separated by a comma (its value isn't shown). Check gateway.env: the installer writes it.");
  }
  consoleKeys = entries;
}

let config;
try {
  config = JSON.parse(fs.readFileSync(configPath, "utf8").replace(/^﻿/, ""));
} catch (error) {
  fail(`${configPath} could not be read as JSON (${error.message}); it was left unchanged.`);
}
if (!config || typeof config !== "object" || Array.isArray(config)) fail(`${configPath} is not a JSON object; it was left unchanged.`);

const object = (value) => (value && typeof value === "object" && !Array.isArray(value) ? value : {});
// Whole or not at all: a new temporary file in the same folder as the target (a file reached through a link is
// written at the link's target, so the link stays), flushed to disk, renamed over the target, then the folder flushed.
// The temporary file is removed if anything fails.
const writeAtomic = (file, text, mode) => {
  let target = file;
  try { target = fs.realpathSync(file); } catch { /* no file yet: written where it was named */ }
  const tmp = `${target}.entrypoint.${process.pid}.${crypto.randomBytes(4).toString("hex")}`;
  const fd = fs.openSync(tmp, "wx", mode);
  try {
    try {
      fs.writeFileSync(fd, text);
      fs.fsyncSync(fd);
    } finally {
      fs.closeSync(fd);
    }
    fs.renameSync(tmp, target);
  } catch (error) {
    fs.rmSync(tmp, { force: true });
    throw error;
  }
  try {
    const folder = fs.openSync(path.dirname(target), "r");
    try { fs.fsyncSync(folder); } finally { fs.closeSync(folder); }
  } catch { /* not every platform can flush a folder; the rename has still replaced the file whole */ }
};

// The service token, in a 600 file beside the config (relative paths are
// relative to the config's folder), as the native install keeps it.
const secretsDir = path.join(path.dirname(configPath), "secrets");
fs.mkdirSync(secretsDir, { recursive: true, mode: 0o700 });
fs.chmodSync(secretsDir, 0o700);
const tokenFile = path.join(secretsDir, "gateway-token");
let current;
try { current = fs.readFileSync(tokenFile, "utf8").trim(); } catch { current = undefined; }
if (current !== token) writeAtomic(tokenFile, `${token}\n`, 0o600);
fs.chmodSync(tokenFile, 0o600);

// The sandbox's token (#218), generated once into the volume the sandbox mounts read-only. Used only when
// sandbox.enabled is true. The sandbox reads it through the gateway's group (#613): with a project folder it runs
// as the folder owner's uid, not 1000, and joins this container's gid (compose.yml's group_add), so on every start
// the file is set to 640 and its folder to 750, group the gateway's, existing installs (600 and 700) included.
// (A volume owned by the sandbox's uid can't work: the gateway writes the token, and chmods it, on every start.)
const sandboxTokenFile = (process.env.MINDSTONE_SANDBOX_TOKEN_FILE || "").trim();
if (sandboxTokenFile) {
  try {
    let existing;
    try { existing = fs.readFileSync(sandboxTokenFile, "utf8").trim(); } catch { existing = undefined; }
    const tokenDir = path.dirname(sandboxTokenFile);
    if (!existing || existing.length < 32) {
      fs.mkdirSync(tokenDir, { recursive: true, mode: 0o750 });
      writeAtomic(sandboxTokenFile, `${crypto.randomBytes(32).toString("hex")}\n`, 0o640);
      console.log("[docker-gateway-entrypoint] generated the sandbox token.");
    }
    const gid = process.getgid();
    for (const [target, mode] of [[tokenDir, 0o750], [sandboxTokenFile, 0o640]]) {
      if (fs.statSync(target).gid !== gid) fs.chownSync(target, -1, gid);
      fs.chmodSync(target, mode);
    }
  } catch (error) {
    // Not fatal: the gateway runs without the sandbox, and a turn with sandbox.enabled is refused.
    console.error(`[docker-gateway-entrypoint] could not prepare the sandbox token at ${sandboxTokenFile} (${error.message}); sandbox turns will be refused until it can be written.`);
  }
}

// The sandbox manager's token (#396, per-agent sandboxes), generated once into the volume the manager mounts read-only.
// Set only by compose.agent-sandboxes.yml. The manager reads it through the gateway's group (its group_add), so on every
// start the file is 640 and its folder 750, group the gateway's. Without it the gateway stays out of per-agent mode
// and doctor says why.
const managerTokenFile = (process.env.MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE || "").trim();
if (managerTokenFile) {
  try {
    let existing;
    try { existing = fs.readFileSync(managerTokenFile, "utf8").trim(); } catch { existing = undefined; }
    const tokenDir = path.dirname(managerTokenFile);
    if (!existing || existing.length < 32) {
      fs.mkdirSync(tokenDir, { recursive: true, mode: 0o750 });
      writeAtomic(managerTokenFile, `${crypto.randomBytes(32).toString("hex")}\n`, 0o640);
      console.log("[docker-gateway-entrypoint] generated the sandbox manager's token.");
    }
    const gid = process.getgid();
    for (const [target, mode] of [[tokenDir, 0o750], [managerTokenFile, 0o640]]) {
      if (fs.statSync(target).gid !== gid) fs.chownSync(target, -1, gid);
      fs.chmodSync(target, mode);
    }
  } catch (error) {
    console.error(`[docker-gateway-entrypoint] could not prepare the sandbox manager's token at ${managerTokenFile} (${error.message}); agents' sandboxes won't start until it can be written.`);
  }
}

const before = JSON.stringify(config);
const gateway = object(config.gateway);
const http = object(gateway.http);
gateway.auth = { mode: "token", tokenFile: "secrets/gateway-token" };
gateway.http = { ...http, chatCompletions: { ...object(http.chatCompletions), enabled: true } };
gateway.admin = { ...object(gateway.admin), tokenSha256: digest };
if (consoleKeys !== undefined && consoleKeys.length > 0) gateway.consoleIdentity = { publicKeys: consoleKeys };
else if (consoleKeys !== undefined) delete gateway.consoleIdentity;
config.gateway = gateway;
if (JSON.stringify(config) !== before) {
  const mode = fs.statSync(configPath).mode & 0o777;
  writeAtomic(configPath, `${JSON.stringify(config, null, 2)}\n`, mode);
  console.log("[docker-gateway-entrypoint] Console settings merged into config.json (token auth, chat completions, admin digest, the Console's identity key).");
} else {
  console.log("[docker-gateway-entrypoint] config.json already has the Console settings.");
}
if (consoleKeys !== undefined && consoleKeys.length > 0) {
  const ids = consoleKeys.map((entry) => sha256(Buffer.from(entry.slice("ed25519:".length), "base64")).slice(0, 16));
  console.log(`[docker-gateway-entrypoint] Signed identity: the Console's key id ${ids.join(", ")}.`);
} else if (consoleKeys !== undefined) {
  console.log("[docker-gateway-entrypoint] Signed identity: no Console key (the Console in this stack doesn't sign).");
}
NODE

# The gateway reads its token from the file above; the variable isn't passed on,
# so the agent's own processes don't inherit it.
unset MINDSTONE_AGENT_GATEWAY_TOKEN

cd "${MINDSTONE_AGENT_ROOT}"
if [[ $# -gt 0 ]]; then
  exec "$@"
fi
exec node packages/mindstone-gateway/dist/main.js
