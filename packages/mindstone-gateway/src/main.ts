import { mcpStackUrlListRefusal } from "@mindstone-agent/core";
import { exitGatewayOnSignals, startGateway } from "./index.js";

const gateway = await startGateway();
console.log(`MindStone-Agent Gateway listening at ${gateway.url}`);
// A refused add-on list, loudly: no add-on address works until it's fixed (the bad entries' places and reasons only).
const stackListRefusal = mcpStackUrlListRefusal();
if (stackListRefusal) console.error(`[mindstone] ERROR: ${stackListRefusal}`);

// Capped shutdown, exit 75 after a restart from the Console (#90).
exitGatewayOnSignals(gateway);
