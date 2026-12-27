import { isAgentModelAlias, multiUserEnabled, type MindStoneConfig, type MindStoneModelProvider } from "@mindstone-agent/core";

/**
 * The turn id rule (#555, #638, #779): which ids a turn may name, for every kind of caller, in one place. The entry
 * points call it at today's positions, so the order of answers doesn't change.
 *
 * - The install's service token and an Admin (the "owner" audience), on `/v1/chat/completions` and `/v1/responses`:
 *   1. The list (namesUnlistedId, before anything is stored). A `metadata.agentId`, when sent, must be `default`, a
 *      configured agent id, or start with exactly "ua-" (that goes on to the owner check). The model is checked too,
 *      whether or not a `metadata.agentId` was sent: a model written with exactly the `mindstone/` prefix must be
 *      exactly an id of the caller's own model list, `mindstone/default`, or an exact `mindstone/ua-...`. On chat
 *      completions a title or summary request's model is passed as `mindstone/default` (it runs no agent turn).
 *   2. The store check (turnAgentStore), as before.
 *   3. The provider (unknownModelRefusal, at the two entry points before anything is stored, and again in the route
 *      for every other caller): any other model the owner names is answered only when the turn's provider has that
 *      exact id. A provider with no model lookup knows no id; a lookup that fails leaves the turn to report it.
 *   Another case of the prefix, a leading space, an invisible or full-width character and a bare id are not the
 *   prefix, so they are provider ids here: answered only when the provider has exactly that text.
 * - A User (any other forwarded role), on the same two routes (userNamesUnlistedId): a model that isn't exactly an id
 *   of their own model list is refused with USER_AGENT_NOT_AVAILABLE, before anything is stored and with no model
 *   asked, whatever the id is (unknown, a configured agent they can't use, an agent removed while only Admins could
 *   use it, a misspelling, another spelling of their own agent's id, a provider model outside the list).
 *   `mindstone/default` and an exact `mindstone/ua-...` keep their own answers, and so do the gateway's title and
 *   summary requests on chat completions. The answer is the same for every such id: the status, the headers and the
 *   body are identical apart from the response's id, its timestamp and the echoed request model. That is a rule about
 *   bytes, not time: the refusal comes before any agent's folder, store or provider is opened, but there is no
 *   constant-time guarantee.
 * - `/chat/send` and RPC `chat.send` take an agent id, not a model (agentIdRefused): an absent id is `default` (and a
 *   blank one on `/chat/send`); any other id is taken as sent, not trimmed, and is answered only when it is `default`,
 *   exactly a configured agent id, or claims the "ua-" prefix (exactly, or in another case while Users' agents are on),
 *   which goes on to the store check and keeps its own refusal. The refusal is AGENT_NOT_CONFIGURED_TEXT.
 */

/** The answer to an id the caller's own model list doesn't hold (#555, Rule A): the service token and Admins. */
export const MODEL_NOT_LISTED_CODE = "model_not_found";
export const MODEL_NOT_LISTED_TEXT = "That model isn't in your model list. Choose one from the list.";

/** A User's answer for any id they can't use (#779): one constant, the same for every such id. */
export const USER_AGENT_NOT_AVAILABLE_TEXT = "That agent isn't available to you.";
export const USER_AGENT_NOT_AVAILABLE = Object.freeze({ code: MODEL_NOT_LISTED_CODE, text: USER_AGENT_NOT_AVAILABLE_TEXT, status: 404 });

/** The answer `/chat/send` and RPC `chat.send` give an agent id they refuse (#779): it names the field those routes take. */
export const AGENT_NOT_CONFIGURED_TEXT = "That agent isn't configured on this gateway.";

/** The status and code of a turn refused for naming a model the gateway doesn't have (#638). */
export const UNKNOWN_MODEL_STATUS = 404;
export const UNKNOWN_MODEL_CODE = "model_not_found";
/** How much of a requested model id the refusal repeats. */
const UNKNOWN_MODEL_SHOWN_MAX = 200;

/** An exact User agent model: its own answer (the owner check, or Users' agents off), not the list's. */
const EXACT_USER_AGENT_MODEL = /^mindstone\/ua-[A-Za-z0-9_.-]+$/;

function configuredAgentId(config: MindStoneConfig | undefined, id: string): boolean {
  return Boolean(config?.agents && Object.prototype.hasOwnProperty.call(config.agents, id));
}

/**
 * Step 1 for the service token and Admins: whether a turn names an id that isn't exactly one this caller may use.
 * `listed` is the caller's own model list (openAiModels for the owner audience). A signed request's
 * `metadata.agentId` is dropped before this.
 */
export function namesUnlistedId(config: MindStoneConfig | undefined, listed: readonly string[], model: string, metadataAgentId: unknown): boolean {
  if (typeof metadataAgentId === "string" && metadataAgentId) {
    const id = metadataAgentId;
    if (!(id === "default" || id.startsWith("ua-") || configuredAgentId(config, id))) return true;
  }
  if (!model.startsWith("mindstone/")) return false;
  if (model === "mindstone/default" || EXACT_USER_AGENT_MODEL.test(model)) return false;
  return !listed.includes(model);
}

/**
 * A User's rule: whether their model isn't one they may name. `listed` is their own model list (openAiModels for the
 * non-owner audience, with their own User agents). A title or summary request on chat completions is not an id.
 */
export function userNamesUnlistedId(listed: readonly string[], model: string, titleOrSummary: boolean): boolean {
  if (titleOrSummary) return false;
  if (model === "mindstone/default" || EXACT_USER_AGENT_MODEL.test(model)) return false;
  return !listed.includes(model);
}

/**
 * Step 3, the provider (#638): the refusal a turn gets when the owner names a model the turn's provider doesn't have.
 * Pi runs an id it doesn't know on another model (the configured default, else the first it has), while the reply
 * named the requested one: a user saw a model answer that didn't. Only an id the owner's request names is checked,
 * and only when the gateway would run that id as a model: an agent alias (`mindstone/<agentId>`), the agent's or the
 * install's own model setting, a User agent's fixed model and a non-owner's request (which doesn't choose the model)
 * are not asked here. A provider with no model lookup knows no id (#779). No provider at all is the setup answer's
 * case, left to the turn. Undefined: the turn may run.
 */
export async function unknownModelRefusal(input: {
  config: MindStoneConfig | undefined;
  metadata: Record<string, unknown> | undefined;
  audience: string;
  provider: MindStoneModelProvider | undefined;
  /** The model id the turn would run on (resolveRouteModel). */
  routeModelId: () => string;
}): Promise<string | undefined> {
  if (!input.provider) return undefined;
  const requested = input.metadata?.model;
  if (typeof requested !== "string" || !requested) return undefined;
  // Only the owner chooses the model (a User agent's own turn is "agent_owner", its model fixed), and an agent alias
  // names the agent, not a model. Both are checked here, not through the resolved model below: with no
  // routing.defaultModel an alias resolves to itself (mindstone/<agentId>), which that check can't tell from a model id.
  if (input.audience !== "owner" || isAgentModelAlias(requested, input.config)) return undefined;
  // The model the turn would run on is the requested id only when the owner names a model, not an agent alias.
  if (input.routeModelId() !== requested) return undefined;
  let known = false;
  if (input.provider.knowsModel) {
    try {
      known = await input.provider.knowsModel(requested);
    } catch {
      // The registry couldn't be read: the turn reports that failure itself.
      return undefined;
    }
  }
  if (known) return undefined;
  const shown = requested.length > UNKNOWN_MODEL_SHOWN_MAX ? `${requested.slice(0, UNKNOWN_MODEL_SHOWN_MAX)}...` : requested;
  return `The model ${shown} isn't available: no model provider on this gateway has it. Choose another model, or add the provider that serves it.`;
}

/**
 * `/chat/send` (#779): the agent id a request names, taken as sent. An absent or blank id is `default`, as before; the
 * route doesn't trim it.
 */
export function requestedAgentId(value: unknown): string {
  return typeof value === "string" && value.trim() ? value : "default";
}

/**
 * RPC `chat.send` (#779): the agent id taken as sent. An absent id (or one that isn't a string) is `default`; a blank
 * string is an id like any other, so agentIdRefused refuses it (before, it ran as the agent id "").
 */
export function requestedRpcAgentId(value: unknown): string {
  return typeof value === "string" ? value : "default";
}

/**
 * Whether `/chat/send` or RPC `chat.send` refuses this agent id: anything but `default`, exactly a configured agent
 * id, or an id that claims the "ua-" prefix (exactly; or in another case while Users' agents are on, where the store
 * check refuses it). Refused with code MODEL_NOT_LISTED_CODE and AGENT_NOT_CONFIGURED_TEXT, status 404.
 */
export function agentIdRefused(config: MindStoneConfig | undefined, agentId: string): boolean {
  if (agentId === "default" || configuredAgentId(config, agentId)) return false;
  if (agentId.startsWith("ua-")) return false;
  if (multiUserEnabled(config) && agentId.toLowerCase().startsWith("ua-")) return false;
  return true;
}
