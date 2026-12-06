import { CLASSIFICATION_REFUSAL_MARKER, ClassificationCallRefusedError, checkClassifiedModelCall } from "@mindstone-agent/core";

/**
 * The wrapped Pi `ModelRuntime` (#324 PR 3, DATA_CLASSIFICATION_DESIGN.md §3.1): `completeSimple` and
 * `streamSimple` check the model they are actually handed against the classification scope they run
 * in, before anything is sent. That covers the calls the gateway never writes itself: Pi's own
 * compaction and branch summaries, a fallback model, and cache warming. With classification off the
 * check returns at once and the runtime behaves exactly as before.
 *
 * A refused `streamSimple` returns a stream that ends at once with an error message, the way Pi's own
 * setup failures do (`lazyStream`), so Pi ends the turn as for any failed call; a refused
 * `completeSimple` rejects with ClassificationCallRefusedError.
 */
type PiModelLike = { provider: string; id: string; api?: string };

const GUARDED = new WeakSet<object>();

function modelId(model: unknown): string {
  const record = model as PiModelLike | undefined;
  return record && typeof record.provider === "string" && typeof record.id === "string" ? `${record.provider}/${record.id}` : "unknown/unknown";
}

function refusedStream(model: unknown): unknown {
  const record = (model ?? {}) as PiModelLike;
  const message = {
    role: "assistant",
    content: [],
    api: record.api,
    provider: record.provider,
    model: record.id,
    usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
    stopReason: "error",
    // A fixed phrase with no digits: Pi's retry rule matches status codes anywhere in the message, and a
    // model id can hold them; a refusal is never retried. The user's notice comes from the gateway.
    errorMessage: CLASSIFICATION_REFUSAL_MARKER,
    timestamp: Date.now(),
  };
  const events = [{ type: "error", reason: "error", error: message }];
  return {
    async *[Symbol.asyncIterator]() {
      yield* events;
    },
    result: async () => message,
  };
}

/** The runtime's methods that send to a model: the promise ones reject, the stream ones end in an error. */
const PROMISE_METHODS = new Set(["completeSimple", "complete"]);
const STREAM_METHODS = new Set(["streamSimple", "stream", "streamDeferred", "fetchDeferred"]);

/** The runtime with its model calls checked (§3.1): every method that sends to a model. Wrapping twice is a no-op. */
export function guardModelRuntime<T extends object>(runtime: T): T {
  if (GUARDED.has(runtime)) return runtime;
  const guarded = new Proxy(runtime, {
    get(object, property, receiver) {
      const value = Reflect.get(object, property, receiver);
      if (typeof value !== "function") return value;
      const name = typeof property === "string" ? property : "";
      if (PROMISE_METHODS.has(name)) {
        return (model: never, ...rest: unknown[]) => {
          try {
            checkClassifiedModelCall(modelId(model));
          } catch (error) {
            return Promise.reject(error);
          }
          return (value as (...args: unknown[]) => unknown).call(object, model, ...rest);
        };
      }
      if (STREAM_METHODS.has(name)) {
        return (model: never, ...rest: unknown[]) => {
          try {
            checkClassifiedModelCall(modelId(model));
          } catch (error) {
            if (error instanceof ClassificationCallRefusedError) return refusedStream(model);
            throw error;
          }
          return (value as (...args: unknown[]) => unknown).call(object, model, ...rest);
        };
      }
      return value.bind(object);
    },
  });
  GUARDED.add(guarded);
  return guarded;
}
