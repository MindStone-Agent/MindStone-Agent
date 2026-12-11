import { lstatSync, readFileSync } from "node:fs";
import { join } from "node:path";

/**
 * Subscription sign-ins MindStone offers (#497). Only ChatGPT Plus/Pro
 * (`openai-codex`) for now. Anthropic's terms don't allow third-party apps to
 * offer Claude.ai sign-in, so `anthropic` is never offered. Other Pi sign-ins
 * (GitHub Copilot, Kimi, xAI, Meta, Google AI Ultra) are offered only after a
 * terms check for each one. A sign-in already stored keeps working.
 */
export const SUBSCRIPTION_SIGN_IN_PROVIDERS: readonly string[] = ["openai-codex"];

/** What to use instead of a Claude subscription sign-in. */
export const ANTHROPIC_SIGN_IN_ALTERNATIVES = "an Anthropic API key, Amazon Bedrock, Google Vertex AI or Microsoft Foundry";

/** The variable Pi reads a Claude subscription sign-in token from. */
export const ANTHROPIC_OAUTH_TOKEN_ENV = "ANTHROPIC_OAUTH_TOKEN";

export function subscriptionSignInOffered(providerId: string): boolean {
  return SUBSCRIPTION_SIGN_IN_PROVIDERS.includes(providerId);
}

/** Why a sign-in isn't offered, or undefined when it is. The allow-list is exact; the message ignores case. */
export function subscriptionSignInRefusal(providerId: string): string | undefined {
  if (subscriptionSignInOffered(providerId)) return undefined;
  if (providerId.trim().toLowerCase() === "anthropic") {
    return `MindStone no longer offers Claude subscription (Claude Pro/Max) sign-in: Anthropic's terms don't allow third-party apps to offer Claude.ai sign-in. Use ${ANTHROPIC_SIGN_IN_ALTERNATIVES} instead.`;
  }
  return `MindStone doesn't offer sign-in for ${providerId} until its terms are checked. Only ChatGPT Plus/Pro sign-in is offered: mindstone auth login openai-codex. You can use the provider's API key instead.`;
}

/** What Pi treats as a Claude sign-in token: any key that contains this (vendor/pi anthropic-messages). */
const SIGN_IN_TOKEN_MARK = "sk-ant-oat";

/** One environment variable name, as the wizard stores it (`$NAME`). */
const ENV_NAME = /^[A-Za-z_][A-Za-z0-9_]*$/;

/**
 * True when the variable holds a Claude sign-in token. A containment test
 * only, read in this process: the value is never returned, printed, logged
 * or audited.
 */
function envHoldsSignInToken(name: string, env: NodeJS.ProcessEnv): boolean {
  const value = env[name];
  return typeof value === "string" && value.includes(SIGN_IN_TOKEN_MARK);
}

/**
 * True when a stored API key is really a Claude sign-in token, the way Pi
 * reads it: the key contains "sk-ant-oat", or it is a `$NAME` / `${NAME}`
 * reference to ANTHROPIC_OAUTH_TOKEN or to a variable that holds one. No part
 * of the key or the variable is returned, printed or logged.
 */
export function apiKeyIsSignInToken(key: string, env: NodeJS.ProcessEnv = process.env): boolean {
  const trimmed = key.trim();
  if (trimmed.includes(SIGN_IN_TOKEN_MARK)) return true;
  const reference = /^\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?$/.exec(trimmed);
  return !!reference && (reference[1] === ANTHROPIC_OAUTH_TOKEN_ENV || envHoldsSignInToken(reference[1]!, env));
}

/**
 * Why a provider credential from the setup wizard or `auth login` is refused
 * (#497), or undefined: a sign-in MindStone doesn't offer; a Claude sign-in
 * token pasted as an API key (Pi sends any key holding "sk-ant-oat" as a
 * subscription token, so it is refused for every provider, as the gateway
 * does); for a key's variable, anything but one variable name, then
 * ANTHROPIC_OAUTH_TOKEN or a variable that holds a sign-in token (a
 * containment test in this process). Never quotes a value.
 */
export function providerAuthSetupRefusal(
  request: { providerId: string; mode: "login" } | { providerId: string; mode: "env"; envVar: string } | { providerId: string; mode: "api_key"; apiKey: string },
  env: NodeJS.ProcessEnv = process.env,
): string | undefined {
  if (request.mode === "login") return subscriptionSignInRefusal(request.providerId);
  if (request.mode === "api_key" && request.apiKey.includes(SIGN_IN_TOKEN_MARK)) {
    return `That is an Anthropic sign-in (OAuth) token, not an API key. ${subscriptionSignInRefusal("anthropic")}`;
  }
  if (request.mode === "env") {
    const name = request.envVar.trim();
    if (!ENV_NAME.test(name)) return "Enter one environment variable name (letters, digits and _).";
    if (name === ANTHROPIC_OAUTH_TOKEN_ENV || envHoldsSignInToken(name, env)) {
      return `${name} holds a Claude sign-in token, not an API key. ${subscriptionSignInRefusal("anthropic")}`;
    }
  }
  return undefined;
}

/**
 * The isolated auth.json's `anthropic` entry, or undefined when there is none
 * or the file is missing, unreadable or a link. auth.json is parsed to find the
 * entry; its callers never print, log or return a token.
 */
function anthropicAuthEntry(agentDir: string): { type?: unknown; key?: unknown; env?: unknown } | undefined {
  const path = join(agentDir, "auth.json");
  try {
    if (!lstatSync(path).isFile()) return undefined;
    const data = JSON.parse(readFileSync(path, "utf-8").replace(/^﻿/, "")) as unknown;
    if (!data || typeof data !== "object" || Array.isArray(data) || !Object.hasOwn(data, "anthropic")) return undefined;
    const entry = (data as Record<string, unknown>).anthropic;
    return entry && typeof entry === "object" ? (entry as { type?: unknown; key?: unknown; env?: unknown }) : undefined;
  } catch {
    return undefined;
  }
}

/**
 * True when the isolated auth.json holds a Claude subscription sign-in (an
 * `anthropic` entry of type `oauth`), stored before #497. auth.json is parsed
 * to find the entry's type; no token is printed, logged or returned.
 */
export function anthropicSignInStored(agentDir: string): boolean {
  return anthropicAuthEntry(agentDir)?.type === "oauth";
}

/**
 * True when a Claude sign-in token was stored as the Anthropic API key before
 * #497 (apiKeyIsSignInToken: the key contains "sk-ant-oat", as Pi tests it, or
 * references a variable that is or holds one; an ordinary "sk-ant-api…" key
 * never matches). No part of the key or a variable is printed, logged or returned.
 */
export function anthropicSignInTokenStoredAsKey(agentDir: string, env: NodeJS.ProcessEnv = process.env): boolean {
  const entry = anthropicAuthEntry(agentDir);
  return entry?.type === "api_key" && typeof entry.key === "string" && apiKeyIsSignInToken(entry.key, env);
}

type KeyTemplatePart = { literal: string } | { env: string };

/**
 * A stored key read as Pi reads it (vendor/pi .../core/resolve-config-value.ts,
 * parseConfigValueTemplate): `$NAME` and `${NAME}` are variables, `$$` and `$!`
 * are a literal `$` and `!`, anything else is literal text.
 */
function keyTemplateParts(key: string): KeyTemplatePart[] {
  const parts: KeyTemplatePart[] = [];
  let index = 0;
  while (index < key.length) {
    const dollar = key.indexOf("$", index);
    if (dollar < 0) {
      parts.push({ literal: key.slice(index) });
      break;
    }
    parts.push({ literal: key.slice(index, dollar) });
    const next = key[dollar + 1];
    if (next === "$" || next === "!") {
      parts.push({ literal: next });
      index = dollar + 2;
      continue;
    }
    if (next === "{") {
      const end = key.indexOf("}", dollar + 2);
      if (end < 0) {
        parts.push({ literal: "$" });
        index = dollar + 1;
        continue;
      }
      const name = key.slice(dollar + 2, end);
      parts.push(ENV_NAME.test(name) ? { env: name } : { literal: key.slice(dollar, end + 1) });
      index = end + 1;
      continue;
    }
    const match = /^[A-Za-z_][A-Za-z0-9_]*/.exec(key.slice(dollar + 1));
    if (match) {
      parts.push({ env: match[0] });
      index = dollar + 1 + match[0].length;
      continue;
    }
    parts.push({ literal: "$" });
    index = dollar + 1;
  }
  return parts;
}

/** A variable as Pi looks it up for a stored key: the entry's own `env`, then the process environment; empty is unset. */
function keyVariable(name: string, env: NodeJS.ProcessEnv, entryEnv: unknown): string | undefined {
  const own = entryEnv && typeof entryEnv === "object" ? (entryEnv as Record<string, unknown>)[name] : undefined;
  return (typeof own === "string" && own) || env[name] || undefined;
}

/**
 * Whether Pi gets a key from a stored `api_key` entry's key (#497): it uses one
 * only when it resolves to a non-empty value; an empty key, or one naming a
 * variable that isn't set, resolves to nothing and Pi reads the environment as
 * if nothing were stored. A `!command` key counts as resolving: by default the
 * gateway refuses the provider before any call (the provider key source
 * policy), and with MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1 Pi runs the command;
 * either way the environment isn't read. Only a boolean leaves this function,
 * never a value.
 */
export function storedKeyResolves(key: unknown, env: NodeJS.ProcessEnv = process.env, entryEnv?: unknown): boolean {
  if (typeof key !== "string" || key === "") return false;
  if (key.startsWith("!")) return true;
  let resolved = "";
  for (const part of keyTemplateParts(key)) {
    if ("literal" in part) {
      resolved += part.literal;
      continue;
    }
    const value = keyVariable(part.env, env, entryEnv);
    if (value === undefined) return false;
    resolved += value;
  }
  return resolved !== "";
}

/**
 * When the stored Anthropic API key resolves to nothing (#497), the variables
 * it names that aren't set (empty for an empty key), for doctor; undefined
 * otherwise (no `api_key` entry, a key that resolves, or a `!command`).
 * Names only, never a value.
 */
export function anthropicStoredKeyUnresolved(agentDir: string, env: NodeJS.ProcessEnv = process.env): { unsetNames: string[] } | undefined {
  const entry = anthropicAuthEntry(agentDir);
  if (entry?.type !== "api_key" || typeof entry.key !== "string" || entry.key.startsWith("!")) return undefined;
  if (storedKeyResolves(entry.key, env, entry.env)) return undefined;
  const unsetNames = [...new Set(keyTemplateParts(entry.key).flatMap((part) => ("env" in part && keyVariable(part.env, env, entry.env) === undefined ? [part.env] : [])))];
  return { unsetNames };
}

/** Doctor's line for a stored Anthropic API key that resolves to nothing. Names variables only. */
export function anthropicStoredKeyUnresolvedWarning(unsetNames: readonly string[]): string {
  const what = unsetNames.length
    ? `refers to ${unsetNames.join(", ")}, which ${unsetNames.length === 1 ? "isn't" : "aren't"} set in this environment`
    : "is empty";
  return `The stored Anthropic API key ${what}, so Pi uses no stored key and reads ANTHROPIC_AUTH_TOKEN, ANTHROPIC_OAUTH_TOKEN and then ANTHROPIC_API_KEY instead. Set the variable in the gateway's environment, or replace the key.`;
}

/**
 * Whether Pi would actually use ANTHROPIC_OAUTH_TOKEN: only when no stored
 * Anthropic entry takes over (an OAuth sign-in or an entry of another type
 * always does, Pi never falling back to the environment for it; an API key
 * does only when it resolves to a value) and ANTHROPIC_AUTH_TOKEN, which Pi
 * reads first, isn't set.
 */
export function anthropicSignInTokenInEnvIsUsed(agentDir: string, env: NodeJS.ProcessEnv = process.env): boolean {
  const entry = anthropicAuthEntry(agentDir);
  const storedTakesOver = entry !== undefined && (entry.type !== "api_key" || storedKeyResolves(entry.key, env, entry.env));
  const authToken = env.ANTHROPIC_AUTH_TOKEN;
  return !storedTakesOver && !(typeof authToken === "string" && authToken.trim() !== "");
}

/**
 * True when ANTHROPIC_OAUTH_TOKEN is set (not blank) in this environment.
 * A presence check only: the value is never returned, logged or compared.
 */
export function anthropicSignInTokenInEnv(env: NodeJS.ProcessEnv = process.env): boolean {
  const value = env[ANTHROPIC_OAUTH_TOKEN_ENV];
  return typeof value === "string" && value.trim() !== "";
}

/** The warning for ANTHROPIC_OAUTH_TOKEN when something else takes over from it. Names the variable, never its value. */
export const ANTHROPIC_SIGN_IN_ENV_UNUSED_WARNING =
  `${ANTHROPIC_OAUTH_TOKEN_ENV} is set in this environment, but a stored Anthropic credential or ANTHROPIC_AUTH_TOKEN takes over, so it is no longer used. `
  + "Remove the variable: MindStone doesn't offer Claude subscription sign-in.";

/** The warning for ANTHROPIC_OAUTH_TOKEN in the gateway's environment. Names the variable, never its value. */
export const ANTHROPIC_SIGN_IN_ENV_WARNING =
  `${ANTHROPIC_OAUTH_TOKEN_ENV} is set in this environment: a Claude subscription (Claude Pro/Max) sign-in token. MindStone doesn't offer that sign-in: Anthropic's terms don't allow third-party apps to offer Claude.ai sign-in. `
  + `It keeps working until you remove the variable. Switch to ${ANTHROPIC_SIGN_IN_ALTERNATIVES}.`;

/** The warning for a Claude sign-in token stored as the Anthropic API key. Never names any part of the value. */
export const ANTHROPIC_SIGN_IN_AS_KEY_WARNING =
  "An Anthropic sign-in token is stored as an API key. MindStone doesn't offer Claude subscription sign-in: Anthropic's terms don't allow third-party apps to offer Claude.ai sign-in. "
  + `It keeps working until you replace it. Switch to ${ANTHROPIC_SIGN_IN_ALTERNATIVES}; an Admin can set the Anthropic API key on the Console's Model providers page.`;

/** The warning for an install that holds a Claude subscription sign-in. */
export const ANTHROPIC_SIGN_IN_WARNING =
  "This install holds a Claude subscription (Claude Pro/Max) sign-in. MindStone no longer offers that sign-in: Anthropic's terms don't allow third-party apps to offer Claude.ai sign-in. "
  + `It keeps working until you replace it. Switch to ${ANTHROPIC_SIGN_IN_ALTERNATIVES}; an Admin can replace it with an API key on the Console's Model providers page.`;
