import { levelHasClearedModel, matchClearance, patternShadows } from "./clearance.js";
import { DEFAULT_CLASSIFICATION_LEVELS, levelOrder, levelRank, type ClassificationLevelOrder } from "./levels.js";
import {
  CLASSIFICATION_DETECTOR_CATEGORIES,
  type ClassificationClearanceRule,
  type ClassificationDetectorCategory,
  type ClassificationLevelConfig,
  type ClassificationUnclearedOutcome,
  type ClassificationZoneConfig,
  type ClassificationZoneKind,
} from "./types.js";

/** A resolved outcome for one level (§4.2). */
export type ResolvedClassificationOutcome = {
  readonly uncleared: ClassificationUnclearedOutcome;
  readonly routeTo: readonly string[];
  readonly else: "refuse" | "approval";
  readonly history?: "redact";
};

export type ResolvedClassificationDetector = {
  readonly enabled: boolean;
  readonly level: string;
  readonly toolOutput: "mask" | "raise";
};

/**
 * A checked, resolved and frozen `classification` block: what decide() and the detectors read.
 * Built only by resolveClassificationPolicy, from a config that validated.
 */
export type ClassificationPolicy = {
  readonly enabled: boolean;
  readonly order: ClassificationLevelOrder;
  readonly defaultLevel: string;
  readonly injectLevel: string;
  readonly hostLevel: string;
  readonly legacyLevel: string;
  readonly clearance: readonly ClassificationClearanceRule[];
  /** By level id. A level with none refuses an uncleared destination. */
  readonly outcomes: Readonly<Record<string, ResolvedClassificationOutcome>>;
  readonly zones: readonly ClassificationZoneConfig[];
  readonly detectors: Readonly<Record<ClassificationDetectorCategory, ResolvedClassificationDetector>>;
  readonly memoryMaxLevel: string;
  readonly excerptMaxLevel: string;
};

export type ClassificationConfigProblems = { errors: string[]; warnings: string[] };

export type ResolvedClassificationPolicy =
  | ({ ok: true; policy: ClassificationPolicy } & ClassificationConfigProblems)
  | ({ ok: false; policy?: undefined } & ClassificationConfigProblems);

const KNOWN_KEYS = new Set([
  "enabled",
  "levels",
  "defaultLevel",
  "injectLevel",
  "hostLevel",
  "legacyLevel",
  "models",
  "outcomes",
  "zones",
  "detectors",
  "memory",
  "events",
  "decisionModel",
]);
const LEVEL_ID = /^[a-z0-9][a-z0-9_-]{0,31}$/;
const ZONE_ID = /^[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}$/;
// No whitespace or control characters; `*` is the only wildcard and everything else is literal.
const PATTERN = /^[^\s\u0000-\u001f\u007f]{1,200}$/;
const ZONE_KINDS: readonly ClassificationZoneKind[] = ["agent_files", "memory", "kb", "kb_source", "connector", "mcp_server", "sandbox_path"];
const ZONE_KINDS_WITH_TARGET = new Set<ClassificationZoneKind>(["kb", "kb_source", "connector", "mcp_server", "sandbox_path"]);
const ZONE_KINDS_WITH_CEILING = new Set<ClassificationZoneKind>(["connector", "mcp_server"]);
const OUTCOMES: readonly ClassificationUnclearedOutcome[] = ["route", "redact", "refuse", "approval"];
/** The §2.5 table's default levels, by id. A level set without that id must name one. */
const DETECTOR_DEFAULT_LEVEL: Record<ClassificationDetectorCategory, string> = {
  credential: "restricted",
  payment_card: "confidential",
  us_ssn: "confidential",
  iban: "confidential",
};

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function describe(value: unknown): string {
  return JSON.stringify(value) ?? String(value);
}

/**
 * Checks a raw `classification` block (§1.1) and, when it holds, resolves it. `undefined` is the
 * default policy: off, the four default levels, no rules. Problems name config paths and values,
 * never content. Nothing here reads files or the clock.
 */
export function resolveClassificationPolicy(raw: unknown): ResolvedClassificationPolicy {
  const errors: string[] = [];
  const warnings: string[] = [];
  const block: Record<string, unknown> = raw === undefined || raw === null ? {} : isRecord(raw) ? raw : {};
  if (raw !== undefined && raw !== null && !isRecord(raw)) errors.push(`classification must be an object, got ${describe(raw)}`);

  for (const key of Object.keys(block)) {
    if (!KNOWN_KEYS.has(key)) warnings.push(`classification.${key} is not a known setting and is ignored`);
  }

  let enabled = false;
  if (block.enabled !== undefined) {
    if (typeof block.enabled !== "boolean") errors.push(`classification.enabled must be true or false, got ${describe(block.enabled)}`);
    else enabled = block.enabled;
  }

  // Levels (§1.1): 2 to 8, unique stable ids, display names.
  let levels: ClassificationLevelConfig[] = DEFAULT_CLASSIFICATION_LEVELS.map((level) => ({ ...level }));
  if (block.levels !== undefined) {
    if (!Array.isArray(block.levels)) {
      errors.push("classification.levels must be a list of { id, name }, lowest first");
    } else {
      const parsed: ClassificationLevelConfig[] = [];
      const seen = new Set<string>();
      block.levels.forEach((entry, index) => {
        const path = `classification.levels[${index}]`;
        if (!isRecord(entry)) return void errors.push(`${path} must be { id, name }`);
        const { id, name } = entry;
        if (typeof id !== "string" || !LEVEL_ID.test(id)) return void errors.push(`${path}.id must be 1 to 32 lower-case letters, digits, "_" or "-", starting with a letter or digit; got ${describe(id)}`);
        if (seen.has(id)) return void errors.push(`${path}.id "${id}" is used by an earlier level`);
        seen.add(id);
        if (typeof name !== "string" || name.trim() === "" || name.length > 64 || /[\u0000-\u001f\u007f]/.test(name)) {
          return void errors.push(`${path}.name must be 1 to 64 characters of display text`);
        }
        parsed.push({ id, name: name.trim() });
      });
      if (block.levels.length < 2 || block.levels.length > 8) errors.push(`classification.levels must hold 2 to 8 levels, got ${block.levels.length}`);
      if (parsed.length >= 1 && parsed.length === block.levels.length) levels = parsed;
    }
  }
  // Every later check names levels: with a broken level set they would cite the wrong one.
  if (errors.length > 0) return { ok: false, errors, warnings };
  const order = levelOrder(levels);
  const isLevel = (value: unknown): value is string => typeof value === "string" && order.rank.has(value);
  const levelAt = (path: string, value: unknown): string | undefined => {
    if (value === undefined) return undefined;
    if (!isLevel(value)) {
      errors.push(`${path} must name a level (${levels.map((level) => level.id).join(", ")}), got ${describe(value)}`);
      return undefined;
    }
    return value;
  };
  /** A setting whose default is a named level: a level set without that name must set it. */
  const namedDefault = (path: string, value: unknown, fallbackId: string): string => {
    const set = levelAt(path, value);
    if (set) return set;
    if (value !== undefined) return order.top;
    if (order.rank.has(fallbackId)) return fallbackId;
    errors.push(`${path} must be set: its default "${fallbackId}" isn't one of these levels`);
    return order.top;
  };

  // Fail-open (D5): unlabelled content counts as the lowest level, and the others follow it.
  const defaultLevel = levelAt("classification.defaultLevel", block.defaultLevel) ?? order.bottom;
  const injectLevel = levelAt("classification.injectLevel", block.injectLevel) ?? defaultLevel;
  const hostLevel = levelAt("classification.hostLevel", block.hostLevel) ?? defaultLevel;
  const legacyLevel = levelAt("classification.legacyLevel", block.legacyLevel) ?? defaultLevel;

  // The model table (§4.1): first match wins; an unmatched model gets the top level.
  const clearance: ClassificationClearanceRule[] = [];
  if (block.models !== undefined) {
    if (!isRecord(block.models)) errors.push("classification.models must be an object with a clearance list");
    else {
      for (const key of Object.keys(block.models)) {
        if (key !== "clearance") warnings.push(`classification.models.${key} is not a known setting and is ignored`);
      }
      const rules = block.models.clearance;
      if (rules !== undefined && !Array.isArray(rules)) errors.push("classification.models.clearance must be a list of { match, level }");
      if (Array.isArray(rules) && rules.length > 200) errors.push(`classification.models.clearance holds ${rules.length} rules; at most 200`);
      if (Array.isArray(rules) && rules.length <= 200) {
        rules.forEach((rule, index) => {
          const path = `classification.models.clearance[${index}]`;
          if (!isRecord(rule)) return void errors.push(`${path} must be { match, level }`);
          if (typeof rule.match !== "string" || !PATTERN.test(rule.match)) {
            return void errors.push(`${path}.match must be a model id or pattern of 1 to 200 characters with no spaces, got ${describe(rule.match)}`);
          }
          const level = levelAt(`${path}.level`, rule.level);
          if (!level) return;
          const shadowedBy = clearance.findIndex((earlier) => patternShadows(earlier.match, rule.match as string));
          if (shadowedBy !== -1) {
            return void errors.push(
              `${path} ("${rule.match}") is never reached: the earlier rule "${clearance[shadowedBy].match}" matches every id it matches (first match wins), so the table would not say what applies`,
            );
          }
          clearance.push({ match: rule.match, level });
        });
      }
    }
  }

  // Outcomes (§4.2), per level.
  const outcomes: Record<string, ResolvedClassificationOutcome> = Object.create(null);
  if (block.outcomes !== undefined) {
    if (!isRecord(block.outcomes)) errors.push("classification.outcomes must be an object keyed by level id");
    else {
      for (const [levelId, value] of Object.entries(block.outcomes)) {
        const path = `classification.outcomes.${levelId}`;
        if (!isLevel(levelId)) {
          errors.push(`${path}: "${levelId}" is not a level`);
          continue;
        }
        if (!isRecord(value)) {
          errors.push(`${path} must be { uncleared, routeTo?, else? }`);
          continue;
        }
        const uncleared = value.uncleared;
        if (typeof uncleared !== "string" || !OUTCOMES.includes(uncleared as ClassificationUnclearedOutcome)) {
          errors.push(`${path}.uncleared must be one of ${OUTCOMES.join(", ")}, got ${describe(uncleared)}`);
          continue;
        }
        let otherwise: "refuse" | "approval" = "refuse";
        if (value.else !== undefined) {
          if (value.else !== "refuse" && value.else !== "approval") errors.push(`${path}.else must be refuse or approval, got ${describe(value.else)}`);
          else otherwise = value.else;
        }
        let routeTo: string[] = [];
        if (value.routeTo !== undefined) {
          const list = typeof value.routeTo === "string" ? [value.routeTo] : value.routeTo;
          if (!Array.isArray(list) || list.length === 0 || list.some((model) => typeof model !== "string" || !PATTERN.test(model) || model.includes("*"))) {
            errors.push(`${path}.routeTo must be a model id or a non-empty list of model ids (no patterns)`);
          } else {
            routeTo = list as string[];
            for (const model of routeTo) {
              const cleared = matchClearance(order, clearance, model);
              if (levelRank(order, cleared.level) < levelRank(order, levelId)) {
                errors.push(`${path}.routeTo "${model}" is cleared only for ${cleared.level} (${cleared.ruleId}), so it can't take ${levelId} content`);
              }
            }
          }
        } else if (uncleared === "route") {
          warnings.push(`${path} routes with no routeTo, so ${otherwise} always applies`);
        }
        if (value.history !== undefined && value.history !== "redact") errors.push(`${path}.history must be "redact" when set`);
        if ((uncleared === "approval" || otherwise === "approval") && !levelHasClearedModel(order, clearance, levelId)) {
          errors.push(
            `${path} uses approval, but no model is cleared for ${levelId}: an approval can't grant what the table forbids (§4.4), so use refuse`,
          );
        }
        if (levelRank(order, levelId) === 0) warnings.push(`${path} never applies: every destination is cleared for the lowest level`);
        outcomes[levelId] = Object.freeze({
          uncleared: uncleared as ClassificationUnclearedOutcome,
          routeTo: Object.freeze([...routeTo]),
          else: otherwise,
          ...(value.history === "redact" ? { history: "redact" as const } : {}),
        });
      }
    }
  }

  // Zones (§5.1): validated here, enforced from PR 6.
  const zones: ClassificationZoneConfig[] = [];
  if (block.zones !== undefined) {
    if (!Array.isArray(block.zones)) errors.push("classification.zones must be a list");
    else {
      const ids = new Set<string>();
      const ceilings = new Set<string>();
      block.zones.forEach((zone, index) => {
        const path = `classification.zones[${index}]`;
        if (!isRecord(zone)) return void errors.push(`${path} must be { id, kind, level, … }`);
        if (typeof zone.id !== "string" || !ZONE_ID.test(zone.id)) return void errors.push(`${path}.id must be 1 to 64 letters, digits, "_", ".", ":" or "-", got ${describe(zone.id)}`);
        if (ids.has(zone.id)) return void errors.push(`${path}.id "${zone.id}" is used by an earlier zone`);
        ids.add(zone.id);
        if (typeof zone.kind !== "string" || !ZONE_KINDS.includes(zone.kind as ClassificationZoneKind)) {
          return void errors.push(`${path}.kind must be one of ${ZONE_KINDS.join(", ")}, got ${describe(zone.kind)}`);
        }
        const kind = zone.kind as ClassificationZoneKind;
        if (ZONE_KINDS_WITH_TARGET.has(kind) && (typeof zone.target !== "string" || zone.target.trim() === "")) {
          return void errors.push(`${path}.target must name the ${kind} the zone covers`);
        }
        const level = levelAt(`${path}.level`, zone.level);
        if (zone.level === undefined) errors.push(`${path}.level must be set`);
        const ceiling = levelAt(`${path}.maxLevel`, zone.maxLevel);
        if (zone.maxLevel !== undefined && !ZONE_KINDS_WITH_CEILING.has(kind)) warnings.push(`${path}.maxLevel applies only to connector and mcp_server zones, and is ignored on ${kind}`);
        if (!level) return;
        if (ZONE_KINDS_WITH_CEILING.has(kind) && typeof zone.target === "string") {
          const key = `${kind}:${zone.target}`;
          if (ceilings.has(key)) return void errors.push(`${path}: another ${kind} zone already covers "${zone.target}"`);
          ceilings.add(key);
        }
        zones.push(Object.freeze({
          id: zone.id,
          kind,
          ...(typeof zone.target === "string" ? { target: zone.target } : {}),
          level,
          ...(ceiling && ZONE_KINDS_WITH_CEILING.has(kind) ? { maxLevel: ceiling } : {}),
        }));
      });
    }
  }

  // Detectors (§2.5): each on by default, at the table's level.
  const detectorsRaw = block.detectors === undefined ? {} : isRecord(block.detectors) ? block.detectors : undefined;
  if (!detectorsRaw) errors.push("classification.detectors must be an object keyed by category");
  const detectors = {} as Record<ClassificationDetectorCategory, ResolvedClassificationDetector>;
  for (const key of Object.keys(detectorsRaw ?? {})) {
    if (!(CLASSIFICATION_DETECTOR_CATEGORIES as readonly string[]).includes(key)) {
      errors.push(`classification.detectors.${key} is not a detector (${CLASSIFICATION_DETECTOR_CATEGORIES.join(", ")})`);
    }
  }
  for (const category of CLASSIFICATION_DETECTOR_CATEGORIES) {
    const path = `classification.detectors.${category}`;
    const entry = detectorsRaw?.[category];
    if (entry !== undefined && !isRecord(entry)) errors.push(`${path} must be { enabled?, level?, toolOutput? }`);
    const settings = isRecord(entry) ? entry : {};
    let detectorEnabled = true;
    if (settings.enabled !== undefined) {
      if (typeof settings.enabled !== "boolean") errors.push(`${path}.enabled must be true or false`);
      else detectorEnabled = settings.enabled;
    }
    let toolOutput: "mask" | "raise" = "mask";
    if (settings.toolOutput !== undefined) {
      if (settings.toolOutput !== "mask" && settings.toolOutput !== "raise") errors.push(`${path}.toolOutput must be mask or raise`);
      else toolOutput = settings.toolOutput;
    }
    // A disabled detector needs no level; an enabled one needs its default to exist or one set.
    const level = detectorEnabled
      ? namedDefault(`${path}.level`, settings.level, DETECTOR_DEFAULT_LEVEL[category])
      : (levelAt(`${path}.level`, settings.level) ?? order.top);
    detectors[category] = Object.freeze({ enabled: detectorEnabled, level, toolOutput });
  }

  const memory = block.memory === undefined ? {} : isRecord(block.memory) ? block.memory : undefined;
  if (!memory) errors.push("classification.memory must be an object");
  for (const key of Object.keys(memory ?? {})) if (key !== "maxLevel") warnings.push(`classification.memory.${key} is not a known setting and is ignored`);
  const memoryMaxLevel = namedDefault("classification.memory.maxLevel", memory?.maxLevel, "confidential");
  const events = block.events === undefined ? {} : isRecord(block.events) ? block.events : undefined;
  if (!events) errors.push("classification.events must be an object");
  for (const key of Object.keys(events ?? {})) {
    if (!["excerpts", "excerptMaxLevel", "retentionDays"].includes(key)) warnings.push(`classification.events.${key} is not a known setting and is ignored`);
  }
  const excerptMaxLevel = namedDefault("classification.events.excerptMaxLevel", events?.excerptMaxLevel, "confidential");
  if (events?.excerpts !== undefined && typeof events.excerpts !== "boolean") errors.push("classification.events.excerpts must be true or false");
  if (events?.retentionDays !== undefined && (typeof events.retentionDays !== "number" || !Number.isInteger(events.retentionDays) || events.retentionDays < 1)) {
    errors.push("classification.events.retentionDays must be a whole number of days, at least 1");
  }
  if (block.decisionModel !== undefined && (typeof block.decisionModel !== "string" || !PATTERN.test(block.decisionModel) || block.decisionModel.includes("*"))) {
    errors.push("classification.decisionModel must be a model id");
  }

  if (errors.length > 0) return { ok: false, errors, warnings };
  const policy: ClassificationPolicy = Object.freeze({
    enabled,
    order,
    defaultLevel,
    injectLevel,
    hostLevel,
    legacyLevel,
    clearance: Object.freeze(clearance.map((rule) => Object.freeze({ ...rule }))),
    outcomes: Object.freeze(outcomes),
    zones: Object.freeze(zones),
    detectors: Object.freeze(detectors),
    memoryMaxLevel,
    excerptMaxLevel,
  });
  return { ok: true, policy, errors, warnings };
}

/**
 * Fail-open (D5) is in force while no clearance rule sits below the top level: every model is
 * cleared for everything, so labels are recorded but stop no model call.
 */
export function classificationFailsOpen(policy: ClassificationPolicy): boolean {
  return !policy.clearance.some((rule) => levelRank(policy.order, rule.level) < policy.order.levels.length - 1);
}
