import { existsSync, readFileSync } from "node:fs";
import { dirname, isAbsolute, resolve } from "node:path";
import type { MindStoneConfig } from "./types.js";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";

export type LoadedMindStoneConfig = {
  path: string;
  exists: boolean;
  config?: MindStoneConfig;
  error?: string;
};

export function defaultConfigPath(paths: MindStoneRuntimePaths = runtimePathsFromEnv()): string {
  return resolve(paths.dataDir, "config.json");
}

export function resolveConfigPath(
  env: NodeJS.ProcessEnv = process.env,
  paths: MindStoneRuntimePaths = runtimePathsFromEnv(env),
): string {
  return resolve(env.MINDSTONE_AGENT_CONFIG ?? defaultConfigPath(paths));
}

/** The `error` of a config file that parses but isn't a JSON object (null, a number, a list). */
export const CONFIG_NOT_AN_OBJECT = "the config must be a JSON object";

export function loadMindStoneConfig(
  configPath = resolveConfigPath(),
): LoadedMindStoneConfig {
  const resolvedPath = resolve(configPath);
  if (!existsSync(resolvedPath)) {
    return { path: resolvedPath, exists: false };
  }

  try {
    const raw = readFileSync(resolvedPath, "utf-8");
    const parsed: unknown = JSON.parse(raw);
    // A config is a JSON object; anything else (null, a number, a list) is read as a config that doesn't load.
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      return { path: resolvedPath, exists: true, error: CONFIG_NOT_AN_OBJECT };
    }
    return { path: resolvedPath, exists: true, config: parsed as MindStoneConfig };
  } catch (error) {
    return {
      path: resolvedPath,
      exists: true,
      error: error instanceof Error ? error.message : String(error),
    };
  }
}

/** The last config that loaded from each path in this process (loadMindStoneConfigKeepingLast). */
const lastLoadedConfigs = new Map<string, LoadedMindStoneConfig>();

/**
 * The config as it loads now, or, when it doesn't (the file removed, unreadable, caught mid-write, or not a JSON
 * object), the last config that loaded from the same path in this process. Then `config` is that last one, `error` says
 * why the file itself didn't load, and `lastGood` is true. A long-running reader (the gateway) uses this, so a read that
 * fails never changes what it does: its checks keep the settings they had. A caller about to write the config still
 * refuses on `error`. With no config loaded before, it is the plain result (no `config`).
 */
export function loadMindStoneConfigKeepingLast(configPath = resolveConfigPath()): LoadedMindStoneConfig & { lastGood?: boolean } {
  const loaded = loadMindStoneConfig(configPath);
  if (loaded.config) {
    lastLoadedConfigs.set(loaded.path, loaded);
    return loaded;
  }
  const last = lastLoadedConfigs.get(loaded.path);
  if (!last) return loaded;
  return { ...last, error: loaded.error ?? "the config file is missing", lastGood: true };
}

export function resolvePathRelativeToConfig(path: string, configPath: string): string {
  return isAbsolute(path) ? path : resolve(dirname(configPath), path);
}
