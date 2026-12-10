/**
 * Images in a chat turn (#228).
 *
 * A Console turn can carry images: OpenAI `image_url` parts holding a `data:` URL. The transcript
 * never keeps an image's data; the message is stored with IMAGE_ATTACHED_NOTE where each image was.
 * The newest user message's images are passed to the model route beside the request, and the route
 * decides per turn what the model is told about each one:
 *
 * - the model answering reads images: the image itself, with the stored note in the text;
 * - otherwise, with `routing.visionModel` set: that model's description of it, in the note;
 * - otherwise: a note that says the image can't be seen, and where the owner can set a vision model.
 *
 * Only images sent in the message are read (`data:` URLs, not links), only PNG, JPEG, GIF and WebP,
 * and at most MAX_TURN_IMAGES of them; any other image gets a note that says why it wasn't read.
 * Every note starts with "[An image was attached here" and holds no other bracket, so a message
 * compares the same whatever its note says (IMAGE_NOTE_PATTERN).
 */
import { ClassificationCallRefusedError, currentClassificationScope } from "@mindstone-agent/core";
import { neutralizeProviderPayload } from "@mindstone-agent/core";
import { IMAGE_ATTACHED_NOTE } from "./console-conversation-path.js";
import { recordPiModelCall } from "./usage-ledger.js";

/**
 * Request metadata key: a function that returns the newest user message's images and the vision
 * model (TurnImagesRequest). A function, not the data: route metadata is copied onto stream events,
 * which can be written to the transcript as JSON, and JSON leaves a function out, so no image data
 * can reach it that way.
 */
export const TURN_IMAGES_METADATA_KEY = "mindstoneTurnImages";
/** At most this many images in one message are read; the rest get a note. */
export const MAX_TURN_IMAGES = 4;
export const TURN_IMAGE_TYPES: readonly string[] = ["image/png", "image/jpeg", "image/gif", "image/webp"];
/** A vision model's description is cut to this many characters. */
const MAX_DESCRIPTION_CHARS = 4000;

export type TurnImage = { ok: true; mimeType: string; data: string } | { ok: false; reason: string };
export type TurnImagesRequest = { images: TurnImage[]; visionModel?: string };
/** An image as Pi takes it. */
export type TurnImageContent = { type: "image"; data: string; mimeType: string };

/** The URL an image part carries: `image_url: { url }` (chat completions) or `image_url: "<url>"` (responses). */
function imagePartUrl(record: Record<string, unknown>): string | undefined {
  const value = record.image_url;
  if (typeof value === "string") return value;
  if (value && typeof value === "object" && typeof (value as { url?: unknown }).url === "string") return (value as { url: string }).url;
  return undefined;
}

function isImagePart(part: unknown): part is Record<string, unknown> {
  if (typeof part !== "object" || part === null) return false;
  const type = (part as { type?: unknown }).type;
  return type === "image_url" || type === "input_image";
}

/** One image part as read: its data and type, or why it isn't read. */
function readImagePart(record: Record<string, unknown>): TurnImage {
  const url = imagePartUrl(record)?.trim();
  if (!url) return { ok: false, reason: "it held no image" };
  const match = /^data:([^;,]*)((?:;[^;,]*)*),/i.exec(url);
  if (!match) return { ok: false, reason: "it was sent as a link, and only images sent in the message are read" };
  let mimeType = (match[1] ?? "").trim().toLowerCase();
  if (mimeType === "image/jpg") mimeType = "image/jpeg";
  if (!TURN_IMAGE_TYPES.includes(mimeType)) {
    return { ok: false, reason: `its type (${mimeType || "none given"}) is not one that is read: PNG, JPEG, GIF or WebP` };
  }
  const base64 = (match[2] ?? "").split(";").some((param) => param.trim().toLowerCase() === "base64");
  if (!base64) return { ok: false, reason: "it was not base64-encoded" };
  const data = url.slice(match[0].length).replace(/\s+/g, "");
  if (!data) return { ok: false, reason: "it was empty" };
  if (!/^[A-Za-z0-9+/]+={0,2}$/.test(data)) return { ok: false, reason: "its data was not valid base64" };
  return { ok: true, mimeType, data };
}

/**
 * The images in one message's content, in order, one for each image part (the parts that are
 * stored as IMAGE_ATTACHED_NOTE). After MAX_TURN_IMAGES readable ones, the rest are not read.
 */
export function turnImagesFromContent(content: unknown): TurnImage[] {
  if (content === null || content === undefined || typeof content === "string") return [];
  const parts = Array.isArray(content) ? content : [content];
  const images: TurnImage[] = [];
  let read = 0;
  for (const part of parts) {
    if (!isImagePart(part)) continue;
    const image = readImagePart(part);
    if (image.ok && read >= MAX_TURN_IMAGES) {
      images.push({ ok: false, reason: `only the first ${MAX_TURN_IMAGES} images in a message are read` });
      continue;
    }
    if (image.ok) read += 1;
    images.push(image);
  }
  return images;
}

/**
 * Text put inside a note: no brackets and no line breaks, so the note stays one note on one line and
 * IMAGE_NOTE_PATTERN always matches it whole (#342 PR B: a line of a description that starts with ">" is never
 * dropped on its own, leaving the rest of the note behind).
 */
function noteSafe(text: string, max: number): string {
  const cleaned = text.replace(/\[/g, "(").replace(/\]/g, ")").replace(/[\r\n\u2028\u2029\u0085]+/g, " ").replace(/[ \t]{2,}/g, " ").trim();
  return cleaned.length > max ? `${cleaned.slice(0, max).trimEnd()}…` : cleaned;
}

export function imageNotReadNote(reason: string): string {
  return `[An image was attached here, but it was not read: ${noteSafe(reason, 300)}. What it shows is unknown.]`;
}

export function imageDescribedNote(visionModel: string, description: string): string {
  return `[An image was attached here. The model answering can't see images, so a vision model (${noteSafe(visionModel, 200)}) described it: ${noteSafe(description, MAX_DESCRIPTION_CHARS)}]`;
}

export function imageDescribeFailedNote(visionModel: string, why: string): string {
  return `[An image was attached here, but the vision model (${noteSafe(visionModel, 200)}) could not describe it (${noteSafe(why, 200)}), so what it shows is unknown.]`;
}

export const IMAGE_NO_VISION_NOTE =
  '[An image was attached here, but the model answering can\'t see images and no vision model is set, so what it shows is unknown. Say so plainly, and that to have images read, the owner can choose a model that reads images, or choose a vision model on the Console\'s Models page (MindStone, Models, "Vision model"; the setting is routing.visionModel).]';

/** For an image note with no image beside it: the request carried none (another route, an older client). */
export const IMAGE_NOT_PASSED_NOTE = imageNotReadNote("this request did not pass the image itself to the model");

/** Each IMAGE_ATTACHED_NOTE in the text, in order, replaced by the next note; any left over by `rest`. */
export function replaceImageNotes(text: string, notes: string[], rest: string): string {
  let index = 0;
  return text.split(IMAGE_ATTACHED_NOTE).reduce((joined, piece, position) => {
    if (position === 0) return piece;
    const note = index < notes.length ? notes[index]! : rest;
    index += 1;
    return `${joined}${note}${piece}`;
  });
}

export function turnImagesRequestFromMetadata(metadata: Record<string, unknown> | undefined): TurnImagesRequest | undefined {
  const holder = metadata?.[TURN_IMAGES_METADATA_KEY];
  const value = typeof holder === "function" ? (holder as () => unknown)() as TurnImagesRequest | undefined : undefined;
  return value && typeof value === "object" && Array.isArray(value.images) ? value : undefined;
}

/** Route metadata for a turn's images: a function, so the data is never serialized with the metadata. */
export function turnImagesMetadata(request: TurnImagesRequest): Record<string, unknown> {
  return { [TURN_IMAGES_METADATA_KEY]: () => request };
}

/** Pi's image preparation (coding-agent utils/image-process): converts, resizes to inline limits, and notes what it did. */
export type PiImageProcessor = (
  bytes: Uint8Array,
  mimeType: string,
  options?: { autoResizeImages?: boolean; resizeOptions?: unknown },
) => Promise<{ ok: true; data: string; mimeType: string; hints: string[] } | { ok: false; message: string }>;

/** Loads Pi's image preparation from the vendored build, as the routes load the rest of Pi. */
export async function loadPiImageProcessor(projectRoot: string): Promise<PiImageProcessor> {
  const { join } = await import("node:path");
  const { pathToFileURL } = await import("node:url");
  const module = (await import(pathToFileURL(join(projectRoot, "vendor/pi/packages/coding-agent/dist/utils/image-process.js")).href)) as { processImage: PiImageProcessor };
  return module.processImage;
}

/**
 * An image prepared as a Pi session prepares one it is given (`_normalizePromptImages`): converted
 * and resized to the model's inline limits, with Pi's notes. For the calls that don't go through a
 * session: the stateless route and a vision model's description. Undefined image: Pi can't use it.
 */
export function piImageNormalizer(processImage: PiImageProcessor, model?: unknown): (image: TurnImageContent) => Promise<{ image?: TurnImageContent; hints: string[] }> {
  const resizeOptions = (model as { inputLimits?: { images?: { resize?: unknown } } } | undefined)?.inputLimits?.images?.resize;
  return async (image) => {
    const processed = await processImage(Buffer.from(image.data, "base64"), image.mimeType, { autoResizeImages: true, ...(resizeOptions ? { resizeOptions } : {}) });
    if (!processed.ok) return { hints: [processed.message] };
    return { image: { type: "image", data: processed.data, mimeType: processed.mimeType }, hints: processed.hints };
  };
}

/**
 * The newest message's text and images as the model is given them. `modelReadsImages`: the model
 * answering takes images (its `input` lists "image"). `describe`: a vision model's description of
 * one image, present when `visionModel` is set and resolvable; it may throw.
 */
export async function prepareTurnImages(input: {
  text: string;
  request: TurnImagesRequest | undefined;
  modelReadsImages: boolean;
  describe?: (image: TurnImageContent) => Promise<string>;
  /** Prepares an image given to the model itself, when no session does (the stateless route). */
  normalize?: (image: TurnImageContent) => Promise<{ image?: TurnImageContent; hints: string[] }>;
}): Promise<{ text: string; images: TurnImageContent[] }> {
  const requested = input.request?.images ?? [];
  if (!input.text.includes(IMAGE_ATTACHED_NOTE) && requested.length === 0) return { text: input.text, images: [] };
  const visionModel = input.request?.visionModel?.trim();
  // In the message's order: an image Pi can't use leaves a gap (undefined) that is dropped below.
  const native: Array<TurnImageContent | undefined> = [];
  // Pi's notes per image, joined in the images' order: they don't name their image, so their place is the link.
  const hintsBySlot: string[][] = [];
  const notes = await Promise.all(requested.map(async (image): Promise<string> => {
    if (!image.ok) return imageNotReadNote(image.reason);
    const content: TurnImageContent = { type: "image", data: image.data, mimeType: image.mimeType };
    if (input.modelReadsImages) {
      const slot = native.length;
      native.push(content);
      if (input.normalize) {
        const prepared = await input.normalize(content);
        native[slot] = prepared.image;
        hintsBySlot[slot] = prepared.hints;
      }
      return IMAGE_ATTACHED_NOTE;
    }
    if (visionModel && input.describe) {
      try {
        const description = (await input.describe(content)).trim();
        return description ? imageDescribedNote(visionModel, description) : imageDescribeFailedNote(visionModel, "it gave no description");
      } catch (error) {
        // Only a reason this module wrote is put in the note: a provider's own error text can name
        // an endpoint or carry a key, and the note goes to the model and from it to the user.
        return imageDescribeFailedNote(visionModel, error instanceof VisionDescribeError ? error.message : "the call failed");
      }
    }
    return IMAGE_NO_VISION_NOTE;
  }));
  const text = replaceImageNotes(input.text, notes, IMAGE_NOT_PASSED_NOTE);
  const hints = hintsBySlot.flatMap((slotHints) => slotHints ?? []);
  // As a Pi session adds them: after the text (PI_IMAGE_HINT_PATTERN in the comparison).
  return { text: hints.length > 0 ? `${text}\n\n${hints.join("\n")}` : text, images: native.filter((image): image is TurnImageContent => image !== undefined) };
}

/** A reason a vision model could not describe an image, safe to put in a note. */
export class VisionDescribeError extends Error {}

/** The model takes images: its `input` lists "image". */
export function modelReadsImages(model: unknown): boolean {
  const input = (model as { input?: unknown } | undefined)?.input;
  return Array.isArray(input) && input.includes("image");
}

type DescribeModel = { provider: string; id: string };
type DescribeRegistry = {
  find(provider: string, modelId: string): DescribeModel | undefined;
  getAvailable(): DescribeModel[];
  hasConfiguredAuth?(model: DescribeModel): boolean;
};
type DescribeRuntime = { completeSimple(model: never, context: unknown, options?: Record<string, unknown>): Promise<unknown> };

/** How long a vision model has to describe one image. */
export const DESCRIBE_IMAGE_TIMEOUT_MS = 60_000;

/**
 * A describer for `routing.visionModel` (named as provider/model), or undefined when none is set.
 * The model must be set up with a key and read images; it is never swapped for another.
 */
export function visionModelDescriber(input: {
  runtime: DescribeRuntime;
  registry: DescribeRegistry;
  visionModel?: string;
  signal?: AbortSignal;
  timeoutMs?: number;
  /** Pi's image preparation, so the vision model gets the image resized to its limits. */
  processImage?: PiImageProcessor;
  /** Why the provider is refused for its key sources (GHSA-95v5-rhf2-g45c), or undefined. */
  refusal?: (provider: string) => string | undefined;
}): ((image: TurnImageContent) => Promise<string>) | undefined {
  const name = input.visionModel?.trim();
  if (!name) return undefined;
  const timeoutMs = input.timeoutMs ?? DESCRIBE_IMAGE_TIMEOUT_MS;
  return async (image) => {
    const slash = name.indexOf("/");
    if (slash <= 0) throw new VisionDescribeError("it is not named as provider/model");
    const model = input.registry.find(name.slice(0, slash), name.slice(slash + 1));
    if (!model) throw new VisionDescribeError("no model of that name is set up");
    // Provider key sources (GHSA-95v5-rhf2-g45c): a refused provider is never used, whatever key would serve it.
    const refused = input.refusal?.(model.provider);
    if (refused) throw new VisionDescribeError(refused);
    const configured = input.registry.hasConfiguredAuth
      ? input.registry.hasConfiguredAuth(model)
      : input.registry.getAvailable().some((available) => available.provider === model.provider && available.id === model.id);
    if (!configured) throw new VisionDescribeError("its provider has no key set");
    if (!modelReadsImages(model)) throw new VisionDescribeError("that model doesn't read images");
    let prepared = image;
    if (input.processImage) {
      try {
        const normalized = await piImageNormalizer(input.processImage, model)(image);
        if (!normalized.image) throw new VisionDescribeError("the image could not be prepared for it");
        prepared = normalized.image;
      } catch (error) {
        if (error instanceof VisionDescribeError) throw error;
        throw new VisionDescribeError("the image could not be prepared for it");
      }
    }
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    const stop = (): void => controller.abort();
    if (input.signal?.aborted) controller.abort();
    input.signal?.addEventListener("abort", stop, { once: true });
    const started = Date.now();
    try {
      const assistant = (await input.runtime.completeSimple(model as never, {
        systemPrompt: DESCRIBE_IMAGE_SYSTEM,
        messages: [{ role: "user", content: [{ type: "text", text: DESCRIBE_IMAGE_PROMPT }, prepared], timestamp: Date.now() }],
        tools: [],
      }, { signal: controller.signal, maxTokens: 1024, onPayload: (payload: unknown) => neutralizeProviderPayload(payload) })) as { stopReason?: unknown; content?: unknown } | undefined;
      // The usage ledger (#323): an image's tokens aren't estimated from text, so a provider with no counts reports the prompt's only.
      recordPiModelCall(model as { provider: string; id: string; api?: string }, assistant, "vision_describe", { sent: [DESCRIBE_IMAGE_SYSTEM, DESCRIBE_IMAGE_PROMPT], startedAt: started });
      if (assistant?.stopReason === "error" || assistant?.stopReason === "aborted") {
        throw new VisionDescribeError(controller.signal.aborted ? `no answer within ${Math.round(timeoutMs / 1000)} s` : "the model returned an error");
      }
      const content = Array.isArray(assistant?.content) ? assistant.content : [];
      return content
        .map((part) => ((part as { type?: unknown })?.type === "text" && typeof (part as { text?: unknown }).text === "string" ? (part as { text: string }).text : ""))
        .filter(Boolean)
        .join("\n");
    } catch (error) {
      if (error instanceof VisionDescribeError) throw error;
      // Data classification (#324 PR 3, M9): the vision model isn't cleared for the message's level. The
      // image gets the usual "can't be seen" note with this reason; the turn itself goes on.
      if (error instanceof ClassificationCallRefusedError) {
        const scope = currentClassificationScope();
        if (scope && scope.refused === error.refusal) scope.refused = undefined;
        throw new VisionDescribeError("it isn't cleared for this conversation's data");
      }
      throw new VisionDescribeError(controller.signal.aborted ? `no answer within ${Math.round(timeoutMs / 1000)} s` : "the call failed");
    } finally {
      clearTimeout(timer);
      input.signal?.removeEventListener("abort", stop);
    }
  };
}

/** What a vision model is asked, for one image. */
export const DESCRIBE_IMAGE_SYSTEM =
  "You describe images for another model that cannot see them. Describe what the image shows: any text in it word for word, the layout, people, objects, charts and their values, and anything unusual. Be factual and complete; don't guess at what you can't see. Reply with the description only.";
export const DESCRIBE_IMAGE_PROMPT = "Describe this image.";

/**
 * A Pi `context` extension: an image in an earlier user message is replaced by a note, so only the
 * newest message's images go to the provider. The model saw each earlier one on its own turn, and
 * its answer is in the conversation; resending every image with every request makes each one larger
 * and costlier. Tool results (an image a tool read) are left alone.
 */
export const EARLIER_IMAGE_NOTE = "[An image was attached here and shown on that turn; it is not sent again.]";

type ContextMessage = { role?: string; content?: unknown; [key: string]: unknown };

export function withoutEarlierUserImages(messages: ContextMessage[]): ContextMessage[] | undefined {
  let lastUser = -1;
  for (let index = messages.length - 1; index >= 0; index -= 1) {
    if (messages[index]?.role === "user") {
      lastUser = index;
      break;
    }
  }
  let changed = false;
  const next = messages.map((message, index) => {
    if (index >= lastUser || message?.role !== "user" || !Array.isArray(message.content)) return message;
    if (!message.content.some((part) => (part as { type?: unknown })?.type === "image")) return message;
    changed = true;
    return {
      ...message,
      content: message.content.map((part) => ((part as { type?: unknown })?.type === "image" ? { type: "text", text: EARLIER_IMAGE_NOTE } : part)),
    };
  });
  return changed ? next : undefined;
}
