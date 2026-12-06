import { randomBytes } from "node:crypto";
import { chmodSync, mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import type { ClassificationLabelSource } from "./types.js";

/**
 * Leak-monitoring events (#324, DATA_CLASSIFICATION_DESIGN.md §6.1). This is PR 2's stub writer: the
 * PR 8 schema, appended to `<dataDir>/admin/classification-events.jsonl` (mode 0600) and nothing else.
 * No admin route reads it yet, no excerpt is written and nothing is pruned; PR 8 replaces the writer.
 * An event holds levels, categories, ids and the conversation's HMAC, never content.
 */
export type ClassificationEvent = {
  /** 128-bit random. */
  id: string;
  at: string;
  schema: 1;
  flow: "model_call" | "embed" | "read" | "tool_egress" | "memory_write" | "upload" | "relabel" | "label_confirmed";
  outcome: "allow" | "route" | "redact" | "refuse" | "approval" | "withheld" | "approved" | "flagged";
  level: string;
  reasons: string[];
  labelSources: ClassificationLabelSource[];
  zone?: string;
  destination: { kind: "model" | "embedder" | "tool" | "connector" | "memory" | "file"; id: string; display?: string };
  requestedModel?: string;
  purpose: string;
  actor: { userId?: string; audience: string; agentId: string; persona?: string; surface: string; senderId?: string };
  conversation: string;
  runId?: string;
  ruleId: string;
  excerpt?: { text: string; masked: number; truncated: boolean };
  decision?: { model: string; confidence: number };
};

export function classificationEventsPath(paths: MindStoneRuntimePaths = runtimePathsFromEnv()): string {
  return join(paths.dataDir, "admin", "classification-events.jsonl");
}

/** Appends one event and returns it. The file is made 0600, in a 0700 folder, beside `audit.jsonl`. */
export function appendClassificationEvent(
  event: Omit<ClassificationEvent, "id" | "at" | "schema">,
  options: { paths?: MindStoneRuntimePaths; now?: Date } = {},
): ClassificationEvent {
  const record: ClassificationEvent = {
    id: randomBytes(16).toString("hex"),
    at: (options.now ?? new Date()).toISOString(),
    schema: 1,
    ...event,
  };
  const path = classificationEventsPath(options.paths);
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  writeFileSync(path, `${JSON.stringify(record)}\n`, { flag: "a", mode: 0o600 });
  // Kept 0600 even when the file was made looser some other way.
  chmodSync(path, 0o600);
  return record;
}
