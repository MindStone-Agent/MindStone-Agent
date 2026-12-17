/**
 * Context compaction for long sessions.
 *
 * Pure functions for compaction logic. The session manager handles I/O,
 * and after compaction the session is reloaded.
 */

import type { AgentMessage, StreamFn, ThinkingLevel } from "@earendil-works/pi-agent-core";
import {
	contentText,
	getCurrentSystemMessage,
	isContextOverflow,
	normalizeContext,
	type RetryCallbacks,
	type RetryPolicy,
	retryAssistantCall,
	uuidv7,
} from "@earendil-works/pi-ai";
import type {
	AssistantMessage,
	Model,
	SimpleStreamOptions,
	SystemMessage,
	TranscriptContext,
	Usage,
} from "@earendil-works/pi-ai/compat";
import { completeSimple } from "@earendil-works/pi-ai/compat";
import { convertToLlm } from "../messages.ts";
import {
	buildSessionProjection,
	type CompactionEntry,
	type ContextEditableContent,
	type ProjectedSessionEntry,
	type SessionEntry,
	type SessionProjection,
	sessionEntryToContextMessages,
} from "../session-manager.ts";
import {
	computeFileLists,
	createFileOps,
	extractFileOpsFromMessage,
	type FileOperations,
	formatFileOperations,
	SUMMARIZATION_SYSTEM_PROMPT,
	serializeConversation,
} from "./utils.ts";

// ============================================================================
// File Operation Tracking
// ============================================================================

/** Details stored in CompactionEntry.details for file tracking */
export interface CompactionDetails {
	readFiles: string[];
	modifiedFiles: string[];
}

/**
 * Extract file operations from messages and previous compaction entries.
 */
function extractFileOperations(
	messages: AgentMessage[],
	entries: SessionEntry[],
	prevCompactionIndex: number,
): FileOperations {
	const fileOps = createFileOps();

	// Collect from previous compaction's details (if pi-generated)
	if (prevCompactionIndex >= 0) {
		const prevCompaction = entries[prevCompactionIndex] as CompactionEntry;
		if (!prevCompaction.fromHook && prevCompaction.details) {
			// fromHook field kept for session file compatibility
			const details = prevCompaction.details as CompactionDetails;
			if (Array.isArray(details.readFiles)) {
				for (const f of details.readFiles) fileOps.read.add(f);
			}
			if (Array.isArray(details.modifiedFiles)) {
				for (const f of details.modifiedFiles) fileOps.edited.add(f);
			}
		}
	}

	// Extract from tool calls in messages
	for (const msg of messages) {
		extractFileOpsFromMessage(msg, fileOps);
	}

	return fileOps;
}

// ============================================================================
// Message Extraction
// ============================================================================

/**
 * Extract AgentMessage from an entry if it produces one.
 * Returns undefined for entries that don't contribute to LLM context.
 */
function getMessagesFromProjectedEntryForCompaction(entry: ProjectedSessionEntry): AgentMessage[] {
	if (entry.sourceEntry.type === "compaction") return [];
	// System messages are prompt state, not conversation; the compaction entry carries their replay.
	return entry.messages.filter((message) => message.role !== "system");
}

/** Result from compact() - SessionManager adds uuid/parentUuid when saving */
export interface CompactionResult<T = unknown> {
	summary: string;
	firstKeptEntryId: string;
	tokensBefore: number;
	estimatedTokensAfter?: number;
	/** Usage from the LLM call(s) that generated this summary, if available */
	usage?: Usage;
	/** Extension-specific data (e.g., ArtifactIndex, version markers for structured compaction) */
	details?: T;
}

function combineUsage(first: Usage, second: Usage): Usage {
	return {
		input: first.input + second.input,
		output: first.output + second.output,
		cacheRead: first.cacheRead + second.cacheRead,
		cacheWrite: first.cacheWrite + second.cacheWrite,
		...(first.cacheWrite1h !== undefined || second.cacheWrite1h !== undefined
			? { cacheWrite1h: (first.cacheWrite1h ?? 0) + (second.cacheWrite1h ?? 0) }
			: {}),
		...(first.reasoning !== undefined || second.reasoning !== undefined
			? { reasoning: (first.reasoning ?? 0) + (second.reasoning ?? 0) }
			: {}),
		totalTokens: first.totalTokens + second.totalTokens,
		cost: {
			input: first.cost.input + second.cost.input,
			output: first.cost.output + second.cost.output,
			cacheRead: first.cost.cacheRead + second.cost.cacheRead,
			cacheWrite: first.cost.cacheWrite + second.cost.cacheWrite,
			total: first.cost.total + second.cost.total,
		},
	};
}

// ============================================================================
// Types
// ============================================================================

export interface CompactionSettings {
	enabled: boolean;
	reserveTokens: number;
	keepRecentTokens: number;
}

export const DEFAULT_COMPACTION_SETTINGS: CompactionSettings = {
	enabled: true,
	reserveTokens: 16384,
	keepRecentTokens: 20000,
};

// ============================================================================
// Token calculation
// ============================================================================

/**
 * Calculate total context tokens from usage.
 * Uses the native totalTokens field when available, falls back to computing from components.
 */
export function calculateContextTokens(usage: Usage): number {
	return usage.totalTokens || usage.input + usage.output + usage.cacheRead + usage.cacheWrite;
}

/**
 * Get usage from an assistant message if available.
 * Skips aborted, error, and all-zero usage messages as they don't have valid usage data.
 */
function getAssistantUsage(msg: AgentMessage): Usage | undefined {
	if (msg.role === "assistant" && "usage" in msg) {
		const assistantMsg = msg as AssistantMessage;
		if (
			assistantMsg.stopReason !== "aborted" &&
			assistantMsg.stopReason !== "error" &&
			assistantMsg.usage &&
			calculateContextTokens(assistantMsg.usage) > 0
		) {
			return assistantMsg.usage;
		}
	}
	return undefined;
}

/**
 * Find the last valid assistant message usage from session entries.
 */
export function getLastAssistantUsage(entries: SessionEntry[]): Usage | undefined {
	for (let i = entries.length - 1; i >= 0; i--) {
		const entry = entries[i];
		if (entry.type === "message") {
			const usage = getAssistantUsage(entry.message);
			if (usage) return usage;
		}
	}
	return undefined;
}

export interface ContextUsageEstimate {
	tokens: number;
	usageTokens: number;
	trailingTokens: number;
	lastUsageIndex: number | null;
}

function getLastAssistantUsageInfo(messages: AgentMessage[]): { usage: Usage; index: number } | undefined {
	for (let i = messages.length - 1; i >= 0; i--) {
		const usage = getAssistantUsage(messages[i]);
		if (usage) return { usage, index: i };
	}
	return undefined;
}

/**
 * Estimate context tokens from messages, using the last assistant usage when available.
 * If there are messages after the last usage, estimate their tokens with estimateTokens.
 */
export function estimateContextTokens(messages: AgentMessage[]): ContextUsageEstimate {
	const usageInfo = getLastAssistantUsageInfo(messages);

	if (!usageInfo) {
		let estimated = 0;
		for (const message of messages) {
			estimated += estimateTokens(message);
		}
		return {
			tokens: estimated,
			usageTokens: 0,
			trailingTokens: estimated,
			lastUsageIndex: null,
		};
	}

	const usageTokens = calculateContextTokens(usageInfo.usage);
	let trailingTokens = 0;
	for (let i = usageInfo.index + 1; i < messages.length; i++) {
		trailingTokens += estimateTokens(messages[i]);
	}

	return {
		tokens: usageTokens + trailingTokens,
		usageTokens,
		trailingTokens,
		lastUsageIndex: usageInfo.index,
	};
}

/** Estimate projected context without trusting usage captured before a later edit or compaction. */
export function estimateProjectedContextTokens(
	projection: SessionProjection,
	branchEntries: SessionEntry[],
): ContextUsageEstimate {
	const estimate = estimateContextTokens(projection.messages);
	if (estimate.lastUsageIndex !== null) {
		let projectedMessageIndex = 0;
		let usageEntryId: string | undefined;
		for (const entry of projection.entries) {
			const nextMessageIndex = projectedMessageIndex + entry.messages.length;
			if (estimate.lastUsageIndex < nextMessageIndex) {
				usageEntryId = entry.sourceEntry.id;
				break;
			}
			projectedMessageIndex = nextMessageIndex;
		}

		const usageEntryIndex = usageEntryId ? branchEntries.findIndex((entry) => entry.id === usageEntryId) : -1;
		let latestInvalidatingEntryIndex = -1;
		for (let i = branchEntries.length - 1; i >= 0; i--) {
			const entry = branchEntries[i];
			if (entry.type === "context_edit" || entry.type === "compaction") {
				latestInvalidatingEntryIndex = i;
				break;
			}
		}
		if (usageEntryIndex > latestInvalidatingEntryIndex) return estimate;
	}

	const currentSystem = getCurrentSystemMessage(projection.messages);
	let tokens = currentSystem ? estimateTokens(currentSystem) : 0;
	for (const message of projection.messages) {
		if (message.role !== "system") tokens += estimateTokens(message);
	}
	return { tokens, usageTokens: 0, trailingTokens: tokens, lastUsageIndex: null };
}

/**
 * Check if compaction should trigger based on context usage.
 */
export function shouldCompact(contextTokens: number, contextWindow: number, settings: CompactionSettings): boolean {
	if (!settings.enabled) return false;
	return contextTokens > contextWindow - settings.reserveTokens;
}

// ============================================================================
// Cut point detection
// ============================================================================

const ESTIMATED_IMAGE_CHARS = 4800;

function estimateTextAndImageContentChars(content: string | Array<{ type: string; text?: string }>): number {
	if (typeof content === "string") {
		return content.length;
	}

	let chars = 0;
	for (const block of content) {
		if (block.type === "text" && block.text) {
			chars += block.text.length;
		} else if (block.type === "image") {
			chars += ESTIMATED_IMAGE_CHARS;
		}
	}
	return chars;
}

/**
 * Estimate token count for a message using chars/4 heuristic.
 * This is conservative (overestimates tokens).
 */
export function estimateTokens(message: AgentMessage): number {
	let chars = 0;

	switch (message.role) {
		case "system": {
			const system = message as SystemMessage;
			chars = estimateTextAndImageContentChars(system.content);
			if (system.sections) {
				for (const section of Object.values(system.sections)) {
					if (section) chars += section.length;
				}
			}
			if (system.toolsAdded) chars += JSON.stringify(system.toolsAdded).length;
			return Math.ceil(chars / 4);
		}
		case "user": {
			chars = estimateTextAndImageContentChars(
				(message as { content: string | Array<{ type: string; text?: string }> }).content,
			);
			return Math.ceil(chars / 4);
		}
		case "assistant": {
			const assistant = message as AssistantMessage;
			for (const block of assistant.content) {
				if (block.type === "text") {
					chars += block.text.length;
				} else if (block.type === "thinking") {
					chars += block.thinking.length;
				} else if (block.type === "toolCall") {
					chars += block.name.length + JSON.stringify(block.arguments).length;
				}
			}
			return Math.ceil(chars / 4);
		}
		case "custom":
		case "toolResult": {
			chars = estimateTextAndImageContentChars(message.content);
			return Math.ceil(chars / 4);
		}
		case "bashExecution": {
			chars = message.command.length + message.output.length;
			return Math.ceil(chars / 4);
		}
		case "branchSummary":
		case "compactionSummary": {
			chars = message.summary.length;
			return Math.ceil(chars / 4);
		}
	}

	return 0;
}

function isCutPointMessage(message: AgentMessage): boolean {
	switch (message.role) {
		case "user":
		case "assistant":
		case "bashExecution":
		case "custom":
		case "branchSummary":
		case "compactionSummary":
			return true;
		case "toolResult":
			return false;
	}
	return false;
}

function isTurnStartMessage(message: AgentMessage): boolean {
	switch (message.role) {
		case "user":
		case "bashExecution":
		case "custom":
		case "branchSummary":
		case "compactionSummary":
			return true;
		case "assistant":
		case "toolResult":
			return false;
	}
	return false;
}

function isTurnStartEntry(entry: SessionEntry): boolean {
	if (entry.type === "compaction") {
		return false;
	}
	return sessionEntryToContextMessages(entry).some(isTurnStartMessage);
}

/**
 * Find valid cut points: indices of context-visible user-like or assistant messages.
 * Never cut at tool results (they must follow their tool call).
 * When we cut at an assistant message with tool calls, its tool results follow it
 * and will be kept.
 */
function findValidCutPoints(entries: SessionEntry[], startIndex: number, endIndex: number): number[] {
	const cutPoints: number[] = [];
	for (let i = startIndex; i < endIndex; i++) {
		const entry = entries[i];
		if (entry.type === "compaction") {
			continue;
		}
		if (sessionEntryToContextMessages(entry).some(isCutPointMessage)) {
			cutPoints.push(i);
		}
	}
	return cutPoints;
}

/**
 * Find the context-visible user-role message that starts the turn containing the given entry index.
 * Returns -1 if no turn start found before the index.
 */
export function findTurnStartIndex(entries: SessionEntry[], entryIndex: number, startIndex: number): number {
	for (let i = entryIndex; i >= startIndex; i--) {
		if (isTurnStartEntry(entries[i])) {
			return i;
		}
	}
	return -1;
}

export interface CutPointResult {
	/** Index of first entry to keep */
	firstKeptEntryIndex: number;
	/** Index of user message that starts the turn being split, or -1 if not splitting */
	turnStartIndex: number;
	/** Whether this cut splits a turn (cut point is not a user message) */
	isSplitTurn: boolean;
}

/**
 * Find the cut point in session entries that keeps approximately `keepRecentTokens`.
 *
 * Algorithm: Walk backwards from newest, accumulating estimated message sizes.
 * Stop when we've accumulated >= keepRecentTokens. Cut at that point.
 *
 * Can cut at user OR assistant messages (never tool results). When cutting at an
 * assistant message with tool calls, its tool results come after and will be kept.
 *
 * Returns CutPointResult with:
 * - firstKeptEntryIndex: the entry index to start keeping from
 * - turnStartIndex: if cutting mid-turn, the user message that started that turn
 * - isSplitTurn: whether we're cutting in the middle of a turn
 *
 * Only considers entries between `startIndex` and `endIndex` (exclusive).
 */
export function findCutPoint(
	entries: SessionEntry[],
	startIndex: number,
	endIndex: number,
	keepRecentTokens: number,
): CutPointResult {
	const cutPoints = findValidCutPoints(entries, startIndex, endIndex);

	if (cutPoints.length === 0) {
		return { firstKeptEntryIndex: startIndex, turnStartIndex: -1, isSplitTurn: false };
	}

	// Walk backwards from newest, accumulating estimated message sizes
	let accumulatedTokens = 0;
	let cutIndex = cutPoints[0]; // Default: keep from first message (not header)

	for (let i = endIndex - 1; i >= startIndex; i--) {
		const entry = entries[i];
		const messageTokens = sessionEntryToContextMessages(entry).reduce(
			(sum, message) => sum + estimateTokens(message),
			0,
		);
		if (messageTokens === 0) continue;
		accumulatedTokens += messageTokens;

		// Check if we've exceeded the budget
		if (accumulatedTokens >= keepRecentTokens) {
			// Prefer the closest valid cut point at or after this entry. If trailing
			// tool results exceed the budget by themselves, keep their preceding
			// assistant tool call instead of falling back to the first message.
			cutIndex = cutPoints.find((candidate) => candidate >= i) ?? cutPoints[cutPoints.length - 1];
			break;
		}
	}

	// Scan backwards from cutIndex to include adjacent metadata entries that do not affect context.
	while (cutIndex > startIndex) {
		const prevEntry = entries[cutIndex - 1];
		// Stop at compaction boundaries or context-visible entries.
		if (prevEntry.type === "compaction" || sessionEntryToContextMessages(prevEntry).length > 0) {
			break;
		}
		cutIndex--;
	}

	// Determine if this is a split turn
	const cutEntry = entries[cutIndex];
	const startsTurn = isTurnStartEntry(cutEntry);
	const turnStartIndex = startsTurn ? -1 : findTurnStartIndex(entries, cutIndex, startIndex);

	return {
		firstKeptEntryIndex: cutIndex,
		turnStartIndex,
		isSplitTurn: !startsTurn && turnStartIndex !== -1,
	};
}

// ============================================================================
// Summarization
// ============================================================================

const SUMMARIZATION_PROMPT = `The messages above are a conversation to summarize. Create a structured context checkpoint summary that another LLM will use to continue the work.

Use this EXACT format:

## Goal
[What is the user trying to accomplish? Can be multiple items if the session covers different tasks.]

## Constraints & Preferences
- [Any constraints, preferences, or requirements mentioned by user]
- [Or "(none)" if none were mentioned]

## Progress
### Done
- [x] [Completed tasks/changes]

### In Progress
- [ ] [Current work]

### Blocked
- [Issues preventing progress, if any]

## Key Decisions
- **[Decision]**: [Brief rationale]

## Next Steps
1. [Ordered list of what should happen next]

## Critical Context
- [Any data, examples, or references needed to continue]
- [Or "(none)" if not applicable]

Keep each section concise. Preserve exact file paths, function names, and error messages.`;

const UPDATE_SUMMARIZATION_INSTRUCTIONS = `Update the existing structured summary with new information. RULES:
- PRESERVE all existing information from the previous summary
- ADD new progress, decisions, and context from the new messages
- UPDATE the Progress section: move items from "In Progress" to "Done" when completed
- UPDATE "Next Steps" based on what was accomplished
- PRESERVE exact file paths, function names, and error messages
- If something is no longer relevant, you may remove it

Use this EXACT format:

## Goal
[Preserve existing goals, add new ones if the task expanded]

## Constraints & Preferences
- [Preserve existing, add new ones discovered]

## Progress
### Done
- [x] [Include previously done items AND newly completed items]

### In Progress
- [ ] [Current work - update based on progress]

### Blocked
- [Current blockers - remove if resolved]

## Key Decisions
- **[Decision]**: [Brief rationale] (preserve all previous, add new)

## Next Steps
1. [Update based on current state]

## Critical Context
- [Preserve important context, add new if needed]

Keep each section concise. Preserve exact file paths, function names, and error messages.`;

const UPDATE_SUMMARIZATION_PROMPT = `The messages above are NEW conversation messages to incorporate into the existing summary provided in <previous-summary> tags.

${UPDATE_SUMMARIZATION_INSTRUCTIONS}`;

/**
 * Returns an error message when a summarization response cannot safely be persisted.
 * A length stop contains partial text and must not become a session checkpoint.
 */
export function getSummarizationFailure(response: AssistantMessage, label: string): string | undefined {
	if (response.stopReason === "error") {
		return `${label} failed: ${response.errorMessage || "Unknown error"}`;
	}
	if (response.stopReason === "length") {
		return `${label} failed: generation hit the token cap and the summary is incomplete`;
	}
	return undefined;
}

function createSummarizationOptions(
	model: Model<any>,
	maxTokens: number,
	apiKey: string | undefined,
	headers: Record<string, string> | undefined,
	env: Record<string, string> | undefined,
	signal: AbortSignal | undefined,
	thinkingLevel: ThinkingLevel | undefined,
	sessionId: string | undefined,
): SimpleStreamOptions {
	const options: SimpleStreamOptions = { maxTokens, signal, apiKey, headers, env, sessionId };
	if (model.reasoning && thinkingLevel && thinkingLevel !== "off") {
		options.reasoning = thinkingLevel;
	}
	return options;
}

/**
 * Shared choke point for every compaction/branch-summary summarization call. Wraps the
 * single LLM call in {@link retryAssistantCall} so transient stream drops (e.g.
 * `terminated`, socket close) honor the configured retry policy instead of failing
 * the whole compaction on the first attempt. Deterministic errors and aborts return
 * immediately (see {@link retryAssistantCall}).
 */
export async function completeSummarization(
	model: Model<any>,
	context: TranscriptContext,
	options: SimpleStreamOptions,
	streamFn?: StreamFn,
	retry?: RetryPolicy,
	callbacks?: RetryCallbacks,
): Promise<AssistantMessage> {
	// Avoid cache writes for one-off summaries. Reuse caller-supplied routing when available;
	// callers without a session ID, including branch summaries, receive a fresh routing ID.
	const requestOptions: SimpleStreamOptions = {
		...options,
		cacheRetention: "none",
		sessionId: options.sessionId ?? uuidv7(),
	};
	const produce = async (): Promise<AssistantMessage> =>
		streamFn
			? (await streamFn(model, context, requestOptions)).result()
			: completeSimple(model, context, requestOptions);
	return retryAssistantCall(produce, retry, requestOptions.signal, callbacks);
}

/**
 * Generate a summary of the conversation using the LLM.
 * If previousSummary is provided, uses the update prompt to merge.
 */
export async function generateSummary(
	currentMessages: AgentMessage[],
	model: Model<any>,
	reserveTokens: number,
	apiKey: string | undefined,
	headers?: Record<string, string>,
	signal?: AbortSignal,
	customInstructions?: string,
	previousSummary?: string,
	thinkingLevel?: ThinkingLevel,
	streamFn?: StreamFn,
	env?: Record<string, string>,
	retry?: RetryPolicy,
	callbacks?: RetryCallbacks,
	sessionId?: string,
): Promise<string> {
	return (
		await generateSummaryWithUsage(
			currentMessages,
			model,
			reserveTokens,
			apiKey,
			headers,
			signal,
			customInstructions,
			previousSummary,
			thinkingLevel,
			streamFn,
			env,
			retry,
			callbacks,
			sessionId,
		)
	).text;
}

/** Build the provider context for a standalone summary request. */
function buildSummarizationContext(promptText: string): TranscriptContext {
	return normalizeContext({
		systemPrompt: SUMMARIZATION_SYSTEM_PROMPT,
		messages: [
			{
				role: "user",
				content: [{ type: "text", text: promptText }],
				timestamp: Date.now(),
			},
		],
	});
}

// MindStone patch (overflow recovery): summarize in parts and fall back without a model call.
const SUMMARY_PROMPT_WINDOW_SHARE = 0.6;
const SUMMARY_RESERVED_SAFETY_TOKENS = 4096;
const MIN_SUMMARY_CHUNK_TOKENS = 512;
const MIN_SUMMARY_CHUNK_CHARS = 1000;
const MAX_SUMMARY_CHUNK_SPLITS = 16;
const MAX_PROVIDER_SCALE = 4;

/** Sizing against the provider's own token count, for summary requests and the no-model fallback. */
export interface ProviderCountOptions {
	/**
	 * The provider's prompt tokens over the characters/4 estimate of the same request. Values
	 * below 1 count as 1 and values above 4 count as 4.
	 */
	providerScale?: number;
}

/** A usable provider scale: at least 1 (characters/4 is the floor), at most 4. */
export function normalizeProviderScale(scale: number | undefined): number {
	if (scale === undefined || !Number.isFinite(scale) || scale <= 1) return 1;
	return Math.min(MAX_PROVIDER_SCALE, scale);
}

function textTokenEstimate(text: string): number {
	return Math.ceil(text.length / 4);
}

/**
 * How many characters/4 tokens one summary request may use for its prompt. A summary request
 * starts from the same context window as the conversation and must leave the model room to
 * write the summary, so output and a safety margin are reserved before taking a share of the
 * rest, and the share is divided by the provider scale. Undefined when the model has no
 * context window to plan against.
 */
function summaryRequestPromptBudget(model: Model<any>, maxTokens: number, providerScale: number): number | undefined {
	const contextWindow = typeof model.contextWindow === "number" ? model.contextWindow : 0;
	if (contextWindow <= 0) return undefined;
	const room = contextWindow - maxTokens - SUMMARY_RESERVED_SAFETY_TOKENS;
	if (room <= 0) return MIN_SUMMARY_CHUNK_TOKENS;
	return Math.max(MIN_SUMMARY_CHUNK_TOKENS, Math.floor((room * SUMMARY_PROMPT_WINDOW_SHARE) / providerScale));
}

/** A summary's output limit: a share of the reserve, capped by the model's output limit. */
function summaryMaxTokens(model: Model<any>, reserveTokens: number, share: number): number {
	return Math.min(Math.floor(share * reserveTokens), model.maxTokens > 0 ? model.maxTokens : Number.POSITIVE_INFINITY);
}

function splitSerializedMessages(parts: string[], maxChars: number): string[] {
	const chunks: string[] = [];
	let current = "";
	const flush = (): void => {
		if (current.length > 0) {
			chunks.push(current);
			current = "";
		}
	};
	for (const part of parts) {
		if (part.length === 0) continue;
		if (part.length > maxChars) {
			flush();
			for (let offset = 0; offset < part.length; offset += maxChars) {
				chunks.push(part.slice(offset, offset + maxChars));
			}
			continue;
		}
		if (current.length > 0 && current.length + 2 + part.length > maxChars) flush();
		current = current.length > 0 ? `${current}\n\n${part}` : part;
	}
	flush();
	return chunks.length > 0 ? chunks : [""];
}

/** Split one chunk in two, at a blank line near the middle when there is one. */
function splitChunkInHalf(chunk: string): [string, string] {
	const middle = Math.floor(chunk.length / 2);
	const slack = Math.floor(chunk.length / 4);
	const before = chunk.lastIndexOf("\n\n", middle);
	const after = chunk.indexOf("\n\n", middle);
	let at = middle;
	if (before >= middle - slack && before > 0) at = before;
	else if (after >= 0 && after <= middle + slack) at = after;
	return [chunk.slice(0, at), chunk.slice(at).replace(/^\n\n/, "")];
}

interface ChunkedSummaryInput {
	llmMessages: ReturnType<typeof convertToLlm>;
	model: Model<any>;
	maxTokens: number;
	previousSummary: string | undefined;
	buildPrompt: (conversationText: string, previousSummary: string | undefined, chunkIndex: number) => string;
	complete: (promptText: string) => Promise<AssistantMessage>;
	label: string;
	providerScale?: number;
}

/**
 * Summarize a span in one request when it fits, otherwise in sequential chunks: each request
 * carries one chunk of the conversation and updates the running summary, so every request
 * leaves room in the context window for the summary it asks the model to write. Chunks are
 * sized by the provider scale; a chunk the provider still reports as overflowing is split in
 * two and sent again.
 */
async function summarizeChunked(input: ChunkedSummaryInput): Promise<{ text: string; usage: Usage }> {
	const { llmMessages, model, maxTokens, previousSummary, buildPrompt, complete, label } = input;
	const providerScale = normalizeProviderScale(input.providerScale);
	const systemTokens = textTokenEstimate(SUMMARIZATION_SYSTEM_PROMPT);
	const firstPromptTokens = textTokenEstimate(buildPrompt("", previousSummary, 0));
	const nextPromptTokens = textTokenEstimate(buildPrompt("", "", 1)) + maxTokens;
	const singleRequestTokens = systemTokens + firstPromptTokens + 64;
	const chunkedRequestTokens = systemTokens + Math.max(firstPromptTokens, nextPromptTokens) + 64;
	const promptBudget = summaryRequestPromptBudget(model, maxTokens, providerScale);
	const serializedParts = llmMessages
		.map((message) => serializeConversation([message]))
		.filter((part) => part.length > 0);
	const conversationChars =
		serializedParts.reduce((sum, part) => sum + part.length, 0) + Math.max(0, serializedParts.length - 1) * 2;
	const conversationTokens = Math.ceil(conversationChars / 4);

	let chunks: string[];
	if (promptBudget === undefined || conversationTokens + singleRequestTokens <= promptBudget) {
		chunks = [serializeConversation(llmMessages)];
	} else {
		const availableTokens = Math.max(MIN_SUMMARY_CHUNK_TOKENS, promptBudget - chunkedRequestTokens);
		chunks = splitSerializedMessages(serializedParts, Math.max(MIN_SUMMARY_CHUNK_CHARS, availableTokens * 4));
	}

	const contextWindow = typeof model.contextWindow === "number" ? model.contextWindow : 0;
	let summary = previousSummary;
	let usage: Usage | undefined;
	let splits = 0;
	let index = 0;
	while (chunks.length > 0) {
		const chunk = chunks.shift()!;
		const response = await complete(buildPrompt(chunk, summary, index));
		usage = usage ? combineUsage(usage, response.usage) : response.usage;
		const overflowed = isContextOverflow(response, contextWindow, maxTokens);
		if (overflowed && chunk.length >= 2 * MIN_SUMMARY_CHUNK_CHARS && splits < MAX_SUMMARY_CHUNK_SPLITS) {
			splits += 1;
			chunks.unshift(...splitChunkInHalf(chunk));
			continue;
		}
		const failure = getSummarizationFailure(response, label);
		if (failure) throw new Error(failure);
		if (response.content.some((block) => block.type === "toolCall")) {
			throw new Error(`${label} attempted to call a tool`);
		}
		summary = contentText(response.content);
		index += 1;
	}
	if (!usage) throw new Error(`${label} returned no usage`);
	return { text: summary ?? "", usage };
}

/** Generate or update a conversation summary and return its provider usage. */
export async function generateSummaryWithUsage(
	currentMessages: AgentMessage[],
	model: Model<any>,
	reserveTokens: number,
	apiKey: string | undefined,
	headers?: Record<string, string>,
	signal?: AbortSignal,
	customInstructions?: string,
	previousSummary?: string,
	thinkingLevel?: ThinkingLevel,
	streamFn?: StreamFn,
	env?: Record<string, string>,
	retry?: RetryPolicy,
	callbacks?: RetryCallbacks,
	sessionId?: string,
	providerCount?: ProviderCountOptions,
): Promise<{ text: string; usage: Usage }> {
	const maxTokens = summaryMaxTokens(model, reserveTokens, 0.8);
	const completionOptions = createSummarizationOptions(
		model,
		maxTokens,
		apiKey,
		headers,
		env,
		signal,
		thinkingLevel,
		sessionId,
	);

	// Serialize conversation to text so model doesn't try to continue it
	// Convert to LLM messages first (handles custom types like bashExecution, custom, etc.)
	const llmMessages = convertToLlm(currentMessages);
	const buildPrompt = (conversationText: string, prior: string | undefined): string => {
		let basePrompt = prior ? UPDATE_SUMMARIZATION_PROMPT : SUMMARIZATION_PROMPT;
		if (customInstructions) {
			basePrompt = `${basePrompt}\n\nAdditional focus: ${customInstructions}`;
		}
		let promptText = `<conversation>\n${conversationText}\n</conversation>\n\n`;
		if (prior) {
			promptText += `<previous-summary>\n${prior}\n</previous-summary>\n\n`;
		}
		promptText += basePrompt;
		return promptText;
	};

	return summarizeChunked({
		llmMessages,
		model,
		maxTokens,
		previousSummary,
		buildPrompt,
		complete: (promptText) =>
			completeSummarization(
				model,
				buildSummarizationContext(promptText),
				completionOptions,
				streamFn,
				retry,
				callbacks,
			),
		label: "Summarization",
		providerScale: providerCount?.providerScale,
	});
}

// ============================================================================
// Compaction Preparation (for extensions)
// ============================================================================

export interface CompactionPreparation {
	/** UUID of first entry to keep */
	firstKeptEntryId: string;
	/** Messages that will be summarized and discarded */
	messagesToSummarize: AgentMessage[];
	/** Messages that will be turned into turn prefix summary (if splitting) */
	turnPrefixMessages: AgentMessage[];
	/** Whether this is a split turn (cut point in middle of turn) */
	isSplitTurn: boolean;
	tokensBefore: number;
	/** Summary from previous compaction, for iterative update */
	previousSummary?: string;
	/** File operations extracted from messagesToSummarize */
	fileOps: FileOperations;
	/** Compaction settions from settings.jsonl	*/
	settings: CompactionSettings;
}

function isProjectedTurnStart(entry: ProjectedSessionEntry): boolean {
	if (entry.sourceEntry.type === "compaction") return false;
	return entry.messages.some(isTurnStartMessage);
}

function findProjectedTurnStartIndex(entries: ProjectedSessionEntry[], entryIndex: number, startIndex: number): number {
	for (let i = entryIndex; i >= startIndex; i--) {
		if (isProjectedTurnStart(entries[i])) return i;
	}
	return -1;
}

function findProjectedCutPoint(
	entries: ProjectedSessionEntry[],
	startIndex: number,
	endIndex: number,
	keepRecentTokens: number,
): CutPointResult {
	const cutPoints: number[] = [];
	for (let i = startIndex; i < endIndex; i++) {
		const entry = entries[i];
		if (entry.sourceEntry.type !== "compaction" && entry.messages.some(isCutPointMessage)) cutPoints.push(i);
	}
	if (cutPoints.length === 0) {
		return { firstKeptEntryIndex: startIndex, turnStartIndex: -1, isSplitTurn: false };
	}

	let accumulatedTokens = 0;
	let exceededBudget = false;
	let cutIndex = cutPoints[0];
	for (let i = endIndex - 1; i >= startIndex; i--) {
		const messageTokens = entries[i].messages.reduce((sum, message) => sum + estimateTokens(message), 0);
		if (messageTokens === 0) continue;
		accumulatedTokens += messageTokens;
		if (accumulatedTokens >= keepRecentTokens) {
			exceededBudget = true;
			cutIndex = cutPoints.find((candidate) => candidate >= i) ?? cutPoints[cutPoints.length - 1];
			break;
		}
	}

	// A recovery attempt and its omission edits are context-invisible after the last
	// visible input. Advance only for a closed suffix containing an omitted assistant
	// attempt; arbitrary metadata must not move the cut past unsent input.
	const suffix = entries.slice(cutIndex + 1, endIndex);
	const isIntrinsicallyVisible = (entry: ProjectedSessionEntry): boolean =>
		entry.sourceEntry.type !== "context_edit" && sessionEntryToContextMessages(entry.sourceEntry).length > 0;
	const isOmitted = (entry: ProjectedSessionEntry): boolean =>
		isIntrinsicallyVisible(entry) && entry.messages.length === 0;
	const omittedSuffixIds = new Set(suffix.filter(isOmitted).map((entry) => entry.sourceEntry.id));
	const hasExternalReplacement = suffix.some(
		(entry) =>
			entry.sourceEntry.type === "context_edit" &&
			entry.sourceEntry.replacement !== null &&
			!omittedSuffixIds.has(entry.sourceEntry.targetId),
	);
	const isRecoveryOmissionSuffix =
		exceededBudget &&
		!hasExternalReplacement &&
		suffix.some(
			(entry) =>
				entry.sourceEntry.type === "message" && entry.sourceEntry.message.role === "assistant" && isOmitted(entry),
		) &&
		suffix.every(
			(entry) => entry.sourceEntry.type !== "compaction" && (!isIntrinsicallyVisible(entry) || isOmitted(entry)),
		);
	if (isRecoveryOmissionSuffix) cutIndex++;

	while (cutIndex > startIndex) {
		const previous = entries[cutIndex - 1];
		if (previous.sourceEntry.type === "compaction" || previous.messages.length > 0) break;
		cutIndex--;
	}
	const startsTurn = isProjectedTurnStart(entries[cutIndex]);
	const turnStartIndex = startsTurn ? -1 : findProjectedTurnStartIndex(entries, cutIndex, startIndex);
	return {
		firstKeptEntryIndex: cutIndex,
		turnStartIndex,
		isSplitTurn: !startsTurn && turnStartIndex !== -1,
	};
}

export function prepareCompaction(
	pathEntries: SessionEntry[],
	settings: CompactionSettings,
): CompactionPreparation | undefined {
	if (pathEntries.length > 0 && pathEntries[pathEntries.length - 1].type === "compaction") {
		return undefined;
	}

	const projection = buildSessionProjection(pathEntries);
	const projectedEntries = projection.entries;
	const sourceEntries = projectedEntries.map((entry) => entry.sourceEntry);
	// The newest compaction is projected first. Older compaction entries can still
	// occur in its retained raw range, but their projected contribution is empty.
	const prevCompactionIndex = projectedEntries.findIndex(
		(entry) => entry.sourceEntry.type === "compaction" && entry.messages.length > 0,
	);

	let previousSummary: string | undefined;
	let boundaryStart = 0;
	if (prevCompactionIndex >= 0) {
		previousSummary = (projectedEntries[prevCompactionIndex].sourceEntry as CompactionEntry).summary;
		// The canonical projection has already selected the previous compaction's retained tail.
		boundaryStart = prevCompactionIndex + 1;
	}
	const boundaryEnd = projectedEntries.length;
	const tokensBefore = estimateProjectedContextTokens(projection, pathEntries).tokens;
	const cutPoint = findProjectedCutPoint(projectedEntries, boundaryStart, boundaryEnd, settings.keepRecentTokens);

	const firstKeptEntry = projectedEntries[cutPoint.firstKeptEntryIndex]?.sourceEntry;
	if (!firstKeptEntry?.id) return undefined;
	const firstKeptEntryId = firstKeptEntry.id;
	const historyEnd = cutPoint.isSplitTurn ? cutPoint.turnStartIndex : cutPoint.firstKeptEntryIndex;

	const messagesToSummarize = projectedEntries
		.slice(boundaryStart, historyEnd)
		.flatMap(getMessagesFromProjectedEntryForCompaction);
	const turnPrefixMessages = cutPoint.isSplitTurn
		? projectedEntries
				.slice(cutPoint.turnStartIndex, cutPoint.firstKeptEntryIndex)
				.flatMap(getMessagesFromProjectedEntryForCompaction)
		: [];

	if (messagesToSummarize.length === 0 && turnPrefixMessages.length === 0) return undefined;

	// Extract file operations from edited model-visible messages and the previous compaction.
	const fileOps = extractFileOperations(messagesToSummarize, sourceEntries, prevCompactionIndex);

	// Also extract file ops from turn prefix if splitting
	if (cutPoint.isSplitTurn) {
		for (const msg of turnPrefixMessages) {
			extractFileOpsFromMessage(msg, fileOps);
		}
	}

	return {
		firstKeptEntryId,
		messagesToSummarize,
		turnPrefixMessages,
		isSplitTurn: cutPoint.isSplitTurn,
		tokensBefore,
		previousSummary,
		fileOps,
		settings,
	};
}

// MindStone patch (overflow recovery): deterministic compaction when summarization fails.
// ============================================================================
// No-model overflow fallback
// ============================================================================

export interface OverflowFallbackDetails extends CompactionDetails {
	fallback: {
		reason: "summarization_failed";
		failedSummaryError: string;
		droppedTurns: number;
		droppedMessages: number;
		droppedByRole: Record<string, number>;
		/** Messages of the current turn left out because the turn alone did not fit. */
		droppedCurrentTurnMessages: number;
		droppedToolResults: number;
		shortenedMessages: number;
		previousSummaryKept: boolean;
		previousSummaryShortened: boolean;
		providerScale: number;
		keepWindowShare: number;
		/** The retained context in provider tokens (characters/4 times the provider scale), with the system prompt and tools. */
		estimatedTokensAfter: number;
		/** Provider tokens the retained context was cut to fit. */
		targetTokens: number;
	};
}

export interface OverflowFallbackCompaction {
	summary: string;
	firstKeptEntryId: string;
	tokensBefore: number;
	estimatedTokensAfter: number;
	details: OverflowFallbackDetails;
	edits: Array<{ targetId: string; replacement: { content: ContextEditableContent } }>;
}

export interface OverflowFallbackOptions extends ProviderCountOptions {
	/** Characters/4 tokens every request sends besides its messages: the system prompt and the tool schemas. */
	overheadTokens?: number;
	/** Share of the context window, in provider tokens, the retained context may use (default 0.6). */
	keepWindowShare?: number;
}

export const FALLBACK_KEEP_WINDOW_SHARE = 0.6;
const MIN_FALLBACK_MESSAGE_TOKENS = 256;
const FALLBACK_NOTE_RESERVE_CHARS = 1200;
const PREVIOUS_SUMMARY_MAX_CHARS = 8000;
const DROPPED_REQUEST_MAX_CHARS = 2000;
const DROPPED_TOOL_RESULT_NOTE = "[tool result dropped to fit the context window]";
const DROPPED_MESSAGE_NOTE = "[message content dropped to fit the context window]";
const SHORTENED_MESSAGE_NOTE = "[earlier content shortened to fit the context window]";
const SHORTENED_ARGUMENTS_NOTE = "[tool call arguments shortened to fit the context window]";

function editableContentText(content: unknown): string {
	if (typeof content === "string") return content;
	if (!Array.isArray(content)) return "";
	let text = "";
	for (const block of content) {
		if (!block || typeof block !== "object") continue;
		const record = block as { type?: unknown; text?: unknown };
		if (record.type === "text" && typeof record.text === "string") text += record.text;
	}
	return text;
}

function shortenFallbackText(text: string, maxChars: number): string {
	if (text.length <= maxChars) return text;
	const marker = `\n${SHORTENED_MESSAGE_NOTE}\n`;
	if (maxChars <= marker.length + 8) return DROPPED_MESSAGE_NOTE;
	const available = maxChars - marker.length;
	const head = Math.ceil(available * 0.6);
	const tail = available - head;
	return `${text.slice(0, head)}${marker}${tail > 0 ? text.slice(text.length - tail) : ""}`;
}

/** A tool call whose arguments fit maxChars, or the same call with its arguments replaced by a shortened preview. */
function shortenToolCall(call: Record<string, unknown>, maxChars: number): Record<string, unknown> {
	const name = typeof call.name === "string" ? call.name : "";
	const json = JSON.stringify(call.arguments ?? {});
	if (name.length + json.length <= maxChars) return call;
	const previewChars = Math.max(0, maxChars - name.length - SHORTENED_ARGUMENTS_NOTE.length - 32);
	const preview = previewChars > 0 ? shortenFallbackText(json, previewChars) : "";
	return {
		...call,
		arguments: preview ? { note: SHORTENED_ARGUMENTS_NOTE, preview } : { note: SHORTENED_ARGUMENTS_NOTE },
	};
}

function fallbackReplacementForEntry(
	entry: ProjectedSessionEntry,
	maxChars: number,
): ContextEditableContent | undefined {
	const projected = entry.messages[0] as { role?: string; content?: unknown } | undefined;
	if (!projected?.role) return undefined;
	if (projected.role === "user" || projected.role === "custom" || projected.role === "toolResult") {
		const text = editableContentText(projected.content);
		if (!text) return DROPPED_MESSAGE_NOTE;
		return shortenFallbackText(text, maxChars);
	}
	if (projected.role === "assistant") {
		// Thinking is left out of a shortened reply; its text and tool calls share what is left.
		const blocks = Array.isArray(projected.content) ? (projected.content as Array<Record<string, unknown>>) : [];
		const toolCalls = blocks.filter((block) => block && block.type === "toolCall");
		const text = blocks
			.map((block) => (block.type === "text" && typeof block.text === "string" ? block.text : ""))
			.join("");
		if (toolCalls.length === 0) return [{ type: "text", text: shortenFallbackText(text, maxChars) }];
		const textChars = Math.min(text.length, Math.floor(maxChars / 4));
		const perCallChars = Math.max(64, Math.floor((maxChars - textChars) / toolCalls.length));
		const replacementBlocks: Array<Record<string, unknown>> = [];
		if (textChars > 0) replacementBlocks.push({ type: "text", text: shortenFallbackText(text, textChars) });
		for (const call of toolCalls) replacementBlocks.push(shortenToolCall(call, perCallChars));
		return replacementBlocks as unknown as ContextEditableContent;
	}
	return undefined;
}

function contextMessageTokens(entry: ProjectedSessionEntry): number {
	return entry.messages.reduce((sum, message) => (message.role === "system" ? sum : sum + estimateTokens(message)), 0);
}

function replacementTokens(entry: ProjectedSessionEntry, content: ContextEditableContent): number {
	const original = entry.messages[0] as AgentMessage | undefined;
	if (!original) return 0;
	const normalized =
		(original.role === "assistant" || original.role === "toolResult") && typeof content === "string"
			? [{ type: "text" as const, text: content }]
			: content;
	return estimateTokens({ ...original, content: normalized } as AgentMessage);
}

function isEditableFallbackEntry(entry: ProjectedSessionEntry): boolean {
	if (entry.messages.length === 0) return false;
	if (entry.sourceEntry.type === "custom_message") return true;
	if (entry.sourceEntry.type !== "message") return false;
	const role = entry.sourceEntry.message.role;
	return role === "user" || role === "assistant" || role === "toolResult";
}

/**
 * Cut context without asking a model when overflow recovery's summary cannot be produced.
 *
 * Everything is measured in provider tokens: characters/4 times the provider scale, with the
 * system prompt and tools counted. The retained context must fit `keepWindowShare` of the
 * window. In order, until it fits:
 * 1. keep the oldest turn from which the rest fits, dropping older turns;
 * 2. replace the oldest tool results of the kept turns with a short note;
 * 3. shorten the largest kept user, assistant (text and tool call arguments) and custom messages;
 * 4. leave out the oldest messages of the current turn, keeping its request in the summary.
 * The previous compaction summary is kept, shortened when it is long. The summary says what
 * was dropped or shortened. Undefined when nothing needs cutting, so the caller does not send
 * the same context again; shortening an earlier fallback's own summary does not count as a cut.
 */
export function prepareOverflowFallbackCompaction(
	pathEntries: SessionEntry[],
	contextWindow: number,
	failedSummaryError: string,
	options?: OverflowFallbackOptions,
): OverflowFallbackCompaction | undefined {
	const projection = buildSessionProjection(pathEntries);
	const entries = projection.entries;
	if (entries.length === 0) return undefined;

	const scale = normalizeProviderScale(options?.providerScale);
	const overheadTokens =
		options?.overheadTokens !== undefined && Number.isFinite(options.overheadTokens)
			? Math.max(0, Math.ceil(options.overheadTokens))
			: 0;
	const requestedShare = options?.keepWindowShare;
	const keepWindowShare =
		requestedShare !== undefined && Number.isFinite(requestedShare) && requestedShare > 0
			? Math.min(0.9, requestedShare)
			: FALLBACK_KEEP_WINDOW_SHARE;

	const prevCompactionIndex = entries.findIndex(
		(entry) => entry.sourceEntry.type === "compaction" && entry.messages.length > 0,
	);
	const boundaryStart = prevCompactionIndex >= 0 ? prevCompactionIndex + 1 : 0;
	const prevCompaction =
		prevCompactionIndex >= 0 ? (entries[prevCompactionIndex].sourceEntry as CompactionEntry) : undefined;

	const entryTokens = entries.map(contextMessageTokens);
	const tokensBefore = Math.ceil((overheadTokens + entryTokens.reduce((sum, tokens) => sum + tokens, 0)) * scale);
	const suffixTokens = (from: number): number => {
		let total = 0;
		for (let i = from; i < entries.length; i += 1) total += entryTokens[i]!;
		return total;
	};

	// The summary: the previous summary (shortened when long), what was dropped, and the dropped request.
	const targetProviderTokens = contextWindow > 0 ? Math.floor(contextWindow * keepWindowShare) : 0;
	const targetMessageTokens =
		contextWindow > 0
			? Math.max(MIN_FALLBACK_MESSAGE_TOKENS, Math.floor(targetProviderTokens / scale) - overheadTokens)
			: undefined;
	const previousSummaryChars =
		targetMessageTokens !== undefined
			? Math.min(PREVIOUS_SUMMARY_MAX_CHARS, Math.floor(targetMessageTokens * 4 * 0.1))
			: PREVIOUS_SUMMARY_MAX_CHARS;
	const previousSummary = prevCompaction ? shortenFallbackText(prevCompaction.summary, previousSummaryChars) : "";
	const summaryReserveTokens = Math.ceil(
		(previousSummary.length + FALLBACK_NOTE_RESERVE_CHARS + DROPPED_REQUEST_MAX_CHARS) / 4,
	);
	const targetTokens =
		targetMessageTokens !== undefined ? Math.max(0, targetMessageTokens - summaryReserveTokens) : undefined;
	const fits = (tokens: number): boolean => targetTokens === undefined || tokens <= targetTokens;

	// 1. Keep the oldest turn from which the rest fits.
	let turnStarts: number[] = [];
	for (let i = boundaryStart; i < entries.length; i += 1) {
		if (isProjectedTurnStart(entries[i]!)) turnStarts.push(i);
	}
	if (turnStarts.length === 0) {
		for (let i = boundaryStart; i < entries.length; i += 1) {
			const entry = entries[i]!;
			if (entry.sourceEntry.type !== "compaction" && entry.messages.some(isCutPointMessage)) {
				turnStarts = [i];
				break;
			}
		}
	}
	if (turnStarts.length === 0) return undefined;
	const latestTurnStart = turnStarts[turnStarts.length - 1]!;
	let cutIndex = turnStarts.find((index) => fits(suffixTokens(index))) ?? latestTurnStart;
	const droppedEntries = entries.slice(boundaryStart, cutIndex);
	const droppedTurns = droppedEntries.filter((entry) => isProjectedTurnStart(entry)).length;

	const edits = new Map<number, ContextEditableContent>();
	let keptTokens = suffixTokens(cutIndex);
	let droppedToolResults = 0;
	let shortenedMessages = 0;

	// 2. Replace the oldest kept tool results with a note.
	const noteTokens = Math.ceil(DROPPED_TOOL_RESULT_NOTE.length / 4);
	for (let i = cutIndex; i < entries.length && !fits(keptTokens); i += 1) {
		const entry = entries[i]!;
		if (!isEditableFallbackEntry(entry) || entry.messages[0]?.role !== "toolResult") continue;
		if (entryTokens[i]! <= noteTokens) continue;
		edits.set(i, DROPPED_TOOL_RESULT_NOTE);
		keptTokens -= entryTokens[i]! - noteTokens;
		entryTokens[i] = noteTokens;
		droppedToolResults += 1;
	}

	// 3. Shorten the largest kept user, assistant and custom messages, only as much as needed.
	if (!fits(keptTokens) && targetTokens !== undefined) {
		const shrinkable = entries
			.map((entry, index) => ({ entry, index }))
			.filter(({ entry, index }) => {
				if (index < cutIndex || !isEditableFallbackEntry(entry)) return false;
				const role = entry.messages[0]?.role;
				return role === "user" || role === "assistant" || role === "custom";
			})
			.sort((a, b) => entryTokens[b.index]! - entryTokens[a.index]! || a.index - b.index);
		for (const { entry, index } of shrinkable) {
			if (fits(keptTokens)) break;
			const current = entryTokens[index]!;
			const needed = keptTokens - targetTokens;
			const maxChars = Math.max(0, (current - needed) * 4 - 4);
			const replacement = fallbackReplacementForEntry(entry, maxChars);
			if (replacement === undefined) continue;
			const after = replacementTokens(entry, replacement);
			if (after >= current) continue;
			edits.set(index, replacement);
			keptTokens -= current - after;
			entryTokens[index] = after;
			shortenedMessages += 1;
		}
	}

	// 4. Leave out the oldest messages of the current turn when it still does not fit.
	let droppedRequest: string | undefined;
	let droppedCurrentTurnMessages = 0;
	if (!fits(keptTokens)) {
		const laterCuts: number[] = [];
		for (let i = cutIndex + 1; i < entries.length; i += 1) {
			const entry = entries[i]!;
			if (entry.sourceEntry.type !== "compaction" && entry.messages.some(isCutPointMessage)) laterCuts.push(i);
		}
		if (laterCuts.length > 0) {
			const nextCut = laterCuts.find((index) => fits(suffixTokens(index))) ?? laterCuts[laterCuts.length - 1]!;
			for (let i = cutIndex; i < nextCut; i += 1) {
				const entry = entries[i]!;
				if (droppedRequest === undefined && entry.messages[0]?.role === "user") {
					const original = entries[i]!.messages[0] as { content?: unknown };
					droppedRequest = shortenFallbackText(editableContentText(original.content), DROPPED_REQUEST_MAX_CHARS);
				}
				droppedCurrentTurnMessages += entry.messages.filter((message) => message.role !== "system").length;
				if (edits.has(i)) {
					if (entry.messages[0]?.role === "toolResult") droppedToolResults -= 1;
					else shortenedMessages -= 1;
					edits.delete(i);
				}
			}
			cutIndex = nextCut;
			keptTokens = suffixTokens(cutIndex);
		}
	}

	const droppedMessages = droppedEntries.flatMap((entry) =>
		entry.messages.filter((message) => message.role !== "system"),
	);
	const previousSummaryShortened =
		Boolean(prevCompaction) && previousSummary.length < (prevCompaction?.summary.length ?? 0);
	// Shortening an earlier fallback's own summary again is not a cut: that summary only says what an
	// earlier fallback dropped, so counting it would let a fallback that removes nothing be applied again
	// on every retry.
	const previousIsFallback = Boolean((prevCompaction?.details as { fallback?: unknown } | undefined)?.fallback);
	const previousSummaryCut = previousSummaryShortened && !previousIsFallback;
	// A fallback that cuts nothing would only send the same context again.
	if (droppedMessages.length === 0 && edits.size === 0 && droppedCurrentTurnMessages === 0 && !previousSummaryCut) {
		return undefined;
	}
	const droppedRoles: Record<string, number> = {};
	for (const message of droppedMessages) {
		droppedRoles[message.role] = (droppedRoles[message.role] ?? 0) + 1;
	}
	const roleSummary = Object.entries(droppedRoles)
		.map(([role, count]) => `${count} ${role === "toolResult" ? "tool result" : role}${count === 1 ? "" : "s"}`)
		.join(", ");
	const plural = (count: number, word: string): string => `${count} ${word}${count === 1 ? "" : "s"}`;
	const summaryLines: string[] = [
		"[Context overflow fallback] A summary could not be generated, so context was cut without a model call to fit the context window.",
		`Dropped ${plural(droppedTurns, "earlier turn")} (${plural(droppedMessages.length, "message")}${roleSummary ? `: ${roleSummary}` : ""}).`,
	];
	if (droppedToolResults > 0) {
		summaryLines.push(`Replaced ${plural(droppedToolResults, "older tool result")} with a short note.`);
	}
	if (shortenedMessages > 0) {
		summaryLines.push(`Shortened ${plural(shortenedMessages, "oversized message")}.`);
	}
	if (droppedCurrentTurnMessages > 0) {
		summaryLines.push(`Left out the first ${plural(droppedCurrentTurnMessages, "message")} of the current turn.`);
		if (droppedRequest) summaryLines.push(`The current turn's request was:\n${droppedRequest}`);
	}
	if (prevCompaction) {
		summaryLines.push(
			previousSummaryShortened
				? `The earlier summary follows, shortened:\n${previousSummary}`
				: `The earlier summary follows:\n${previousSummary}`,
		);
	}
	summaryLines.push(
		"The conversation continues from the latest kept message. In your next reply, say once, briefly, that earlier context was dropped to fit the context window.",
	);
	const summary = summaryLines.join("\n");
	const summaryTokens = Math.ceil(summary.length / 4);
	const estimatedTokensAfter = Math.ceil((overheadTokens + keptTokens + summaryTokens) * scale);

	const previousDetails =
		prevCompaction?.details && typeof prevCompaction.details === "object"
			? (prevCompaction.details as Partial<CompactionDetails>)
			: undefined;
	const details: OverflowFallbackDetails = {
		readFiles: Array.isArray(previousDetails?.readFiles) ? previousDetails.readFiles : [],
		modifiedFiles: Array.isArray(previousDetails?.modifiedFiles) ? previousDetails.modifiedFiles : [],
		fallback: {
			reason: "summarization_failed",
			failedSummaryError,
			droppedTurns,
			droppedMessages: droppedMessages.length,
			droppedByRole: droppedRoles,
			droppedCurrentTurnMessages,
			droppedToolResults,
			shortenedMessages,
			previousSummaryKept: Boolean(prevCompaction),
			previousSummaryShortened,
			providerScale: scale,
			keepWindowShare,
			estimatedTokensAfter,
			targetTokens: targetProviderTokens,
		},
	};

	return {
		summary,
		firstKeptEntryId: entries[cutIndex]!.sourceEntry.id,
		tokensBefore,
		estimatedTokensAfter,
		details,
		edits: [...edits.entries()]
			.sort(([a], [b]) => a - b)
			.map(([index, content]) => ({ targetId: entries[index]!.sourceEntry.id, replacement: { content } })),
	};
}

// ============================================================================
// Main compaction function
// ============================================================================

const TURN_PREFIX_SUMMARIZATION_PROMPT = `The messages above are earlier context from an ongoing conversation. Later messages are stored separately and do not need to be reconstructed.

Create a concise checkpoint of the user's request and the progress shown above. This checkpoint will be placed before the later messages so the conversation can continue with the necessary context.

## Original Request
[What did the user ask for?]

## Progress So Far
- [Key decisions and work completed in these messages]

## Context Needed to Continue
- [Information from these messages needed to understand the later work]

Only summarize information explicitly present above. Do not infer or recreate later messages.`;

/**
 * Generate summaries for compaction using prepared data.
 * Returns CompactionResult - SessionManager adds uuid/parentUuid when saving.
 *
 * @param preparation - Pre-calculated preparation from prepareCompaction()
 * @param customInstructions - Optional custom focus for the summary
 * @param sessionId - Optional routing session ID forwarded without enabling prompt caching
 */
export async function compact(
	preparation: CompactionPreparation,
	model: Model<any>,
	apiKey: string | undefined,
	headers?: Record<string, string>,
	customInstructions?: string,
	signal?: AbortSignal,
	thinkingLevel?: ThinkingLevel,
	streamFn?: StreamFn,
	env?: Record<string, string>,
	retry?: RetryPolicy,
	callbacks?: RetryCallbacks,
	sessionId?: string,
	providerCount?: ProviderCountOptions,
): Promise<CompactionResult> {
	const {
		firstKeptEntryId,
		messagesToSummarize,
		turnPrefixMessages,
		isSplitTurn,
		tokensBefore,
		previousSummary,
		fileOps,
		settings,
	} = preparation;

	// Generate summaries and merge into one
	let summary: string;
	let summaryUsage: Usage;

	if (isSplitTurn && turnPrefixMessages.length > 0) {
		let historyText = previousSummary ?? "No prior history.";
		let historyUsage: Usage | undefined;
		if (messagesToSummarize.length > 0) {
			const historyResult = await generateSummaryWithUsage(
				messagesToSummarize,
				model,
				settings.reserveTokens,
				apiKey,
				headers,
				signal,
				customInstructions,
				previousSummary,
				thinkingLevel,
				streamFn,
				env,
				retry,
				callbacks,
				sessionId,
				providerCount,
			);
			historyText = historyResult.text;
			historyUsage = historyResult.usage;
		}
		const turnPrefixResult = await generateTurnPrefixSummary(
			turnPrefixMessages,
			model,
			settings.reserveTokens,
			apiKey,
			headers,
			env,
			signal,
			thinkingLevel,
			streamFn,
			retry,
			callbacks,
			sessionId,
			providerCount,
		);
		// Merge into single summary
		summary = `${historyText}\n\n---\n\n**Turn Context (split turn):**\n\n${turnPrefixResult.text}`;
		summaryUsage = historyUsage ? combineUsage(historyUsage, turnPrefixResult.usage) : turnPrefixResult.usage;
	} else {
		// Just generate history summary
		const result = await generateSummaryWithUsage(
			messagesToSummarize,
			model,
			settings.reserveTokens,
			apiKey,
			headers,
			signal,
			customInstructions,
			previousSummary,
			thinkingLevel,
			streamFn,
			env,
			retry,
			callbacks,
			sessionId,
			providerCount,
		);
		summary = result.text;
		summaryUsage = result.usage;
	}

	// Compute file lists and append to summary
	const { readFiles, modifiedFiles } = computeFileLists(fileOps);
	summary += formatFileOperations(readFiles, modifiedFiles);

	if (!firstKeptEntryId) {
		throw new Error("First kept entry has no UUID - session may need migration");
	}

	return {
		summary,
		firstKeptEntryId,
		tokensBefore,
		usage: summaryUsage,
		details: { readFiles, modifiedFiles } as CompactionDetails,
	};
}

/**
 * Generate a summary for a turn prefix (when splitting a turn).
 */
async function generateTurnPrefixSummary(
	messages: AgentMessage[],
	model: Model<any>,
	reserveTokens: number,
	apiKey: string | undefined,
	headers?: Record<string, string>,
	env?: Record<string, string>,
	signal?: AbortSignal,
	thinkingLevel?: ThinkingLevel,
	streamFn?: StreamFn,
	retry?: RetryPolicy,
	callbacks?: RetryCallbacks,
	sessionId?: string,
	providerCount?: ProviderCountOptions,
): Promise<{ text: string; usage: Usage }> {
	const maxTokens = summaryMaxTokens(model, reserveTokens, 0.5); // Smaller budget for turn prefix
	const completionOptions = createSummarizationOptions(
		model,
		maxTokens,
		apiKey,
		headers,
		env,
		signal,
		thinkingLevel,
		sessionId,
	);
	const llmMessages = convertToLlm(messages);
	const buildPrompt = (conversationText: string, prior: string | undefined): string => {
		if (!prior) {
			return `# Conversation\n${conversationText}\n\n# Instructions\n${TURN_PREFIX_SUMMARIZATION_PROMPT}`;
		}
		// A later part of a turn prefix too large for one request: merge it into the summary so far.
		return `# Conversation\n${conversationText}\n\n<previous-summary>\n${prior}\n</previous-summary>\n\n# Instructions\nThe summary in <previous-summary> covers the earlier part of this turn prefix, and the messages above continue it. Return one updated summary of the whole prefix.\n\n${TURN_PREFIX_SUMMARIZATION_PROMPT}`;
	};

	return summarizeChunked({
		llmMessages,
		model,
		maxTokens,
		previousSummary: undefined,
		buildPrompt,
		complete: (promptText) =>
			completeSummarization(
				model,
				buildSummarizationContext(promptText),
				completionOptions,
				streamFn,
				retry,
				callbacks,
			),
		label: "Turn prefix summarization",
		providerScale: providerCount?.providerScale,
	});
}
