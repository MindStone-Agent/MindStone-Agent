/**
 * Which personas and workflow steps list each skill (#462): a skill that is off by default comes on while one of
 * them answers, so the "Available to turn on" block says "comes on with" them, and the Skills page's note says
 * which ones still turn a skill on. Read from the persona and workflow folders as they are now; a persona or
 * workflow that doesn't load lists nothing, and is reported in `unreadable`.
 */
import { discoverMindStoneWorkflows, loadMindStoneWorkflow } from "../workflow/load.js";
import { discoverMindStonePersonas, loadMindStonePersona } from "./load.js";

export type SkillLister = { kind: "persona" | "workflow"; id: string; name: string };

export type SkillListers = {
  bySkill: Record<string, SkillLister[]>;
  /** Persona and workflow folders that don't load: what they list is unknown. */
  unreadable: { kind: "persona" | "workflow"; id: string }[];
};

/** Every persona and workflow that lists a skill, by skill id. Never throws. */
export function skillListers(dirs: { personasDir: string; workflowsDir: string }): SkillListers {
  const bySkill: Record<string, SkillLister[]> = {};
  const unreadable: SkillListers["unreadable"] = [];
  const add = (skillId: string, lister: SkillLister) => {
    const list = (bySkill[skillId] ??= []);
    if (!list.some((entry) => entry.kind === lister.kind && entry.id === lister.id)) list.push(lister);
  };
  try {
    for (const summary of discoverMindStonePersonas(dirs.personasDir)) {
      const loaded = loadMindStonePersona(dirs.personasDir, summary.id);
      if (!loaded.ok) {
        unreadable.push({ kind: "persona", id: summary.id });
        continue;
      }
      for (const skillId of loaded.persona.skills) add(skillId, { kind: "persona", id: loaded.persona.id, name: loaded.persona.name || loaded.persona.id });
    }
  } catch {
    unreadable.push({ kind: "persona", id: "*" });
  }
  try {
    for (const summary of discoverMindStoneWorkflows(dirs.workflowsDir)) {
      const loaded = loadMindStoneWorkflow(dirs.workflowsDir, summary.id);
      if (!loaded.ok) {
        unreadable.push({ kind: "workflow", id: summary.id });
        continue;
      }
      for (const step of loaded.workflow.steps) {
        for (const skillId of step.skills ?? []) add(skillId, { kind: "workflow", id: loaded.workflow.id, name: loaded.workflow.name || loaded.workflow.id });
      }
    }
  } catch {
    unreadable.push({ kind: "workflow", id: "*" });
  }
  for (const list of Object.values(bySkill)) list.sort((a, b) => a.kind.localeCompare(b.kind) || a.name.localeCompare(b.name));
  return { bySkill, unreadable };
}

/** The names the "Available to turn on" block gives after "comes on with", by skill id. */
export function skillComesWith(listers: SkillListers): Record<string, string[]> {
  return Object.fromEntries(Object.entries(listers.bySkill).map(([id, list]) => [id, list.map((entry) => (entry.kind === "workflow" ? `the ${entry.name} workflow` : entry.name))]));
}
