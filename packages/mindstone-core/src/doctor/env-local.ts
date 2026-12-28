import { closeSync, constants, fstatSync, openSync, readFileSync } from "node:fs";
import { join } from "node:path";

/**
 * The runtime's env.local, read only to choose LINE NUMBERS for the doctor (#641). Nothing read from the file (no
 * name, no value, no part of a line) is ever returned from here, so nothing from it can reach the doctor's output:
 * the CLI, the JSON report or GET /admin/doctor. Names are compared inside scanEnvLocal and dropped there.
 */

/** The most of env.local the doctor reads. A bigger file is reported, never read (it would hold the event loop). */
export const ENV_LOCAL_MAX_BYTES = 1024 * 1024;

/**
 * An assignment as the CLI's own loader sees it (packages/mindstone-cli/bin/mindstone.js, loadEnvLocal), matched
 * against each line it reads, split on \r?\n and trimmed. That loader sets every such line in the environment;
 * scripts/env.sh sources the file with bash, where a line without `export` stays a shell variable unless its name
 * is already exported.
 */
const LOADER_ASSIGNMENT = /^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$/;

/**
 * The names scripts/env.sh exports itself before it sources env.local (its `export NAME=` lines, 8 to 30). Bash keeps
 * the export flag when env.local assigns one of them without `export`, so such a line does reach the gateway.
 * smoke-doctor-env-local.sh checks this list against scripts/env.sh. Names from our code, never from the file.
 */
export const ENV_SH_EXPORTED_NAMES: readonly string[] = Object.freeze([
  "MINDSTONE_AGENT_ROOT", "MINDSTONE_AGENT_RUNTIME_DIR", "PI_CODING_AGENT_DIR", "PI_CODING_AGENT_SESSION_DIR",
  "PI_PACKAGE_DIR", "PI_SKIP_VERSION_CHECK", "PI_OFFLINE", "MINDSTONE_AGENT_DATA_DIR", "MINDSTONE_AGENT_TOKEN_DIR",
  "MINDSTONE_AGENT_VECTOR_DIR", "MINDSTONE_AGENT_TRANSCRIPT_DIR", "MINDSTONE_AGENT_MEMORY_DIR",
  "MINDSTONE_AGENT_JOURNAL_DIR", "MINDSTONE_AGENT_LOG_PATH", "MINDSTONE_AGENT_MEMORY_INDEX_PATH",
  "MINDSTONE_AGENT_GATEWAY_HOST", "MINDSTONE_AGENT_GATEWAY_PORT",
]);

/**
 * An assignment command as bash reads it: only spaces and tabs separate words. Only `export` is read: a line that
 * starts with `declare`, `typeset` or `local` stops the reading, since the CLI's loader (the launchd service) skips
 * such a line entirely, and a pass for it would be false.
 */
const COMMAND_ASSIGNMENT = /^(export[ \t]+)?([A-Za-z_][A-Za-z0-9_]*)=/;

/** A command that starts with `declare`, `typeset` or `local`: the stop at such a line gets its own reason. */
const LOADER_SKIPS = /^(?:declare|typeset|local)(?:[ \t]|$)/;

/**
 * `export NAME [NAME...]` with no value, and at most a comment after it: it exports those names. A comment runs to the
 * end of the line, a CR included ([\s\S], not ".", which doesn't match a CR; a line holds no \n).
 */
const BARE_EXPORT = /^export((?:[ \t]+[A-Za-z_][A-Za-z0-9_]*)+)(?:[ \t]+(?:#[\s\S]*)?)?$/;

/** A line that, with its trailing CR set aside, is blank (spaces and tabs only) or a comment. */
const BLANK_OR_COMMENT = /^[ \t]*(?:#|$)/;

/** Characters JavaScript counts as white space (a BOM, a no-break space, a form feed, a CR, ...) that bash doesn't. */
const NOT_A_BASH_SPACE = /[^\S \t]/;

/** Characters that start shell syntax the doctor doesn't read when they appear unquoted in a value. */
const UNQUOTED_SPECIAL = new Set(["(", ")", "`", ";", "&", "|", "<", ">"]);

/** `$NAME` or `${NAME}`: the only expansions the doctor reads (they can't open anything that spans lines). */
const PARAMETER = /^\$(?:[A-Za-z_][A-Za-z0-9_]*|\{[A-Za-z_][A-Za-z0-9_]*\})/;

/** What the doctor reports about env.local: line numbers only (from 1), never anything read from the file. */
export type EnvLocalScan = {
  /**
   * Lines where bash assigns a variable without exporting it, and the CLI's loader loads the same one. Empty when the
   * reading stopped early (uncheckedFrom): a line past the stop could export them.
   */
  unexportedLines: number[];
  /** Lines that start a value spanning lines: the CLI's loader (the launchd service) reads only the first line. */
  multilineLines: number[];
  /**
   * How many lines of the whole file end in \r (Windows line endings) and, with that CR set aside, aren't blank or a
   * comment. Counted apart from the reading: where, or whether, it stops doesn't change this. A line inside a value
   * that spans lines counts as its own line (bash keeps its CR in the value).
   */
  crLines: number;
  /** Lines where a command starts with a character bash doesn't treat as a space. */
  badSpaceLines: number[];
  /** The first line the doctor doesn't read (shell syntax it doesn't model): nothing from there on is reported. */
  uncheckedFrom?: number;
  /** Set when the line at uncheckedFrom starts with `declare`, `typeset` or `local` (the CLI's loader skips it). */
  uncheckedReason?: "declare";
  /** The line of a quote that is never closed: bash fails there, so every start through scripts/env.sh does. */
  unclosedQuoteLine?: number;
};

type ValueEnd = { kind: "ok"; end: number } | { kind: "unsupported" } | { kind: "unclosed" };
const UNSUPPORTED: ValueEnd = { kind: "unsupported" };
const UNCLOSED: ValueEnd = { kind: "unclosed" };

/**
 * Reads one assignment's value as bash does, from `from` on line `start`, and says where it ends. Only a small
 * grammar is read: plain characters, a backslash escaping the next character, $NAME and ${NAME}, '...' (nothing
 * special inside), and "..." (only a backslash escape and $NAME or ${NAME} inside); the quoted forms may span lines.
 * After the value: nothing, or spaces and tabs and a comment. Anything else is "unsupported", and the doctor stops
 * reading there: it never guesses where a command it doesn't model ends.
 */
function readValue(lines: string[], start: number, from: number): ValueEnd {
  let index = start;
  let line = lines[index]!;
  let at = from;
  for (;;) {
    if (at >= line.length) return { kind: "ok", end: index };
    const ch = line[at]!;
    // A comment runs to the end of the line, a CR included ([\s\S]: "." doesn't match a CR, and a line holds no \n). A
    // space and then a CR with no "#" stays unsupported: bash reads the CR as another word.
    if (ch === " " || ch === "\t") return /^[ \t]+(?:#[\s\S]*)?$/.test(line.slice(at)) ? { kind: "ok", end: index } : UNSUPPORTED;
    if (ch === "'") {
      let close = line.indexOf("'", at + 1);
      while (close < 0) {
        index += 1;
        if (index >= lines.length) return UNCLOSED;
        line = lines[index]!;
        close = line.indexOf("'");
      }
      at = close + 1;
      continue;
    }
    if (ch === '"') {
      at += 1;
      for (;;) {
        if (at >= line.length) {
          index += 1;
          if (index >= lines.length) return UNCLOSED;
          line = lines[index]!;
          at = 0;
          continue;
        }
        const inner = line[at]!;
        if (inner === "\\") {
          at += 2;
          continue;
        }
        if (inner === '"') {
          at += 1;
          break;
        }
        if (inner === "`") return UNSUPPORTED;
        if (inner === "$") {
          if (line[at + 1] === "(") return UNSUPPORTED; // "$(...)": a command, whose quotes nest inside this one
          const quotedParameter = line.slice(at).match(PARAMETER);
          if (!quotedParameter) return UNSUPPORTED; // "${...}" with more than a name, "$1", "$$", ...
          at += quotedParameter[0].length;
          continue;
        }
        at += 1;
      }
      continue;
    }
    if (ch === "\\") {
      if (at === line.length - 1) return UNSUPPORTED; // a backslash at the end of the line: the command goes on
      at += 2;
      continue;
    }
    if (ch === "$") {
      if (line[at + 1] === "'") return UNSUPPORTED; // $'...': escapes the doctor doesn't read
      const parameter = line.slice(at).match(PARAMETER);
      if (!parameter) return UNSUPPORTED;
      at += parameter[0].length;
      continue;
    }
    if (UNQUOTED_SPECIAL.has(ch)) return UNSUPPORTED;
    at += 1;
  }
}

/**
 * Reads env.local as bash does, command by command, and only as far as it can be sure, to choose line numbers. The
 * commands it reads are blank lines, comments, `export NAME...` with no value, and `NAME=value` or
 * `export NAME=value` with a value in the small grammar of readValue (whose quoted forms may span lines, so a PEM
 * key's lines are part of its value). Anything else (a here-document, `$(...)`, a backtick, `${...}` with more than a
 * name, an array, `set -a`, two commands on a line, ...) stops the reading at its line, and nothing from there on is
 * reported but that line's number.
 *
 * A line is reported when bash assigns a variable there without `export`, the CLI's loader would load the same one
 * from that line, no `export` of it was read anywhere (bash keeps or adds the export flag either way), and it isn't
 * one of the names scripts/env.sh exports itself (ENV_SH_EXPORTED_NAMES). When the reading
 * stops early, no line is reported as unexported: a line past the stop could export it. A line that
 * starts with a character bash doesn't treat as a space is reported by its number; the reading goes on past it only
 * when it holds nothing that could span lines.
 */
export function scanEnvLocal(text: string): EnvLocalScan {
  // Kept only here, to drop a line whose variable an `export` exports: never returned.
  const assignedAt: Array<{ line: number; name: string }> = [];
  const exported = new Set<string>(ENV_SH_EXPORTED_NAMES);
  const badSpaceLines: number[] = [];
  const multilineLines: number[] = [];
  let uncheckedFrom: number | undefined;
  let uncheckedReason: "declare" | undefined;
  let unclosedQuoteLine: number | undefined;
  // bash splits commands on \n; a \r is an ordinary character to it (so a CRLF file's blank line is the command "\r").
  const lines = text.split("\n");
  for (let index = 0; index < lines.length; ) {
    const raw = lines[index]!;
    const lineNumber = index + 1;
    const rest = raw.replace(/^[ \t]+/, "");
    const afterExport = rest.match(/^export(\s+)/);
    if (/^\s/.test(rest) || (afterExport && NOT_A_BASH_SPACE.test(afterExport[1]!))) {
      badSpaceLines.push(lineNumber);
      if (/["'`$\\(<]/.test(raw)) {
        uncheckedFrom = lineNumber;
        break;
      }
      index += 1;
      continue;
    }
    if (rest === "" || rest.startsWith("#")) {
      index += 1;
      continue;
    }
    const bare = rest.match(BARE_EXPORT);
    if (bare) {
      for (const name of bare[1]!.trim().split(/[ \t]+/)) exported.add(name);
      index += 1;
      continue;
    }
    const assignment = rest.match(COMMAND_ASSIGNMENT);
    if (!assignment) {
      uncheckedFrom = lineNumber; // a command the doctor doesn't read
      if (LOADER_SKIPS.test(rest)) uncheckedReason = "declare";
      break;
    }
    const value = readValue(lines, index, raw.length - rest.length + assignment[0].length);
    if (value.kind === "unsupported") {
      uncheckedFrom = lineNumber;
      break;
    }
    if (value.kind === "unclosed") {
      unclosedQuoteLine = lineNumber;
      break;
    }
    if (assignment[1]) exported.add(assignment[2]!);
    else if (raw.replace(/\r$/, "").trim().match(LOADER_ASSIGNMENT)?.[1] === assignment[2]) assignedAt.push({ line: lineNumber, name: assignment[2]! });
    if (value.end > index) multilineLines.push(lineNumber);
    index = value.end + 1;
  }
  // Over the whole file, apart from the reading above, so a stop (or none) doesn't change it.
  const crLines = lines.filter((line) => line.endsWith("\r") && !BLANK_OR_COMMENT.test(line.slice(0, -1))).length;
  return {
    // Past a stop, a later line could export an earlier one: no claim then (the unchecked line says to check them all).
    unexportedLines: uncheckedFrom !== undefined ? [] : assignedAt.filter((entry) => !exported.has(entry.name)).map((entry) => entry.line),
    multilineLines,
    crLines,
    badSpaceLines,
    ...(uncheckedFrom !== undefined ? { uncheckedFrom } : {}),
    ...(uncheckedReason !== undefined ? { uncheckedReason } : {}),
    ...(unclosedQuoteLine !== undefined ? { unclosedQuoteLine } : {}),
  };
}

export type EnvLocalExportStatus =
  | { state: "absent"; path: string }
  | { state: "unreadable"; path: string; code: string }
  | { state: "tooLarge"; path: string; bytes: number }
  | ({ state: "read"; path: string } & EnvLocalScan);

/** An error's code (ENOENT, EACCES, ...) and never its message, which could quote something. */
function errorCode(error: unknown): string {
  const code = (error as NodeJS.ErrnoException | undefined)?.code;
  return typeof code === "string" && /^E[A-Z0-9]+$/.test(code) ? code : "unknown error";
}

/**
 * `<runtimeDir>/env.local` as the doctor reports it. Only a regular file is read, as scripts/env.sh's `[[ -f ]]`
 * does: it is opened without blocking and checked before reading, so a FIFO or a folder there is reported as
 * unreadable and never hangs the doctor (or the gateway serving GET /admin/doctor). A file over ENV_LOCAL_MAX_BYTES
 * is reported and not read.
 */
export function envLocalExportStatus(runtimeDir: string): EnvLocalExportStatus {
  const path = join(runtimeDir, "env.local");
  let fd: number;
  try {
    fd = openSync(path, constants.O_RDONLY | (constants.O_NONBLOCK ?? 0));
  } catch (error) {
    const code = errorCode(error);
    if (code === "ENOENT") return { state: "absent", path };
    return { state: "unreadable", path, code };
  }
  try {
    const stat = fstatSync(fd);
    if (!stat.isFile()) return { state: "unreadable", path, code: "not a regular file" };
    if (stat.size > ENV_LOCAL_MAX_BYTES) return { state: "tooLarge", path, bytes: stat.size };
    return { state: "read", path, ...scanEnvLocal(readFileSync(fd, "utf-8")) };
  } catch (error) {
    return { state: "unreadable", path, code: errorCode(error) };
  } finally {
    closeSync(fd);
  }
}

/**
 * What scripts/env.sh needs before it sources `<runtimeDir>/env.local` (#686), from the same reading the doctor
 * uses: one line of fixed words and at most one line number, never text from the file.
 * - `spaces N`: line N has a character bash doesn't treat as a space; bash always stops there.
 * - `unclosed N`: line N opens a quote that is never closed; bash always stops there.
 * - `unchecked N`: the doctor doesn't read the shell syntax from line N on. That may be valid bash (a here-document,
 *   `$(...)`, `set -a`), so scripts/env.sh still sources the file and uses N only in its message if bash stops.
 * - `ok`, `absent`, `unreadable`, `tooLarge`: nothing to point at.
 * The first line bash stops on wins when there are both.
 */
export function envLocalShellVerdict(runtimeDir: string): string {
  const status = envLocalExportStatus(runtimeDir);
  if (status.state !== "read") return status.state;
  const stops: Array<[string, number]> = [];
  if (status.badSpaceLines.length > 0) stops.push(["spaces", Math.min(...status.badSpaceLines)]);
  if (status.unclosedQuoteLine !== undefined) stops.push(["unclosed", status.unclosedQuoteLine]);
  if (stops.length > 0) {
    const [kind, line] = stops.sort((a, b) => a[1] - b[1])[0]!;
    return `${kind} ${line}`;
  }
  if (status.uncheckedFrom !== undefined) return `unchecked ${status.uncheckedFrom}`;
  return "ok";
}
