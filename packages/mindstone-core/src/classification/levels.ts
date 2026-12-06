import type { ClassificationLevelConfig } from "./types.js";

/** The default level set (§1.1), lowest first. */
export const DEFAULT_CLASSIFICATION_LEVELS: readonly ClassificationLevelConfig[] = Object.freeze([
  Object.freeze({ id: "public", name: "Public" }),
  Object.freeze({ id: "internal", name: "Internal" }),
  Object.freeze({ id: "confidential", name: "Confidential" }),
  Object.freeze({ id: "restricted", name: "Restricted" }),
]);

/** The ordering of one level set: comparison is index comparison (§1.1). */
export type ClassificationLevelOrder = {
  readonly levels: readonly ClassificationLevelConfig[];
  readonly rank: ReadonlyMap<string, number>;
  /** The highest level's id. */
  readonly top: string;
  /** The lowest level's id. */
  readonly bottom: string;
};

export function levelOrder(levels: readonly ClassificationLevelConfig[]): ClassificationLevelOrder {
  if (levels.length === 0) throw new Error("a level set needs at least one level");
  const rank = new Map<string, number>();
  levels.forEach((level, index) => {
    if (!rank.has(level.id)) rank.set(level.id, index);
  });
  return Object.freeze({
    levels: Object.freeze(levels.map((level) => Object.freeze({ id: level.id, name: level.name }))),
    rank,
    top: levels[levels.length - 1].id,
    bottom: levels[0].id,
  });
}

/**
 * The rank of a level id. An id the set doesn't hold ranks as the top level: an unknown label is
 * treated as the most sensitive, never as unlabelled. (Fail-open, D5, covers content with no label
 * at all, which callers give `defaultLevel`.)
 */
export function levelRank(order: ClassificationLevelOrder, id: string | undefined): number {
  const rank = id === undefined ? undefined : order.rank.get(id);
  return rank ?? order.levels.length - 1;
}

/** Negative, zero or positive as `a` is below, equal to or above `b`. */
export function compareLevels(order: ClassificationLevelOrder, a: string, b: string): number {
  return levelRank(order, a) - levelRank(order, b);
}

/** True when content at `level` may go where `ceiling` is the limit. */
export function levelWithin(order: ClassificationLevelOrder, level: string, ceiling: string): boolean {
  return levelRank(order, level) <= levelRank(order, ceiling);
}

/** The highest of `floor` and every id in `ids`, as a known id (an unknown id counts as the top). */
export function maxLevel(order: ClassificationLevelOrder, ids: Iterable<string>, floor: string): string {
  let best = levelRank(order, floor);
  for (const id of ids) best = Math.max(best, levelRank(order, id));
  return order.levels[best].id;
}

export function levelName(order: ClassificationLevelOrder, id: string): string {
  return order.levels[levelRank(order, id)].name;
}
