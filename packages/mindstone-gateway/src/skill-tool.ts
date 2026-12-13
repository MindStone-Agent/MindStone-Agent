/**
 * `skill_load` on the gateway (#342 item 5): core's tool (skills/load-tool.ts), added to a turn the way the
 * memory tools are, as an SDK tool in the turn's metadata.
 *
 * Offered on exactly the turns whose skills block is the catalog: a turn that gets skills at all (the
 * owner's, a connector's toolSenders'; `toolsAllowed`), when skillsLoadOnDemand(config) holds (pi-session,
 * no routing.pi.noExtensions, skills.loadOnDemand not false), and only while the turn has a skill to load.
 * The tool is narrowed to the turn's skill list (the persona's, or a workflow step's) and reads the skills
 * again at each call.
 */
import {
  createSkillLoadTool,
  resolveTurnMindStoneSkills,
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

/** This turn's skill_load tool, or none. */
export function skillLoadToolsForTurn(turn: SkillLoadTurn): MemoryToolDefinition[] {
  if (!skillsCatalogForTurn(turn)) return [];
  // Nothing to load: no tool (a turn with no tools is told so, #290).
  if (resolveTurnMindStoneSkills(turn.skillsDir, turn.only).skills.length === 0) return [];
  return [createSkillLoadTool({ skillsDir: turn.skillsDir, only: turn.only, files: turn.files })];
}
