import { clearanceSubject, levelHasClearedModel, matchClearance, type ClearanceMatch } from "./clearance.js";
import type { ClassificationPolicy } from "./config.js";
import { levelName, levelRank } from "./levels.js";
import type {
  ClassificationDestination,
  ClassificationFlow,
  ClassificationLabelRef,
  ClassificationNotice,
  PolicyDecision,
  PolicyRequest,
  PolicyTicket,
} from "./types.js";

/**
 * Every ticket decide() has minted (§3.1). Module-private: the only way in is mintTicket below. A
 * forged object, a copy, a spread or a Proxy of a real ticket is a different object, so it isn't in
 * the set; and a minted ticket is frozen to the bone, so its destination and level can't be changed
 * after it is issued.
 */
const MINTED = new WeakMap<object, ClassificationPolicy>();

function mintTicket(policy: ClassificationPolicy, destination: ClassificationDestination, level: string, flow: ClassificationFlow): PolicyTicket {
  const bound = Object.freeze({ kind: destination.kind, id: destination.id });
  const ticket = Object.freeze({ destination: bound, level, flow }) as unknown as PolicyTicket;
  // Each ticket remembers the policy that minted it, so it is only good under that policy: a ticket
  // minted while classification was off, or under a looser table before a reload, covers nothing
  // under another.
  MINTED.set(ticket, policy);
  return ticket;
}

/** True only for a ticket decide() minted (§3.1): the runtime half of the ticket check. The policy that minted it is checked by verifyPolicyTicket. */
export function isPolicyTicket(value: unknown): value is PolicyTicket {
  return typeof value === "object" && value !== null && MINTED.has(value);
}

export type PolicyTicketCheck = { ok: true } | { ok: false; reason: "not_minted" | "wrong_policy" | "wrong_destination" | "level_too_high" };

/**
 * The check a guarded entry point makes before it sends anything (wired in PR 3): the ticket was
 * minted by decide() under this same `policy` object, for exactly this destination, and for at
 * least `level`. With classification off the level isn't compared, since off changes nothing. An
 * unknown `level` counts as the top level. Callers must resolve one policy per loaded config and
 * pass that same object to decide() and here (PR 3): a policy resolved again, even off, is another
 * policy, and its tickets don't carry over.
 */
export function verifyPolicyTicket(
  ticket: unknown,
  expected: { destination: ClassificationDestination; level: string },
  policy: ClassificationPolicy,
): PolicyTicketCheck {
  if (!isPolicyTicket(ticket)) return { ok: false, reason: "not_minted" };
  if (MINTED.get(ticket) !== policy) return { ok: false, reason: "wrong_policy" };
  const record = ticket;
  if (record.destination.kind !== expected.destination.kind || record.destination.id !== expected.destination.id) {
    return { ok: false, reason: "wrong_destination" };
  }
  // An expected level the policy doesn't know counts as the top level. A ticket's own level is
  // always known here: tickets are bound to their policy (above), and the only tickets with a level
  // their policy doesn't know come from an off policy, where levels aren't compared. Keep that
  // binding if this check changes.
  if (policy.enabled && levelRank(policy.order, expected.level) > levelRank(policy.order, record.level)) {
    return { ok: false, reason: "level_too_high" };
  }
  return { ok: true };
}

/** The destination's ceiling: the clearance table for models and embedders, else a zone or memory limit. */
export function destinationClearance(policy: ClassificationPolicy, destination: ClassificationDestination): ClearanceMatch {
  if (destination.kind === "model" || destination.kind === "embedder") {
    return matchClearance(policy.order, policy.clearance, clearanceSubject(destination));
  }
  if (destination.kind === "memory") return { level: policy.memoryMaxLevel, ruleId: "memory.maxLevel" };
  // Connectors, tools (MCP servers) and zones: a zone naming them with a ceiling. None means no
  // ceiling: the top level (fail-open, D5), until an admin sets `maxLevel`.
  const zone = policy.zones.find(
    (entry) =>
      entry.maxLevel !== undefined &&
      ((destination.kind === "zone" && entry.id === destination.id) ||
        (destination.kind === "connector" && entry.kind === "connector" && entry.target === destination.id) ||
        (destination.kind === "tool" && entry.kind === "mcp_server" && entry.target === destination.id)),
  );
  if (zone?.maxLevel) return { level: zone.maxLevel, ruleId: `zones.${zone.id}.maxLevel` };
  return { level: policy.order.top, ruleId: "unmatched" };
}

function reasonsOf(request: PolicyRequest): string[] {
  const reasons = new Set<string>();
  for (const label of request.labels) for (const reason of label.reasons ?? []) reasons.add(reason);
  return [...reasons];
}

const REASON_PHRASES: Record<string, string> = {
  credential: "a credential",
  payment_card: "a payment card number",
  us_ssn: "a social security number",
  iban: "a bank account number",
};

function reasonPhrase(reasons: string[]): string {
  const phrases = reasons.map((reason) => (Object.hasOwn(REASON_PHRASES, reason) ? REASON_PHRASES[reason] : undefined)).filter((phrase): phrase is string => Boolean(phrase));
  if (phrases.length === 0) return "";
  if (phrases.length === 1) return phrases[0];
  return `${phrases.slice(0, -1).join(", ")} and ${phrases[phrases.length - 1]}`;
}

/** The gateway-written notice (§4.3). Built from level names, reason categories and ids only. */
function notice(
  policy: ClassificationPolicy,
  request: PolicyRequest,
  code: ClassificationNotice["code"],
  extra: { routedTo?: string; dropped?: number } = {},
): ClassificationNotice {
  const level = policy.order.levels[levelRank(policy.order, request.level)].id;
  const name = levelName(policy.order, level);
  const reasons = reasonsOf(request);
  const holds = reasonPhrase(reasons);
  const destination = request.destination.id;
  let text: string;
  switch (code) {
    case "routed":
      text = `This conversation holds ${name} data, which ${destination} isn't cleared for, so ${extra.routedTo} answered.`;
      break;
    case "redacted":
      text = `${extra.dropped ?? 0} item(s) marked above what ${destination} is cleared for were left out.`;
      break;
    case "approval_required":
      text = `Not sent yet. Sending ${name} data to ${destination} needs an admin's approval; it's waiting in Approvals. Send again once it's approved.`;
      break;
    case "refused":
      text = holds
        ? `Not sent. This contains ${holds} (${name}), and ${destination} isn't cleared for ${name} data. Edit the message to take it out, or start a new conversation.`
        : `Not sent. This holds ${name} data, and ${destination} isn't cleared for it. Edit the message to take it out, or start a new conversation.`;
      break;
  }
  return {
    code,
    level,
    levelName: name,
    reasons,
    destination: { kind: request.destination.kind, id: request.destination.id },
    ...(extra.routedTo ? { routedTo: extra.routedTo } : {}),
    text,
  };
}

function refuse(policy: ClassificationPolicy, request: PolicyRequest): PolicyDecision {
  return { outcome: "refuse", notice: notice(policy, request, "refused") };
}

function approval(policy: ClassificationPolicy, request: PolicyRequest): PolicyDecision {
  // An approval can't grant what the table forbids (§4.4): a level no model is cleared for refuses.
  if (!levelHasClearedModel(policy.order, policy.clearance, request.level)) return refuse(policy, request);
  return {
    outcome: "approval",
    proposal: {
      level: policy.order.levels[levelRank(policy.order, request.level)].id,
      reasons: reasonsOf(request),
      destination: { kind: request.destination.kind, id: request.destination.id },
      ...(request.actor.userId ? { userId: request.actor.userId } : {}),
      agentId: request.actor.agentId,
      sessionKey: request.actor.sessionKey,
    },
    notice: notice(policy, request, "approval_required"),
  };
}

/**
 * The one policy check (§3.1): may content up to `request.level` cross to `request.destination`?
 * Pure apart from minting the ticket it returns. With classification off it always allows, with a
 * ticket, so call sites behave as before.
 *
 * On: a destination cleared for the level is allowed. Otherwise the level's outcome (§4.2) applies:
 * `route` to the first `routeTo` model cleared for the level (only for model calls), `redact` the
 * labels above the destination's clearance (the caller treats it as `refuse` for required content,
 * §3.2), `approval` (refused when no model can be cleared for the level), or `refuse`, the default
 * for a level with no outcome. A level id the policy doesn't know counts as the top level.
 */
export function decide(request: PolicyRequest, policy: ClassificationPolicy): PolicyDecision {
  if (!policy.enabled) return { outcome: "allow", ticket: mintTicket(policy, request.destination, request.level, request.flow) };

  const order = policy.order;
  const rank = levelRank(order, request.level);
  const level = order.levels[rank].id;
  const clearance = destinationClearance(policy, request.destination);
  if (rank <= levelRank(order, clearance.level)) {
    return { outcome: "allow", ticket: mintTicket(policy, request.destination, level, request.flow) };
  }

  const outcome = Object.hasOwn(policy.outcomes, level) ? policy.outcomes[level] : undefined;
  if (!outcome) return refuse(policy, request);
  const fallback = (): PolicyDecision => (outcome.else === "approval" ? approval(policy, request) : refuse(policy, request));

  switch (outcome.uncleared) {
    case "route": {
      if (request.destination.kind !== "model") return fallback();
      for (const candidate of outcome.routeTo) {
        const to = { kind: "model" as const, id: candidate };
        if (rank <= levelRank(order, destinationClearance(policy, to).level)) {
          return { outcome: "route", to: candidate, ticket: mintTicket(policy, to, level, request.flow), notice: notice(policy, request, "routed", { routedTo: candidate }) };
        }
      }
      return fallback();
    }
    case "redact": {
      const ceiling = levelRank(order, clearance.level);
      const drop: ClassificationLabelRef[] = [];
      request.labels.forEach((label, index) => {
        if (levelRank(order, label.level) > ceiling) drop.push({ label: index, level: order.levels[levelRank(order, label.level)].id });
      });
      // Redact only when the labels account for the whole level: if the request's level is above
      // every label (it came from something unlabelled), dropping labels can't bring it down.
      const labelled = request.labels.reduce((best, label) => Math.max(best, levelRank(order, label.level)), -1);
      if (drop.length === 0 || labelled < rank) return refuse(policy, request);
      return {
        outcome: "redact",
        drop,
        ticket: mintTicket(policy, request.destination, clearance.level, request.flow),
        notice: notice(policy, request, "redacted", { dropped: drop.length }),
      };
    }
    case "approval":
      return approval(policy, request);
    case "refuse":
    default:
      return refuse(policy, request);
  }
}
