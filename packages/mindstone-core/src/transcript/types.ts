import type { AgentId } from "../identity/types.js";
import type { ClassificationLabel } from "../classification/types.js";

export type TranscriptRole = "user" | "assistant" | "tool" | "system" | "event";

export type TranscriptSource = {
  substrate?: string;
  channel?: string;
  accountId?: string;
  senderId?: string;
  senderName?: string;
  chatType?: "direct" | "group" | "channel" | "thread" | "internal";
};

export type TranscriptEntry = {
  id: string;
  sessionKey: string;
  agentId: AgentId;
  role: TranscriptRole;
  text?: string;
  content?: unknown;
  timestamp: string;
  source?: TranscriptSource;
  runId?: string;
  parentId?: string;
  metadata?: Record<string, unknown>;
  /**
   * The entry's data-classification label (#324, DATA_CLASSIFICATION_DESIGN.md §1.2). Written by the
   * gateway (and the host's own writers) only, never taken from a client: a client's metadata can
   * carry anything, so the label lives here, outside `metadata`. Absent unless classification is on.
   */
  classification?: TranscriptClassification;
};

/** The label on a transcript entry: §1.2's label, plus the model a reply ran on and the one asked for when it was routed (§3.2). */
export type TranscriptClassification = ClassificationLabel & { model?: string; requestedModel?: string };
