import type { TranscriptEntry } from "../transcript/index.js";

export type MindStoneModelInfo = {
  id: string;
  provider: string;
  name?: string;
  contextWindowTokens?: number;
  maxOutputTokens?: number;
  /** What the model takes, as Pi records it: `["text", "image"]` reads images (#297). */
  input?: Array<"text" | "image">;
};

export type MindStoneProviderAuthStatus = {
  configured: boolean;
  source?: "stored" | "runtime" | "environment" | "fallback" | "models_json_key" | "models_json_command" | "oauth" | "api_key";
  label?: string;
};

export type MindStoneProviderInfo = {
  id: string;
  name: string;
  authStatus?: MindStoneProviderAuthStatus;
  modelCount: number;
  availableModelCount: number;
  /** Why the provider isn't used for its key sources (the rule and the fix), when it is refused; never a value. */
  refused?: string;
};

export type MindStoneChatMessage = {
  role: "system" | "user" | "assistant" | "tool";
  text?: string;
  content?: unknown;
  sourceEntryId?: string;
};

export type MindStoneChatRequest = {
  agentId: string;
  sessionKey: string;
  model: MindStoneModelInfo;
  messages: MindStoneChatMessage[];
  transcriptEntries: TranscriptEntry[];
  signal?: AbortSignal;
  metadata?: Record<string, unknown>;
};

export type MindStoneChatResult = {
  role: "assistant";
  text: string;
  content?: unknown;
  model?: MindStoneModelInfo;
  usage?: {
    inputTokens?: number;
    outputTokens?: number;
    totalTokens?: number;
  };
  raw?: unknown;
};

export interface MindStoneModelProvider {
  id: string;
  listModels(): Promise<MindStoneModelInfo[]> | MindStoneModelInfo[];
  completeChat(request: MindStoneChatRequest): Promise<MindStoneChatResult>;
  /**
   * Whether a model id a caller names runs as exactly that model, never as a fallback (#638). Left out by a provider
   * with no model registry, which runs any id it is given.
   */
  knowsModel?(modelId: string): Promise<boolean>;
}
