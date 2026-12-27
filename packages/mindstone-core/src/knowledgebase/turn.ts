import { join } from "node:path";
import type { MindStoneConfig } from "../config/types.js";
import { isRealDirectory, isSafeComponentId, personaPrivateKnowledgebasesDir, type MindStoneTurnComponents } from "../persona/components.js";
import { loadMindStonePersona, personasDirFromConfig } from "../persona/load.js";
import { agentPathsOf, agentStoreKey, installPathsOf, isUserAgentStore, multiUserEnabled, readUserAgentIndex, tryPathsForAgent, type AgentPaths } from "../paths/agent.js";
import { installIdMatches } from "../paths/install-id.js";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import { knowledgebasesDirFromConfig } from "./load.js";
import { knowledgebaseRecallSettings } from "./recall.js";
import { SHARED_DOCUMENTS_KB, documentsKbRoot } from "./shared.js";

/**
 * The knowledge bases a turn reads (#530): the one place that decides them, from the turn's agent store. KB recall,
 * `kb_search` and the core chat turn read only what this returns. discoverKnowledgebaseRecall and
 * createKnowledgebaseRecallProvider take only an object this function made: each one is recorded here when it is made,
 * frozen through its lists, and the readers refuse any other object (a copy, a spread with more folders, a literal).
 * Each output also records the agent store it was made for, and a reader, given its own turn's store, refuses an output
 * made for another.
 *
 * - The default store (the default agent and every configured agent): the install's knowledge bases folder with the
 *   persona's list and a workflow step's narrowing, then the persona's private knowledge bases when the turn has
 *   them. Exactly what these turns read before this function existed; the grants below don't apply to it.
 * - A User agent's store: only with the audience `agent_owner`, which is the only audience such a turn has; any other
 *   audience gets no knowledge base at all. In this order:
 *   1. Its own Documents knowledge base (`documentsKbRoot`, the folder the upload routes write), read with links
 *      refused and with only the documents in its own folder: folder and URL sources its kb.json may name are left
 *      out, and so is a source file that is a link or resolves outside its own `sources` folder.
 *   2. The install knowledge bases its grant names, never the install's Documents knowledge base.
 *   3. The persona knowledge base grant (#766), intersected here with the persona answering the turn: only the grant's
 *      entries for that persona, and of those only the ones whose persona and knowledge base both still have the
 *      install id recorded when they were granted. Their private knowledge bases are read from the persona's own
 *      folder, which this function works out from the personas folder and the persona's id, with the same rules as
 *      its own Documents (links refused, only its own source files). A persona the install can't load grants nothing.
 *      An empty intersection adds no folder.
 *   The turn's `privateKnowledgebases` and the persona's lists are never read for it: what a User agent may have
 *   beyond its own Documents comes only through its grants.
 * - `knowledgebases.recall.enabled: false` leaves every store with none.
 */

declare const turnKnowledgebasesBrand: unique symbol;

/** A turn's audience, as the gateway names it. */
export type TurnKnowledgebaseAudience = "owner" | "tenant" | "non_owner" | "agent_owner";

/**
 * One entry of the persona knowledge base grant (#766, the policy's `knowledgebases.personaKnowledgebases`): this
 * persona's private knowledge base `kb` may reach the User's agent while that persona answers its turn. Each id is
 * stored with the install id it was granted under ("Grants follow the item", design 5.1); a persona or knowledge base
 * removed and made again under the same id has a new one, so the entry grants nothing until it is granted again.
 * The policy writer (#395's routes, #766 part 2) refuses an entry whose persona isn't available, and granting one needs
 * the advanced-settings permission, while granting the persona itself doesn't; this decision only reads the entries.
 */
export type PersonaKnowledgebaseGrant = {
  readonly persona: string;
  readonly personaInstallId: string;
  readonly kb: string;
  readonly kbInstallId: string;
};

/**
 * What a User agent's store may read beyond the turn's own store (#395, #766). Production passes no ids yet.
 * - `documents`: its own Documents knowledge base (absent: yes).
 * - `available`: install knowledge base ids it may read (the policy's `knowledgebases.available`); the install's
 *   Documents id is never read through it.
 * - `personaKnowledgebases`: persona private knowledge bases it may read (the policy's
 *   `knowledgebases.personaKnowledgebases`), each read only while its persona answers the turn. Production passes an
 *   empty list until #395 and #398 fill it, so none is read yet.
 */
export type TurnKnowledgebaseGrants = {
  readonly documents?: boolean;
  readonly available?: readonly string[];
  readonly personaKnowledgebases?: readonly PersonaKnowledgebaseGrant[];
};

/** One folder of knowledge bases a turn reads, and how. */
export type TurnKnowledgebaseFolder = {
  readonly kind: "install" | "own_documents" | "granted" | "persona_private";
  readonly dir: string;
  /** Only these KB ids (absent: every one in the folder). */
  readonly only?: readonly string[];
  /** A workflow step's KB ids, which narrow this folder on their own (see MindStoneTurnComponents). */
  readonly step?: readonly string[];
  /** A KB with a link in it is left out. */
  readonly noLinks: boolean;
  /**
   * Only documents in the KB's own `sources` folder: folder and URL sources in its kb.json are left out, and so is a
   * source file that is a link, that resolves outside that folder, or that isn't there.
   */
  readonly ownFilesOnly: boolean;
  readonly idPrefix: string;
  readonly label: string;
  readonly titleTag: string;
  readonly searchCommand: string;
  readonly personaId?: string;
};

/** The knowledge bases of one turn. Made only by knowledgebasesForTurn. */
export type TurnKnowledgebases = {
  readonly [turnKnowledgebasesBrand]: true;
  readonly store: "default" | "user";
  readonly folders: readonly TurnKnowledgebaseFolder[];
  /**
   * The install's knowledge bases folder, for the default store only, also when recall is off: what a workflow
   * step's KB ids are matched against, to name the ones that match nothing.
   */
  readonly installDir?: string;
  /** `knowledgebases.recall` from the config (maxResults, minSimilarity). */
  readonly settings: { readonly maxResults?: number; readonly minSimilarity?: number };
};

export type TurnKnowledgebasesInput = {
  config: MindStoneConfig | undefined;
  /** The turn's agent store. Required: there is no "absent means the default store". */
  paths: AgentPaths;
  audience: TurnKnowledgebaseAudience;
  components: Pick<MindStoneTurnComponents, "personaId" | "loadFailed" | "globalKnowledgebases" | "stepKnowledgebases" | "privateKnowledgebases">;
  /** A User agent's grants; ignored for the default store. */
  grants?: TurnKnowledgebaseGrants;
};

/** Every output knowledgebasesForTurn made, and only those, each with the agent store it was made for (its agent root). */
const madeHere = new WeakMap<object, string>();

function made(paths: AgentPaths, value: Omit<TurnKnowledgebases, typeof turnKnowledgebasesBrand>): TurnKnowledgebases {
  const folders = Object.freeze(value.folders.map((folder) => Object.freeze({
    ...folder,
    ...(folder.only ? { only: Object.freeze([...folder.only]) } : {}),
    ...(folder.step ? { step: Object.freeze([...folder.step]) } : {}),
  })));
  const output = Object.freeze({ ...value, settings: Object.freeze({ ...value.settings }), folders }) as TurnKnowledgebases;
  madeHere.set(output, agentPathsOf(paths).agentRoot);
  return output;
}

/** Whether knowledgebasesForTurn made this object: the readers read nothing from any other. */
export function madeByKnowledgebasesForTurn(value: unknown): value is TurnKnowledgebases {
  return typeof value === "object" && value !== null && madeHere.has(value);
}

/** Whether knowledgebasesForTurn made this output for the agent store of these paths: a reader reads it only for that store. */
export function knowledgebasesMadeForStore(value: TurnKnowledgebases, paths: MindStoneRuntimePaths): boolean {
  return madeHere.get(value) === agentPathsOf(paths).agentRoot;
}

const list = (ids: readonly string[] | undefined): readonly string[] | undefined => (ids ? Object.freeze([...ids]) : undefined);

/**
 * One User agent's own Documents knowledge base folder, for the background re-embed and the doctor (#767). Made only
 * by userAgentKnowledgebaseTargets: the re-embed refuses any other object. `dir`, `only`, `noLinks` and `ownFilesOnly`
 * are what that agent's own turn reads (knowledgebasesForTurn's own_documents folder), and `agentRoot` is the store it
 * was made for.
 */
export type UserAgentKnowledgebaseTarget = {
  readonly storeKey: string;
  readonly agentRoot: string;
  readonly dir: string;
  readonly only: readonly string[];
  readonly noLinks: boolean;
  readonly ownFilesOnly: boolean;
  readonly paths: AgentPaths;
};

const targetsMadeHere = new WeakSet<object>();

/** Whether userAgentKnowledgebaseTargets made this object. */
export function madeByUserAgentKnowledgebaseTargets(value: unknown): value is UserAgentKnowledgebaseTarget {
  return typeof value === "object" && value !== null && targetsMadeHere.has(value);
}

/**
 * Every listed User agent's own Documents knowledge base folder (#767), from the agent index and tryPathsForAgent (no
 * second walk of the agents folder), each folder decided by knowledgebasesForTurn as that agent's own turn reads it,
 * with no grants: a granted install KB or a persona's KB is never one of them. None while Users' agents are off. A
 * store tryPathsForAgent refuses is left out and counted in `refused`. With `agentId`, that agent's store only.
 * Ranked Recall is not read: an agent with it off is listed too.
 */
export function userAgentKnowledgebaseTargets(
  config: MindStoneConfig | undefined,
  options: { paths?: MindStoneRuntimePaths; agentId?: string } = {},
): { targets: UserAgentKnowledgebaseTarget[]; listed: number; refused: number } {
  if (!multiUserEnabled(config)) return { targets: [], listed: 0, refused: 0 };
  const install = installPathsOf(options.paths ?? runtimePathsFromEnv());
  const agents = readUserAgentIndex(install.dataDir).agents.filter((agent) => options.agentId === undefined || agent.id === options.agentId);
  const targets: UserAgentKnowledgebaseTarget[] = [];
  let refused = 0;
  for (const agent of agents) {
    const resolved = tryPathsForAgent(agent.id, { config, paths: install });
    if (!resolved.ok || resolved.paths.store !== "user") {
      refused += 1;
      continue;
    }
    const store = resolved.paths;
    const turn = knowledgebasesForTurn({ config, paths: store, audience: "agent_owner", components: {}, grants: { available: [], personaKnowledgebases: [] } });
    for (const folder of turn.folders) {
      if (folder.kind !== "own_documents") continue;
      const target = Object.freeze({
        storeKey: agentStoreKey(store),
        agentRoot: store.agentRoot,
        dir: folder.dir,
        only: Object.freeze([...(folder.only ?? [])]),
        noLinks: folder.noLinks,
        ownFilesOnly: folder.ownFilesOnly,
        paths: store,
      });
      targetsMadeHere.add(target);
      targets.push(target);
    }
  }
  return { targets, listed: agents.length, refused };
}

/**
 * A User agent's persona folder (#766), as a list of none or one: the grant's entries intersected with the persona
 * answering the turn. The folder is worked out here from the personas folder, never taken from the turn's components.
 */
function grantedPersonaFolder(
  config: MindStoneConfig | undefined,
  paths: AgentPaths,
  components: TurnKnowledgebasesInput["components"],
  grants: TurnKnowledgebaseGrants["personaKnowledgebases"],
): TurnKnowledgebaseFolder[] {
  const personaId = components.loadFailed ? undefined : components.personaId;
  if (!isSafeComponentId(personaId)) return [];
  const personasDir = personasDirFromConfig(config, paths);
  // A persona the install can't load isn't one it offers: an entry naming it grants nothing.
  if (!loadMindStonePersona(personasDir, personaId).ok) return [];
  const personaDir = join(personasDir, personaId);
  const kbRoot = personaPrivateKnowledgebasesDir({ id: personaId, dir: personaDir });
  if (!kbRoot) return [];
  const ids = [...new Set((Array.isArray(grants) ? grants : [])
    .filter((entry) => entry?.persona === personaId)
    .filter((entry) => installIdMatches(personaDir, entry.personaInstallId))
    .filter((entry) => isSafeComponentId(entry.kb) && isRealDirectory(join(kbRoot, entry.kb)) && installIdMatches(join(kbRoot, entry.kb), entry.kbInstallId))
    .map((entry) => entry.kb))];
  if (ids.length === 0) return [];
  return [{
    kind: "persona_private",
    dir: kbRoot,
    only: ids,
    step: list(components.stepKnowledgebases),
    noLinks: true,
    ownFilesOnly: true,
    idPrefix: `pkb:${personaId}:`,
    label: `Persona ${personaId} private knowledgebase`,
    titleTag: "Persona KB",
    searchCommand: "kb_search",
    personaId,
  }];
}

export function knowledgebasesForTurn(input: TurnKnowledgebasesInput): TurnKnowledgebases {
  const { config, paths, audience, components, grants } = input;
  const settings = Object.freeze(knowledgebaseRecallSettings(config));
  const off = config?.knowledgebases?.recall?.enabled === false;
  if (!isUserAgentStore(paths)) {
    const installDir = knowledgebasesDirFromConfig(config, paths);
    if (off) return made(paths, { store: "default", folders: [], installDir, settings });
    const folders: TurnKnowledgebaseFolder[] = [{
      kind: "install",
      dir: installDir,
      only: list(components.globalKnowledgebases),
      step: list(components.stepKnowledgebases),
      noLinks: false,
      ownFilesOnly: false,
      idPrefix: "kb:",
      label: "Knowledgebase",
      titleTag: "KB",
      searchCommand: "mindstone kb search",
    }];
    const persona = components.privateKnowledgebases;
    if (persona) {
      folders.push({
        kind: "persona_private",
        dir: persona.dir,
        step: list(components.stepKnowledgebases),
        noLinks: true,
        ownFilesOnly: false,
        idPrefix: `pkb:${persona.personaId}:`,
        label: `Persona ${persona.personaId} private knowledgebase`,
        titleTag: "Persona KB",
        searchCommand: `mindstone kb search --persona ${persona.personaId}`,
        personaId: persona.personaId,
      });
    }
    return made(paths, { store: "default", folders, installDir, settings });
  }
  // A User agent's store is only ever its owner's turn: anything else reads nothing.
  if (off || audience !== "agent_owner") return made(paths, { store: "user", folders: [], settings });
  const folders: TurnKnowledgebaseFolder[] = [];
  if (grants?.documents !== false) {
    folders.push({
      kind: "own_documents",
      dir: documentsKbRoot(config, paths),
      only: [SHARED_DOCUMENTS_KB.id],
      noLinks: true,
      ownFilesOnly: true,
      idPrefix: "kb:",
      label: "Knowledgebase",
      titleTag: "KB",
      searchCommand: "kb_search",
    });
  }
  // The install's Documents KB is the Admin's own documents: never granted, whatever the list holds.
  const granted = [...new Set(grants?.available ?? [])].filter((id) => typeof id === "string" && id !== SHARED_DOCUMENTS_KB.id);
  if (granted.length > 0) {
    folders.push({
      kind: "granted",
      dir: knowledgebasesDirFromConfig(config, paths),
      only: granted,
      noLinks: true,
      ownFilesOnly: false,
      idPrefix: "kb:",
      label: "Knowledgebase",
      titleTag: "KB",
      searchCommand: "kb_search",
    });
  }
  folders.push(...grantedPersonaFolder(config, paths, components, grants?.personaKnowledgebases));
  return made(paths, { store: "user", folders, settings });
}
