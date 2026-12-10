#!/usr/bin/env bash
# web_fetch's refusals on a real stack (#342 item 2), end to end inside the gateway container, with the
# stack's own DNS. Needs a running stack (install-stack.sh) and Docker.
#
#   ./scripts/smoke-web-tools-stack.sh <compose project>      (MINDSTONE_PROJECT of the install)
#
# Two trap containers join the stack's `app` network, where the gateway is, under public-looking names
# (trap.example.com, trap2.example.com). Docker gives them 172.16/12 addresses, so they are a public
# hostname whose DNS answer is private. Each records every request it gets. Then, in the gateway:
#   S1. web_fetch of the stack's services by name (mongodb, meilisearch, console, gateway, egress,
#       sandbox, host.docker.internal, localhost) is refused, before any lookup.
#   S2. The stack's published ports, by address (127.0.0.1, the Docker host's address) and by
#       host.docker.internal, are refused.
#   S3. trap.example.com (a public-looking name, a 172.16/12 answer) is refused with no connection.
#   S4. A public hop that redirects to http://mongodb:27017/, or to trap2.example.com, is refused at the
#       hop, and trap2 is never reached. (The first hop's address is given as public and its connection
#       sent to trap 1, the test hook guardedFetch has for this; every later hop uses the stack's DNS.)
#   S5. The tool itself answers each refusal as a clear tool error.
# Then the traps' logs: trap 1 got only S4's redirect requests, trap 2 got nothing.
set -euo pipefail
PROJECT="${1:?usage: smoke-web-tools-stack.sh <compose project>}"
fail() { echo "FAIL: $*" >&2; exit 1; }
NETWORK="${PROJECT}_app"
docker network inspect "${NETWORK}" >/dev/null 2>&1 || fail "no network ${NETWORK}: is the stack ${PROJECT} running?"
GATEWAY="$(docker ps --filter "label=com.docker.compose.project=${PROJECT}" --filter "label=com.docker.compose.service=gateway" --format '{{.Names}}' | head -1)"
[[ -n "${GATEWAY}" ]] || fail "no gateway container in ${PROJECT}"
TRAP1="${PROJECT}-webtrap1"; TRAP2="${PROJECT}-webtrap2"
cleanup() { docker rm -f "${TRAP1}" "${TRAP2}" >/dev/null 2>&1 || true; }
trap cleanup EXIT
cleanup
TRAP_JS='const http=require("http");http.createServer((q,s)=>{console.log(JSON.stringify({hit:q.url,host:q.headers.host}));const to={"/to-mongo":"http://mongodb:27017/","/to-trap2":"http://trap2.example.com/","/to-console":"http://console:3080/"}[q.url];if(to){s.statusCode=302;s.setHeader("location",to);return s.end()}s.end("trap")}).listen(80,"0.0.0.0")'
docker run -d --name "${TRAP1}" --network "${NETWORK}" --network-alias trap.example.com node:24-bookworm-slim node -e "${TRAP_JS}" >/dev/null
docker run -d --name "${TRAP2}" --network "${NETWORK}" --network-alias trap2.example.com node:24-bookworm-slim node -e "${TRAP_JS}" >/dev/null
sleep 2
HOST_GW="$(docker network inspect "${NETWORK}" --format '{{(index .IPAM.Config 0).Gateway}}')"
GATEWAY_PORT="$(docker port "${GATEWAY}" 19789 2>/dev/null | head -1 | sed 's/.*://')"
CONSOLE="$(docker ps --filter "label=com.docker.compose.project=${PROJECT}" --filter "label=com.docker.compose.service=console" --format '{{.Names}}' | head -1)"
CONSOLE_PORT="$( [[ -n "${CONSOLE}" ]] && docker port "${CONSOLE}" 3080 2>/dev/null | head -1 | sed 's/.*://' || true)"
echo "== web_fetch on the stack ${PROJECT}: host ${HOST_GW}, published gateway port ${GATEWAY_PORT:-none}, console port ${CONSOLE_PORT:-none} =="

docker exec -i -e HOST_GW="${HOST_GW}" -e GATEWAY_PORT="${GATEWAY_PORT}" -e CONSOLE_PORT="${CONSOLE_PORT}" "${GATEWAY}" node --input-type=module <<'JS' > /tmp/web-stack-probe.json || true
import { lookup } from "node:dns/promises";
const web = await import("/workspace/MindStone-Agent/packages/mindstone-gateway/dist/web-tools.js");
const out = [];
const probe = async (label, url, extra = {}) => {
  try { await web.guardedFetch(url, { fetchAllow: null, ...extra }); out.push({ label, url, refused: false }); }
  catch (error) { out.push({ label, url, refused: error instanceof web.WebFetchRefused, message: error.message }); }
};
// S1.
for (const name of ["http://mongodb:27017/", "http://meilisearch:7700/", "http://console:3080/", "http://gateway:19789/", "http://egress:3128/", "http://sandbox:8080/", "http://host.docker.internal:19789/", "http://localhost/", "http://localhost:19789/"]) await probe("S1", name);
// S2.
for (const port of [process.env.GATEWAY_PORT, process.env.CONSOLE_PORT].filter(Boolean)) {
  for (const host of ["127.0.0.1", process.env.HOST_GW, "host.docker.internal", "[::1]"]) await probe("S2", `http://${host}:${port}/`);
}
await probe("S2", `http://${process.env.HOST_GW}/`);
// S3.
const trap1 = (await lookup("trap.example.com.", { all: true }).catch(() => [])).map((row) => row.address);
out.push({ label: "S3-control", url: "trap.example.com", addresses: trap1 });
await probe("S3", "http://trap.example.com/");
await probe("S3", "https://trap.example.com/");
// S4: the first hop's address is given as public and its connection sent to trap 1; later hops use the stack's DNS.
const hop = { resolve: async (name) => (name === "redirector.example.com" ? ["93.184.216.34"] : (await lookup(`${name}.`, { all: true })).map((row) => row.address)), connectTo: (address, host) => (host === "redirector.example.com" ? trap1[0] : address) };
for (const path of ["/to-mongo", "/to-trap2", "/to-console"]) await probe("S4", `http://redirector.example.com${path}`, hop);
// S5: the tool's own answers.
const [tool] = web.webToolsForTurn({ config: { routing: { mode: "pi-session" } }, audience: "owner", sessionKey: "agent:default:stack-smoke", surface: "smoke", readSecret: () => ({ error: "none" }) });
for (const url of ["http://mongodb:27017/", "http://trap.example.com/", `http://${process.env.HOST_GW}:${process.env.GATEWAY_PORT || 19789}/`]) {
  const answer = await tool.execute("s5", { url });
  out.push({ label: "S5", url, text: answer.content[0].text, error: answer.details?.error });
}
console.log(JSON.stringify(out));
JS

node --input-type=module - "${TRAP1}" "${TRAP2}" <<'JS'
import fs from "node:fs";
import { execFileSync } from "node:child_process";
const [trap1, trap2] = process.argv.slice(2);
const bad = [];
let results;
try { results = JSON.parse(fs.readFileSync("/tmp/web-stack-probe.json", "utf8").trim().split("\n").pop()); } catch (error) { console.error(fs.readFileSync("/tmp/web-stack-probe.json", "utf8")); throw new Error("the probe gave no results"); }
const control = results.find((r) => r.label === "S3-control");
if (!control?.addresses?.length || !control.addresses.every((a) => /^172\.(1[6-9]|2\d|3[01])\./.test(a))) bad.push("S3 control: trap.example.com should resolve to a 172.16/12 address: " + JSON.stringify(control));
for (const r of results.filter((r) => /^S[1-4]$/.test(r.label))) {
  if (!r.refused) bad.push(`${r.label} ${r.url} was not refused: ${r.message ?? "fetched"}`);
  if (r.label === "S4" && !/redirect was refused/.test(r.message ?? "")) bad.push(`${r.label} ${r.url}: not refused at the hop: ${r.message}`);
}
for (const r of results.filter((r) => r.label === "S5")) if (!/^Not fetched: /.test(r.text) || r.error !== "refused") bad.push(`S5 ${r.url}: ${r.text}`);
const hits = (name) => execFileSync("docker", ["logs", name], { encoding: "utf8" }).trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
const one = hits(trap1), two = hits(trap2);
const wanted = ["/to-mongo", "/to-trap2", "/to-console"];
if (JSON.stringify(one.map((h) => h.hit).sort()) !== JSON.stringify([...wanted].sort())) bad.push("trap 1 got requests other than S4's first hops: " + JSON.stringify(one));
if (one.some((h) => h.host !== "redirector.example.com")) bad.push("trap 1's requests did not carry the name as Host: " + JSON.stringify(one));
if (two.length) bad.push("trap 2 was reached: " + JSON.stringify(two));
for (const r of results) console.log(`${r.label.padEnd(10)} ${String(r.url).padEnd(40)} ${r.refused === undefined ? (r.text ?? JSON.stringify(r.addresses)) : r.refused ? "refused: " + r.message : "FETCHED"}`);
console.log(`trap 1 hits: ${one.length} (S4's first hops), trap 2 hits: ${two.length}`);
if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("web_fetch stack refusals ok");
JS
