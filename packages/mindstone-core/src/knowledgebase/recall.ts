import type { MindStoneConfig } from "../config/types.js";
import type { MemoryEmbeddingProvider } from "../memory/embedding.js";
import { KB_RECALL_QUOTA } from "../memory/recall.js";
import type { MemoryDocument, MemoryHit, MemoryQuery, MemoryRecallProvider } from "../memory/types.js";
import { discoverKnowledgebaseRecall, type KnowledgebaseRecall } from "./load.js";
import type { TurnKnowledgebases } from "./turn.js";
import type { MindStoneRuntimePaths } from "../paths/runtime.js";
import { cosineSimilarity } from "./vectors.js";
import { questionHasOwnWords, questionWords, wordMatchScore } from "./words.js";
import { withUsagePurpose } from "../usage/attribution.js";

export { KB_OTHER_FORM_WEIGHT, KB_QUESTION_LIMITS, KB_STOP_WORDS, questionHasOwnWords, questionWords, wordMatchScore, type KbQuestionWord } from "./words.js";

/** Sections a KB source found by meaning shows in the prompt. */
export const KB_MEANING_SECTIONS = 5;

export const KB_RECALL_DEFAULTS = {
  /**
   * Slots a turn keeps for KB sources ranked by meaning, and at most as many
   * for parts of uploaded documents found by words (see
   * KB_WORD_MATCH_QUOTA_SCORE), within KB_RESERVED_SLOTS for both together.
   */
  maxResults: 3,
  /** Least cosine similarity between the query and a KB entry for its source to be recalled. */
  minSimilarity: 0.5,
};

/**
 * Parts of one uploaded document a turn may be given (#279), so a long
 * document with many matching parts leaves room for other documents: the
 * best `wordMatch` by words, and the best `meaning` by meaning.
 */
export const KB_PARTS_PER_DOCUMENT = { wordMatch: 3, meaning: 2 };

/** Default for the hits a search returns, as memory recall's. */
const DEFAULT_LIMIT = 8;

/**
 * Least share of a question's words a part of an uploaded document holds for
 * it to be given a slot of its own (#279): chat transcripts that repeat the
 * question's words score as high as the part that answers it.
 */
export const KB_WORD_MATCH_QUOTA_SCORE = 0.5;

/**
 * The same for the one part a turn's word match ranks first: it is given a
 * slot from this share up, so the part most likely to answer is not left out
 * for earlier chats when it holds under half of the question's words.
 */
export const KB_WORD_MATCH_BEST_PART_SCORE = 0.25;

/**
 * Slots of their own a turn gives knowledge bases, found by meaning and by
 * words together: half of a turn's default of 8. Parts without a slot of their
 * own still compete by score, so knowledge bases can hold more of a turn than
 * this. Slots found by meaning are counted first (at most
 * `maxResults`, 3 unless set); parts found by words take what is left, and
 * one at least when a part earns it, so a `maxResults` of 4 or more goes
 * past this number.
 */
export const KB_RESERVED_SLOTS = 4;

/** The document a part belongs to, for a recall document that is one part of an uploaded document. */
function partSource(document: { metadata?: Record<string, unknown> }): string | undefined {
  const source = document.metadata?.kbSource;
  return typeof source === "string" ? source : undefined;
}

/** `hits`, best first, with at most `perSource` parts of any one uploaded document. */
function capPartsPerDocument<T extends MemoryHit>(hits: T[], perSource: number): T[] {
  const taken = new Map<string, number>();
  return hits.filter((hit) => {
    const source = partSource(hit);
    if (source === undefined) return true;
    const count = taken.get(source) ?? 0;
    if (count >= perSource) return false;
    taken.set(source, count + 1);
    return true;
  });
}

/**
 * The turn's KB recall provider (#125 §5), or none when no KB takes part.
 * `embedder` is the turn's shared one, so the query is embedded once for
 * memory and KB recall together.
 */
export function createKnowledgebaseRecallProvider(
  sources: TurnKnowledgebases,
  options: { paths: MindStoneRuntimePaths; embedder?: MemoryEmbeddingProvider },
): MemoryRecallProvider | undefined {
  const recall = discoverKnowledgebaseRecall(sources, { paths: options.paths, embedder: options.embedder });
  if (recall.documents.length === 0) return undefined;
  return new KnowledgebaseRecallProvider(recall, { embedder: options.embedder, ...sources.settings });
}

/** `knowledgebases.recall` from the config; a value out of range is left to the default. */
export function knowledgebaseRecallSettings(config: MindStoneConfig | undefined): { maxResults?: number; minSimilarity?: number } {
  const settings = config?.knowledgebases?.recall;
  const maxResults = settings?.maxResults;
  const minSimilarity = settings?.minSimilarity;
  return {
    maxResults: typeof maxResults === "number" && Number.isInteger(maxResults) && maxResults >= 0 && maxResults <= 20 ? maxResults : undefined,
    minSimilarity: typeof minSimilarity === "number" && Number.isFinite(minSimilarity) && minSimilarity >= -1 && minSimilarity <= 1 ? minSimilarity : undefined,
  };
}

/**
 * KB recall documents searched two ways. Every document is scored by word
 * match, by the knowledge bases' own rule (`words.ts`). A document whose KB has vectors from the install's
 * embedder is also ranked by meaning: the query is embedded (once per turn,
 * through the shared embedder), each entry scored by cosine, and the best
 * `maxResults` sources at or above `minSimilarity` returned as quota hits.
 * If the embedder fails, only the word-match hits are returned.
 *
 * A part of an uploaded document (#279) is a document of its own here, with
 * the part's whole text. Parts are scored the same two ways, and a turn is
 * given at most KB_PARTS_PER_DOCUMENT of one uploaded document by each. The
 * best parts found by words are quota hits too, like sources found by
 * meaning: without a slot of their own, earlier chats that repeat the
 * question's words take every slot of the turn. Parts that match equally well
 * are ordered by how rare the words they hold are among the parts searched.
 */
export class KnowledgebaseRecallProvider implements MemoryRecallProvider {
  readonly id = "knowledgebase";
  readonly #recall: KnowledgebaseRecall;
  /** Sources indexed by section, each with its place among them. */
  readonly #sections: Array<{ document: MemoryDocument; ordinal: number }>;
  /** Parts of uploaded documents, each with its place among the recall documents and the text its words are matched in. */
  readonly #parts: Array<{ document: MemoryDocument; ordinal: number; wordText?: string }>;
  readonly #embedder?: MemoryEmbeddingProvider;
  readonly #maxResults: number;
  readonly #minSimilarity: number;

  constructor(recall: KnowledgebaseRecall, options: { embedder?: MemoryEmbeddingProvider; maxResults?: number; minSimilarity?: number } = {}) {
    this.#recall = recall;
    this.#sections = recall.documents.filter((document) => partSource(document) === undefined).map((document, ordinal) => ({ document, ordinal }));
    this.#parts = recall.documents.flatMap((document, ordinal) => (partSource(document) === undefined ? [] : [{ document, ordinal, wordText: recall.partWordText?.get(document.id) }]));
    this.#embedder = options.embedder;
    this.#maxResults = options.maxResults ?? KB_RECALL_DEFAULTS.maxResults;
    this.#minSimilarity = options.minSimilarity ?? KB_RECALL_DEFAULTS.minSimilarity;
  }

  /**
   * A source can come back twice, by meaning and by words (its own chunk ids):
   * the turn's selection keeps the meaning copy when it takes a slot, and the
   * word-match copy otherwise, so an exact term is never lost to a weak
   * meaning score (#125 §5 review). A part found both ways has its slot from
   * the meaning copy: its word-match copy asks for none.
   */
  async search(query: MemoryQuery): Promise<MemoryHit[]> {
    const semantic = await this.#semanticSearch(query.text);
    // Word-match hits say so, as memory's do (#140, #151).
    const lexical = this.#wordSearch(query, new Set(semantic.map((hit) => hit.id)), semantic.length).map((hit) => ({ ...hit, metadata: { ...(hit.metadata ?? {}), recallMode: "lexical" } }));
    return [...semantic, ...lexical];
  }

  /** Word match over the sources indexed by section and, a few a document, the parts of uploaded documents. */
  #wordSearch(query: MemoryQuery, foundByMeaning: Set<string>, meaningSlots: number): MemoryHit[] {
    const words = questionWords(query.text);
    if (words.length === 0) return [];
    const limit = query.limit ?? DEFAULT_LIMIT;
    const byScore = (a: MemoryHit, b: MemoryHit) => b.score - a.score || a.id.localeCompare(b.id);
    const score = (from: Array<{ document: MemoryDocument; ordinal: number; wordText?: string }>) => {
      const scored: MemoryHit[] = [];
      for (const { document, ordinal, wordText } of from) {
        const value = wordMatchScore(words, wordText ?? document.text);
        if (value > 0) scored.push({ ...document, chunkId: `${document.id}#0`, sourceId: document.id, ordinal, score: value });
      }
      return scored;
    };
    const bySection = score(this.#sections).sort(byScore).slice(0, limit);
    if (this.#parts.length === 0) return bySection;
    // Parts are scored with the words each holds, counted over all of them: a word few parts hold says more.
    const partsHolding = new Array<number>(words.length).fill(0);
    const scoredParts: Array<{ hit: MemoryHit; matched: number[]; rarity: number }> = [];
    for (const { document, ordinal, wordText } of this.#parts) {
      const matched: number[] = [];
      const value = wordMatchScore(words, wordText ?? document.text, matched);
      if (value <= 0) continue;
      for (const index of matched) partsHolding[index]! += 1;
      scoredParts.push({ hit: { ...document, chunkId: `${document.id}#0`, sourceId: document.id, ordinal, score: value }, matched, rarity: 0 });
    }
    // Lower is rarer: the product of the counts, as a sum of logarithms.
    const weight = partsHolding.map((count) => Math.log(Math.max(1, count)));
    for (const part of scoredParts) for (const index of part.matched) part.rarity += weight[index]!;
    // Thousands of parts can match. Best score first; on a tie the part whose words are rarer; then by
    // code unit, which is the order of a document's parts.
    const parts = capPartsPerDocument(
      scoredParts.sort((a, b) => b.hit.score - a.hit.score || a.rarity - b.rarity || (a.hit.id < b.hit.id ? -1 : a.hit.id > b.hit.id ? 1 : 0)).map((part) => part.hit),
      KB_PARTS_PER_DOCUMENT.wordMatch,
    );
    // The best parts keep a slot each: those that hold at least KB_WORD_MATCH_QUOTA_SCORE of the question's
    // words, and the first of all from KB_WORD_MATCH_BEST_PART_SCORE. None for a question of common words
    // alone ("what is it"): every part holds those. With slots found by meaning, KB_RESERVED_SLOTS in all.
    const slots = questionHasOwnWords(words) ? Math.min(this.#maxResults, Math.max(1, KB_RESERVED_SLOTS - meaningSlots)) : 0;
    const reserved: MemoryHit[] = [];
    const others: MemoryHit[] = [];
    parts.forEach((part, rank) => {
      const earned = part.score >= KB_WORD_MATCH_QUOTA_SCORE || (rank === 0 && part.score >= KB_WORD_MATCH_BEST_PART_SCORE);
      if (reserved.length < slots && earned && !foundByMeaning.has(part.id)) {
        reserved.push({ ...part, metadata: { ...(part.metadata ?? {}), recallQuota: KB_RECALL_QUOTA } });
      } else {
        others.push(part);
      }
    });
    // A stable sort by score alone: parts that tie stay in the order made above.
    return [...reserved, ...[...bySection, ...others].sort((a, b) => b.score - a.score).slice(0, limit)];
  }

  async #semanticSearch(text: string): Promise<MemoryHit[]> {
    if (!this.#embedder || this.#maxResults <= 0) return [];
    const allVectors = this.#recall.vectors();
    if (allVectors.size === 0) return [];
    let queryVector: number[] | undefined;
    try {
      const embedder = this.#embedder;
      [queryVector] = await withUsagePurpose("kb_recall", () => embedder.embedTexts([text]));
    } catch {
      return [];
    }
    // An all-zero question vector matches nothing (cosine 0), however low minSimilarity is set.
    if (!queryVector?.length || queryVector.every((value) => value === 0)) return [];
    const hits: MemoryHit[] = [];
    this.#recall.documents.forEach((document, ordinal) => {
      const vectors = allVectors.get(document.id);
      // Vectors of another dimension than the query's came from another model: ignored.
      if (!vectors || vectors.dimension !== queryVector!.length) return;
      const scored = vectors.entries
        .map((entry) => ({ entry, similarity: cosineSimilarity(queryVector!, entry.vector) }))
        .sort((a, b) => b.similarity - a.similarity);
      const best = scored[0];
      if (!best || !(best.similarity >= this.#minSimilarity)) return;
      // The sections closest to the question first, at most KB_MEANING_SECTIONS
      // of them, so one long source can't use up the prompt's recall budget.
      const shown = scored.slice(0, KB_MEANING_SECTIONS).map(({ entry }) => entry.line);
      const more = scored.length - shown.length;
      hits.push({
        ...document,
        text: [...vectors.header, [...shown, ...(more > 0 ? [`- …and ${more} more section(s) of this source`] : [])].join("\n"), ...vectors.footer].join("\n"),
        chunkId: `${document.id}#meaning`,
        sourceId: document.id,
        ordinal,
        score: best.similarity,
        metadata: {
          ...(document.metadata ?? {}),
          recallMode: "embedding",
          recallQuota: KB_RECALL_QUOTA,
          bestCitation: best.entry.citation,
        },
      });
    });
    return capPartsPerDocument(hits.sort((a, b) => b.score - a.score || a.id.localeCompare(b.id)), KB_PARTS_PER_DOCUMENT.meaning)
      .slice(0, this.#maxResults);
  }
}
