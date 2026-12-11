/**
 * Neutralize model control tokens that appear as plain text in a request.
 *
 * Text an agent sends (a fetched web page, a file, a tool result) can contain a model's own
 * special-token strings. A Hugging Face model card quotes its chat template, for example, and
 * DeepSeek's template contains `<｜deepseek_image｜>`; so does MSA's own CHANGELOG.md. Some
 * providers then fail the whole request with a bare 500. Every later turn fails the same way,
 * because the text stays in the session.
 *
 * Measured against Ollama cloud (`/api/chat` and `/v1/chat/completions`) on 2026-10-28, with one
 * image attached (the provider counts the image-placeholder tokens in the text against the images
 * attached and finds a mismatch):
 * - deepseek-v4.1-flash:1017-cloud fails on `<｜deepseek_image｜>`
 * - gemma4:31b-cloud fails on `<|image|>`
 * Then, the same requests passed with no image.
 *
 * Measured on `/v1/chat/completions` on 2026-12-11 (#549), with no image: deepseek-v4.1-flash:cloud
 * answers 500 to `<｜deepseek_image｜>` in a user message, and in a tool result with a tool defined.
 * deepseek-v4-pro:cloud and glm-5.3-flash:cloud accept it. `<|image|>`, `<|im_end|>` and
 * `<｜tool▁calls▁begin｜>` in a tool result pass on deepseek-v4.1-flash:cloud. Every failing request
 * passes with the angle brackets swapped for full-width ones, so every request is rewritten now,
 * with or without an image.
 *
 * Media-placeholder tokens in both shapes are rewritten: `<｜…image…｜>` (DeepSeek) and `<|…image…|>`
 * (Gemma, Qwen and others), also `img`, `vision`, `video` and `audio`. Only the outer angle brackets
 * change, to `＜` and `＞`, so the text still reads the same to the model but no longer matches a
 * tokenizer's special token. Other control tokens (`<|im_end|>`, `<｜tool▁calls▁begin｜>`) are left
 * alone: they don't break requests, and agents copy them into files.
 *
 * What this means for files: the model sees a file's media tokens full-width, and can copy that
 * form into an edit or a write. Before Pi's `edit` or `write` tool runs, its file-content arguments
 * get the raw form back ({@link restoreFileToolArguments}; the gateway's session guard and the Pi
 * adapter's tool_call hook), so an edit of the token's own line, an edit that uses it as context and
 * a write from that view all save the raw token. Without that, Pi's fuzzy edit match (NFKC folds `＜`
 * to `<` and `｜` to `|`) matched the copied text and wrote it full-width (measured 2026-12-11).
 * The trade-off: a full-width media token in an edit or write argument is always taken as this
 * rewrite's artifact, so a file that truly holds the full-width form (text about this rewrite, such
 * as this comment) is written with the raw form when the agent edits those lines or writes it.
 * Tool-call arguments in requests are rewritten too, since leaving them raw would keep sending a
 * token the agent wrote; the tool runs with the restored arguments.
 *
 * Deliberately not rewritten:
 * - Gemma 4's one-sided tokens (`<|image>`, `<image|>`, `<|turn>`): measured with a photo attached
 *   on gemma4:31b-cloud, they pass with and without an image.
 * - Plain tags such as `<image>` and `[IMG]`: ordinary text on the models tested, and HTML uses
 *   that shape.
 */

// Only media-placeholder names (image, img, vision, video, audio) are rewritten. Those are the ones
// measured to fail a request. Rewriting every control token would also hit tokens like <|im_end|>
// that agents read from and edit back into files, and a fuzzy edit match (NFKC folds ＜ back to <)
// would then write the full-width form to disk.
const MEDIA = "[^｜|<>\\s]{0,40}(?:image|img|vision|video|audio)[^｜|<>\\s]{0,40}";
const FULLWIDTH_BAR_TOKEN = new RegExp(`<｜(${MEDIA})｜>`, "gi");
const ASCII_BAR_TOKEN = new RegExp(`<\\|(${MEDIA})\\|>`, "gi");

// The neutralized forms, for the way back (restoreModelControlTokens): the same names, full-width brackets.
const FULLWIDTH_BAR_NEUTRALIZED = new RegExp(`＜｜(${MEDIA})｜＞`, "gi");
const ASCII_BAR_NEUTRALIZED = new RegExp(`＜\\|(${MEDIA})\\|＞`, "gi");

export function neutralizeModelControlTokens(text: string): string {
  if (!text.includes("<")) return text;
  return text.replace(FULLWIDTH_BAR_TOKEN, "＜｜$1｜＞").replace(ASCII_BAR_TOKEN, "＜|$1|＞");
}

/**
 * The inverse of {@link neutralizeModelControlTokens}: `＜｜…image…｜＞` becomes `<｜…image…｜>` and
 * `＜|…image…|＞` becomes `<|…image…|>`, for the same media-placeholder names. Text that genuinely
 * holds the full-width form (text about this rewrite) is turned into the raw form too.
 */
export function restoreModelControlTokens(text: string): string {
  if (!text.includes("＜")) return text;
  return text.replace(FULLWIDTH_BAR_NEUTRALIZED, "<｜$1｜>").replace(ASCII_BAR_NEUTRALIZED, "<|$1|>");
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function restoreStringField(owner: Record<string, unknown>, key: string): void {
  const value = owner[key];
  if (typeof value === "string") owner[key] = restoreModelControlTokens(value);
}

/**
 * Before Pi's `edit` or `write` tool runs, turn full-width media-placeholder tokens in its file-content
 * arguments back into the raw form, in place: write's `content`, edit's `edits[].oldText` and
 * `newText` (and the single `oldText` / `newText` form). The model sees a file's media tokens
 * full-width only because every request is neutralized, so a full-width media token in these
 * arguments is that rewrite's artifact, and the file is written with the raw form. Paths and other
 * tools' arguments are not touched.
 */
export function restoreFileToolArguments(toolName: unknown, args: unknown): void {
  if ((toolName !== "edit" && toolName !== "write") || !isRecord(args)) return;
  if (toolName === "write") {
    restoreStringField(args, "content");
    return;
  }
  restoreStringField(args, "oldText");
  restoreStringField(args, "newText");
  if (Array.isArray(args.edits)) {
    for (const edit of args.edits) {
      if (!isRecord(edit)) continue;
      restoreStringField(edit, "oldText");
      restoreStringField(edit, "newText");
    }
  }
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  if (value === null || typeof value !== "object") return false;
  const proto = Object.getPrototypeOf(value);
  return proto === Object.prototype || proto === null;
}

/**
 * Blocks a provider checks byte for byte against a signature: changing their text, even inside a
 * block the model wrote itself, makes every later request in the session fail.
 */
function isSignedBlock(value: Record<string, unknown>): boolean {
  return (value.type === "thinking" && typeof value.signature === "string" && value.signature.length > 0) // Anthropic
    || (value.type === "thinking" && typeof value.thinkingSignature === "string" && value.thinkingSignature.length > 0) // Pi-native (pi-messages)
    || value.type === "redacted_thinking"
    || isPlainObject(value.reasoningContent) // Bedrock reasoningText+signature / redactedContent
    || (typeof value.thoughtSignature === "string" && value.thoughtSignature.length > 0) // Gemini parts
    || (value.type === "reasoning" && typeof value.encrypted_content === "string") // OpenAI Responses
    || (typeof value.type === "string" && value.type.startsWith("reasoning.") && typeof value.signature === "string"); // OpenRouter reasoning_details
}

/**
 * Apply {@link neutralizeModelControlTokens} to every string inside plain objects and arrays.
 * Signed blocks, byte arrays (Bedrock's image bytes) and class instances are kept as they are,
 * and the input is never modified.
 */
export function neutralizeModelControlTokensDeep<T>(value: T): T {
  if (typeof value === "string") return neutralizeModelControlTokens(value) as T;
  if (Array.isArray(value)) return value.map((item) => neutralizeModelControlTokensDeep(item)) as T;
  if (isPlainObject(value)) {
    if (isSignedBlock(value)) return value;
    // fromEntries defines keys, so a "__proto__" key in tool arguments is kept rather than dropped.
    return Object.fromEntries(Object.entries(value).map(([key, item]) => [key, neutralizeModelControlTokensDeep(item)])) as T;
  }
  return value;
}

/**
 * Whether a provider payload carries an image, in any of the wire shapes Pi's providers use. Each
 * shape has its own marker; a string that merely starts with a data URL (user text) doesn't count.
 * It no longer decides whether a request is rewritten (#549: every request is).
 */
export function payloadCarriesImage(value: unknown, depth = 0): boolean {
  if (depth > 64) return false;
  if (Array.isArray(value)) return value.some((item) => payloadCarriesImage(item, depth + 1));
  if (!isPlainObject(value)) return false;
  const type = value.type;
  if (type === "image" || type === "image_url" || type === "input_image") return true; // Anthropic and Pi, OpenAI and Mistral, Responses
  const inline = (value.inlineData ?? value.fileData) as { mimeType?: unknown } | undefined; // Google
  if (inline && typeof inline.mimeType === "string" && inline.mimeType.startsWith("image/")) return true;
  if (isPlainObject(value.image) && ("source" in value.image || "format" in value.image)) return true; // Bedrock
  return Object.values(value).some((item) => payloadCarriesImage(item, depth + 1));
}

// Tool definitions are the caller's schemas, not conversation text: an enum or const value
// rewritten here would come back from the model in the full-width form and fail validation.
// They sit at the top level (`tools`, Bedrock `toolConfig`), under Google's `config`, and, for
// tools added mid-session, as `tools`/`toolsAdded` on a system message (pi-messages, Kimi) or on a
// Responses `additional_tools` / `tool_search_output` item. A tool-call argument that happens to
// be named `tools` or `toolsAdded` is still rewritten.
const TOOL_DEFINITION_KEYS = new Set(["tools", "toolConfig"]);
const TOOL_DEFINITION_CONTAINERS = new Set(["config"]);
const TOOL_DEFINITION_ITEMS = new Set(["additional_tools", "tool_search_output"]);

function isToolDefinitionEntry(owner: Record<string, unknown>, key: string, topLevel: boolean): boolean {
  if (topLevel && TOOL_DEFINITION_KEYS.has(key)) return true;
  if (key !== "tools" && key !== "toolsAdded") return false;
  return owner.role === "system" || (typeof owner.type === "string" && TOOL_DEFINITION_ITEMS.has(owner.type));
}

function neutralizePayloadEntries(value: Record<string, unknown>, topLevel: boolean): Record<string, unknown> {
  return Object.fromEntries(Object.entries(value).map(([key, item]) => {
    if (isToolDefinitionEntry(value, key, topLevel)) return [key, item];
    if (topLevel && TOOL_DEFINITION_CONTAINERS.has(key) && isPlainObject(item)) return [key, neutralizePayloadEntries(item, true)];
    return [key, neutralizePayloadValue(item)];
  }));
}

function neutralizePayloadValue(value: unknown): unknown {
  if (Array.isArray(value)) return value.map((item) => neutralizePayloadValue(item));
  if (isPlainObject(value) && !isSignedBlock(value)) return neutralizePayloadEntries(value, false);
  return neutralizeModelControlTokensDeep(value);
}

/**
 * A Pi `onPayload` / `before_provider_request` hook. Every request, with or without an image, goes
 * out with media-placeholder tokens neutralized in its system prompt, messages, tool results and
 * tool-call arguments; tool definitions and signed blocks are left alone. The session's stored text
 * is not changed, but the model sees the rewritten form.
 */
export function neutralizeProviderPayload(payload: unknown): unknown {
  if (!isPlainObject(payload)) return neutralizePayloadValue(payload);
  return neutralizePayloadEntries(payload, true);
}
