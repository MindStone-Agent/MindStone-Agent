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
| Provider key sources, literal values (the stored secret ownership rule): a template with no variable is asked of the host policy too, as `{ kind: "literal", value }` (its refusal is given the value for the policy's own lookup and must never include it), and the module exports `configValuePolicySeesLiterals`; the gateway refuses a literal that is a copy of a stored secret its provider doesn't own | `packages/coding-agent/src/core/resolve-config-value.ts` (`ConfigValueSource`, `ConfigValuePolicy.refusal`, `refusedConfigValueSource`) | `npm run smoke:stored-secret-owner` (with a Pi base built before this patch, the gateway logs why at start and every model call fails until it is rebuilt) |

## Fork trigger

Create a MindStone-owned fork only if one of these becomes true:

1. We need recurring patches inside Pi internals.
2. Upstream update cadence threatens MindStone stability.
3. MindStone needs a modified Pi release artifact.
4. We need CI against a pinned Pi branch with backported fixes.

Until then, keep MindStone code outside `vendor/pi` and treat upstream Pi as a base dependency.
