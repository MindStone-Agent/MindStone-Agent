#!/usr/bin/env bash
# models.json lock smoke (#500, slice 1): one cross-process lock for Pi's isolated models.json, the link refusal in
# every writer, the provider model list state file, and the plain-value rules R1 to R3 and R10.
#
#   T-1.1  two Node processes, each importing core's writer from the built dist, add 50 distinct ids each; all 100
#          are kept, in every one of 20 runs (MODELS_LOCK_RACE_RUNS)
#   T-1.2  a stale lock (a crashed writer's, or a killed holder's) is broken; each writer (upsert, remove, record,
#          restore) waits for a live holder (under the 2 s stale threshold) and writes only after it releases, one
#          check per writer; a lock that can't be had in 5 s gives "models.json is busy; try again" in core, in the
#          CLI setup's message (try again, not "fix or remove that file") and a 409 from each gateway route that
#          writes models.json (the enterprise DELETE, the preset registration, the enterprise registration).
#          Timing. The median and lag checks on the retry are gone: each tuning of their statistics left a blind
#          spot the next crafted retry aimed at. The retry is now checked exactly, and its wiring once on the real
#          clock:
#            retry trace         the lock's wait takes an optional clock and sleep, for tests only; whole waits run
#                                on a fake clock that advances by each sleep, with every sleep recorded, through
#                                withFileLock and withModelsFileLock: every sleep is exactly 5 ms; a fresh holder
#                                makes the waiter give up with FileLockTimeoutError on the first try past 5 s; a
#                                lock older than 2 s by the fake clock is broken on the first try past 2 s; no
#                                holder means no sleep. Any other retry fails it, on every run. It also counts the
#                                clock reads and stops a wait past about twice what a whole wait makes, so a sleep
#                                that bypasses the one passed in fails by name instead of hanging;
#            test-only clock     the scan of the built core, gateway, CLI and pi-adapter checks exactly this: no call
#                                to withFileLock or withModelsFileLock outside the lock's two modules passes a clock
#                                argument, in the call shapes it reads (a direct call by name); those two modules
#                                don't read process.env or globalThis and declare no export let or export var; and
#                                the defaults are Date.now and the module's own sleep;
#            real clock          with the real clock and the lock's own sleep (only a counting `now` that reads
#                                Date.now is passed) and wide bounds, to prove the production wiring: a lock another
#                                process holds 200 ms is taken within 2 s of its release, after at least 10 tries;
#                                a lock that can't be had times out between 4 s and 8 s, after at least 100 tries
#                                (an evenly spaced sleep of at most about 50 ms), using under 0.5 s of CPU (a waiter that spins
#                                uses seconds). It runs in a child killed after 12 s, so a wait that never ends
#                                fails it, and the later checks that would wait on such a lock fail by name instead
#                                of hanging; a child that crashes is reported as a crash.
#          Event-loop latency at the gateway is checked only by these three:
#            no lock held        /health's median during back-to-back admin writes (at least 10, for at least 1 s)
#                                is within 100 ms of its median over 2 s with no writes (a 400 ms block on every
#                                write fails);
#            isolated writes     5 admin writes, each after more than 1.1 s with none; the longest /health time in
#                                each write's window, from its start to 1 s after its answer, past the median before
#                                the first write, has a median under 100 ms (a gateway that blocks 800 ms on the
#                                first write after an idle second, before or just after answering, fails);
#            a busy lock         /health is held no longer than the lock's 5 s wait plus 1 s. Kept as a fixed limit:
#                                a gateway waiting twice the wait is 4 s past it, while a load average near 100
#                                moved this time by 337 ms.
#          The live-holder check at the gateway keeps its correctness (the write waits, answers after the release,
#          and the holder keeps its lock) with no latency limit.
#          Each request goes on a connection of its own, so a kept-alive connection the gateway closed while its
#          loop was blocked can't reset the next request; a request that fails anyway fails its check by name.
#   T-1.3  a linked models.json (and a dangling link) is refused by every writer in core and by each gateway route
#   T-1.4  a models.json that doesn't parse is never rewritten (regression guard)
#   T-1.5  with no agent directory, the first locked write creates it at 0700
#   reset  mindstone reset --keep-pi-auth puts models.json and auth.json back byte for byte at 0600, in a pi-agent
#          made 0700 whichever files were kept; the runtime folder keeps its usual mode
#   S-1..9 the state file: path, round trip, modes, a file that doesn't parse, nothing but its own fields, no
#          "running", ids such as "constructor" find only what was stored, a link is neither read nor written over
#   R1..R3, R10  the plain-value rules. A Console id is visible ASCII only (real Ollama, Hugging Face and LM
#          Studio ids accepted; a variation selector, a combining mark or a space refused). A name (plan 3.1: no
#          control or bidi characters) also refuses the characters that can hide text: control, format,
#          surrogate, private-use and separator characters, default-ignorable code points, U+2800, the Hangul
#          fillers, any space but U+0020, a space at the start or the end or two in a row, a variation selector
#          anywhere but after an emoji, and a joiner anywhere but between two characters that aren't ASCII; each
#          rule a check of its own with named cases (the hidden-text names among them), and accepted names in many
#          scripts (Burmese, Bengali ra with ya-phala among them), emoji sequences and typography
#
# A real gateway (base+150) in a temporary runtime, with a network guard that refuses every address but loopback.
# No model or provider is called. Every check prints PASS or FAIL with its name, and a failing check never stops the
# others, so a run on a base without the lock names each check it fails; the run exits non-zero on any FAIL.
# SKIP_BUILD=1 skips the build (the mutation suite builds first).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The processes listening on a port, through lsof or ss; on a host with neither the smoke stops here, saying so (#705).
source "${SCRIPT_DIR}/lib/port-listeners.sh"
port_listeners_require
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-models-lock-smoke.XXXXXX")"
TEMP_RUNTIME="$(cd "${TEMP_RUNTIME}" && pwd -P)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 150))"
CHECKS="${SCRIPT_DIR}/smoke-models-json-lock-checks.mjs"
# T-1.5 and S-3 check modes; a umask of 077 would hide a directory made without its mode.
umask 022

stop_gateway() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid; fi
  stop_port_listeners "${GATEWAY_PORT}"
}
cleanup() {
  stop_gateway
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export GUARD_LOG="${TEMP_RUNTIME}/guard.log"
export GATEWAY_PORT
export SMOKE_GW_TOKEN="models-lock-smoke-service-token-5001"
export SMOKE_ADMIN_TOKEN="models-lock-smoke-admin-token-5001"
mkdir -p "${PI_CODING_AGENT_DIR}" "${TEMP_RUNTIME}/scratch"
: >"${GUARD_LOG}"
cd "${PROJECT_ROOT}"

echo "== models.json lock smoke test =="
if [[ "${SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

failures=0
# The core checks: T-1.1 to T-1.5, the reset, the state file and the rules.
node "${CHECKS}" unit "${TEMP_RUNTIME}/scratch" || failures=$((failures + 1))

# The network guard: only loopback is reached; any other address is refused and written down.
cat >"${TEMP_RUNTIME}/net-guard.mjs" <<'MJS'
import { appendFileSync } from "node:fs";
import dns from "node:dns";
const loopback = (host) => host === "localhost" || host === "127.0.0.1" || host === "::1" || host === "[::1]";
const note = (what) => appendFileSync(process.env.GUARD_LOG, `${what}\n`);
const realFetch = globalThis.fetch;
globalThis.fetch = async (input, init) => {
  const url = new URL(typeof input === "string" ? input : input instanceof URL ? input.href : input.url);
  if (!loopback(url.hostname)) { note(`fetch ${url.hostname}`); throw new TypeError(`net guard: ${url.hostname} is not loopback`); }
  return realFetch(input, init);
};
const realLookup = dns.lookup;
dns.lookup = function (host, ...rest) {
  if (!loopback(host)) { note(`dns ${host}`); const callback = rest[rest.length - 1]; const error = Object.assign(new Error(`net guard: ${host}`), { code: "ENOTFOUND" }); if (typeof callback === "function") { process.nextTick(callback, error); return; } throw error; }
  return realLookup.call(this, host, ...rest);
};
MJS

python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "token", "tokenEnv": "SMOKE_GW_TOKEN"}
gw["admin"] = {"tokenEnv": "SMOKE_ADMIN_TOKEN"}
c.setdefault("memory", {})["autoRecall"] = False
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# The gateway checks: T-1.2's /health latency and 409s, T-1.3 at the gateway.
NODE_OPTIONS="--import=file://${TEMP_RUNTIME}/net-guard.mjs" ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
up=0
for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && { up=1; break; }; sleep 0.5; done
if [[ "${up}" == "1" ]]; then
  node "${CHECKS}" gateway "${TEMP_RUNTIME}/scratch" || failures=$((failures + 1))
else
  echo "FAIL gateway: the gateway did not start"
  tail -n 20 "${TEMP_RUNTIME}/gateway.log" || true
  failures=$((failures + 1))
fi
stop_gateway
if grep -q "models-lock-smoke-service-token-5001\|models-lock-smoke-admin-token-5001" "${TEMP_RUNTIME}/gateway.log"; then
  echo "FAIL gateway log: it holds a token"
  failures=$((failures + 1))
fi

if [[ "${failures}" -gt 0 ]]; then
  echo "== models.json lock smoke FAILED (${failures} part(s) with a FAIL above) =="
  exit 1
fi
echo "== models.json lock smoke passed =="
