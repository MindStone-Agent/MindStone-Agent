import { createHash, createPrivateKey, X509Certificate, type KeyObject } from "node:crypto";
import { statSync, type Stats } from "node:fs";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import { resolveConnectorCredential, resolveConnectorSecretPath } from "./credentials.js";

/**
 * A connector's client certificate (#480): the credential Microsoft recommends for production in place of a client
 * secret. The certificate (public) and its private key are PEM files the operator places on the gateway host and
 * names in the connector's settings (`certificateFile`, `certificateKeyFile`, which may name the same file). Neither is
 * set or read through the admin API or the Console: both are host-only settings, like the client secret's file. The
 * key is read under the same stored-secret ownership rule as a secret file. Nothing here returns or logs the key.
 *
 * The rules, each a refusal naming the setting and what to do, never the key:
 *   - an RSA key (the assertion is signed PS256), at least 2048 bits, unencrypted PEM (PKCS#8 or PKCS#1);
 *   - the certificate's public key matches the private key;
 *   - the certificate is valid now (not before its start, not after its end).
 * A certificate that ends within CERTIFICATE_EXPIRY_WARNING_DAYS, and a key file other users can read, are warnings.
 */
export const CERTIFICATE_EXPIRY_WARNING_DAYS = 30;
const MIN_RSA_BITS = 2048;

export type ClientCertificateSettings = { certificateFile?: unknown; certificateKeyFile?: unknown };

export type ClientCertificate = {
  /** The private key, for signing. */
  privateKey: KeyObject;
  /** base64url SHA-256 of the certificate's DER: the assertion's `x5t#S256` header. */
  thumbprintS256: string;
  notBefore: Date;
  notAfter: Date;
  keyBits: number;
  /** A hash of the key's PEM (never the PEM), so a rotated key never reuses a token fetched with the old one. */
  keyFingerprint: string;
  /** The key's PEM body, for the caller's redaction list only: never shown, logged or sent. */
  keyPem: string;
  /** Where the key file is (resolved), for the doctor's owner and mode check. */
  keyPath: string;
};

/**
 * The doctor's owner check (#480): the key file should belong to the user that owns the data folder, which is the
 * gateway's user (the CLI doctor can run as someone else, root included). `stat` is for the smoke.
 */
export function clientKeyOwnerProblem(keyPath: string, dataDir: string, stat: (path: string) => Pick<Stats, "uid"> = statSync): string | undefined {
  let keyUid: number;
  let dataUid: number;
  try {
    keyUid = stat(keyPath).uid;
    dataUid = stat(dataDir).uid;
  } catch {
    return `the private key file ${keyPath} can't be checked for its owner`;
  }
  if (keyUid === dataUid) return undefined;
  return `the private key file ${keyPath} is owned by uid ${keyUid}, not uid ${dataUid}, which owns the data folder (the gateway's user): make it that user's (chown), readable only by it (chmod 600)`;
}

export type ClientCertificateLoad = { ok: true; certificate: ClientCertificate; warnings: string[] } | { ok: false; error: string };

function setting(value: unknown): string | undefined {
  return typeof value === "string" && value.trim() ? value.trim() : undefined;
}

/** Whether a section names a client certificate at all (either setting). */
export function clientCertificateConfigured(section: ClientCertificateSettings | undefined): boolean {
  return Boolean(section && (setting(section.certificateFile) || setting(section.certificateKeyFile)));
}

const CERT_BLOCKS = /-----BEGIN CERTIFICATE-----[A-Za-z0-9+/=\s]+?-----END CERTIFICATE-----/g;
const KEY_BLOCK = /-----BEGIN (RSA PRIVATE KEY|PRIVATE KEY|ENCRYPTED PRIVATE KEY|EC PRIVATE KEY)-----[A-Za-z0-9+/=\s:,-]+?-----END \1-----/;

/**
 * Load and check a connector's client certificate. `connectorId` is whose read it is (the stored-secret ownership
 * rule). Errors name the setting and the reason, never the key or the file's content.
 */
export function loadClientCertificate(
  section: ClientCertificateSettings,
  options: { connectorId: string; env?: NodeJS.ProcessEnv; paths?: MindStoneRuntimePaths; now?: Date },
): ClientCertificateLoad {
  const certificateFile = setting(section.certificateFile);
  const certificateKeyFile = setting(section.certificateKeyFile);
  if (!certificateFile || !certificateKeyFile) {
    return { ok: false, error: `set both certificateFile (the certificate) and certificateKeyFile (its private key); ${certificateFile ? "certificateKeyFile" : "certificateFile"} is missing` };
  }
  const env = options.env ?? process.env;
  const paths = options.paths ?? runtimePathsFromEnv(env);
  const warnings: string[] = [];

  const read = (file: string, fileSetting: string): { value: string; path: string } | { error: string } => {
    const path = resolveConnectorSecretPath(file, paths);
    try {
      if (!statSync(path).isFile()) return { error: `${fileSetting} is not a file (${path})` };
    } catch {
      return { error: `${fileSetting} not found: ${path}` };
    }
    let resolved: ReturnType<typeof resolveConnectorCredential>;
    try {
      resolved = resolveConnectorCredential({ tokenFile: file }, { connectorId: options.connectorId, fileSetting, env, paths });
    } catch (error) {
      // A file this user can't open (another user's, mode 600) is a refusal that names it, never a throw: the doctor
      // and the connector report it like any other problem.
      const code = (error as NodeJS.ErrnoException).code ?? "unreadable";
      return { error: `${fileSetting} can't be read by this user (${code}): ${path}: make it the gateway's user's (chown), readable only by it (chmod 600); if this check runs as another user than the gateway's, run it as the gateway's user` };
    }
    if (!resolved.present) return { error: `${fileSetting}: ${resolved.error ?? "can't be read"}` };
    if (fileSetting === "certificateKeyFile" && resolved.warning) warnings.push(resolved.warning.replace(/^secret file /, "the private key file "));
    return { value: resolved.value, path };
  };

  const certRead = read(certificateFile, "certificateFile");
  if ("error" in certRead) return { ok: false, error: certRead.error };
  const keyRead = read(certificateKeyFile, "certificateKeyFile");
  if ("error" in keyRead) return { ok: false, error: keyRead.error };

  const certPems = certRead.value.match(CERT_BLOCKS) ?? [];
  if (certPems.length === 0) return { ok: false, error: `certificateFile holds no PEM certificate (a "-----BEGIN CERTIFICATE-----" block): ${certRead.path}` };
  const certificates: X509Certificate[] = [];
  for (const pem of certPems) {
    try {
      certificates.push(new X509Certificate(pem));
    } catch {
      return { ok: false, error: `certificateFile's certificate can't be read: ${certRead.path}` };
    }
  }

  const keyMatch = KEY_BLOCK.exec(keyRead.value);
  if (!keyMatch) return { ok: false, error: `certificateKeyFile holds no PEM private key (a "-----BEGIN PRIVATE KEY-----" block): ${keyRead.path}` };
  if (keyMatch[1] === "ENCRYPTED PRIVATE KEY" || /Proc-Type:\s*4,ENCRYPTED/.test(keyMatch[0])) {
    return { ok: false, error: `certificateKeyFile's private key is encrypted: store it unencrypted, readable only by the gateway's user (chmod 600): ${keyRead.path}` };
  }
  if (keyMatch[1] === "EC PRIVATE KEY") return { ok: false, error: `certificateKeyFile's private key is an EC key: the assertion is signed PS256, which needs an RSA key of at least ${MIN_RSA_BITS} bits` };
  let privateKey: KeyObject;
  try {
    privateKey = createPrivateKey(keyMatch[0]);
  } catch {
    return { ok: false, error: `certificateKeyFile's private key can't be read: ${keyRead.path}` };
  }
  if (privateKey.asymmetricKeyType !== "rsa") {
    return { ok: false, error: `certificateKeyFile's private key is ${privateKey.asymmetricKeyType ?? "not RSA"}: the assertion is signed PS256, which needs an RSA key of at least ${MIN_RSA_BITS} bits` };
  }
  const keyBits = privateKey.asymmetricKeyDetails?.modulusLength ?? 0;
  if (keyBits < MIN_RSA_BITS) return { ok: false, error: `certificateKeyFile's RSA key is ${keyBits} bits: use at least ${MIN_RSA_BITS}` };
  // A chain file may hold the CA's certificates too, in any order: the app's certificate is the one that is the key's.
  // Of the key's certificates (a renewal can sit beside the old one), the one that ends last.
  const certificate = certificates
    .filter((candidate) => candidate.checkPrivateKey(privateKey))
    .sort((a, b) => Date.parse(b.validTo) - Date.parse(a.validTo))[0];
  if (!certificate) return { ok: false, error: `the certificate (certificateFile) and the private key (certificateKeyFile) don't match: name the key the certificate was made from${certificates.length > 1 ? ` (none of the file's ${certificates.length} certificates is the key's)` : ""}` };

  const now = options.now ?? new Date();
  const notBefore = new Date(certificate.validFrom);
  const notAfter = new Date(certificate.validTo);
  if (Number.isNaN(notBefore.getTime()) || Number.isNaN(notAfter.getTime())) return { ok: false, error: "certificateFile's validity dates can't be read" };
  if (now < notBefore) return { ok: false, error: `the certificate isn't valid until ${notBefore.toISOString()}` };
  if (now > notAfter) return { ok: false, error: `the certificate expired on ${notAfter.toISOString()}: make a new one and upload it to the app registration (TEAMS_SETUP.md)` };
  const daysLeft = Math.floor((notAfter.getTime() - now.getTime()) / 86_400_000);
  if (daysLeft < CERTIFICATE_EXPIRY_WARNING_DAYS) warnings.push(`the certificate expires on ${notAfter.toISOString()} (in ${daysLeft} day${daysLeft === 1 ? "" : "s"}): make a new one and upload it to the app registration before then`);

  return {
    ok: true,
    certificate: {
      privateKey,
      thumbprintS256: createHash("sha256").update(certificate.raw).digest("base64url"),
      notBefore,
      notAfter,
      keyBits,
      keyFingerprint: createHash("sha256").update(keyMatch[0]).digest("hex"),
      keyPem: keyMatch[0],
      keyPath: keyRead.path,
    },
    warnings,
  };
}
