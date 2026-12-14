// For the setup-incomplete smokes (#593): one log line per setup answer. Prints, for every surface (and connector), how
// many setup_incomplete events the runtime's transcripts hold and how many setup_incomplete lines the gateway log holds,
// as `<surface>\t<events>\t<lines>`. Events are counted once by entry id, wherever a store keeps its transcripts.
// Usage: node scripts/smoke-setup-incomplete-log-counts.mjs <runtime dir> <gateway log>
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";

const [runtimeDir, gatewayLog] = process.argv.slice(2);
if (!runtimeDir || !gatewayLog) {
  console.error("usage: smoke-setup-incomplete-log-counts.mjs <runtime dir> <gateway log>");
  process.exit(2);
}

const events = new Map();
const walk = (dir) => {
  for (const item of readdirSync(dir, { withFileTypes: true })) {
    const path = join(dir, item.name);
    if (item.isDirectory()) walk(path);
    else if (item.name.endsWith(".jsonl")) {
      for (const line of readFileSync(path, "utf8").split("\n")) {
        if (!line.trim()) continue;
        let entry;
        try { entry = JSON.parse(line); } catch { continue; }
        if (entry?.role !== "event" || entry.metadata?.event !== "setup_incomplete" || typeof entry.id !== "string") continue;
        const { source, connector } = entry.metadata;
        events.set(entry.id, typeof connector === "string" ? `${source} ${connector}` : String(source));
      }
    }
  }
};
walk(runtimeDir);

const counts = new Map();
const bump = (key, at) => {
  const row = counts.get(key) ?? [0, 0];
  row[at] += 1;
  counts.set(key, row);
};
for (const surface of events.values()) bump(surface, 0);
const LINE = /^\[mindstone\] setup_incomplete: a (.+?) turn was answered with the setup line/;
for (const line of readFileSync(gatewayLog, "utf8").split("\n")) {
  const match = LINE.exec(line);
  if (match) bump(match[1], 1);
}
for (const [surface, [eventCount, lineCount]] of [...counts].sort()) console.log(`${surface}\t${eventCount}\t${lineCount}`);
