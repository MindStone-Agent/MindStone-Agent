# Upstream Pi Base Strategy

**Project:** MindStone-Agent  
**Date:** 2026-06-16  
**Status:** Initial strategy

## Decision

MindStone-Agent should track upstream Pi as a vendored base under `vendor/pi`, while keeping MindStone-specific code outside the upstream tree wherever possible.

Use **git subtree** rather than a submodule for the initial phase.

## Why subtree

- Clones are self-contained; no extra submodule initialization step.
- Docker builds can use the vendored source without network access to a nested repo.
- Upstream updates are explicit and reviewable.
- MindStone can carry local integration patches if absolutely necessary.
- If sustained Pi internals changes become necessary, we can move to a proper fork later.

## Upstream

```text
https://github.com/earendil-works/pi
```

Current local installed package evidence:

```text
@earendil-works/pi-coding-agent 0.76.0
repository: git+https://github.com/earendil-works/pi-mono.git
published package now points to earendil-works/pi
```

## Layout

```text
MindStone-Agent/
  vendor/pi/                # upstream Pi subtree
  packages/                 # MindStone-owned packages
  docs/refactor/            # PRD/design/architecture/implementation plan
  docker/                   # Docker assets
  scripts/                  # native install/dev scripts
```

## Update command

After the subtree is added, update from upstream with:

```bash
git subtree pull --prefix vendor/pi https://github.com/earendil-works/pi main --squash
```

Review the resulting diff before merging any MindStone overlay changes.

## Local patches that must survive an update

`vendor/pi` carries these MindStone patches. Each block is marked in the source with its name. After an update, check every one is still in place and run its smoke; the smoke fails if the patch is lost.

| Patch | Files | Smoke |
|---|---|---|
| Provider key sources (GHSA-95v5-rhf2-g45c): an optional host policy over which provider key and header values Pi resolves | `packages/coding-agent/src/core/resolve-config-value.ts`, `packages/coding-agent/src/core/provider-composer.ts` | `npm run smoke:provider-key-sources` (with a Pi base without the policy hook, the gateway logs why at start and every model call fails until it is rebuilt) |
| Provider key sources, provider named: every resolver call names the provider the value belongs to (an optional trailing `context` argument, `{ providerId }`), and the module exports `configValuePolicyNamesProvider`; the gateway's policy refuses a value no provider is named for | `packages/coding-agent/src/core/resolve-config-value.ts` (the policy's `allows` and `refusal`, and `isConfigValueAllowed`, `resolveConfigValue`, `resolveConfigValueUncached`, `resolveConfigValueOrThrow`, `resolveHeaders`, `resolveHeadersOrThrow` take `context`), `packages/coding-agent/src/core/provider-composer.ts` (the key check, the key and header resolution, model headers, `configuredRequestAuthStatus`), `packages/coding-agent/src/core/auth-storage.ts` (both stored-key resolutions), `packages/coding-agent/src/core/model-runtime.ts` (both `configuredRequestAuthStatus` calls) | `npm run smoke:local-provider-keys` (with a Pi base built before this patch, the gateway logs why at start and every model call fails until it is rebuilt) |
| Near-zero length overflow: a `length` stop with at most `NEAR_ZERO_OUTPUT_TOKENS` (32) output tokens at 99 percent or more of the context window counts as context overflow, so a provider that reports one output token left at a full window triggers recovery; a reply whose output reached the output limit the request asked for is not counted (output exactly zero still is) | `packages/ai/src/utils/overflow.ts` (`NEAR_ZERO_OUTPUT_TOKENS`, `isNearZeroOutput`, and the length-stop branch and optional `maxOutputTokens` argument of `isContextOverflow`), `packages/ai/test/overflow.test.ts`, `packages/coding-agent/src/core/agent-session.ts` (`_checkCompaction` passes the model's `maxTokens`), `packages/agent/src/harness/runtime/drive/response.ts` (`publishResponse` passes `intendedOutputLimit`) | `npm run smoke:overflow-recovery` (its first two direct checks fail when the rule goes back to output exactly zero or counts a reply that used its whole output limit) |
| Overflow recovery sized by the provider's count, with summaries in parts and a no-model fallback: the provider scale (the provider's prompt tokens over the characters/4 estimate of the same request, held in [1, 4]: the larger of the estimate from the newest replies on the branch and the ratio a context extension reports for the request it sent, through the optional `providerScale` field of a context handler's result, kept per model) sizes summary requests and the fallback; a summary span that would leave the model no room to write the summary is sent in sequential parts, and a part the provider still reports as overflowing is split and sent again; when the summary fails (or there is nothing to summarize, or the retry overflows again), recovery cuts without a model call to 60 percent of the window by the provider's count with the system prompt and tools counted, dropping the oldest turns, replacing the oldest kept tool results with a note, shortening the largest kept user, assistant (text and tool call arguments) and custom messages, and last leaving out the oldest messages of the current turn with its request kept in the summary; each further fallback in one recovery keeps half the share of the one before (at most three), and then recovery fails with "Context overflow recovery failed after compacting and retrying, including N cuts without a model call", N being the cuts applied ("after compacting and retrying" alone when there were none; upstream's "after one compact-and-retry attempt" wording is replaced); a fallback that would cut nothing is not applied, and shortening an earlier fallback's own summary again does not count as a cut; a recovery with nothing to summarize or cut emits a failed `compaction_end` and `session_compact_failed` instead of ending silently; while an overflow recovery is in progress, or when the latest compaction is a no-model fallback, a reply whose entry comes after the latest compaction on the branch is never skipped as older than it, even with the same millisecond timestamp (a reply's timestamp is its request's start, and a recovery's retry goes out as soon as its compaction entry is written, after a model summary as after a fallback; other compactions keep the timestamp rule); the compaction details record the fallback for the gateway's log | `packages/coding-agent/src/core/compaction/compaction.ts` (`ProviderCountOptions`, `normalizeProviderScale`, `summaryRequestPromptBudget`, `summaryMaxTokens`, `splitChunkInHalf`, `summarizeChunked`, the `providerCount` argument of `compact`, `generateSummaryWithUsage` and `generateTurnPrefixSummary`, `prepareOverflowFallbackCompaction` and its helpers), `packages/coding-agent/src/core/agent-session.ts` (`MAX_OVERFLOW_FALLBACK_ATTEMPTS`, `estimateRequestTokens`, `providerTokenScale`, `_overflowFallbackAttempts`, `_requestOverheadTokens`, `_providerTokenScale`, `_applyOverflowFallback` and its calls in `_checkCompaction` and `_runAutoCompaction`, the failure event when there is nothing to summarize or cut, the branch-order check during a recovery or after a fallback compaction beside the timestamp check at the top of `_checkCompaction`, the failure wording built from the cuts applied, and the scale passed to `compact` in `_runDefaultCompaction`, keyed to the model the summary is requested from), `packages/coding-agent/src/core/extensions/types.ts` (`ContextEventResult.providerScale`), `packages/coding-agent/src/core/extensions/runner.ts` (`emitContext` keeps the reported scale; `getReportedProviderScale`), `packages/coding-agent/test/suite/agent-session-boundaries.test.ts` (a failed recovery summary now falls back and retries, built with a reply stamped after the fallback; recovery stops after three fallbacks; a retry that starts in a fallback's or a model summary's own millisecond is still recovered; a provider scale learned on one model sizes neither a summary nor a fallback for another; a fallback that would only shorten an earlier fallback's summary is not applied), `packages/coding-agent/test/suite/agent-session-compaction.test.ts` and `packages/coding-agent/test/agent-session-auto-compaction-queue.test.ts` (the new failure wording) | `npm run smoke:overflow-recovery` and `npm run smoke:overflow-recovery-mutation` (removes the fallback, the gateway log, tool result replacement, the provider scale, the deeper cut on a retry, message shortening, tool call argument shortening, summaries in parts, provider-sized parts, splitting an overflowing part, the retry cap, the third fallback's deeper cut, the window's ratio in the scale, the window reporting it, the per-model keying of the reported scale and of the branch scale's samples, the current-turn cut, its cut at a reply and its cut only as deep as needed, the system prompt and tools in the fallback's count, the gateway's provider ratio floor, its reset on a model switch and its pairing of a reply with its own request in turn, and requires each named check to fail) |

## Fork trigger

Create a MindStone-owned fork only if one of these becomes true:

1. We need recurring patches inside Pi internals.
2. Upstream update cadence threatens MindStone stability.
3. MindStone needs a modified Pi release artifact.
4. We need CI against a pinned Pi branch with backported fixes.

Until then, keep MindStone code outside `vendor/pi` and treat upstream Pi as a base dependency.
