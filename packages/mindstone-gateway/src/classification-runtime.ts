import { ClassificationCallRefusedError, checkClassifiedModelCall } from "@mindstone-agent/core";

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
type RuntimeLike = {
  completeSimple(model: never, context: unknown, options?: Record<string, unknown>): Promise<unknown>;
  streamSimple?(model: never, context: unknown, options?: Record<string, unknown>): unknown;
};

const GUARDED = new WeakSet<object>();

function modelId(model: unknown): string {
  const record = model as PiModelLike | undefined;
  return record && typeof record.provider === "string" && typeof record.id === "string" ? `${record.provider}/${record.id}` : "unknown/unknown";
}

function refusedStream(model: unknown, error: Error): unknown {
  const record = (model ?? {}) as PiModelLike;
  const message = {
    role: "assistant",
    content: [],
    api: record.api,
    provider: record.provider,
    model: record.id,
    usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
    stopReason: "error",
    errorMessage: error.message,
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

/** The runtime with its model calls checked (§3.1). Wrapping twice is a no-op. */
export function guardModelRuntime<T extends object>(runtime: T): T {
  if (GUARDED.has(runtime)) return runtime;
  const target = runtime as unknown as RuntimeLike;
  const guarded = new Proxy(runtime, {
    get(object, property, receiver) {
      if (property === "completeSimple") {
        return (model: never, context: unknown, options?: Record<string, unknown>) => {
          try {
            checkClassifiedModelCall(modelId(model));
          } catch (error) {
            return Promise.reject(error);
          }
          return target.completeSimple.call(object, model, context, options);
        };
      }
      if (property === "streamSimple" && typeof target.streamSimple === "function") {
        return (model: never, context: unknown, options?: Record<string, unknown>) => {
          try {
            checkClassifiedModelCall(modelId(model));
          } catch (error) {
            if (error instanceof ClassificationCallRefusedError) return refusedStream(model, error);
            throw error;
          }
          return target.streamSimple!.call(object, model, context, options);
        };
      }
      const value = Reflect.get(object, property, receiver);
      return typeof value === "function" ? value.bind(object) : value;
    },
  });
  GUARDED.add(guarded);
  return guarded;
}
