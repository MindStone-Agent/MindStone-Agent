/**
 * The automatic use check's switch, `memory.experientialWeighting.enabled` (#199 part 1). It fails closed: absent or
 * exactly "default" is the per-digest default (on only for a measured digest), exactly true is on by hand, and anything
 * else (false, "false", "off", 0, null, a typo) is off. A leaf module, so the config's own check can read it.
 */
export function useCheckSwitchOf(enabled: unknown): "on" | "off" | "default" {
  if (enabled === undefined || enabled === "default") return "default";
  return enabled === true ? "on" : "off";
}

/** Whether a value is one the docs list: true, false, "default", or absent. Any other value reads as off. */
export function useCheckSwitchListed(enabled: unknown): boolean {
  return enabled === undefined || enabled === true || enabled === false || enabled === "default";
}

/**
 * Whether the section that holds the switch, `memory.experientialWeighting`, is usable: absent, or a plain object
 * (one whose prototype is Object's, or none, as JSON gives). Anything else there (false, null, a string, a number, an
 * array) makes the check off, as an unlisted value of the switch does.
 */
export function useCheckSectionListed(section: unknown): boolean {
  if (section === undefined) return true;
  if (section === null || typeof section !== "object" || Array.isArray(section)) return false;
  const proto = Object.getPrototypeOf(section);
  return proto === Object.prototype || proto === null;
}

/**
 * The first level above the switch, from the top, that is present but isn't a plain object: `memory`, then
 * `memory.experientialWeighting`; undefined when both are absent or objects. Any such level makes the check off.
 */
export function useCheckMalformedParent(config: unknown): { path: "memory" | "memory.experientialWeighting"; value: unknown } | undefined {
  if (!config || typeof config !== "object") return undefined;
  const memory = (config as { memory?: unknown }).memory;
  if (!useCheckSectionListed(memory)) return { path: "memory", value: memory };
  const section = (memory as { experientialWeighting?: unknown } | undefined)?.experientialWeighting;
  if (!useCheckSectionListed(section)) return { path: "memory.experientialWeighting", value: section };
  return undefined;
}
