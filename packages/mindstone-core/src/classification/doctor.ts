import type { MindStoneDoctorCheck } from "../doctor/types.js";
import { classificationFailsOpen, resolveClassificationPolicy, type ClassificationPolicy } from "./config.js";
import { levelName, levelRank } from "./levels.js";
import { destinationClearance } from "./policy.js";

/**
 * The safety caps that apply as soon as classification is on, whatever the model table says (§11
 * D5). The `classification.fail_open` warning lists them so it never reads as "nothing is enforced".
 */
export function classificationSafetyCaps(policy: ClassificationPolicy): string[] {
  return [
    `memory above ${levelName(policy.order, policy.memoryMaxLevel)} (classification.memory.maxLevel) isn't learned or indexed as text`,
    "turns above sandbox.maxLevel get no sandbox tools",
    "turns above sandbox.egress.maxLevel get the shell only while no egress domain is approved",
    "the gateway's unsandboxed built-in tools, and Pi's discovered extensions and context files, are off",
  ];
}

export type ClassificationDoctorInput = {
  /** The raw `classification` block from config.json; absent adds no check at all. */
  raw: unknown;
  /** Agent id → the model its turns run on, as the registry names it. */
  agentModels?: Record<string, string>;
};

/**
 * `mindstone doctor`'s classification checks (#324). With no `classification` block there are none,
 * so an install that never set it sees no change. With the block present but off, problems are
 * warnings; on, they fail the doctor.
 */
export function classificationDoctorChecks(input: ClassificationDoctorInput): MindStoneDoctorCheck[] {
  if (input.raw === undefined || input.raw === null) return [];
  const checks: MindStoneDoctorCheck[] = [];
  const resolved = resolveClassificationPolicy(input.raw);
  const meantOn = typeof input.raw === "object" && input.raw !== null && (input.raw as Record<string, unknown>).enabled === true;

  if (!resolved.ok) {
    checks.push({
      id: "classification.config",
      severity: meantOn ? "fail" : "warn",
      title: meantOn ? "Classification config is invalid: every chat turn is refused until it is fixed" : "Classification config is invalid (classification is off)",
      detail: `${resolved.errors.join("; ")}. Fix: correct these settings in the classification block of config.json${meantOn ? ", or set classification.enabled to false to turn classification off" : ""}, then run mindstone doctor again`,
    });
  }
  if (resolved.warnings.length > 0) {
    checks.push({ id: "classification.config_warnings", severity: "warn", title: "Classification config has settings that do nothing", detail: resolved.warnings.join("; ") });
  }
  if (!resolved.ok) return checks;

  const policy = resolved.policy;
  const levels = policy.order.levels.map((level) => level.name).join(" < ");
  if (!policy.enabled) {
    checks.push({ id: "classification.enabled", severity: "info", title: "Data classification is configured but off", detail: `levels: ${levels}` });
    return checks;
  }

  checks.push({
    id: "classification.config",
    severity: "pass",
    title: "Classification config is valid",
    detail: `levels: ${levels} · default level: ${levelName(policy.order, policy.defaultLevel)} · ${policy.clearance.length} clearance rule(s) · ${policy.zones.length} zone(s)`,
  });
  checks.push({
    id: "classification.enforcement",
    severity: "warn",
    title: "Classification checks model calls; recall, reads and egress aren't checked yet",
    detail: "each turn's message, history and handoff are labelled and checked against its model before it runs, and routed or refused; every model call after that (tool rounds, Pi's compaction, titles, summaries, image descriptions, learning) is checked against the model it actually reaches (#324 PRs 2 and 3; an `approval` outcome refuses until approval exceptions land). Recall, embedders, reads and tool egress aren't checked yet: they land with PRs 4 to 7",
  });

  if (classificationFailsOpen(policy)) {
    checks.push({
      id: "classification.fail_open",
      severity: "warn",
      title: "Classification fails open: every model is cleared for every level",
      detail: [
        `no clearance rule is below ${levelName(policy.order, policy.order.top)}, so labels are recorded and monitored but stop no model call; add a rule (or a catch-all { "match": "*", "level": "${policy.order.bottom}" }) to restrict models`,
        `Safety caps that apply whatever the model table says, as each lands with its PR (none is enforced by this build): ${classificationSafetyCaps(policy).join("; ")}`,
      ].join(". "),
    });
  }

  // §4.1: each agent's model with its clearance, and the agents whose model isn't cleared for a
  // level the zones or detectors use (the turns that would be refused). Empty under fail-open.
  const agentModels = Object.entries(input.agentModels ?? {});
  if (agentModels.length > 0) {
    const used = [
      ...policy.zones.map((zone) => zone.level),
      ...Object.values(policy.detectors).filter((detector) => detector.enabled).map((detector) => detector.level),
    ];
    const highest = used.reduce((best, level) => Math.max(best, levelRank(policy.order, level)), levelRank(policy.order, policy.defaultLevel));
    const rows = agentModels.map(([agentId, model]) => {
      const cleared = destinationClearance(policy, { kind: "model", id: model });
      return { agentId, model, cleared, short: levelRank(policy.order, cleared.level) < highest };
    });
    checks.push({
      id: "classification.models",
      severity: "info",
      title: "Agent models and their clearance",
      detail: rows.map((row) => `${row.agentId}: ${row.model} → ${levelName(policy.order, row.cleared.level)} (${row.cleared.ruleId})`).join(" · "),
    });
    const short = rows.filter((row) => row.short);
    if (short.length > 0) {
      checks.push({
        id: "classification.refused_agents",
        severity: "warn",
        title: `Agents whose model isn't cleared for ${policy.order.levels[highest].name}, which a zone or detector uses: their turns with that data would be routed or refused`,
        detail: short.map((row) => `${row.agentId} (${row.model}, cleared for ${levelName(policy.order, row.cleared.level)})`).join(", "),
      });
    }
  }
  return checks;
}
