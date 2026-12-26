/**
 * Approval cards in Teams (#786): the cards the gateway has posted, and their Adaptive Card JSON.
 *
 * A card's id is 128 random bits and the only thing its buttons carry. It is a capability: never written to a log, an
 * audit line, a transcript or an error. What it stands for lives here, in `<dataDir>/connectors/teams/cards.json`
 * (mode 600): the approval, the conversation it was posted in, the person it was posted to (their AAD object id),
 * when, the activity holding it (from the send's answer), and when it was used. A card works for 24 hours; after that
 * the approval is decided in the Console. Reads and writes are synchronous, so two in one process never interleave.
 * Every function takes the connector's data folder (core's connectorDataDir("teams")) as `dataDir`.
 */
import { randomBytes, randomUUID } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { ConnectorCardAnswer, ConnectorOutboundCard } from "@mindstone-agent/core";

/** How long a card can be used. */
export const TEAMS_CARD_TTL_MS = 24 * 60 * 60 * 1000;
/** Cards kept: the newest; one past it, or older than twice the TTL, is dropped. */
const TEAMS_CARD_LIMIT = 500;
/** The verb of a card's buttons. */
export const TEAMS_CARD_VERB = "mindstone.approval";
const CARD_ID = /^[0-9a-f]{32}$/;

export type TeamsCardRecord = {
  approvalId: string;
  conversationId: string;
  /** The AAD object id of the person the card was posted to: the only one who may use it. */
  holder: string;
  issuedAt: string;
  /** The activity holding the card, from the send's answer: the one the outcome edits. */
  activityId?: string;
  usedAt?: string;
};

type CardsFile = { version: 1; cards: Record<string, TeamsCardRecord> };

export class TeamsCardsError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "TeamsCardsError";
  }
}

/** `teamsDir` is the connector's data folder (core's connectorDataDir("teams")). */
export function teamsCardsPath(teamsDir: string): string {
  return join(teamsDir, "cards.json");
}

/** The TTL: a smoke may shorten it, only with the stub flag and MINDSTONE_TEAMS_CARD_TTL_MS (never a real install). */
export function teamsCardTtlMs(): number {
  if (process.env.MINDSTONE_TEAMS_ALLOW_STUB === "1") {
    const override = Number(process.env.MINDSTONE_TEAMS_CARD_TTL_MS);
    if (Number.isInteger(override) && override > 0) return override;
  }
  return TEAMS_CARD_TTL_MS;
}

function readCards(dataDir: string): CardsFile {
  const path = teamsCardsPath(dataDir);
  if (!existsSync(path)) return { version: 1, cards: {} };
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(path, "utf8"));
  } catch {
    throw new TeamsCardsError("the Teams cards file can't be read");
  }
  const file = parsed as Partial<CardsFile> | null;
  if (!file || file.version !== 1 || typeof file.cards !== "object" || file.cards === null || Array.isArray(file.cards)) {
    throw new TeamsCardsError("the Teams cards file isn't as expected");
  }
  const cards: Record<string, TeamsCardRecord> = Object.create(null);
  for (const [id, card] of Object.entries(file.cards)) if (CARD_ID.test(id)) cards[id] = card;
  return { version: 1, cards };
}

function writeCards(dataDir: string, file: CardsFile, now: number): void {
  // Old cards go: past twice the TTL, then the oldest past the limit.
  const kept = Object.entries(file.cards)
    .filter(([, card]) => now - Date.parse(card.issuedAt) <= 2 * teamsCardTtlMs())
    .sort(([, a], [, b]) => Date.parse(b.issuedAt) - Date.parse(a.issuedAt))
    .slice(0, TEAMS_CARD_LIMIT);
  const path = teamsCardsPath(dataDir);
  mkdirSync(dataDir, { recursive: true });
  const temp = `${path}.tmp-${randomUUID().slice(0, 8)}`;
  try {
    writeFileSync(temp, `${JSON.stringify({ version: 1, cards: Object.fromEntries(kept) }, null, 2)}\n`, { mode: 0o600 });
    chmodSync(temp, 0o600);
    renameSync(temp, path);
  } catch (error) {
    try {
      unlinkSync(temp);
    } catch {
      // never written
    }
    throw error;
  }
}

/** A new card for an approval, posted to `holder` in `conversationId`: its id. */
export function createTeamsCard(dataDir: string, input: { approvalId: string; conversationId: string; holder: string; now?: Date }): string {
  const now = input.now ?? new Date();
  const file = readCards(dataDir);
  const cardId = randomBytes(16).toString("hex");
  file.cards[cardId] = { approvalId: input.approvalId, conversationId: input.conversationId, holder: input.holder, issuedAt: now.toISOString() };
  writeCards(dataDir, file, now.getTime());
  return cardId;
}

/** The card a button names, or undefined for one this gateway never posted (or a malformed id). */
export function readTeamsCard(dataDir: string, cardId: string): TeamsCardRecord | undefined {
  if (!CARD_ID.test(cardId)) return undefined;
  return readCards(dataDir).cards[cardId];
}

/** The activity a card was posted in, from the send's answer. */
export function noteTeamsCardActivity(dataDir: string, cardId: string, activityId: string): void {
  const file = readCards(dataDir);
  const card = file.cards[cardId];
  if (!card || card.activityId) return;
  card.activityId = activityId;
  writeCards(dataDir, file, Date.now());
}

/** The card was used for a decision. */
export function markTeamsCardUsed(dataDir: string, cardId: string, now: Date = new Date()): void {
  const file = readCards(dataDir);
  const card = file.cards[cardId];
  if (!card || card.usedAt) return;
  card.usedAt = now.toISOString();
  writeCards(dataDir, file, now.getTime());
}

/**
 * Text shown on a card: one line, at most `max` characters, with Teams markdown neutralized (brackets, parentheses,
 * emphasis, code, angle brackets, headings, bars and backslashes removed) and URLs broken, so a summary written by the
 * model can't render as a link or markup.
 */
export function teamsCardText(text: string, max = 300): string {
  let cleaned = text
    .normalize("NFKC")
    .replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029]+/g, " ")
    .replace(/\p{Cf}/gu, "")
    .replace(/[[\]()*_`<>#|\\~]/g, "")
    .replace(/:\/\//g, "\uff1a//")
    .replace(/www\./gi, "www\u2024")
    .replace(/\s{2,}/g, " ")
    .trim();
  const characters = [...cleaned];
  if (characters.length > max) cleaned = `${characters.slice(0, max - 1).join("")}\u2026`;
  return cleaned;
}

/** The Adaptive Card for an approval: its title, its facts, and Approve and Reject (Action.Execute, Action.Submit fallback). */
export function teamsApprovalCardJson(card: ConnectorOutboundCard): Record<string, unknown> {
  const button = (title: string, choice: "approve" | "reject") => ({
    type: "Action.Execute",
    title,
    verb: TEAMS_CARD_VERB,
    data: { c: card.cardId, d: choice },
    fallback: { type: "Action.Submit", title, data: { c: card.cardId, d: choice } },
  });
  return {
    type: "AdaptiveCard",
    $schema: "http://adaptivecards.io/schemas/adaptive-card.json",
    version: "1.5",
    body: [
      { type: "TextBlock", text: teamsCardText(card.title, 120), weight: "Bolder", wrap: true },
      { type: "FactSet", facts: card.facts.map((fact) => ({ title: teamsCardText(fact.title, 40), value: teamsCardText(fact.value) })) },
      // Wrapped in an ActionSet so an older client takes the fallback (Microsoft's Universal Actions guidance).
      { type: "ActionSet", actions: [button("Approve", "approve"), button("Reject", "reject")] },
    ],
  };
}

/** The card an action is answered with, and the one its activity is edited to: the outcome's fixed text, no summary. */
export function teamsAnswerCardJson(answer: ConnectorCardAnswer): Record<string, unknown> {
  return {
    type: "AdaptiveCard",
    $schema: "http://adaptivecards.io/schemas/adaptive-card.json",
    version: "1.5",
    body: [{ type: "TextBlock", text: answer.text, wrap: true }],
  };
}
