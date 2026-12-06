/**
 * Release checks (#322): the gateway asks GitHub's releases API whether a newer
 * MindStone-Agent release than its own version is published, and keeps the
 * answer in `<dataDir>/admin/updates.json` for the admin API to read.
 *
 * - Read-only: it never downloads, installs or changes anything. Installing an
 *   update is the host updater's job, and only on an admin's request.
 * - `updates.check: false` turns it off completely (air-gapped installs): no
 *   request is made, by the timer or by "Check now". The timer still re-reads
 *   the config at each interval (so turning checks on needs no restart), and a
 *   config that can't be read counts as off: it fails closed.
 * - Drafts are ignored; pre-releases count, since every release so far is a beta.
 */
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { randomBytes } from "node:crypto";
import type { MindStoneConfig } from "@mindstone-agent/core";

export const DEFAULT_UPDATES_REPO = "MindStone-Agent/MindStone-Agent";
export const DEFAULT_INTERVAL_HOURS = 24;
const MIN_INTERVAL_HOURS = 1;
const MAX_INTERVAL_HOURS = 168;
/** The first check waits a little after start, so a restart loop doesn't hammer the API. */
const FIRST_CHECK_DELAY_MS = 2 * 60 * 1000;
const REQUEST_TIMEOUT_MS = 15_000;
const NOTES_LIMIT = 20_000;
const REPO_PATTERN = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;
/** The most of an API answer read: a page of releases is far smaller. */
const BODY_LIMIT = 2 * 1024 * 1024;

function validRepo(repo: unknown): repo is string {
  return typeof repo === "string" && REPO_PATTERN.test(repo) && !repo.split("/").some((part) => /^\.+$/.test(part));
}

export type UpdatesSettings = { check: boolean; intervalHours: number; repo: string };

export type ReleaseInfo = {
  version: string;
  tag: string;
  url: string;
  publishedAt: string | null;
  prerelease: boolean;
  /** The release notes (Markdown), cut at 20,000 characters. */
  notes: string;
  /** The MindStone Console version the release was tested with, when its notes name one. */
  consoleVersion: string | null;
};

export type UpdateState = {
  checkedAt: string | null;
  latest: ReleaseInfo | null;
  /** Why the last check failed; the last good `latest` is kept. */
  error: string | null;
};

/** The `updates` section with its defaults; an out-of-range interval is clamped, a malformed repo falls back to the default. */
export function updatesSettings(config: MindStoneConfig | undefined): UpdatesSettings {
  const raw = (config as { updates?: unknown } | undefined)?.updates;
  // A section that is set but isn't an object ("updates": false, null, "off") is off.
  if (raw !== undefined && (raw === null || typeof raw !== "object" || Array.isArray(raw))) {
    return { check: false, intervalHours: DEFAULT_INTERVAL_HOURS, repo: DEFAULT_UPDATES_REPO };
  }
  const section = raw as { check?: unknown; intervalHours?: unknown; repo?: unknown } | undefined;
  const hours = typeof section?.intervalHours === "number" && Number.isFinite(section.intervalHours) ? section.intervalHours : DEFAULT_INTERVAL_HOURS;
  const repo = validRepo(section?.repo) ? section.repo : DEFAULT_UPDATES_REPO;
  return {
    // On unless set; anything set but true (false, "false", 0) is off.
    check: section?.check === undefined ? true : section.check === true,
    intervalHours: Math.min(MAX_INTERVAL_HOURS, Math.max(MIN_INTERVAL_HOURS, hours)),
    repo,
  };
}

let cachedVersion: string | null | undefined;
/** This install's MindStone-Agent version: the repository root's package.json (named mindstone-agent). */
export function gatewayVersion(): string | null {
  if (cachedVersion !== undefined) return cachedVersion;
  cachedVersion = null;
  // src/update-check.ts and dist/update-check.js both sit two levels under packages/.
  const root = fileURLToPath(new URL("../../../", import.meta.url));
  try {
    const pkg = JSON.parse(readFileSync(join(root, "package.json"), "utf8")) as { name?: unknown; version?: unknown };
    if (pkg.name === "mindstone-agent" && typeof pkg.version === "string") cachedVersion = pkg.version;
  } catch {
    // No root package.json (an unusual layout): the version is unknown.
  }
  return cachedVersion;
}

type ParsedVersion = { core: [number, number, number]; pre: string[] };
const VERSION_PATTERN = /^v?(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/;

export function parseVersion(text: string): ParsedVersion | null {
  const match = VERSION_PATTERN.exec(text.trim());
  if (!match || text.length > 100) return null;
  const pre = match[4] ? match[4].split(".") : [];
  // Semver: no empty identifier, and no leading zero in a numeric one.
  if (pre.some((part) => part === "" || /^0\d+$/.test(part))) return null;
  return { core: [Number(match[1]), Number(match[2]), Number(match[3])], pre };
}

/** Semantic-version order: negative when a is older than b. Unparseable versions sort first. */
export function compareVersions(a: string, b: string): number {
  const pa = parseVersion(a);
  const pb = parseVersion(b);
  if (!pa || !pb) return pa ? 1 : pb ? -1 : 0;
  for (let i = 0; i < 3; i += 1) if (pa.core[i] !== pb.core[i]) return pa.core[i] - pb.core[i];
  // A release outranks its own pre-releases.
  if (pa.pre.length === 0 || pb.pre.length === 0) return pb.pre.length - pa.pre.length;
  for (let i = 0; i < Math.max(pa.pre.length, pb.pre.length); i += 1) {
    const x = pa.pre[i];
    const y = pb.pre[i];
    if (x === undefined) return -1;
    if (y === undefined) return 1;
    const nx = /^\d+$/.test(x) ? Number(x) : null;
    const ny = /^\d+$/.test(y) ? Number(y) : null;
    if (nx !== null && ny !== null) { if (nx !== ny) return nx - ny; continue; }
    if (nx !== null) return -1;
    if (ny !== null) return 1;
    if (x !== y) return x < y ? -1 : 1;
  }
  return 0;
}

/** The Console version a release's notes name: "MindStone Console 0.1.0-beta" or "MindStone Console v0.1.0-beta". */
export function consoleVersionFromNotes(notes: string): string | null {
  const match = /MindStone Console\W{0,4}v?(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)/.exec(notes);
  if (!match) return null;
  const version = match[1].replace(/[.-]+$/, "");
  return parseVersion(version) ? version : null;
}

type GitHubRelease = { tag_name?: unknown; html_url?: unknown; published_at?: unknown; prerelease?: unknown; draft?: unknown; body?: unknown };

/** The newest published (non-draft) release with a version tag, or null when there is none. */
export function newestRelease(releases: unknown): ReleaseInfo | null {
  if (!Array.isArray(releases)) throw new Error("the releases API did not answer with a list");
  let best: ReleaseInfo | null = null;
  for (const raw of releases as GitHubRelease[]) {
    if (!raw || typeof raw !== "object" || raw.draft === true) continue;
    if (typeof raw.tag_name !== "string" || !parseVersion(raw.tag_name)) continue;
    const version = raw.tag_name.replace(/^v/, "");
    if (best && compareVersions(version, best.version) <= 0) continue;
    const notes = typeof raw.body === "string" ? raw.body.slice(0, NOTES_LIMIT) : "";
    best = {
      version,
      tag: raw.tag_name,
      // Only a link to a GitHub page is passed on.
      url: typeof raw.html_url === "string" && raw.html_url.startsWith("https://github.com/") && raw.html_url.length <= 500 ? raw.html_url : "",
      publishedAt: typeof raw.published_at === "string" && raw.published_at.length <= 40 ? raw.published_at : null,
      prerelease: raw.prerelease === true,
      notes,
      consoleVersion: consoleVersionFromNotes(notes),
    };
  }
  return best;
}

export function updateStatePath(dataDir: string): string {
  return join(dataDir, "admin", "updates.json");
}

export function readUpdateState(dataDir: string): UpdateState {
  const empty: UpdateState = { checkedAt: null, latest: null, error: null };
  const file = updateStatePath(dataDir);
  if (!existsSync(file)) return empty;
  try {
    const parsed = JSON.parse(readFileSync(file, "utf8")) as Partial<UpdateState>;
    return { checkedAt: parsed.checkedAt ?? null, latest: parsed.latest ?? null, error: parsed.error ?? null };
  } catch {
    return empty;
  }
}

function writeUpdateState(dataDir: string, state: UpdateState): void {
  const file = updateStatePath(dataDir);
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  const temporary = `${file}.${randomBytes(4).toString("hex")}.tmp`;
  writeFileSync(temporary, `${JSON.stringify(state, null, 2)}\n`, { mode: 0o600 });
  renameSync(temporary, file);
}

/** The releases API's base; a smoke points it at a stub. */
function apiBase(): string {
  return (process.env.MINDSTONE_UPDATES_API_BASE ?? "https://api.github.com").replace(/\/+$/, "");
}

/** Asks the releases API once, records the answer (or the error, keeping the last good answer) and returns the new state. */
export async function checkForUpdates(input: { config: MindStoneConfig | undefined; dataDir: string; fetchImpl?: typeof fetch; now?: () => Date }): Promise<UpdateState> {
  const settings = updatesSettings(input.config);
  if (!settings.check) throw new Error("update checks are off (updates.check is false)");
  const previous = readUpdateState(input.dataDir);
  const checkedAt = (input.now ?? (() => new Date()))().toISOString();
  const fetchImpl = input.fetchImpl ?? fetch;
  let state: UpdateState;
  try {
    const response = await fetchImpl(`${apiBase()}/repos/${settings.repo}/releases?per_page=30`, {
      headers: { accept: "application/vnd.github+json", "user-agent": `MindStone-Agent/${gatewayVersion() ?? "unknown"}` },
      signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
    });
    if (!response.ok) throw new Error(`the releases API answered ${response.status}`);
    const text = await response.text();
    if (text.length > BODY_LIMIT) throw new Error("the releases API answer is too large");
    state = { checkedAt, latest: newestRelease(JSON.parse(text)), error: null };
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    state = { checkedAt, latest: previous.latest, error: message.slice(0, 300) };
  }
  writeUpdateState(input.dataDir, state);
  return state;
}

/** What `GET /admin/updates` answers. */
export function updatesView(config: MindStoneConfig | undefined, dataDir: string): Record<string, unknown> {
  const settings = updatesSettings(config);
  const state = readUpdateState(dataDir);
  const current = gatewayVersion();
  const updateAvailable = Boolean(current && state.latest && compareVersions(state.latest.version, current) > 0);
  return {
    current: { version: current },
    check: settings,
    checkedAt: state.checkedAt,
    latest: state.latest,
    updateAvailable,
    error: state.error,
    ...(installerKind() ? { installer: installerKind() } : {}),
    ...(localSourceInstall() ? { localSource: localSourceInstall() } : {}),
  };
}

/**
 * Which installer made this install (#357): `sh` (install-stack.sh, macOS and Linux) or `ps1` (install-stack.ps1,
 * Windows), from MINDSTONE_INSTALLER, which each writes to the stack's .env and compose passes in. Anything else, or
 * unset (a stack started another way), is unknown: the Console then points at the README instead of a command.
 */
export function installerKind(env: NodeJS.ProcessEnv = process.env): "sh" | "ps1" | undefined {
  const value = env.MINDSTONE_INSTALLER?.trim();
  return value === "sh" || value === "ps1" ? value : undefined;
}

/**
 * Which half of the install was built from a local checkout (#375): `both` (MindStone-Agent and the Console, as in one
 * repository with the Console in console/), `msa` (the Console cloned at its ref), or `console` (MindStone-Agent from
 * GitHub), from MINDSTONE_LOCAL_SOURCE, which install-stack.sh and install-stack.ps1 write to the stack's .env (`0`
 * for none). A half from a checkout ignores its ref and a half from GitHub doesn't, so the Console gives each case its
 * own update command. Anything else is undefined.
 */
export function localSourceInstall(env: NodeJS.ProcessEnv = process.env): "both" | "msa" | "console" | undefined {
  const value = env.MINDSTONE_LOCAL_SOURCE?.trim();
  return value === "both" || value === "msa" || value === "console" ? value : undefined;
}

export type UpdateChecks = { stop: () => void };

/**
 * Checks on a timer (first after two minutes, then every `intervalHours`). The
 * config is read again at each tick, so turning checks off stops the next request.
 */
export function startUpdateChecks(input: { load: () => { config?: MindStoneConfig }; dataDir: string; log?: (line: string) => void }): UpdateChecks {
  const log = input.log ?? ((line: string) => console.log(line));
  let timer: NodeJS.Timeout | undefined;
  let stopped = false;
  const schedule = (ms: number) => {
    if (stopped) return;
    timer = setTimeout(tick, ms);
    timer.unref();
  };
  const tick = async () => {
    // A config that can't be read counts as checks off: an air-gapped install
    // with a typo in its config must still make no request.
    let config: MindStoneConfig | undefined;
    let readable = false;
    try { const loaded = input.load() as { config?: MindStoneConfig; error?: unknown }; config = loaded.config; readable = Boolean(loaded.config) && !loaded.error; } catch { readable = false; }
    const settings = updatesSettings(config);
    if (readable && settings.check) {
      const state = await checkForUpdates({ config, dataDir: input.dataDir }).catch((error: unknown) => ({ error: error instanceof Error ? error.message : String(error) }) as Partial<UpdateState>);
      if (state.error) log(`[mindstone] update check failed: ${state.error}`);
    }
    schedule(settings.intervalHours * 60 * 60 * 1000);
  };
  // A smoke shortens the first delay to see the timer fire (or not).
  const firstDelay = Number(process.env.MINDSTONE_UPDATES_FIRST_CHECK_MS);
  schedule(Number.isFinite(firstDelay) && firstDelay >= 100 ? firstDelay : FIRST_CHECK_DELAY_MS);
  return { stop: () => { stopped = true; if (timer) clearTimeout(timer); } };
}
