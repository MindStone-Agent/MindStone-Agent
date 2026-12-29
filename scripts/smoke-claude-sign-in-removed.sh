#!/usr/bin/env bash
# Claude subscription sign-in removed (#497). Anthropic's terms don't allow
# third-party apps to offer Claude.ai sign-in, so MindStone no longer offers it:
#   - the setup wizard offers sign-in only for ChatGPT Plus/Pro (openai-codex);
#   - `mindstone auth login anthropic` (and any provider but openai-codex) is refused;
#   - the help lists only openai-codex;
#   - an install that holds a Claude sign-in is warned (doctor, CLI start, gateway
#     start), and the sign-in keeps working: it is never changed or deleted;
#   - an Admin with advanced settings can replace it with an Anthropic API key
#     (POST /admin/auth/anthropic), after the same checks as any key; a refused
#     replace leaves the sign-in byte-identical, and no other OAuth entry can be
#     replaced or removed.
# Every assertion is named and checked; the run reports all failures at the end.
# No live sign-in, no model call, synthetic tokens only.
# Binds gateway port base+100: serialize per smoke protocol.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-claude-sign-in.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 100))"
stop_gateway() { if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid; fi; }
cleanup() { stop_gateway; rm -rf "${TEMP_RUNTIME}"; }
trap cleanup EXIT

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export SIGNIN_SMOKE_TOKEN="claude-sign-in-smoke-service-token"
export SIGNIN_SMOKE_ADMIN_TOKEN="claude-sign-in-smoke-admin-token"
AUTHJSON="${PI_CODING_AGENT_DIR}/auth.json"
CONFIG="${TEMP_RUNTIME}/mindstone/config.json"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
cd "${PROJECT_ROOT}"
echo "== Claude sign-in removed smoke test (#497) =="
# The mutation check builds each mutant itself (SKIP_BUILD=1).
if [[ "${SKIP_BUILD:-0}" != "1" ]]; then npm run build:mindstone >"${TEMP_RUNTIME}/build.log" 2>&1 || { cat "${TEMP_RUNTIME}/build.log" >&2; exit 1; }; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

FAILED=()
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1: $2" >&2; FAILED+=("$1"); }
# check NAME DESCRIPTION -- command...: the command's exit status decides.
check() { local name="$1" why="$2"; shift 3; if "$@"; then pass "${name}"; else fail "${name}" "${why}"; fi; }
contains() { grep -qF -- "$2" <<<"$1"; }
lacks() { ! grep -qiF -- "$2" <<<"$1"; }
cli() { ./scripts/mindstone "$@" </dev/null; }
# Starts the gateway as start-gateway.sh does; extra "NAME=value" words are put back after scripts/env.sh.
start_gateway() {
  local log="$1"; shift
  bash -c 'source scripts/env.sh; for kv in "$@"; do export "$kv"; done; exec node packages/mindstone-gateway/dist/main.js' _ "$@" >"${log}" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -sf "${BASE}/health" >/dev/null 2>&1 || { cat "${log}" >&2; echo "the gateway did not start" >&2; exit 1; }
  sleep 0.5
}
entry() { node -e 'let a={};try{a=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"))}catch{};const e=a[process.argv[2]];console.log(e?JSON.stringify(e):"none")' "${AUTHJSON}" "$1"; }
put_entry() { node -e 'const fs=require("fs");const f=process.argv[1];let a={};try{a=JSON.parse(fs.readFileSync(f,"utf8"))}catch{};a[process.argv[2]]=JSON.parse(process.argv[3]);fs.writeFileSync(f,JSON.stringify(a,null,2),{mode:0o600})' "${AUTHJSON}" "$1" "$2"; }

# 1. The setup wizard (#497, Done when 1 and 3): sign-in only for openai-codex.
WIZARD_OUT="$(MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" MINDSTONE_AGENT_CONFIG="${TEMP_RUNTIME}/wizard-config.json" npx tsx <<'TS' 2>&1 || true
import { runMindStoneOnboardingWizard, type MindStonePrompter, type MindStoneSelectOption } from "./packages/mindstone-core/src/index.ts";

type Seen = { connect?: Array<{ value: string; hint?: string }>; providers?: Array<{ value: string; hint?: string }> };
async function run(providerId: string, name: string, modelId: string): Promise<Seen> {
  const seen: Seen = {};
  const selects = ["software_engineering_partner", "balanced", "direct", "act_directly", "standard", "propose_checkpoint_memories", "none", "defer", "quickstart", "connect", `provider:${providerId}`, "skip", `model:${modelId}`];
  const texts = ["Smoke work.", "smoke goal", "smoke preference"];
  const confirms = [true, true, true];
  const prompter: MindStonePrompter = {
    intro: async () => undefined,
    outro: async () => undefined,
    note: async () => undefined,
    confirm: async () => confirms.shift() ?? false,
    select: async <T extends string>({ message, options }: { message: string; options: Array<MindStoneSelectOption<T>>; initialValue?: T }): Promise<T> => {
      if (message.startsWith("How do you want to connect")) seen.connect = options.map((o) => ({ value: o.value, hint: o.hint }));
      if (options.some((o) => String(o.value).startsWith("provider:"))) seen.providers = options.map((o) => ({ value: o.value, hint: o.hint }));
      const next = selects.shift();
      const found = options.find((option) => option.value === next);
      if (!found) throw new Error(`Selection not available for ${message}: ${next}; available=${options.map((option) => option.value).join(",")}`);
      return found.value;
    },
    text: async () => texts.shift() ?? "",
  };
  await runMindStoneOnboardingWizard(prompter, {
    configPath: process.env.MINDSTONE_AGENT_CONFIG!,
    showHeader: false,
    availableProviders: [{ id: providerId, name, authStatus: { configured: false, source: "missing", label: "not connected" }, modelCount: 1, availableModelCount: 0 }],
    availableModels: [{ id: modelId, name: modelId, provider: providerId, contextWindowTokens: 200000, maxOutputTokens: 8000 }],
    setupProviderAuth: async () => undefined,
  });
  return seen;
}
const say = (name: string, ok: boolean, detail: unknown) => console.log(`${ok ? "WIZARD-PASS" : "WIZARD-FAIL"} ${name}${ok ? "" : ` ${JSON.stringify(detail)}`}`);
const anthropic = await run("anthropic", "Anthropic", "anthropic/claude-sonnet-4-5");
say("wizard.anthropic.noSignIn", !!anthropic.connect && !anthropic.connect.some((o) => o.value === "login"), anthropic.connect);
const anthropicHints = JSON.stringify(anthropic.providers ?? []);
say("wizard.anthropic.providerHint", !!anthropic.providers && !/claude subscription|oauth/i.test(anthropicHints), anthropic.providers);
const copilot = await run("github-copilot", "GitHub Copilot", "github-copilot/gpt-5.5");
say("wizard.copilot.noSignIn", !!copilot.connect && !copilot.connect.some((o) => o.value === "login"), copilot.connect);
const codex = await run("openai-codex", "OpenAI Codex", "openai-codex/gpt-5.5");
const codexLogin = codex.connect?.find((o) => o.value === "login");
say("wizard.codex.signIn", !!codexLogin, codex.connect);
say("wizard.codex.hintNoClaude", !!codexLogin && !/claude|pro\/max|copilot/i.test(codexLogin.hint ?? ""), codexLogin);
TS
)"
echo "${WIZARD_OUT}" | grep -E '^WIZARD-(PASS|FAIL)' >/dev/null || { echo "${WIZARD_OUT}" >&2; }
for name in wizard.anthropic.noSignIn wizard.anthropic.providerHint wizard.copilot.noSignIn wizard.codex.signIn wizard.codex.hintNoClaude; do
  if grep -qx "WIZARD-PASS ${name}" <<<"${WIZARD_OUT}"; then pass "${name}"; else fail "${name}" "$(grep -F "${name}" <<<"${WIZARD_OUT}" || echo "the wizard run did not reach it")"; fi
done

# 2. `mindstone auth login`: refused with the advice, nothing written; openai-codex still works.
ADVICE="Use an Anthropic API key, Amazon Bedrock, Google Vertex AI or Microsoft Foundry instead."
REASON="Anthropic's terms don't allow third-party apps to offer Claude.ai sign-in"
rm -f "${AUTHJSON}"
set +e
out="$(cli auth login anthropic 2>&1)"; status=$?
set -e
check cli.refuse.anthropic "auth login anthropic must fail with the reason and the advice: ${out}" -- bash -c '[[ $0 -ne 0 ]] && grep -qF -- "$1" <<<"$3" && grep -qF -- "$2" <<<"$3"' "${status}" "${REASON}" "${ADVICE}" "${out}"
set +e
out="$(cli auth login anthropic --dry-run 2>&1)"; status=$?
set -e
check cli.refuse.anthropicDryRun "auth login anthropic --dry-run must be refused too: ${out}" -- bash -c '[[ $0 -ne 0 ]] && grep -qF -- "$1" <<<"$2"' "${status}" "${ADVICE}" "${out}"
set +e
out="$(cli auth login github-copilot --dry-run 2>&1)"; status=$?
set -e
check cli.refuse.copilot "auth login github-copilot must be refused until its terms are checked: ${out}" -- bash -c '[[ $0 -ne 0 ]] && grep -qF -- "until its terms are checked" <<<"$1"' "${status}" "${out}"
set +e
out="$(cli auth login Anthropic --dry-run 2>&1)"; status=$?
set -e
check cli.refuse.anthropicMixedCase "auth login Anthropic (any case) must get the Anthropic reason and advice: ${out}" -- bash -c '[[ $0 -ne 0 ]] && grep -qF -- "$1" <<<"$2"' "${status}" "${REASON}" "${out}"

# 2b. The wizard's key options (the CLI's own setupProviderAuth, as onboard and config call it): a Claude
# sign-in token as an API key, or ANTHROPIC_OAUTH_TOKEN as a key's variable, is refused, before --dry-run
# too, and nothing is written; an ordinary Anthropic API key is still stored.
WIZKEY_OUT="$(MY_CLAUDE_497="sk-ant-oat01-ENVVALUE-SENTINEL-497" ORDINARY_KEY_497="sk-ant-api03-ORDINARY-SENTINEL-497" node --input-type=module -e '
const { setupProviderAuth } = await import("./packages/mindstone-cli/dist/provider-auth.js");
const fs = await import("node:fs");
const auth = process.env.PI_CODING_AGENT_DIR + "/auth.json";
const prompter = { note: async () => {}, close() {} };
const outcome = async (request, dryRun) => { try { await setupProviderAuth(prompter, request, { dryRun }); return "stored"; } catch (error) { return "refused: " + error.message; } };
const say = (name, ok, detail) => console.log(`${ok ? "WIZKEY-PASS" : "WIZKEY-FAIL"} ${name}${ok ? "" : " " + JSON.stringify(detail)}`);
const token = "sk-ant-oat01-WIZARD-SENTINEL-497";
const advice = "Use an Anthropic API key, Amazon Bedrock, Google Vertex AI or Microsoft Foundry instead.";
const refusedToken = [await outcome({ providerId: "anthropic", mode: "api_key", apiKey: token }, false), await outcome({ providerId: "openrouter", mode: "api_key", apiKey: token }, true)];
say("wizardKey.refuse.token", refusedToken.every((r) => r.startsWith("refused: That is an Anthropic sign-in (OAuth) token") && r.includes(advice)) && !fs.existsSync(auth), refusedToken.map((r) => r.slice(0, 60)));
say("wizardKey.refuse.tokenNoValue", refusedToken.every((r) => !r.includes("WIZARD-SENTINEL")), "the refusal quoted the token");
const refusedEnv = [await outcome({ providerId: "anthropic", mode: "env", envVar: "ANTHROPIC_OAUTH_TOKEN" }, false), await outcome({ providerId: "anthropic", mode: "env", envVar: " ANTHROPIC_OAUTH_TOKEN " }, true)];
say("wizardKey.refuse.envName", refusedEnv.every((r) => r.startsWith("refused: ANTHROPIC_OAUTH_TOKEN holds a Claude sign-in token") && r.includes(advice)) && !fs.existsSync(auth), refusedEnv.map((r) => r.slice(0, 60)));
const refusedValue = [await outcome({ providerId: "anthropic", mode: "env", envVar: "MY_CLAUDE_497" }, false), await outcome({ providerId: "openrouter", mode: "env", envVar: "MY_CLAUDE_497" }, true)];
say("wizardKey.refuse.envValue", refusedValue.every((r) => r.startsWith("refused: MY_CLAUDE_497 holds a Claude sign-in token") && r.includes(advice) && !r.includes("ENVVALUE-SENTINEL")) && !fs.existsSync(auth), refusedValue.map((r) => r.slice(0, 60)));
const badNames = [await outcome({ providerId: "anthropic", mode: "env", envVar: "X$ANTHROPIC_OAUTH_TOKEN" }, false), await outcome({ providerId: "anthropic", mode: "env", envVar: "${ANTHROPIC_OAUTH_TOKEN}" }, true), await outcome({ providerId: "anthropic", mode: "env", envVar: "TWO WORDS" }, true)];
say("wizardKey.refuse.badName", badNames.every((r) => r === "refused: Enter one environment variable name (letters, digits and _).") && !fs.existsSync(auth), badNames.map((r) => r.slice(0, 60)));
const allowed = [await outcome({ providerId: "anthropic", mode: "api_key", apiKey: "sk-ant-api03-ORDINARY-SENTINEL-497" }, true), await outcome({ providerId: "anthropic", mode: "env", envVar: "ANTHROPIC_API_KEY" }, true), await outcome({ providerId: "anthropic", mode: "env", envVar: "ORDINARY_KEY_497" }, true)];
say("wizardKey.allowsApiKey", allowed.every((r) => r === "stored"), allowed.map((r) => r.slice(0, 60)));
' 2>&1 || true)"
for name in wizardKey.refuse.token wizardKey.refuse.tokenNoValue wizardKey.refuse.envName wizardKey.refuse.envValue wizardKey.refuse.badName wizardKey.allowsApiKey; do
  if grep -qx "WIZKEY-PASS ${name}" <<<"${WIZKEY_OUT}"; then pass "${name}"; else fail "${name}" "$(grep -F "${name}" <<<"${WIZKEY_OUT}" || echo "${WIZKEY_OUT}" | tail -3)"; fi
done
check cli.refuse.nothingWritten "a refused sign-in must not create auth.json" -- test ! -e "${AUTHJSON}"
# A pasted key is stored escaped, as POST /admin/auth stores one: a leading "!" or a "$NAME" in it stays literal when
# Pi reads it (no command, no variable). The sentinels are a command name that doesn't exist and a variable whose value
# must never appear.
WIZESC_OUT="$(WIZ_ENV_497="ENV-READ-SENTINEL-497" node --input-type=module -e '
const { setupProviderAuth } = await import("./packages/mindstone-cli/dist/provider-auth.js");
const { resolveConfigValue } = await import("./vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js");
const fs = await import("node:fs");
const auth = process.env.PI_CODING_AGENT_DIR + "/auth.json";
const prompter = { note: async () => {}, close() {} };
await setupProviderAuth(prompter, { providerId: "openrouter", mode: "api_key", apiKey: "!wizard-bang-sentinel-497" });
await setupProviderAuth(prompter, { providerId: "groq", mode: "api_key", apiKey: "pre$WIZ_ENV_497post" });
const stored = JSON.parse(fs.readFileSync(auth, "utf8"));
const bang = stored.openrouter.key, dollar = stored.groq.key;
const bangOk = bang === "$!wizard-bang-sentinel-497" && resolveConfigValue(bang) === "!wizard-bang-sentinel-497";
const dollarOk = dollar === "pre$$WIZ_ENV_497post" && resolveConfigValue(dollar) === "pre$WIZ_ENV_497post";
console.log(bangOk ? "WIZESC-PASS wizardKey.escapesBang" : "WIZESC-FAIL wizardKey.escapesBang " + JSON.stringify(bang));
console.log(dollarOk ? "WIZESC-PASS wizardKey.escapesDollar" : "WIZESC-FAIL wizardKey.escapesDollar " + JSON.stringify(dollar));
' 2>&1 || true)"
rm -f "${AUTHJSON}"
for name in wizardKey.escapesBang wizardKey.escapesDollar; do
  if grep -qx "WIZESC-PASS ${name}" <<<"${WIZESC_OUT}"; then pass "${name}"; else fail "${name}" "$(grep -F "${name}" <<<"${WIZESC_OUT}" || echo "${WIZESC_OUT}" | tail -3)"; fi
done
check wizardKey.escapesNoEnvRead "a stored pasted key read the variable it named" -- lacks "${WIZESC_OUT}" "ENV-READ-SENTINEL-497"
set +e
out="$(cli auth login openai-codex --dry-run 2>&1)"; status=$?
set -e
check cli.codex.dryRun "auth login openai-codex --dry-run must still start the embedded sign-in: ${out}" -- bash -c '[[ $0 -eq 0 ]] && grep -qF -- "MindStone would start embedded subscription/OAuth login for openai-codex" <<<"$1"' "${status}" "${out}"

# 3. Help: no `auth login anthropic`; the usage names openai-codex.
auth_help="$(cli auth --help 2>&1)"
check help.auth.noAnthropic "auth --help still lists auth login anthropic" -- lacks "${auth_help}" "auth login anthropic"
check help.auth.codexOnly "auth --help must say only ChatGPT Plus/Pro sign-in is offered" -- contains "${auth_help}" "Only ChatGPT Plus/Pro sign-in (openai-codex) is offered"
check docs.installNoPiAgent "install.sh must point at mindstone auth login openai-codex, not scripts/pi-agent" -- bash -c '! grep -qF "scripts/pi-agent" install.sh && grep -qF "auth login openai-codex" install.sh'
main_help="$(cli help 2>&1)"
check help.main.codexOnly "mindstone help must name auth login openai-codex, not <provider>" -- bash -c 'grep -qF -- "mindstone auth login openai-codex" <<<"$0" && ! grep -qF -- "auth login <provider>" <<<"$0"' "${main_help}"

# 4. Doctor without a Claude sign-in: no warning (control).
doctor_out="$(cli doctor 2>&1 || true)"
check control.doctor.noWarnWithoutSignIn "doctor warned without a Claude sign-in" -- lacks "${doctor_out}" "provider.anthropicSignIn"
check control.doctor.noEnvWarnWithoutVar "doctor warned about ANTHROPIC_OAUTH_TOKEN without it" -- lacks "${doctor_out}" "provider.anthropicSignInEnv"

# 4b. ANTHROPIC_OAUTH_TOKEN in the environment: a presence warning, the value never shown.
# (scripts/env.sh drops host provider variables; the sentinel is put back after it, alone.)
ENV_SENTINEL="sk-ant-oat01-ENV-SENTINEL-497"
env_doctor="$(ENV_SENTINEL="${ENV_SENTINEL}" bash -c 'source scripts/env.sh; export ANTHROPIC_OAUTH_TOKEN="${ENV_SENTINEL}"; exec node packages/mindstone-cli/dist/index.js doctor' </dev/null 2>&1 || true)"
check doctor.envWarn "doctor must warn when ANTHROPIC_OAUTH_TOKEN is set (nothing stored: it keeps working)" -- bash -c 'grep -qF -- "provider.anthropicSignInEnv" <<<"$0" && grep -qF -- "ANTHROPIC_OAUTH_TOKEN is set in this environment" <<<"$0" && grep -qF -- "It keeps working until you remove the variable" <<<"$0"' "${env_doctor}"
check doctor.envNoValue "doctor printed ANTHROPIC_OAUTH_TOKEN's value" -- lacks "${env_doctor}" "ENV-SENTINEL-497"
# From the runtime's env.local (loaded after scripts/env.sh drops host provider variables): warned too.
printf 'export ANTHROPIC_OAUTH_TOKEN=sk-ant-oat01-ENVLOCAL-SENTINEL-497\n' > "${TEMP_RUNTIME}/env.local"
envlocal_doctor="$(cli doctor 2>&1 || true)"
rm -f "${TEMP_RUNTIME}/env.local"
check doctor.envLocalWarn "doctor must warn when env.local sets ANTHROPIC_OAUTH_TOKEN" -- contains "${envlocal_doctor}" "provider.anthropicSignInEnv"
check doctor.envLocalNoValue "doctor printed env.local's ANTHROPIC_OAUTH_TOKEN value" -- lacks "${envlocal_doctor}" "ENVLOCAL-SENTINEL-497"
# The npm/launchd entry (bin/mindstone.js) drops it from the inherited environment, as scripts/env.sh does.
bin_doctor="$(ANTHROPIC_OAUTH_TOKEN="${ENV_SENTINEL}" node packages/mindstone-cli/bin/mindstone.js doctor </dev/null 2>&1 || true)"
check bin.scrubsSignInToken "bin/mindstone.js kept an inherited ANTHROPIC_OAUTH_TOKEN" -- bash -c 'grep -qF "MindStone-Agent doctor" <<<"$0" && ! grep -qF "provider.anthropicSignInEnv" <<<"$0"' "${bin_doctor}"

# 4c. A Claude sign-in token stored as the Anthropic API key (before #497): warned (doctor, CLI start,
# gateway start), never shown; an ordinary Anthropic API key raises no warning.
put_entry anthropic '{"type":"api_key","key":"sk-ant-oat01-ASKEY-SENTINEL-497"}'
askey_doctor="$(cli doctor 2>&1 || true)"
check asKey.doctor.warn "doctor must warn (level warn) about a sign-in token stored as an API key" -- bash -c 'grep -qF "! [warn] provider.anthropicSignInAsKey:" <<<"$0" && grep -qF "An Anthropic sign-in token is stored as an API key" <<<"$0"' "${askey_doctor}"
set +e
askey_chat="$(cli chat --once "hello" 2>&1 >/dev/null)"
set -e
check asKey.chatStart.warn "mindstone chat must warn about a sign-in token stored as an API key: ${askey_chat}" -- contains "${askey_chat}" "WARNING: An Anthropic sign-in token is stored as an API key."
start_gateway "${TEMP_RUNTIME}/gateway-askey.log"
stop_gateway
check asKey.gateway.warn "the gateway's startup log must warn about a sign-in token stored as an API key" -- grep -qF "[mindstone] WARNING: An Anthropic sign-in token is stored as an API key." "${TEMP_RUNTIME}/gateway-askey.log"
check asKey.noValue "a warning showed part of the stored token" -- bash -c '! grep -qF "ASKEY-SENTINEL" <<<"$0$1" && ! grep -qF "ASKEY-SENTINEL" "$2"' "${askey_doctor}" "${askey_chat}" "${TEMP_RUNTIME}/gateway-askey.log"
put_entry anthropic '{"type":"api_key","key":"$ANTHROPIC_OAUTH_TOKEN"}'
askey_ref="$(cli doctor 2>&1 || true)"
check asKey.envRef.warn "doctor must warn about an Anthropic key stored as a reference to ANTHROPIC_OAUTH_TOKEN" -- contains "${askey_ref}" "provider.anthropicSignInAsKey"
put_entry anthropic '{"type":"api_key","key":"Bearer sk-ant-oat01-PREFIXED-SENTINEL-497"}'
askey_contains="$(cli doctor 2>&1 || true)"
check asKey.containsWarn "doctor must warn when the stored key contains a sign-in token anywhere (Pi's own test)" -- bash -c 'grep -qF "provider.anthropicSignInAsKey" <<<"$0" && ! grep -qF "PREFIXED-SENTINEL" <<<"$0"' "${askey_contains}"
put_entry anthropic '{"type":"api_key","key":"$MY_CLAUDE_497"}'
askey_varref="$(MY_CLAUDE_497="sk-ant-oat01-VARREF-SENTINEL-497" ./scripts/mindstone doctor </dev/null 2>&1 || true)"
check asKey.varRef.warn "doctor must warn when the stored key references a variable holding a sign-in token, never showing it" -- bash -c 'grep -qF "provider.anthropicSignInAsKey" <<<"$0" && ! grep -qF "VARREF-SENTINEL" <<<"$0"' "${askey_varref}"
askey_varref_ok="$(MY_CLAUDE_497="sk-ant-api03-VARREF-ORDINARY-SENTINEL-497" ./scripts/mindstone doctor </dev/null 2>&1 || true)"
check asKey.varRef.noWarnOnApiKey "a stored reference to an ordinary API key raised a sign-in warning" -- lacks "${askey_varref_ok}" "provider.anthropicSignInAsKey"
put_entry anthropic '{"type":"api_key","key":"sk-ant-api03-REALSHAPED-SENTINEL-497"}'
apikey_doctor="$(cli doctor 2>&1 || true)"
set +e
apikey_chat="$(cli chat --once "hello" 2>&1 >/dev/null)"
set -e
check asKey.noWarnOnApiKey "an ordinary Anthropic API key (sk-ant-api03-...) raised a sign-in warning" -- bash -c '! grep -qF "provider.anthropicSignIn" <<<"$0" && ! grep -qF "WARNING:" <<<"$1"' "${apikey_doctor}" "${apikey_chat}"

# 4c2. A stored Anthropic key that resolves to nothing (an unset variable, or empty): Pi uses no stored key and reads
# the environment as if nothing were stored, so ANTHROPIC_OAUTH_TOKEN is used and doctor names only the variable.
for unresolved_case in ref empty; do
  if [[ "${unresolved_case}" == ref ]]; then put_entry anthropic '{"type":"api_key","key":"$UNSET_VAR_497"}'; what="refers to UNSET_VAR_497, which isn't set"; else put_entry anthropic '{"type":"api_key","key":""}'; what="The stored Anthropic API key is empty"; fi
  unresolved_doctor="$(ENV_SENTINEL="${ENV_SENTINEL}" bash -c 'source scripts/env.sh; export ANTHROPIC_OAUTH_TOKEN="${ENV_SENTINEL}"; exec node packages/mindstone-cli/dist/index.js doctor' </dev/null 2>&1 || true)"
  check "unresolved.${unresolved_case}.doctor" "doctor must report a stored Anthropic key that resolves to nothing, naming only the variable" -- bash -c 'grep -qF "! [warn] provider.anthropicKeyUnresolved:" <<<"$0" && grep -qF "$1" <<<"$0" && ! grep -qF "SENTINEL-497" <<<"$0"' "${unresolved_doctor}" "${what}"
  check "unresolved.${unresolved_case}.envUsed" "with a stored key that resolves to nothing, ANTHROPIC_OAUTH_TOKEN is used: doctor must say it keeps working" -- bash -c 'grep -qF "It keeps working until you remove the variable" <<<"$0" && ! grep -qF "takes over, so it is no longer used" <<<"$0"' "${unresolved_doctor}"
done
# A "!command" key counts as taking over (the gateway refuses the provider by default; allowed, Pi runs the command):
# the env token is reported as no longer used, and doctor doesn't call the key unresolved. The command doesn't exist.
put_entry anthropic '{"type":"api_key","key":"!wizard-bang-sentinel-497"}'
bang_doctor="$(ENV_SENTINEL="${ENV_SENTINEL}" bash -c 'source scripts/env.sh; export ANTHROPIC_OAUTH_TOKEN="${ENV_SENTINEL}"; exec node packages/mindstone-cli/dist/index.js doctor' </dev/null 2>&1 || true)"
check unresolved.bang.takesOver "a stored !command key must count as taking over: env token no longer used, no unresolved-key line" -- bash -c 'grep -qF "takes over, so it is no longer used" <<<"$0" && ! grep -qF "provider.anthropicKeyUnresolved" <<<"$0" && ! grep -qF "SENTINEL-497" <<<"$0"' "${bang_doctor}"
put_entry anthropic '{"type":"api_key","key":"$UNSET_VAR_497"}'
start_gateway "${TEMP_RUNTIME}/gateway-unresolved.log" "ANTHROPIC_OAUTH_TOKEN=${ENV_SENTINEL}"
stop_gateway
check unresolved.gateway.envUsed "with a stored key that resolves to nothing, the startup warning must say ANTHROPIC_OAUTH_TOKEN keeps working" -- bash -c 'grep -qF "ANTHROPIC_OAUTH_TOKEN is set in this environment" "$0" && grep -qF "It keeps working until you remove the variable" "$0" && ! grep -qF "no longer used" "$0" && ! grep -qF "SENTINEL-497" "$0"' "${TEMP_RUNTIME}/gateway-unresolved.log"

# 4d. routing.pi.agentDir names another directory: its auth.json is the one checked.
mkdir -p "${TEMP_RUNTIME}/custom-agent"
printf '{"anthropic":{"type":"oauth","access":"CUSTOM-OAUTH-SENTINEL-497","refresh":"r","expires":4102444800000}}\n' > "${TEMP_RUNTIME}/custom-agent/auth.json"
node -e 'const fs=require("fs");const p=process.argv[1];const c=JSON.parse(fs.readFileSync(p,"utf8"));c.routing={...(c.routing||{}),pi:{...((c.routing||{}).pi||{}),agentDir:process.argv[2]}};fs.writeFileSync(p,JSON.stringify(c,null,2)+"\n")' "${CONFIG}" "${TEMP_RUNTIME}/custom-agent"
agentdir_doctor="$(cli doctor 2>&1 || true)"
set +e
agentdir_chat="$(cli chat --once "hello" 2>&1 >/dev/null)"
set -e
node -e 'const fs=require("fs");const p=process.argv[1];const c=JSON.parse(fs.readFileSync(p,"utf8"));delete c.routing.pi.agentDir;if(!Object.keys(c.routing.pi).length)delete c.routing.pi;fs.writeFileSync(p,JSON.stringify(c,null,2)+"\n")' "${CONFIG}"
check agentDir.doctor.warn "doctor must check the auth.json in routing.pi.agentDir" -- contains "${agentdir_doctor}" "! [warn] provider.anthropicSignIn:"
check agentDir.chatStart.warn "mindstone chat must check the auth.json in routing.pi.agentDir: ${agentdir_chat}" -- contains "${agentdir_chat}" "WARNING: This install holds a Claude subscription (Claude Pro/Max) sign-in."

# 5. An install that holds a Claude sign-in: warned everywhere, the sign-in untouched.
SIGNIN='{"type":"oauth","access":"OAUTH-SENTINEL-497","refresh":"REFRESH-SENTINEL-497","expires":4102444800000}'
put_entry anthropic "${SIGNIN}"
put_entry xai '{"type":"oauth","access":"XAI-OAUTH-SENTINEL-497","refresh":"r","expires":4102444800000}'
sig_before="$(entry anthropic)"
WARNING="MindStone no longer offers that sign-in: Anthropic's terms don't allow third-party apps to offer Claude.ai sign-in."
doctor_out="$(cli doctor 2>&1 || true)"
check doctor.warn "doctor must warn about a stored Claude sign-in" -- bash -c 'grep -qF -- "provider.anthropicSignIn" <<<"$0" && grep -qF -- "$1" <<<"$0" && grep -qF -- "It keeps working until you replace it" <<<"$0"' "${doctor_out}" "${WARNING}"
check doctor.noToken "doctor printed a token" -- lacks "${doctor_out}" "SENTINEL-497"
check doctor.warnLevel "doctor must report the stored sign-in at level warn" -- contains "${doctor_out}" "! [warn] provider.anthropicSignIn:"
set +e
tui_err="$(cli tui 2>&1 >/dev/null)"
set -e
check cli.tuiStart.warn "mindstone tui must warn on start (stderr): ${tui_err}" -- contains "${tui_err}" "WARNING: This install holds a Claude subscription (Claude Pro/Max) sign-in."
set +e
chat_err="$(cli chat --once "hello" 2>&1 >/dev/null)"
set -e
check cli.chatStart.warn "mindstone chat must warn on start (stderr): ${chat_err}" -- contains "${chat_err}" "WARNING: This install holds a Claude subscription (Claude Pro/Max) sign-in."
check cli.chatStart.noToken "the CLI start warning printed a token" -- lacks "${chat_err}" "SENTINEL-497"

# 6. The gateway: startup warning, then the Admin's replace path.
node -e '
const fs=require("fs"); const p=process.argv[1]; const c=JSON.parse(fs.readFileSync(p,"utf8"));
c.gateway={...(c.gateway||{}), auth:{mode:"token", tokenEnv:"SIGNIN_SMOKE_TOKEN"}, admin:{tokenEnv:"SIGNIN_SMOKE_ADMIN_TOKEN"}};
fs.writeFileSync(p, JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
# Started as start-gateway.sh does, with the env sentinel put back after scripts/env.sh.
start_gateway "${TEMP_RUNTIME}/gateway.log" "ANTHROPIC_OAUTH_TOKEN=${ENV_SENTINEL}"
check gateway.startup.warn "the gateway's startup log must warn: $(tail -5 "${TEMP_RUNTIME}/gateway.log")" -- grep -qF "[mindstone] WARNING: This install holds a Claude subscription (Claude Pro/Max) sign-in." "${TEMP_RUNTIME}/gateway.log"
check gateway.startup.noToken "the gateway's startup log printed a token" -- bash -c '! grep -qF "SENTINEL-497" "$0"' "${TEMP_RUNTIME}/gateway.log"
check gateway.startup.envWarn "the gateway's startup log must warn when ANTHROPIC_OAUTH_TOKEN is set" -- grep -qF "[mindstone] WARNING: ANTHROPIC_OAUTH_TOKEN is set in this environment" "${TEMP_RUNTIME}/gateway.log"
check gateway.startup.envUnused "with an Anthropic entry stored, the startup warning must say the variable is no longer used" -- grep -qF "takes over, so it is no longer used" "${TEMP_RUNTIME}/gateway.log"
check signIn.untouchedByWarnings "warnings changed the stored sign-in" -- test "$(entry anthropic)" == "${sig_before}"

BODY="${TEMP_RUNTIME}/body.json"
AUDIT="${TEMP_RUNTIME}/mindstone/admin/audit.jsonl"
PERMS="${TEMP_RUNTIME}/mindstone/admin/permissions.json"
ADMIN=(-H "Authorization: Bearer ${SIGNIN_SMOKE_TOKEN}" -H "x-mindstone-admin-token: ${SIGNIN_SMOKE_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
post() { curl -s -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" -d "$2" "${BASE}$1"; }
del() { curl -s -o "${BODY}" -w '%{http_code}' -X DELETE "${ADMIN[@]}" "${BASE}$1"; }
get() { curl -s -o "${BODY}" -w '%{http_code}' "${ADMIN[@]}" "${BASE}$1"; }
KEY="sk-ant-api03-REPLACEMENT-SENTINEL-497"
[[ "$(post /admin/secrets/anth497.secret "{\"value\":\"${KEY}\",\"owner\":\"provider:anthropic\"}")" == 200 ]] || { echo "storing the replacement key failed: $(cat "${BODY}")" >&2; exit 1; }
# The same key as xai's own (a stored secret is used only by its owner: the stored secret ownership rule).
[[ "$(post /admin/secrets/anth497-xai.secret "{\"value\":\"${KEY}\",\"owner\":\"provider:xai\"}")" == 200 ]] || { echo "storing xai's copy failed: $(cat "${BODY}")" >&2; exit 1; }
[[ "$(post /admin/secrets/svc497.secret "{\"value\":\"${SIGNIN_SMOKE_TOKEN}\",\"owner\":\"provider:anthropic\"}")" == 200 ]] || { echo "storing the service-token copy failed: $(cat "${BODY}")" >&2; exit 1; }
[[ "$(post /admin/secrets/svcin497.secret "{\"value\":\"sk-ant-api03-${SIGNIN_SMOKE_TOKEN}-tail\",\"owner\":\"provider:anthropic\"}")" == 200 ]] || { echo "storing the embedded service-token copy failed: $(cat "${BODY}")" >&2; exit 1; }
[[ "$(post /admin/secrets/oat497.secret '{"value":"sk-ant-oat01-SIGN-IN-TOKEN-SENTINEL-497","owner":"provider:anthropic"}')" == 200 ]] || { echo "storing the sign-in token copy failed: $(cat "${BODY}")" >&2; exit 1; }
printf 'CONNECTOR-TOKEN-SENTINEL-497\n' > "${TEMP_RUNTIME}/mindstone/secrets/conn497.key"
[[ "$(post /admin/secrets/conncopy497.secret '{"value":"CONNECTOR-TOKEN-SENTINEL-497","owner":"provider:anthropic"}')" == 200 ]] || { echo "storing the connector-token copy failed: $(cat "${BODY}")" >&2; exit 1; }
node -e 'const fs=require("fs");const p=process.argv[1];const c=JSON.parse(fs.readFileSync(p,"utf8"));c.channels={...(c.channels||{}),telegram:{enabled:false,tokenFile:"secrets/conn497.key"}};fs.writeFileSync(p,JSON.stringify(c,null,2)+"\n")' "${CONFIG}"

# The gateway's own doctor (the Console's Diagnostics): the same warnings, no value.
code="$(get /admin/doctor)"
check gateway.doctor.envWarn "GET /admin/doctor must warn about ANTHROPIC_OAUTH_TOKEN and the stored sign-in, got ${code}" -- bash -c '[[ "$1" == 200 ]] && grep -qF "provider.anthropicSignInEnv" "$0" && grep -qF "provider.anthropicSignIn\"" "$0"' "${BODY}" "${code}"
check gateway.doctor.noValue "GET /admin/doctor showed a token or the variable's value" -- bash -c '! grep -qF "SENTINEL-497" "$0"' "${BODY}"

# Same gate as any key write: advanced settings.
printf '{"advancedSettings":false}\n' > "${PERMS}"
code="$(post /admin/auth/anthropic '{"secret":"anth497.secret"}')"
check replace.needsAdvanced "a replace without advanced settings must be 403, got ${code}" -- test "${code}" == 403
check replace.needsAdvanced.untouched "a replace refused for permission changed the sign-in" -- test "$(entry anthropic)" == "${sig_before}"
[[ "$(post /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" == 200 ]] || { echo "granting advanced settings failed: $(cat "${BODY}")" >&2; exit 1; }

# A refused key leaves the sign-in byte-identical (validate first, write once).
code="$(post /admin/auth/anthropic '{"secret":"svc497.secret"}')"
check replace.refused.gatewayCredential "a gateway credential as the replacement must be 422, got ${code}" -- test "${code}" == 422
check replace.refused.gatewayCredential.untouched "a refused replace (gateway credential) changed the sign-in" -- test "$(entry anthropic)" == "${sig_before}"
code="$(post /admin/auth/anthropic '{"secret":"svcin497.secret"}')"
check replace.refused.gatewayCredentialInside "a replacement that carries a gateway credential inside a longer value must be 422, got ${code}" -- test "${code}" == 422
check replace.refused.gatewayCredentialInside.untouched "a refused replace (credential inside a longer value) changed the sign-in" -- test "$(entry anthropic)" == "${sig_before}"
code="$(post /admin/auth/anthropic '{"secret":"oat497.secret"}')"
check replace.refused.signInToken "a Claude sign-in token as the replacement must be 422, got ${code}" -- test "${code}" == 422
check replace.refused.signInToken.untouched "a refused replace (sign-in token) changed the sign-in" -- test "$(entry anthropic)" == "${sig_before}"
check replace.refused.newText "the sign-in-token refusal must not point at mindstone auth login: $(cat "${BODY}")" -- bash -c 'grep -qF "store an Anthropic API key instead" "$0" && ! grep -qF "mindstone auth login" "$0"' "${BODY}"
code="$(post /admin/auth/anthropic '{"secret":"conncopy497.secret"}')"
check replace.refused.connectorTokenCopy "a copy of a connector's token under another name must be 422, got ${code}" -- test "${code}" == 422
check replace.refused.connectorTokenCopy.untouched "a refused replace (connector token copy) changed the sign-in" -- test "$(entry anthropic)" == "${sig_before}"
code="$(post /admin/auth/anthropic '{"secret":"conn497.key"}')"
check replace.refused.connectorToken "a connector's token as the replacement must be 422, got ${code}" -- test "${code}" == 422
check replace.refused.connectorToken.untouched "a refused replace (connector token) changed the sign-in" -- test "$(entry anthropic)" == "${sig_before}"

# No other OAuth entry can be replaced or removed; a Claude sign-in can't be removed.
code="$(post /admin/auth/xai '{"secret":"anth497-xai.secret"}')"
check replace.otherProvider409 "replacing another provider's OAuth entry must stay 409, got ${code}" -- test "${code}" == 409
code="$(del /admin/auth/anthropic)"
check replace.deleteSignIn409 "removing the Claude sign-in must stay 409, got ${code}" -- test "${code}" == 409
code="$(del /admin/auth/xai)"
check replace.deleteOtherOAuth409 "removing another OAuth entry must stay 409, got ${code}" -- test "${code}" == 409
check replace.refusals.untouched "a refusal changed an OAuth entry" -- bash -c '[[ "$0" == "$1" ]] && grep -qF "XAI-OAUTH-SENTINEL-497" <<<"$2"' "$(entry anthropic)" "${sig_before}" "$(entry xai)"

# The replace: one write, the key stored literal, never echoed, audited without the value.
code="$(post /admin/auth/anthropic '{"secret":"anth497.secret"}')"
check replace.ok "an Admin with advanced settings must be able to replace the Claude sign-in with an API key, got ${code}: $(cat "${BODY}")" -- test "${code}" == 200
check replace.stored "the anthropic entry must now be the API key: $(entry anthropic | sed 's/SENTINEL/S…/g')" -- test "$(entry anthropic)" == "{\"type\":\"api_key\",\"key\":\"${KEY}\"}"
check replace.noEcho "the replace response showed the key" -- bash -c '! grep -qF "REPLACEMENT-SENTINEL-497" "$0"' "${BODY}"
check replace.audited "the replace must be audited as an Anthropic sign-in replaced by an API key" -- bash -c 'grep -F "\"action\":\"provider_sign_in_replaced\"" "$0" | grep -F "\"userId\":\"smoke-admin\"" | grep -F "\"provider\":\"anthropic\"" | grep -qF "anthropic oauth replaced by api key"' "${AUDIT}"
check replace.auditNoValue "the audit holds a key or token value" -- bash -c '! grep -qE "SENTINEL-497" "$0"' "${AUDIT}"
code="$(get /admin/auth)"
check replace.listed "GET /admin/auth must show anthropic as a stored key without the value" -- bash -c '[[ "$1" == 200 ]] && ! grep -qF "SENTINEL-497" "$0" && node -e "const b=JSON.parse(require(\"fs\").readFileSync(process.argv[1],\"utf8\"));process.exit(b.providers.find(p=>p.providerId===\"anthropic\").auth===\"stored key\"?0:1)" "$0"' "${BODY}" "${code}"
check replace.otherOAuthKept "the replace changed another provider's OAuth entry" -- bash -c 'grep -qF "XAI-OAUTH-SENTINEL-497" <<<"$0"' "$(entry xai)"

# An Anthropic API-key entry still updates as before.
[[ "$(post /admin/secrets/anth497b.secret '{"value":"sk-ant-api03-SECOND-SENTINEL-497","owner":"provider:anthropic"}')" == 200 ]] || { echo "storing the second key failed" >&2; exit 1; }
code="$(post /admin/auth/anthropic '{"secret":"anth497b.secret"}')"
check replace.apiKeyUpdate "an Anthropic API key must still update as before, got ${code}" -- bash -c '[[ "$0" == 200 ]] && grep -qF "\"action\":\"provider_key_stored\",\"provider\":\"anthropic\",\"keySource\":\"secret:anth497b.secret\"" "$1"' "${code}" "${AUDIT}"
# With no Anthropic entry, ANTHROPIC_OAUTH_TOKEN in the gateway's environment is what Pi uses: the Console's
# list shows it as a sign-in (so the Providers page warns and offers the replace), never the value.
del_code="$(del /admin/auth/anthropic)"
code="$(get /admin/auth)"
check console.envSignInShown "with the Anthropic key removed (DELETE ${del_code}), GET /admin/auth must show an env sign-in token as signed in (OAuth): $(cat "${BODY}" | head -c 300)" -- bash -c '[[ "$2" == 200 ]] && [[ "$1" == 200 ]] && node -e "const b=JSON.parse(require(\"fs\").readFileSync(process.argv[1],\"utf8\"));process.exit(b.providers.find(p=>p.providerId===\"anthropic\").auth===\"signed in (OAuth)\"?0:1)" "$0" && ! grep -qF "SENTINEL-497" "$0"' "${BODY}" "${code}" "${del_code}"
# Saving a key over the env sign-in is a replace: the Console shows the replace text, and the audit says so.
code="$(post /admin/auth/anthropic '{"secret":"anth497.secret"}')"
check console.envReplaceIsReplace "a key saved over an env sign-in token must answer replacedSignIn, got ${code}: $(cat "${BODY}")" -- bash -c '[[ "$1" == 200 ]] && node -e "process.exit(JSON.parse(require(\"fs\").readFileSync(process.argv[1],\"utf8\")).replacedSignIn===true?0:1)" "$0" && grep -qF "anthropic sign-in token replaced by api key" "$2" && ! grep -qF "SENTINEL-497" "$0"' "${BODY}" "${code}" "${AUDIT}"
# A sign-in token stored as the Anthropic key: the list shows a sign-in (the row warns), and a key saved over it is a replace.
put_entry anthropic '{"type":"api_key","key":"sk-ant-oat01-ASKEY2-SENTINEL-497"}'
code="$(get /admin/auth)"
check console.asKeyShown "GET /admin/auth must show a sign-in token stored as the key as signed in (OAuth): $(head -c 300 "${BODY}")" -- bash -c '[[ "$1" == 200 ]] && node -e "const b=JSON.parse(require(\"fs\").readFileSync(process.argv[1],\"utf8\"));process.exit(b.providers.find(p=>p.providerId===\"anthropic\").auth===\"signed in (OAuth)\"?0:1)" "$0" && ! grep -qF "SENTINEL-497" "$0"' "${BODY}" "${code}"
code="$(post /admin/auth/anthropic '{"secret":"anth497.secret"}')"
check console.asKeyReplace "a key saved over a sign-in token stored as the key must answer replacedSignIn, got ${code}" -- bash -c '[[ "$1" == 200 ]] && node -e "process.exit(JSON.parse(require(\"fs\").readFileSync(process.argv[1],\"utf8\")).replacedSignIn===true?0:1)" "$0"' "${BODY}" "${code}"
# An Anthropic entry of an unknown type: Pi uses no credential for it (never the environment), so the list shows null,
# not the env sign-in token (ANTHROPIC_OAUTH_TOKEN is set on this gateway).
put_entry anthropic '{"type":"weird","access":"WEIRD-SENTINEL-497"}'
code="$(get /admin/auth)"
check console.unknownTypeNull "an Anthropic entry of an unknown type must show as not set up (null): $(head -c 300 "${BODY}")" -- bash -c '[[ "$1" == 200 ]] && node -e "const b=JSON.parse(require(\"fs\").readFileSync(process.argv[1],\"utf8\"));process.exit(b.providers.find(p=>p.providerId===\"anthropic\").auth===null?0:1)" "$0" && ! grep -qF "SENTINEL-497" "$0"' "${BODY}" "${code}"
# A stored Anthropic key that resolves to nothing: the list shows the env sign-in Pi falls back to (the row warns),
# and a key saved over it is a replace.
for unresolved_case in ref empty; do
  if [[ "${unresolved_case}" == ref ]]; then put_entry anthropic '{"type":"api_key","key":"$UNSET_VAR_497"}'; else put_entry anthropic '{"type":"api_key","key":""}'; fi
  code="$(get /admin/auth)"
  check "unresolved.${unresolved_case}.console" "a stored key that resolves to nothing must show the env sign-in Pi uses (signed in (OAuth)): $(head -c 300 "${BODY}")" -- bash -c '[[ "$1" == 200 ]] && node -e "const b=JSON.parse(require(\"fs\").readFileSync(process.argv[1],\"utf8\"));process.exit(b.providers.find(p=>p.providerId===\"anthropic\").auth===\"signed in (OAuth)\"?0:1)" "$0" && ! grep -qF "SENTINEL-497" "$0"' "${BODY}" "${code}"
  code="$(post /admin/auth/anthropic '{"secret":"anth497.secret"}')"
  check "unresolved.${unresolved_case}.replace" "a key saved over a key that resolves to nothing must be answered and audited as a replace, got ${code}" -- bash -c '[[ "$1" == 200 ]] && node -e "process.exit(JSON.parse(require(\"fs\").readFileSync(process.argv[1],\"utf8\")).replacedSignIn===true?0:1)" "$0" && tail -1 "$2" | grep -qF "anthropic sign-in token replaced by api key"' "${BODY}" "${code}" "${AUDIT}"
done
stop_gateway
# Nothing stored, ANTHROPIC_AUTH_TOKEN and ANTHROPIC_OAUTH_TOKEN both set: Pi uses the AUTH token (as a Bearer header).
node -e 'const fs=require("fs");const f=process.argv[1];const a=JSON.parse(fs.readFileSync(f,"utf8"));delete a.anthropic;fs.writeFileSync(f,JSON.stringify(a,null,2),{mode:0o600})' "${AUTHJSON}"
start_gateway "${TEMP_RUNTIME}/gateway-auth.log" "ANTHROPIC_OAUTH_TOKEN=${ENV_SENTINEL}" "ANTHROPIC_AUTH_TOKEN=AUTH-TOKEN-SENTINEL-497"
code="$(get /admin/auth)"
check console.authTokenWins "with ANTHROPIC_AUTH_TOKEN set too, GET /admin/auth must show what Pi uses (env: ANTHROPIC_AUTH_TOKEN): $(head -c 300 "${BODY}")" -- bash -c '[[ "$1" == 200 ]] && node -e "const b=JSON.parse(require(\"fs\").readFileSync(process.argv[1],\"utf8\"));process.exit(b.providers.find(p=>p.providerId===\"anthropic\").auth===\"env: ANTHROPIC_AUTH_TOKEN\"?0:1)" "$0" && ! grep -qF "SENTINEL-497" "$0"' "${BODY}" "${code}"
stop_gateway
check gateway.startup.envUnusedAuth "with ANTHROPIC_AUTH_TOKEN set, the startup warning must say ANTHROPIC_OAUTH_TOKEN is no longer used" -- bash -c 'grep -qF "takes over, so it is no longer used" "$0" && ! grep -qF "SENTINEL-497" "$0"' "${TEMP_RUNTIME}/gateway-auth.log"

check gateway.log.noValue "the gateway's log holds a token or the variable's value" -- bash -c '! grep -qF "SENTINEL-497" "$0"' "${TEMP_RUNTIME}/gateway.log"

# Once replaced, the warnings stop.
doctor_out="$(cli doctor 2>&1 || true)"
check doctor.noWarnAfterReplace "doctor still warned after the sign-in was replaced" -- lacks "${doctor_out}" "provider.anthropicSignIn"

# 7. Pi run on its own (scripts/pi-agent, documented in the README for development and the root
# Dockerfile's entrypoint): its /login list offers only openai-codex. Read through a probe extension
# loaded after the wrapper's filter, in RPC mode: no sign-in, no network (PI_OFFLINE=1).
cat >"${TEMP_RUNTIME}/probe.ts" <<'PROBE'
export default function probe(pi: any): void {
  pi.on("session_start", (_event: any, ctx: any) => {
    const ids = ["anthropic", "github-copilot", "kimi-coding", "meta", "openrouter", "xai", "openai-codex"];
    const rows = ids.map((id) => {
      const auth = ctx.modelRegistry.getProvider(id)?.auth;
      return `${id}:${auth?.oauth ? "oauth" : "none"}:${auth?.apiKey ? "key" : "nokey"}`;
    });
    require("node:fs").writeFileSync(process.env.PI_PROBE_OUT, rows.join("\n") + "\n");
  });
}
PROBE
PI_PROBE_OUT="${TEMP_RUNTIME}/pi-probe.txt"
( sleep 5 ) | PI_PROBE_OUT="${PI_PROBE_OUT}" perl -e 'alarm 60; exec @ARGV' ./scripts/pi-agent --mode rpc --no-session --no-context-files --extension "${TEMP_RUNTIME}/probe.ts" >"${TEMP_RUNTIME}/pi-rpc.log" 2>&1 || true
probe="$(cat "${PI_PROBE_OUT}" 2>/dev/null || echo "no probe output: $(tail -3 "${TEMP_RUNTIME}/pi-rpc.log")")"
check piAgent.noClaudeSignIn "scripts/pi-agent still offers Claude sign-in: ${probe}" -- grep -qx "anthropic:none:key" <<<"${probe}"
check piAgent.noOtherSignIns "scripts/pi-agent still offers a sign-in whose terms aren't checked: ${probe}" -- bash -c 'for id in github-copilot kimi-coding meta openrouter xai; do grep -qE "^${id}:none:" <<<"$0" || exit 1; done' "${probe}"
check piAgent.codexSignIn "scripts/pi-agent must still offer ChatGPT Plus/Pro sign-in: ${probe}" -- grep -qx "openai-codex:oauth:nokey" <<<"${probe}"
check piAgent.allowListInStep "the pi-agent filter's sign-in list must match SUBSCRIPTION_SIGN_IN_PROVIDERS" -- node -e '
const fs = require("fs");
const list = (text, re) => { const m = re.exec(text); return m ? JSON.stringify(JSON.parse(m[1].replace(/\x27/g, "\""))) : null; };
const core = list(fs.readFileSync("packages/mindstone-core/src/provider/subscription-sign-in.ts", "utf8"), /SUBSCRIPTION_SIGN_IN_PROVIDERS: readonly string\[\] = (\[[^\]]*\]);/);
let filter = null;
try { filter = list(fs.readFileSync("scripts/pi-sign-in-filter.ts", "utf8"), /const OFFERED_SIGN_INS = new Set\((\[[^\]]*\])\);/); } catch {}
process.exit(core !== null && core === filter ? 0 : 1);'

echo
if [[ ${#FAILED[@]} -gt 0 ]]; then
  echo "Claude sign-in removed smoke: ${#FAILED[@]} failed: ${FAILED[*]}" >&2
  exit 1
fi
echo "Claude sign-in removed smoke passed."
