/**
 * `skill_load` on the gateway (#342 item 5): core's tool (skills/load-tool.ts), added to a turn the way the
 * memory tools are, as an SDK tool in the turn's metadata.
 *
 * Offered on exactly the turns whose skills block is the catalog: a turn that gets skills at all (the
 * owner's, a connector's toolSenders'; `toolsAllowed`), when skillsLoadOnDemand(config) holds (pi-session,
 * no routing.pi.noExtensions, skills.loadOnDemand not false), and only while the turn has a skill to load.
 * The tool is narrowed to the turn's skill list (the persona's, or a workflow step's) and reads the skills
 * again at each call.
 *
 * `skill_describe` (#462) is offered on the same turns, with skills.listAvailable on, while the turn has a skill to
 * describe (one that is on, or one in the "Available to turn on" block). Each skill skill_load loads is recorded
 * (`onLoaded`) for the Skills page's "not used in the last 30 days".
 */
import {
  availableMindStoneSkills,
  createSkillDescribeTool,
  createSkillLoadTool,
  resolveTurnMindStoneSkills,
  skillsListAvailable,
  skillsLoadOnDemand,
  type MemoryToolDefinition,
  type MindStoneConfig,
  type SkillLoadFilesAccess,
} from "@mindstone-agent/core";

export type SkillLoadTurn = {
  config: MindStoneConfig | undefined;
  /** Whether this turn gets the skills block at all (the gateway's toolsAllowed). */
  toolsAllowed: boolean;
  skillsDir: string;
  /** The turn's skill list (the persona's or a workflow step's); absent: every installed skill. */
  only?: string[];
  /** Where this turn may read skills' files (#403): the sandbox's /skills, and which versions are there. */
  files?: SkillLoadFilesAccess;
};

/** Whether this turn's skills block is the catalog (and so whether it may be offered skill_load). */
export function skillsCatalogForTurn(turn: Pick<SkillLoadTurn, "config" | "toolsAllowed">): boolean {
  return turn.toolsAllowed && skillsLoadOnDemand(turn.config);
}

/** Whether this turn is offered skill_describe (#462): a catalog turn, skills.listAvailable on, and a skill to describe. */
export function skillDescribeForTurn(turn: Pick<SkillLoadTurn, "config" | "toolsAllowed" | "skillsDir" | "only">): boolean {
  if (!skillsCatalogForTurn(turn) || !skillsListAvailable(turn.config)) return false;
  const resolved = resolveTurnMindStoneSkills(turn.skillsDir, turn.only);
  return resolved.skills.length > 0 || availableMindStoneSkills(turn.skillsDir, resolved).length > 0;
}

/** This turn's skill_load tool (while it has a skill to load) and skill_describe (#462), or none. */
export function skillLoadToolsForTurn(turn: SkillLoadTurn & { onLoaded?: (id: string) => void }): MemoryToolDefinition[] {
  if (!skillsCatalogForTurn(turn)) return [];
  const tools: MemoryToolDefinition[] = [];
  // Nothing to load: no skill_load (a turn with no tools is told so, #290).
  if (resolveTurnMindStoneSkills(turn.skillsDir, turn.only).skills.length > 0) {
    tools.push(createSkillLoadTool({ skillsDir: turn.skillsDir, only: turn.only, files: turn.files, ...(turn.onLoaded ? { onLoaded: turn.onLoaded } : {}) }));
  }
  if (skillDescribeForTurn(turn)) tools.push(createSkillDescribeTool({ skillsDir: turn.skillsDir, only: turn.only }));
  return tools;
}
