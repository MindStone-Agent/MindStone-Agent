/**
 * The gateway's own credentials: where they are held, and whether a value is
 * one of them. Shared by the admin API's provider-key guards and by the
 * provider key source policy (provider-key-sources.ts).
 */

import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, isAbsolute, resolve as resolvePath } from "node:path";
import { credentialCandidates, gatewayCredentialEnvNames, resolveGatewayAuthRequirement, type MindStoneConfig } from "@mindstone-agent/core";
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

/**
 * The gateway's own credentials that are held in plain form: the service
 * token or password in use, the admin token from its variable, and what the
 * credential files hold. (An admin token given only as a digest isn't here.)
 */
export function gatewayCredentialValues(config: MindStoneConfig | undefined, configPath: string): string[] {
  const values: string[] = [];
  const auth = resolveGatewayAuthRequirement({ config: config?.gateway?.auth as Parameters<typeof resolveGatewayAuthRequirement>[0]["config"], configPath }) as { token?: string; password?: string };
  if (auth.token) values.push(auth.token.trim());
  if (auth.password) values.push(auth.password.trim());
  const adminEnv = (config?.gateway as { admin?: { tokenEnv?: unknown } } | undefined)?.admin?.tokenEnv;
  if (typeof adminEnv === "string" && adminEnv.trim()) {
    const held = process.env[adminEnv.trim()]?.trim();
    if (held) values.push(held);
  }
  for (const file of hostCredentialFiles(config, configPath)) {
    try {
      const held = readFileSync(file, "utf-8").trim();
      if (held) values.push(held);
    } catch {
      // Missing or unreadable: nothing held.
    }
  }
  return [...new Set(values.filter((value) => value.length > 0))];
}

/** The shortest credential looked for inside a longer value. */
const MIN_CONTAINED_CREDENTIAL = 16;

/**
 * A credential's base64 at each of the three byte alignments (only the
 * characters it alone determines), and the same in base64url.
 */
function base64Forms(credential: string): string[] {
  const forms: string[] = [];
  for (let shift = 0; shift < 3; shift += 1) {
    const encoded = Buffer.from("\0".repeat(shift) + credential, "utf-8").toString("base64");
    const core = encoded.slice(Math.ceil((shift * 4) / 3), encoded.length - 4);
    if (core.length >= 16) forms.push(core, core.replace(/\+/g, "-").replace(/\//g, "_"));
  }
  return forms;
}

/**
 * Whether a value carries one of the gateway's own credentials: it is one
 * (whole, or one of its words), or it contains one of 16 or more characters,
 * as it is or base64-encoded (at any alignment, with or without line breaks).
 */
export function carriesGatewayCredential(value: string, config: MindStoneConfig | undefined, configPath: string): boolean {
  if (credentialCandidates(value).some((part) => holdsGatewayCredential(part, config, configPath))) return true;
  const compact = value.replace(/\s+/g, "");
  return gatewayCredentialValues(config, configPath)
    .filter((credential) => credential.length >= MIN_CONTAINED_CREDENTIAL)
    .some((credential) => value.includes(credential) || base64Forms(credential).some((form) => compact.includes(form)));
}

/** Absolute paths of the files holding the gateway's own credentials (auth and admin token files). */
export function hostCredentialFiles(config: MindStoneConfig | undefined, configPath: string): string[] {
  const gateway = config?.gateway as { auth?: { tokenFile?: unknown }; admin?: { tokenFile?: unknown } } | undefined;
  return [gateway?.auth?.tokenFile, gateway?.admin?.tokenFile]
    .filter((file): file is string => typeof file === "string" && file.trim() !== "")
    .map((file) => (isAbsolute(file) ? resolvePath(file) : resolvePath(dirname(configPath), file)));
}
