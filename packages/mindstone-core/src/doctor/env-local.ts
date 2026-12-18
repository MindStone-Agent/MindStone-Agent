import { closeSync, constants, fstatSync, openSync, readFileSync } from "node:fs";
import { join } from "node:path";

/**
 * What counts as an assignment in the runtime's env.local for the CLI's own loader
 * (packages/mindstone-cli/bin/mindstone.js, loadEnvLocal), matched against each line it reads (split on \r?\n and
 * trimmed). That loader sets every such line in the process environment. scripts/env.sh sources the file with bash
 * instead, where a line without `export` stays a shell variable unless its name is already exported (#641).
 */
export const ENV_LOCAL_ASSIGNMENT = /^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$/;

/** The same assignment as bash reads it: only spaces and tabs separate words. */
const BASH_ASSIGNMENT = /^(?:export[ \t]+)?([A-Za-z_][A-Za-z0-9_]*)=/;

/** An assignment that bash exports: `export`, then a space or a tab. */
const ENV_LOCAL_EXPORTED = /^export[ \t]/;

/** Characters JavaScript counts as white space (a BOM, a no-break space, a form feed, a CR, ...) that bash doesn't. */
const NOT_A_BASH_SPACE = /[^\S \t]/;

/** Characters before which an unquoted `#` starts a comment in bash (a word starts there). */
const WORD_BREAK = new Set([" ", "\t", ";", "&", "|", "(", ")", "<", ">"]);

export type EnvLocalScan = {
  /** Names bash would assign without exporting them, each once, in the order they first appear. Never values. */
  unexported: string[];
  /** Line numbers (from 1) where a command starts with a character bash doesn't treat as a space. Never content. */
  badSpaceLines: number[];
};

/**
 * Reads env.local as bash does, line by line with its quote state: a value that opens a `"`, `'` or `$'` it doesn't
 * close continues on the next lines, a backslash escapes the next character (except inside `'...'`), a line ending in
 * an unquoted backslash continues on the next, and an unquoted `#` at the start of a word starts a comment. Only a
 * line where bash starts a new command is looked at, so the lines of a multi-line value (a PEM key's base64, which
 * can read as `NAME==`) are never taken for assignments. Such a line is reported when bash would assign a name
 * there without `export` and the CLI's loader would load that same name; or, by line number only, when it starts
 * with a character bash doesn't treat as a space (bash then fails on it, and so does every start through
 * scripts/env.sh). Not modeled: command substitution and here-documents spanning lines.
 */
export function scanEnvLocal(text: string): EnvLocalScan {
  const unexported: string[] = [];
  const seen = new Set<string>();
  const badSpaceLines: number[] = [];
  // bash splits commands on \n; a \r is an ordinary character to it (so a CRLF file's blank line is the command "\r").
  const lines = text.split("\n");
  let open: '"' | "'" | "$'" | undefined;
  let continued = false;
  for (let index = 0; index < lines.length; index += 1) {
    const raw = lines[index]!;
    const commandStarts = open === undefined && !continued;
    if (commandStarts) {
      const rest = raw.replace(/^[ \t]+/, "");
      const afterExport = rest.match(/^export(\s+)/);
      if (/^\s/.test(rest) || (afterExport && NOT_A_BASH_SPACE.test(afterExport[1]!))) {
        badSpaceLines.push(index + 1);
      } else if (rest && !rest.startsWith("#") && !ENV_LOCAL_EXPORTED.test(rest)) {
        const bash = rest.match(BASH_ASSIGNMENT);
        const loader = raw.replace(/\r$/, "").trim().match(ENV_LOCAL_ASSIGNMENT);
        if (bash && loader && bash[1] === loader[1] && !seen.has(bash[1]!)) {
          seen.add(bash[1]!);
          unexported.push(bash[1]!);
        }
      }
    }
    // Carry the quote state through this line.
    continued = false;
    let wordStart = true;
    for (let at = 0; at < raw.length; at += 1) {
      const ch = raw[at]!;
      // Inside a quote nothing starts a word: a `#` right after the closing quote is part of the same word.
      if (open === "'") {
        if (ch === "'") open = undefined;
        wordStart = false;
        continue;
      }
      if (open === '"' || open === "$'") {
        if (ch === "\\") at += 1;
        else if (ch === (open === '"' ? '"' : "'")) open = undefined;
        wordStart = false;
        continue;
      }
      if (ch === "\\") {
        if (at === raw.length - 1) continued = true;
        at += 1;
        wordStart = false;
        continue;
      }
      if (ch === "#" && wordStart) break;
      if (ch === "'") open = "'";
      else if (ch === '"') open = '"';
      else if (ch === "$" && raw[at + 1] === "'") {
        open = "$'";
        at += 1;
      }
      wordStart = WORD_BREAK.has(ch);
    }
  }
  return { unexported, badSpaceLines };
}

/** The names of env.local's assignments that bash wouldn't export (scanEnvLocal). Names only, never values. */
export function unexportedEnvLocalNames(text: string): string[] {
  return scanEnvLocal(text).unexported;
}

export type EnvLocalExportStatus =
  | { state: "absent"; path: string }
  | { state: "unreadable"; path: string; code: string }
  | ({ state: "read"; path: string } & EnvLocalScan);

/**
 * `<runtimeDir>/env.local` as the doctor reports it. Only a regular file is read, as scripts/env.sh's `[[ -f ]]`
 * does: it is opened without blocking and checked before reading, so a FIFO or a folder there is reported as
 * unreadable and never hangs the doctor (or the gateway serving GET /admin/doctor).
 */
export function envLocalExportStatus(runtimeDir: string): EnvLocalExportStatus {
  const path = join(runtimeDir, "env.local");
  let fd: number;
  try {
    fd = openSync(path, constants.O_RDONLY | (constants.O_NONBLOCK ?? 0));
  } catch (error) {
    const code = (error as NodeJS.ErrnoException).code ?? "unknown error";
    if (code === "ENOENT") return { state: "absent", path };
    return { state: "unreadable", path, code };
  }
  try {
    if (!fstatSync(fd).isFile()) return { state: "unreadable", path, code: "not a regular file" };
    return { state: "read", path, ...scanEnvLocal(readFileSync(fd, "utf-8")) };
  } catch (error) {
    return { state: "unreadable", path, code: (error as NodeJS.ErrnoException).code ?? "unknown error" };
  } finally {
    closeSync(fd);
  }
}
