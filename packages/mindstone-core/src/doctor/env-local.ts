import { readFileSync } from "node:fs";
import { join } from "node:path";

/**
 * What counts as an assignment in the runtime's env.local: the CLI's own loader's pattern
 * (packages/mindstone-cli/bin/mindstone.js, loadEnvLocal), matched against each trimmed line, after blank lines and
 * comments are skipped. That loader sets every such line in the process environment. scripts/env.sh sources the file
 * with bash instead, and a line without `export` stays a shell variable there: a gateway started through env.sh
 * (`npm run mindstone`, scripts/start-gateway.sh, the Docker entrypoint) never sees it (#641).
 */
export const ENV_LOCAL_ASSIGNMENT = /^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$/;

/** An assignment that bash exports: it starts with `export` and whitespace. */
const ENV_LOCAL_EXPORTED = /^export\s/;

/**
 * The names of env.local's assignments that don't start with `export`, each once, in the order they first appear.
 * Names only: a value is never read into the result.
 */
export function unexportedEnvLocalNames(text: string): string[] {
  const names: string[] = [];
  for (const rawLine of text.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith("#")) continue;
    const match = line.match(ENV_LOCAL_ASSIGNMENT);
    if (!match) continue;
    if (ENV_LOCAL_EXPORTED.test(line)) continue;
    const name = match[1]!;
    if (!names.includes(name)) names.push(name);
  }
  return names;
}

export type EnvLocalExportStatus =
  | { state: "absent"; path: string }
  | { state: "unreadable"; path: string; code: string }
  | { state: "exported"; path: string }
  | { state: "unexported"; path: string; names: string[] };

/** Whether every assignment in `<runtimeDir>/env.local` starts with `export`, as the doctor reports it. */
export function envLocalExportStatus(runtimeDir: string): EnvLocalExportStatus {
  const path = join(runtimeDir, "env.local");
  let text: string;
  try {
    text = readFileSync(path, "utf-8");
  } catch (error) {
    const code = (error as NodeJS.ErrnoException).code ?? "unknown error";
    if (code === "ENOENT") return { state: "absent", path };
    return { state: "unreadable", path, code };
  }
  const names = unexportedEnvLocalNames(text);
  return names.length ? { state: "unexported", path, names } : { state: "exported", path };
}
