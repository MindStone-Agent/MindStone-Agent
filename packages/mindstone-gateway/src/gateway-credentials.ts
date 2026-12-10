/**
 * The gateway's own credentials: where they are held, and whether a value is
 * one of them. Shared by the admin API's provider-key guards and by the
 * provider key source policy (provider-key-sources.ts).
 */

import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, isAbsolute, resolve as resolvePath } from "node:path";
import { gatewayCredentialEnvNames, resolveGatewayAuthRequirement, type MindStoneConfig } from "@mindstone-agent/core";
import { resolveAdminDigest } from "./admin-api.js";

export { gatewayCredentialEnvNames };

/**
 * Whether a value is one of the gateway's own credentials: the credential in
 * use, or what any configured credential file holds (a file another setting
 * takes precedence over is still the gateway's).
 */
export function holdsGatewayCredential(value: string, config: MindStoneConfig | undefined, configPath: string): boolean {
  if (isGatewayCredentialValue(value, config, configPath)) return true;
  return hostCredentialFiles(config, configPath).some((file) => {
    try {
      const held = readFileSync(file, "utf-8").trim();
      return held.length > 0 && held === value;
    } catch {
      return false;
    }
  });
}

/**
 * Whether a value is the service token or password as the gateway resolves
 * them, or the admin credential (by its digest). Catches a credential copied
 * into a secret or another variable.
 */
export function isGatewayCredentialValue(value: string, config: MindStoneConfig | undefined, configPath: string): boolean {
  const candidate = value.trim();
  if (!candidate) return false;
  const auth = resolveGatewayAuthRequirement({ config: config?.gateway?.auth as Parameters<typeof resolveGatewayAuthRequirement>[0]["config"], configPath });
  const resolved = auth as { token?: string; password?: string };
  if ((resolved.token && resolved.token.trim() === candidate) || (resolved.password && resolved.password.trim() === candidate)) return true;
  const adminDigest = resolveAdminDigest(config, configPath);
  return Boolean(adminDigest && createHash("sha256").update(candidate).digest().equals(adminDigest));
}

/** Absolute paths of the files holding the gateway's own credentials (auth and admin token files). */
export function hostCredentialFiles(config: MindStoneConfig | undefined, configPath: string): string[] {
  const gateway = config?.gateway as { auth?: { tokenFile?: unknown }; admin?: { tokenFile?: unknown } } | undefined;
  return [gateway?.auth?.tokenFile, gateway?.admin?.tokenFile]
    .filter((file): file is string => typeof file === "string" && file.trim() !== "")
    .map((file) => (isAbsolute(file) ? resolvePath(file) : resolvePath(dirname(configPath), file)));
}
