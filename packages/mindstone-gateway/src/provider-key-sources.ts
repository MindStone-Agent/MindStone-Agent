/**
 * Provider key sources (GHSA-95v5-rhf2-g45c): the gateway's policy over the
 * provider key and header values in models.json and auth.json.
 *
 * Without MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1 in the gateway's environment at
 * start, the values core's key-sources.ts describes are refused: by their form,
 * or for naming a gateway credential (by the variable's name, or by what it holds).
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
  findRefusedKeySources,
  loadMindStoneConfig,
  loadMindStoneConfigKeepingLast,
  providerKeySourcesAllowed,
  refusedKeySourceDescription,
  refusedKeySourceMessage,
  resolveConfigPath,
  runtimePathsFromEnv,
  type MindStoneConfig,
} from "@mindstone-agent/core";
import { carriesGatewayCredential, gatewayCredentialEnvNames } from "./gateway-credentials.js";

type ConfigValueSource = { kind: "bang" } | { kind: "env"; name: string; value?: string };

type PiConfigValuePolicy = {
  allows(source: ConfigValueSource): boolean;
  refusal(description: string, source: { kind: "bang" } | { kind: "env"; name: string }): string;
};

type PiResolverModule = { setConfigValuePolicy?: unknown };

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

/** The gateway's policy: everything is allowed when the host operator set the flag at start. */
export const providerKeySourcePolicy: PiConfigValuePolicy = {
  allows(source) {
    if (providerKeySourcesAllowed()) return true;
    if (source.kind === "bang") return false;
    const { config, configPath } = currentConfig();
    if (gatewayCredentialEnvNames(config).includes(source.name)) return false;
    return !(source.value !== undefined && source.value.trim() !== "" && carriesGatewayCredential(source.value, config, configPath));
  },
  refusal(description, source) {
    const message = refusedKeySourceMessage(description, source);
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
 * The model is accepted for the callers' convenience; it doesn't narrow this.
 */
export function providerKeySourceRefusal(agentDir: string, providerId: string, _modelId?: string): string | undefined {
  const refused = refusedSources(agentDir, providerId)[0];
  if (!refused) return undefined;
  const reason = refused.reason.kind === "bang" ? { kind: "bang" as const } : { kind: "env" as const, name: refused.reason.name };
  return refusedKeySourceMessage(refusedKeySourceDescription(refused), reason);
}

/** The providers in this Pi agent directory refused for their key sources (none with the flag). */
export function refusedKeySourceProviders(agentDir: string): Set<string> {
  return new Set(refusedSources(agentDir).map((source) => source.providerId));
}

/** What a Pi base without the policy hook means: every model call fails until it is rebuilt. */
const MISSING_HOOK = "the vendored Pi base has no provider key source policy (the MindStone patch in resolve-config-value.ts is missing), so every model call fails until it is rebuilt with npm run build:pi";

/**
 * Install the gateway's policy in the vendored Pi resolver. Throws when the
 * Pi base lacks the policy hook, so no Pi runtime runs in the gateway without it
 * (the gateway stays up; each model call fails with this reason).
 */
export async function installProviderKeySourcePolicy(projectRoot: string): Promise<void> {
  const resolver = (await import(pathToFileURL(join(projectRoot, RESOLVER_PATH)).href)) as PiResolverModule;
  if (typeof resolver.setConfigValuePolicy !== "function") throw new Error(MISSING_HOOK);
  (resolver.setConfigValuePolicy as (policy: PiConfigValuePolicy) => void)(providerKeySourcePolicy);
}

/** Why model calls will fail for want of the policy hook, or undefined when the Pi base has it. For the gateway's start. */
export async function providerKeySourceHookProblem(projectRoot: string): Promise<string | undefined> {
  try {
    const resolver = (await import(pathToFileURL(join(projectRoot, RESOLVER_PATH)).href)) as PiResolverModule;
    return typeof resolver.setConfigValuePolicy === "function" ? undefined : MISSING_HOOK;
  } catch {
    return "the vendored Pi base can't be loaded, so every model call fails until it is built with npm run build:pi";
  }
}
