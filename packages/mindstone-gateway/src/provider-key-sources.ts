/**
 * Provider key sources (GHSA-95v5-rhf2-g45c): the gateway's policy over the
 * provider key and header values in models.json and auth.json.
 *
 * Without MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1 in the gateway's environment at
 * start, the values core's key-sources.ts describes are refused: by their form,
 * or for naming a gateway credential (by the variable's name, or by what it holds).
 *
 * Providers whose key sources are pinned, with or without the flag: a local
 * provider (ollama, lmstudio, local-openai), whose own variable is
 * MINDSTONE_LOCAL_<ID>_API_KEY, and Ollama Cloud (OLLAMA_API_KEY or
 * MINDSTONE_OLLAMA_CLOUD_API_KEY). A key or header value of one that runs a
 * command, or reads any other variable, is refused (pinnedKeySourceRefusal).
 * Pi names the provider for every value it resolves, so this one policy is where
 * every local provider request takes its key from.
 *
 * A literal key or header value (no variable, no command) that is a copy of a stored secret its provider
 * doesn't own is refused too, for every provider, with or without the flag: the stored secret ownership rule
 * (core's secret-owners.ts), looked up in memory against the stored secrets; Pi's resolver asks about literal
 * values (configValuePolicySeesLiterals). A stored credential's `env` values, which Pi hands to the provider
 * without resolving them, are checked before each call (crossOwnerSecretRefusal).
 *
 * The policy is installed in Pi's one resolver (the marked MindStone patch in
 * vendor/pi/.../resolve-config-value.ts), so it covers every file, field and
 * caller in this process. It is installed by the loaders that hand the gateway
 * its Pi modules, before any Pi runtime exists; with a Pi base without the
 * patch, every model call fails (the gateway stays up and logs why at start)
 * rather than run unguarded.
 */

import { statSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import {
  crossOwnerCopyMessage,
  crossOwnerSecretCopy,
  providerSendAddresses,
  findCrossOwnerSecretCopies,
  findPinnedKeySourceRefusals,
  findRefusedKeySources,
  isPinnedKeySourceRefused,
  pinnedKeySourceMessage,
  printableKeySourceText,
  loadMindStoneConfig,
  loadMindStoneConfigKeepingLast,
  providerKeySourcesAllowed,
  refusedKeySourceDescription,
  refusedKeySourceMessage,
  resolveConfigPath,
  runtimePathsFromEnv,
  type MindStoneConfig,
} from "@mindstone-agent/core";
import { carriesGatewayCredential, gatewayCredentialEnvNames, hostCredentialFiles } from "./gateway-credentials.js";

/** What Pi asks about: a command, a variable (with its value), or a literal (with its text; asked only by a Pi base that sees literals). */
type ConfigValueSource = { kind: "bang" } | { kind: "env"; name: string; value?: string } | { kind: "literal"; value: string };
type RefusedSource = { kind: "bang" } | { kind: "env"; name: string } | { kind: "literal"; value: string };

/** The provider whose value Pi resolves. Pi names it for every value; a call that doesn't is refused. */
type ConfigValueContext = { providerId: string } | undefined;

type PiConfigValuePolicy = {
  allows(source: ConfigValueSource, context: ConfigValueContext): boolean;
  refusal(description: string, source: RefusedSource, context: ConfigValueContext): string;
};

type PiResolverModule = { setConfigValuePolicy?: unknown; configValuePolicyNamesProvider?: unknown; configValuePolicySeesLiterals?: unknown };

const RESOLVER_PATH = "vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js";

let cachedConfig: { key: string; configPath: string; config: MindStoneConfig | undefined } | undefined;

/**
 * The gateway's config, read again when the file changes (path, inode, size,
 * mtime, ctime), never cached on content. While it doesn't parse, the last
 * config read is kept, so a configured credential variable or file stays refused.
 */
function currentConfig(): { configPath: string; config: MindStoneConfig | undefined } {
  const configPath = resolveConfigPath(process.env, runtimePathsFromEnv());
  let key = `${configPath}:missing`;
  try {
    const stat = statSync(configPath);
    key = `${configPath}:${stat.ino}:${stat.size}:${stat.mtimeMs}:${stat.ctimeMs}`;
  } catch {
    // Missing: only the default credential names apply.
  }
  if (cachedConfig?.key !== key) {
    const loaded = loadMindStoneConfigKeepingLast(configPath);
    cachedConfig = { key, configPath, config: loaded.config ?? cachedConfig?.config };
  }
  return cachedConfig;
}

const loggedRefusals = new Set<string>();

/** Every refusal this process built from its own templates (rule, fix) and names: the only text shown past the usual caps. */
const producedRefusals = new Set<string>();

function produced<T extends string | undefined>(message: T): T {
  if (message) {
    producedRefusals.delete(message);
    producedRefusals.add(message);
    if (producedRefusals.size > 1000) producedRefusals.delete(producedRefusals.values().next().value as string);
  }
  return message;
}

/** The refusal this process built that `text` holds (the longest one), or undefined: then `text` is a provider's or an input's words. */
export function keyRefusalIn(text: string): string | undefined {
  let found: string | undefined;
  for (const message of [...loggedRefusals, ...producedRefusals]) if (text.includes(message) && (!found || message.length > found.length)) found = message;
  return found;
}

/**
 * The text to show for an error that holds a refusal this process built, at most `max` characters: the whole text when
 * it adds only a short prefix ("the model call failed: "), else the refusal alone. Undefined when it holds none, so the
 * caller keeps its usual cap for a provider's or an input's words.
 */
export function keyRefusalText(text: string, max: number): string | undefined {
  const refusal = keyRefusalIn(text);
  if (!refusal) return undefined;
  return (text.length <= refusal.length + 64 ? text : refusal).slice(0, max);
}

/**
 * The stored secret a provider's literal key or header value is a copy of, which the provider doesn't own (the
 * stored secret ownership rule), or `{ error }` when it can't be checked (a stored secret the provider owns can't be
 * read, or the recorded owners can't be). Looked up in memory; the
 * gateway's own credential files are left out (refused by their own rule).
 */
function literalCopyRefusal(providerId: string, value: string) {
  const { config, configPath } = currentConfig();
  const paths = runtimePathsFromEnv();
  // A copy the provider owns is sent only to the address it was entered for: where the provider sends now.
  const agentDir = config?.routing?.pi?.agentDir ?? paths.piAgentDir;
  return crossOwnerSecretCopy(paths.dataDir, { kind: "provider", id: providerId }, value, hostCredentialFiles(config, configPath), { address: providerSendAddresses(agentDir, providerId) });
}

/** The provider Pi named, or undefined when it named none. */
function namedProvider(context: ConfigValueContext): string | undefined {
  return context && typeof context.providerId === "string" ? context.providerId : undefined;
}

/**
 * The gateway's policy. A pinned provider's value (a local provider's, Ollama Cloud's) is refused by its rule whatever the flag says;
 * a value no provider is named for is refused (fail-closed); otherwise everything is allowed when the host
 * operator set the flag at start.
 */
export const providerKeySourcePolicy: PiConfigValuePolicy = {
  allows(source, context) {
    const providerId = namedProvider(context);
    if (providerId === undefined) return false;
    if (source.kind === "literal") return literalCopyRefusal(providerId, source.value) === undefined;
    if (isPinnedKeySourceRefused(providerId, source)) return false;
    if (providerKeySourcesAllowed()) return true;
    if (source.kind === "bang") return false;
    const { config, configPath } = currentConfig();
    if (gatewayCredentialEnvNames(config).includes(source.name)) return false;
    return !(source.value !== undefined && source.value.trim() !== "" && carriesGatewayCredential(source.value, config, configPath));
  },
  refusal(description, source, context) {
    const providerId = namedProvider(context);
    if (source.kind === "literal") {
      // The secret's name and owner, never the value (looked up again: the policy has just refused this literal).
      const user = { kind: "provider" as const, id: providerId ?? "" };
      const copy = providerId === undefined ? undefined : literalCopyRefusal(providerId, source.value);
      const message = crossOwnerCopyMessage(printableKeySourceText(description), user, copy ?? { name: "(unknown)" });
      if (!loggedRefusals.has(message)) {
        loggedRefusals.add(message);
        console.warn(`[mindstone] refused: ${message}`);
      }
      return message;
    }
    const message = providerId !== undefined && isPinnedKeySourceRefused(providerId, source)
      ? pinnedKeySourceMessage(description, providerId, source)
      : refusedKeySourceMessage(description, source);
    if (!loggedRefusals.has(message)) {
      loggedRefusals.add(message);
      // The message has no control or bidirectional formatting characters (refusedKeySourceMessage).
      console.warn(`[mindstone] refused: ${message}`);
    }
    return message;
  },
};

function refusedSources(agentDir: string, providerId?: string) {
  if (providerKeySourcesAllowed()) return [];
  const { config, configPath } = currentConfig();
  return findRefusedKeySources([agentDir], config, {
    holdsGatewayCredential: (value) => carriesGatewayCredential(value, config, configPath),
    ...(providerId === undefined ? {} : { providerId }),
  });
}

/**
 * Why a provider in this Pi agent directory is refused, in the resolver's
 * words, or undefined when it isn't. Any refused key or header value of the
 * provider refuses it, a model's own header included, for every model of it.
 * A pinned provider's value that its rule refuses comes first,
 * with or without the flag. The model is accepted for the callers'
 * convenience; it doesn't narrow this.
 */
export function providerKeySourceRefusal(agentDir: string, providerId: string, modelId?: string): string | undefined {
  return produced(providerKeySourceRefusalText(agentDir, providerId, modelId));
}

function providerKeySourceRefusalText(agentDir: string, providerId: string, _modelId?: string): string | undefined {
  const local = findPinnedKeySourceRefusals([agentDir], { providerId })[0];
  if (local) return pinnedKeySourceMessage(refusedKeySourceDescription(local), local.providerId, local.source);
  const owned = crossOwnerSecretRefusal(agentDir, providerId);
  if (owned) return owned;
  const refused = refusedSources(agentDir, providerId)[0];
  if (!refused) return undefined;
  const reason = refused.reason.kind === "bang" ? { kind: "bang" as const } : { kind: "env" as const, name: refused.reason.name };
  return refusedKeySourceMessage(refusedKeySourceDescription(refused), reason);
}

function crossOwnerCopies(agentDir: string, providerId?: string) {
  const { config, configPath } = currentConfig();
  return findCrossOwnerSecretCopies([agentDir], runtimePathsFromEnv().dataDir, { ...(providerId === undefined ? {} : { providerId }), skip: hostCredentialFiles(config, configPath) });
}

/**
 * Why a provider's key, header or stored env value isn't used under the stored secret ownership rule, or
 * undefined: one of them is a copy of a stored secret the provider doesn't own (named, with its owner, the rule
 * and the fix), or a stored secret the provider owns can't be read (named), so its values can't be checked. Never a value.
 */
export function crossOwnerSecretRefusal(agentDir: string, providerId: string): string | undefined {
  return produced(crossOwnerSecretRefusalText(agentDir, providerId));
}

function crossOwnerSecretRefusalText(agentDir: string, providerId: string): string | undefined {
  const found = crossOwnerCopies(agentDir, providerId);
  const user = { kind: "provider" as const, id: providerId };
  const entry = found.entries[0];
  if (entry) return crossOwnerCopyMessage(printableKeySourceText(refusedKeySourceDescription(entry)), user, entry.copy);
  // Held back only when it can't be checked: a stored secret this provider owns can't be read (named), or the
  // recorded owners can't be. Another owner's secret that can't be read doesn't stop it.
  const unchecked = found.unchecked[0];
  if (unchecked) return crossOwnerCopyMessage(printableKeySourceText(refusedKeySourceDescription(unchecked)), user, { error: unchecked.error });
  return undefined;
}

/** The providers in this Pi agent directory refused for their key sources: by a pinned provider's rule, by the stored secret ownership rule, and (without the flag) the others. */
export function refusedKeySourceProviders(agentDir: string): Set<string> {
  const owned = crossOwnerCopies(agentDir);
  return new Set([...findPinnedKeySourceRefusals([agentDir]), ...owned.entries, ...owned.unchecked, ...refusedSources(agentDir)].map((source) => source.providerId));
}

/** What a Pi base without the policy hook means: every model call fails until it is rebuilt. */
const MISSING_HOOK = "the vendored Pi base has no provider key source policy (the MindStone patch in resolve-config-value.ts is missing), so every model call fails until it is rebuilt with npm run build:pi";

/** What a Pi base whose hook doesn't name the provider means: built before it did, so it is rebuilt. */
const OLD_HOOK = "the vendored Pi base's provider key source policy doesn't name the provider (it was built from an older MindStone patch in resolve-config-value.ts), so every model call fails until it is rebuilt with npm run build:pi";

/** What a Pi base whose hook doesn't ask about literal values means: built before the stored secret ownership rule, so it is rebuilt. */
const NO_LITERAL_HOOK = "the vendored Pi base's provider key source policy doesn't see literal key values (it was built from an older MindStone patch in resolve-config-value.ts), so every model call fails until it is rebuilt with npm run build:pi";

function hookProblem(resolver: PiResolverModule): string | undefined {
  if (typeof resolver.setConfigValuePolicy !== "function") return MISSING_HOOK;
  if (resolver.configValuePolicyNamesProvider !== true) return OLD_HOOK;
  if (resolver.configValuePolicySeesLiterals !== true) return NO_LITERAL_HOOK;
  return undefined;
}

/**
 * Install the gateway's policy in the vendored Pi resolver. Throws when the
 * Pi base lacks the policy hook, so no Pi runtime runs in the gateway without it
 * (the gateway stays up; each model call fails with this reason).
 */
export async function installProviderKeySourcePolicy(projectRoot: string): Promise<void> {
  const resolver = (await import(pathToFileURL(join(projectRoot, RESOLVER_PATH)).href)) as PiResolverModule;
  const problem = hookProblem(resolver);
  if (problem) throw new Error(problem);
  (resolver.setConfigValuePolicy as (policy: PiConfigValuePolicy) => void)(providerKeySourcePolicy);
}

/** Why model calls will fail for want of the policy hook, or undefined when the Pi base has it. For the gateway's start. */
export async function providerKeySourceHookProblem(projectRoot: string): Promise<string | undefined> {
  try {
    const resolver = (await import(pathToFileURL(join(projectRoot, RESOLVER_PATH)).href)) as PiResolverModule;
    return hookProblem(resolver);
  } catch {
    return "the vendored Pi base can't be loaded, so every model call fails until it is built with npm run build:pi";
  }
}
