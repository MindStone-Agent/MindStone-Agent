import { levelRank, type ClassificationLevelOrder } from "./levels.js";
import type { ClassificationClearanceRule, ClassificationDestination } from "./types.js";

/**
 * `*`-glob match, case-sensitive: `*` takes any run of characters, every other character matches
 * itself. Greedy two-pointer matching with one saved star, so it never backtracks further than the
 * last star: at most pattern × text steps, and patterns are short (validation caps them).
 */
export function globMatches(pattern: string, text: string): boolean {
  let p = 0;
  let t = 0;
  let star = -1;
  let starText = 0;
  while (t < text.length) {
    if (p < pattern.length && pattern[p] !== "*" && pattern[p] === text[t]) {
      p += 1;
      t += 1;
    } else if (p < pattern.length && pattern[p] === "*") {
      star = p;
      starText = t;
      p += 1;
    } else if (star !== -1) {
      p = star + 1;
      starText += 1;
      t = starText;
    } else {
      return false;
    }
  }
  while (p < pattern.length && pattern[p] === "*") p += 1;
  return p === pattern.length;
}

/** A pattern made of `*` alone matches everything. */
export function isCatchAllPattern(pattern: string): boolean {
  return pattern.length > 0 && /^\*+$/.test(pattern);
}

/**
 * A pattern that matches every `provider/model` id, such as `*` or `*` + `/` + `*`: a catch-all for chat models
 * (sound by patternShadows, so it never calls a narrower pattern a catch-all).
 */
export function isModelCatchAllPattern(pattern: string): boolean {
  return isCatchAllPattern(pattern) || patternShadows(pattern, "*/*");
}

/**
 * True when every id `later` matches is also matched by `earlier`, so a first-match list never
 * reaches `later`. Sound, not complete: `earlier` matching `later` read as literal text (its `*`
 * taken as a plain character) implies it. It can miss some shadowed pairs; it never reports one
 * that isn't.
 */
export function patternShadows(earlier: string, later: string): boolean {
  return globMatches(earlier, later);
}

/** The id a destination is matched by: embedders as `embedding:<spec>` (§4.1). */
export function clearanceSubject(destination: ClassificationDestination): string {
  if (destination.kind === "embedder" && !destination.id.startsWith("embedding:")) return `embedding:${destination.id}`;
  return destination.id;
}

/** The longest model or embedder id the matcher reads (§4.1). */
export const MAX_CLEARANCE_SUBJECT = 512;

export type ClearanceMatch = {
  /** The highest level the destination may see. */
  level: string;
  /** The index of the rule that matched, or undefined when none did (the fail-open default). */
  ruleIndex?: number;
  /** A stable name for events: `models.clearance[<i>]`, or `unmatched` for the default. */
  ruleId: string;
};

/**
 * The clearance of a model or embedder id (§4.1): the first rule whose pattern matches wins. An
 * id no rule matches gets the top level (fail-open, decided D5): every model is allowed until an
 * admin restricts it, by a lower rule or by a catch-all such as `{ match: "*", level: "public" }`.
 */
export function matchClearance(
  order: ClassificationLevelOrder,
  rules: readonly ClassificationClearanceRule[],
  subject: string,
): ClearanceMatch {
  // No registry id is this long, so the matcher doesn't read one (its cost stays bounded): it is
  // treated as unmatched, which is the top level under fail-open (D5) and the catch-all's level
  // once there is one. A deliberate exception: when rules exist but none covers every id, an
  // over-long id gets the lowest level rather than the top, since it can't be checked against
  // the rules that would restrict it.
  if (subject.length > MAX_CLEARANCE_SUBJECT) {
    if (rules.length === 0) return { level: order.top, ruleId: "unmatched" };
    const catchAll = rules.findIndex((rule) => isModelCatchAllPattern(rule.match));
    if (catchAll !== -1) return { level: order.levels[levelRank(order, rules[catchAll].level)].id, ruleIndex: catchAll, ruleId: `models.clearance[${catchAll}]` };
    return { level: order.bottom, ruleId: "subject_too_long" };
  }
  for (let index = 0; index < rules.length; index += 1) {
    if (globMatches(rules[index].match, subject)) {
      return { level: order.levels[levelRank(order, rules[index].level)].id, ruleIndex: index, ruleId: `models.clearance[${index}]` };
    }
  }
  return { level: order.top, ruleId: "unmatched" };
}

/**
 * Clint's level → models view of the table (§4.1): for each level, lowest first, the rule patterns
 * cleared for it, plus `unmatched: true` while ids no rule matches are cleared for it (always, as
 * they get the top level). A pattern is listed at its own level and every level below it, so the
 * view is monotone: whatever is allowed at a level is allowed at each level below.
 */
export function clearanceTable(
  order: ClassificationLevelOrder,
  rules: readonly ClassificationClearanceRule[],
): Array<{ level: string; patterns: string[]; unmatched: boolean }> {
  const live = liveClearanceRules(rules);
  const catchAll = live.some((rule) => isModelCatchAllPattern(rule.match));
  return order.levels.map((level, rank) => ({
    level: level.id,
    patterns: live.filter((rule) => levelRank(order, rule.level) >= rank).map((rule) => rule.match),
    unmatched: !catchAll,
  }));
}

/** The rules a first-match list can reach: each one not shadowed by an earlier one. */
export function liveClearanceRules(rules: readonly ClassificationClearanceRule[]): ClassificationClearanceRule[] {
  return rules.filter((rule, index) => !rules.slice(0, index).some((earlier) => patternShadows(earlier.match, rule.match)));
}

/**
 * True when some chat model can be cleared for `level`: a reachable rule at or above it (embedder
 * rules, `embedding:…`, don't count), or no rule that covers every `provider/model` id (see
 * isModelCatchAllPattern), since unmatched models get the top level.
 */
export function levelHasClearedModel(
  order: ClassificationLevelOrder,
  rules: readonly ClassificationClearanceRule[],
  level: string,
): boolean {
  const rank = levelRank(order, level);
  const live = liveClearanceRules(rules);
  if (!live.some((rule) => isModelCatchAllPattern(rule.match))) return true;
  return live.some((rule) => !rule.match.startsWith("embedding:") && levelRank(order, rule.level) >= rank);
}
