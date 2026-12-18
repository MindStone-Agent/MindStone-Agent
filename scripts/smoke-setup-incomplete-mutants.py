#!/usr/bin/env python3
"""Mutants for scripts/smoke-setup-incomplete-mutation.sh (#561).

Each mutant changes the BUILT output (dist) once: the first occurrence of OLD after ANCHOR becomes NEW. A mutant whose
text is not in the build is an error (it would prove nothing), and every mutated file must still parse (node --check) so a
mutant that only breaks the build is never counted as a kill. Usage:
  smoke-setup-incomplete-mutants.py list                      names, one per line
  smoke-setup-incomplete-mutants.py info NAME                 smoke script, then the expected tags (comma separated)
  smoke-setup-incomplete-mutants.py apply NAME ORIGINALS_DIR  restore every file from ORIGINALS_DIR, then mutate one
"""
import os
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CORE_DETECT = "packages/mindstone-core/dist/routing/setup-incomplete.js"
CORE_DOCTOR = "packages/mindstone-core/dist/doctor/doctor.js"
GATEWAY = "packages/mindstone-gateway/dist/index.js"
CORE_MEMORY = "packages/mindstone-core/dist/memory/sqlite-memory.js"
WEBCHAT = "packages/mindstone-gateway/dist/webchat-ui.js"
ADMIN_API = "packages/mindstone-gateway/dist/admin-api.js"
# The smokes' own log-count helper (#593): mutated to crash, so a count check that fails open is caught.
COUNTS = "scripts/smoke-setup-incomplete-log-counts.mjs"
FILES = [CORE_DETECT, CORE_DOCTOR, CORE_MEMORY, WEBCHAT, ADMIN_API, GATEWAY, COUNTS]
HTTP = "scripts/smoke-setup-incomplete.sh"
CONN = "scripts/smoke-setup-incomplete-connectors.sh"
ALL_CONNECTORS = "C_TELEGRAM,C_SLACK,C_DISCORD,C_TEAMS,C_SYNAPSE,C_EMAIL"

# name: (file, anchor, old, new, smoke, expected tags)
MUTANTS = {
    # the detection
    "detect-never": (CORE_DETECT, "export function isSetupIncomplete", "return !CONFIGURED_ROUTING_MODES.includes(mode);", "return false;", HTTP, "D_DETECT,DOC_LINE"),
    "detect-always": (CORE_DETECT, "export function isSetupIncomplete", "return !CONFIGURED_ROUTING_MODES.includes(mode);", "return true;", HTTP, "D_DETECT,CTL_CHAT,CTL_CONSOLE,CTL_DOCTOR"),
    # the configured-install control: a configured mode dropped from the list reads as not set up
    "control-mock-not-configured": (CORE_DETECT, "export const CONFIGURED_ROUTING_MODES", '["mock", "pi", "pi-session"]', '["pi", "pi-session"]', HTTP, "D_DETECT,D_DERIVED,CTL_CHAT,CTL_DOCTOR"),
    "control-console-branch-always": (GATEWAY, "if (!routed.routed && roleHeaderSent) {", "if (!routed.routed && roleHeaderSent) {", "if (roleHeaderSent) {", HTTP, "CTL_CONSOLE,CTL_CONSOLE_USER"),
    "setup-event-renamed": (GATEWAY, "function recordSetupIncomplete", 'event: "setup_incomplete"', 'event: "setup_incomplete_x"', HTTP, "E_EVENT"),
    # each entry point's answer
    "chat-direct-501": (GATEWAY, 'metadata: { source: "openai-chat-completions", model } });', "sendJson(res, SETUP_INCOMPLETE_STATUS, {", "sendJson(res, 501, {", HTTP, "E_CHAT"),
    "chat-no-retry-header": (GATEWAY, "const SETUP_INCOMPLETE_HEADERS", '{ "x-should-retry": "false" }', "{}", HTTP, "E_CHAT_RETRY,E_RESP_RETRY"),
    "chat-console-not-in-chat": (GATEWAY, "if (!routed.routed && roleHeaderSent) {", "if (!routed.routed && roleHeaderSent) {", "if (false) {", HTTP, "E_CONSOLE_ADMIN,E_CONSOLE_USER,E_CONSOLE_STREAM"),
    "chat-user-gets-admin-text": (CORE_DETECT, "export function setupIncompleteText", 'audience === "owner" ? SETUP_INCOMPLETE_ADMIN_TEXT : SETUP_INCOMPLETE_USER_TEXT', "SETUP_INCOMPLETE_ADMIN_TEXT", HTTP, "E_CONSOLE_USER,E_USER_NOLINK,E_RESP_USER,E_RUNS_USER"),
    "responses-501": (GATEWAY, 'metadata: { source: "openai-responses", model } });', "sendJson(res, SETUP_INCOMPLETE_STATUS, {", "sendJson(res, 501, {", HTTP, "E_RESP"),
    "rpc-not-implemented-code": (GATEWAY, "function rpcError(", "", "", HTTP, ""),  # replaced below
    "rest-send-501": (GATEWAY, 'metadata: { source: "gateway-rest", threadId', "sendJson(res, SETUP_INCOMPLETE_STATUS, {", "sendJson(res, 501, {", HTTP, "E_REST"),
    "rest-runs-501": (GATEWAY, 'metadata: { source: "gateway-app-engine", memoryScope } });', "sendJson(res, SETUP_INCOMPLETE_STATUS, {", "sendJson(res, 501, {", HTTP, "E_RUNS,E_RUNS_USER"),
    # the retry header, on every entry point that sends it
    "rpc-no-retry-header": (GATEWAY, "headers: SETUP_INCOMPLETE_HEADERS,", "headers: SETUP_INCOMPLETE_HEADERS,", "", HTTP, "E_RPC_RETRY"),
    "rest-send-no-retry-header": (GATEWAY, 'metadata: { source: "gateway-rest", threadId', "}, SETUP_INCOMPLETE_HEADERS);", "});", HTTP, "E_REST_RETRY"),
    "rest-runs-no-retry-header": (GATEWAY, "entries: [userEntry, runEventEntry],", "}, SETUP_INCOMPLETE_HEADERS);", "});", HTTP, "E_RUNS_RETRY"),
    # what the Console's 200 answer leaves behind
    "console-answer-not-recorded": (GATEWAY, "body: { ok: true, setupIncomplete: true", 'entry: recordSetupIncomplete({ sessionKey, agentId, audience, source, paths: store.paths, metadata: { source: "openai-chat-completions", model } })', 'entry: { role: "event", sessionKey, agentId, text: setupIncompleteText(audience === "owner" ? "owner" : "non_owner") }', HTTP, "E_CONSOLE_EVENT"),
    "turn-not-asked-ignores-setup": (GATEWAY, "function turnNotAsked(body)", "return classificationRefused(body) || setupIncompleteAnswered(body) || unknownModelAnswered(body);", "return classificationRefused(body) || unknownModelAnswered(body);", HTTP, "E_CONSOLE_PATH"),
    # memory: the event is never recalled
    "bookkeeping-forgets-setup-event": (CORE_MEMORY, "const BOOKKEEPING_EVENTS = new Set", '    "setup_incomplete",\n', "", HTTP, "M_BOOKKEEPING"),
    # the gateway's own WebChat
    "webchat-reads-501": (WEBCHAT, "A message sent while no model is set up", "response.status === 503", "response.status === 501", HTTP, "W_WEBCHAT"),
    # the Admin's text says where, on the Console and on a connector
    "admin-text-no-where": (CORE_DETECT, "export const SETUP_INCOMPLETE_FIX", "Open MindStone settings in the Console and choose Set up MindStone.", "Finish setup.", HTTP, "E_CHAT,E_CONSOLE_ADMIN,E_RPC"),
    # connectors (one shared path: every connector's reply goes through it)
    "connector-silent": (GATEWAY, "No model or routing is set up, so nothing ran (#561)", 'replyText = setupIncompleteText(setupAudience);', "if (!answerEveryTrigger) return; replyText = noAnswer(\"no model provider is configured\");", CONN, ALL_CONNECTORS),
    "connector-owner-gets-user-text": (GATEWAY, "No model or routing is set up, so nothing ran (#561)", 'replyText = setupIncompleteText(setupAudience);', 'replyText = setupIncompleteText("non_owner");', CONN, "C_TELEGRAM,C_SLACK,C_DISCORD,C_TEAMS"),
    "connector-user-gets-admin-text": (GATEWAY, "No model or routing is set up, so nothing ran (#561)", 'replyText = setupIncompleteText(setupAudience);', 'replyText = setupIncompleteText("owner");', CONN, ALL_CONNECTORS),
    # the gateway's log line for a setup answer (#593): dropped, and one that names the session (and so the sender)
    "setup-log-dropped": (GATEWAY, "function recordSetupIncomplete", "console.warn(setupIncompleteLogLine(params.metadata));", "void 0;", HTTP, "L_LOG"),
    "setup-log-names-session": (GATEWAY, "function recordSetupIncomplete", "console.warn(setupIncompleteLogLine(params.metadata));", "console.warn(`${setupIncompleteLogLine(params.metadata)} (${params.sessionKey})`);", CONN, "C_LOG_EXACT"),
    "setup-log-names-session-http": (GATEWAY, "function recordSetupIncomplete", "console.warn(setupIncompleteLogLine(params.metadata));", "console.warn(`${setupIncompleteLogLine(params.metadata)} (${params.sessionKey})`);", HTTP, "L_LOG_EXACT"),
    # one answer logged twice: under the HTTP smoke and under the connectors smoke
    "setup-log-doubled": (GATEWAY, "function recordSetupIncomplete", "console.warn(setupIncompleteLogLine(params.metadata));", "console.warn(setupIncompleteLogLine(params.metadata)); console.warn(setupIncompleteLogLine(params.metadata));", HTTP, "L_LOG_COUNT"),
    # the count helper crashes: each smoke must fail its count check, not skip it
    "setup-log-counts-crash": (COUNTS, "const [runtimeDir, gatewayLog]", "const [runtimeDir, gatewayLog] = process.argv.slice(2);", 'process.exit(1); const [runtimeDir, gatewayLog] = process.argv.slice(2);', HTTP, "L_LOG_COUNT"),
    "setup-log-counts-crash-connector": (COUNTS, "const [runtimeDir, gatewayLog]", "const [runtimeDir, gatewayLog] = process.argv.slice(2);", 'process.exit(1); const [runtimeDir, gatewayLog] = process.argv.slice(2);', CONN, "C_LOG_COUNT"),
    "setup-log-old-connector-line": (GATEWAY, "No model or routing is set up, so nothing ran (#561)", "replyText = setupIncompleteText(setupAudience);", 'replyText = setupIncompleteText(setupAudience); process.stderr.write(`[mindstone-gateway] connector ${connectorId}: the message ${message.messageId ?? "(no id)"} was answered with the setup-incomplete line (no model or routing is set up)\\n`);', CONN, "C_LOG_OLD"),
    "setup-log-doubled-connector": (GATEWAY, "function recordSetupIncomplete", "console.warn(setupIncompleteLogLine(params.metadata));", "console.warn(setupIncompleteLogLine(params.metadata)); console.warn(setupIncompleteLogLine(params.metadata));", CONN, "C_LOG_COUNT"),
    "connector-event-not-recorded": (GATEWAY, "No model or routing is set up, so nothing ran (#561)", "recordSetupIncomplete({ sessionKey, agentId, audience: setupAudience,", "void ({ sessionKey, agentId, audience: setupAudience,", CONN, "C_EVENTS"),
    "connector-channel-gets-admin-text": (GATEWAY, "No model or routing is set up, so nothing ran (#561)", "ownerTurn && isOwnerDirectMessage(message, connectorOwnerSenders(ctx.config, connectorId))", "ownerTurn", CONN, "C_SYNAPSE"),
    # the setup line sits after the access filter: a sender the policy rejects gets nothing (the mutant lets them through the filter)
    "connector-setup-before-access-filter": (GATEWAY, "evaluateConnectorAccess(connectorAccessPolicyFromChannelConfig(channelConfig), message)", "if (!access.allowed) {", "if (!access.allowed && !isSetupIncomplete(ctx.config)) {", CONN, "C_TELEGRAM_DENIED,C_SLACK_DENIED,C_DISCORD_DENIED,C_TEAMS_DENIED,C_SYNAPSE_DENIED,C_EMAIL_DENIED,C_EMAIL_DRAFTS"),
    "connector-email-owner-gets-user-text": (GATEWAY, "No model or routing is set up, so nothing ran (#561)", "ownerTurn && isOwnerDirectMessage(message, connectorOwnerSenders(ctx.config, connectorId))", "false", CONN, "C_EMAIL_ADMIN,C_TELEGRAM,C_SLACK,C_DISCORD,C_TEAMS"),
    # the unknown routing.mode, in the status and in the doctor
    "status-provider-ignores-mode": (ADMIN_API, "export function onboardingSteps", "const provider = isSetupIncomplete(config)", 'const provider = mode === "placeholder"', HTTP, "A_STATUS"),
    "doctor-invalid-mode-no-fix": (CORE_DOCTOR, "is not a routing mode", "Fix: ${SETUP_INCOMPLETE_FIX}", "Fix: none", HTTP, "DOC_BOGUS"),
    # the doctor line
    "doctor-warns": (CORE_DOCTOR, "isSetupIncomplete(config)", 'check(checks, "fail", "routing.mode", "No model configured"', 'check(checks, "warn", "routing.mode", "No model configured"', HTTP, "DOC_LINE,DOC_RC"),
    "doctor-no-fix": (CORE_DOCTOR, "isSetupIncomplete(config)", "Fix: ${SETUP_INCOMPLETE_FIX}", "Fix: see the documentation", HTTP, "DOC_FIX"),
}


def locate_rpc():
    """The RPC answer's code: the one SETUP_INCOMPLETE_CODE inside rpcError(...)."""
    return (GATEWAY, "...rpcError(id, SETUP_INCOMPLETE_CODE", "SETUP_INCOMPLETE_CODE", '"not_implemented"', HTTP, "E_RPC")


MUTANTS["rpc-not-implemented-code"] = locate_rpc()

# MUTATION_ANCHORS_ONLY=1 (#610): how many times a mutant's OLD is within 3000 characters after its ANCHOR, where that
# isn't 1 (the apply changes the first). Anchors-only mode wants exactly this count.
# The two connector-audience mutants: the provider quota answer (#582) added a second, identical audience line
# (quotaAudience) within the window; the apply changes the first, which is the setup line's (setupAudience).
ANCHORS_WINDOW_COUNTS = {
    "doctor-invalid-mode-no-fix": 2,
    "connector-channel-gets-admin-text": 2,
    "connector-email-owner-gets-user-text": 2,
}


def restore(originals):
    for rel in FILES:
        shutil.copyfile(os.path.join(originals, rel.replace("/", "__")), os.path.join(ROOT, rel))


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "list":
        print("\n".join(MUTANTS))
    elif cmd == "info":
        _, _, _, _, smoke, tags = MUTANTS[sys.argv[2]]
        print(smoke)
        print(tags)
    elif cmd == "apply":
        name, originals = sys.argv[2], sys.argv[3]
        rel, anchor, old, new, _, _ = MUTANTS[name]
        # MUTATION_ANCHORS_ONLY=1 (#610): find the text in the build as below, but restore, write and parse-check nothing.
        anchors_only = os.environ.get("MUTATION_ANCHORS_ONLY", "0") == "1"

        # Exit 3: a stale anchor, which the suite reports as STALE ANCHOR. Any other exit is a crash, which the suite
        # reports as a helper crash.
        def stale(msg):
            print(msg, file=sys.stderr)
            sys.exit(3)

        def stop(msg):  # a stale anchor in anchors-only mode, an error in a real run
            if anchors_only:
                stale(msg)
            sys.exit(msg)

        if not anchors_only: restore(originals)
        path = os.path.join(ROOT, rel)
        text = open(path).read()
        if anchors_only:
            # Exact counts, so a new copy of either text that would move what the real apply changes is stale: ANCHOR
            # exactly once in the file, and OLD exactly once (or its recorded count) where the apply below looks for it,
            # from ANCHOR to 3000 characters after it.
            anchors = text.count(anchor)
            if anchors != 1:
                stale(f"mutant {name}: its anchor is in the build {anchors} times, wanted exactly 1: {anchor!r}")
            start = text.find(anchor)
            olds, wanted = text[start:start + 3000 + len(old)].count(old), ANCHORS_WINDOW_COUNTS.get(name, 1)
            if olds != wanted:
                stale(f"mutant {name}: its text is in the build {olds} times within 3000 characters after the anchor, wanted exactly {wanted}: {old!r}")
        at = text.find(anchor)
        if at < 0:
            stop(f"mutant {name}: its anchor is not in the build: {anchor!r}")
        at_old = text.find(old, at)
        if at_old < 0 or (len(old) > 0 and at_old - at > 3000):
            stop(f"mutant {name}: its text is not in the build near the anchor: {old!r}")
        mutated = text[:at_old] + new + text[at_old + len(old):]
        if mutated == text:
            stop(f"mutant {name}: the change is a no-op")
        if anchors_only:
            return
        open(path, "w").write(mutated)
        # Parse-sweep: a mutant that no longer parses dies by crash, which is not a kill.
        check = subprocess.run(["node", "--check", path], capture_output=True, text=True)
        if check.returncode != 0:
            sys.exit(f"mutant {name}: the mutated file does not parse, so it can't count as a kill:\n{check.stderr[:400]}")
    elif cmd == "backup":
        os.makedirs(sys.argv[2], exist_ok=True)
        for rel in FILES:
            shutil.copyfile(os.path.join(ROOT, rel), os.path.join(sys.argv[2], rel.replace("/", "__")))
    elif cmd == "restore":
        restore(sys.argv[2])
    else:
        sys.exit("usage: list | info NAME | backup DIR | apply NAME DIR | restore DIR")


main()
