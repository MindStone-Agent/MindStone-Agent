import { mcpStackUrlListRefusal } from "@mindstone-agent/core";
import { exitGatewayOnSignals, startGateway } from "./index.js";
import { CONNECTOR_EXTRA_HOSTS_ENV, connectorExtraEndpoints } from "./connectors/endpoints.js";

const gateway = await startGateway();
console.log(`MindStone-Agent Gateway listening at ${gateway.url}`);
// A refused add-on list, loudly: no add-on address works until it's fixed (the bad entries' places and reasons only).
const stackListRefusal = mcpStackUrlListRefusal();
if (stackListRefusal) console.error(`[mindstone] ERROR: ${stackListRefusal}`);
// Operator-only extra connector endpoints: which are allowed, and each ignored entry's place and reason.
{
  const extra = connectorExtraEndpoints();
  for (const entry of extra.allowed) console.log(`[mindstone] ${CONNECTOR_EXTRA_HOSTS_ENV}: channels.${entry.connectorId}.${entry.field} may also be ${entry.url.origin}${entry.url.pathname.replace(/\/+$/, "")}`);
  for (const problem of extra.problems) console.error(`[mindstone] ERROR: ${CONNECTOR_EXTRA_HOSTS_ENV} entry ${problem.index} is ignored: ${problem.reason}`);
}

// Capped shutdown, exit 75 after a restart from the Console (#90).
exitGatewayOnSignals(gateway);
