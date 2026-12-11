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

export function subscriptionSignInOffered(providerId: string): boolean {
  return SUBSCRIPTION_SIGN_IN_PROVIDERS.includes(providerId);
}

/** Why a sign-in isn't offered, or undefined when it is. */
export function subscriptionSignInRefusal(providerId: string): string | undefined {
  if (subscriptionSignInOffered(providerId)) return undefined;
  if (providerId === "anthropic") {
    return `MindStone no longer offers Claude subscription (Claude Pro/Max) sign-in: Anthropic's terms don't allow third-party apps to offer Claude.ai sign-in. Use ${ANTHROPIC_SIGN_IN_ALTERNATIVES} instead.`;
  }
  return `MindStone doesn't offer sign-in for ${providerId} until its terms are checked. Only ChatGPT Plus/Pro sign-in is offered: mindstone auth login openai-codex. You can use the provider's API key instead.`;
}

/**
 * True when the isolated auth.json holds a Claude subscription sign-in
 * (an `anthropic` entry of type `oauth`), stored before #497. Reads only the
 * entry's type, never its token. A missing, unreadable or linked file is false.
 */
export function anthropicSignInStored(agentDir: string): boolean {
  const path = join(agentDir, "auth.json");
  try {
    if (!lstatSync(path).isFile()) return false;
    const data = JSON.parse(readFileSync(path, "utf-8").replace(/^﻿/, "")) as unknown;
    if (!data || typeof data !== "object" || Array.isArray(data) || !Object.hasOwn(data, "anthropic")) return false;
    const entry = (data as Record<string, unknown>).anthropic as { type?: unknown } | null;
    return !!entry && typeof entry === "object" && entry.type === "oauth";
  } catch {
    return false;
  }
}

/** The variable Pi reads a Claude subscription sign-in token from. */
export const ANTHROPIC_OAUTH_TOKEN_ENV = "ANTHROPIC_OAUTH_TOKEN";

/**
 * True when ANTHROPIC_OAUTH_TOKEN is set (not blank) in this environment.
 * A presence check only: the value is never returned, logged or compared.
 */
export function anthropicSignInTokenInEnv(env: NodeJS.ProcessEnv = process.env): boolean {
  const value = env[ANTHROPIC_OAUTH_TOKEN_ENV];
  return typeof value === "string" && value.trim() !== "";
}

/** The warning for ANTHROPIC_OAUTH_TOKEN in the gateway's environment. Names the variable, never its value. */
export const ANTHROPIC_SIGN_IN_ENV_WARNING =
  `${ANTHROPIC_OAUTH_TOKEN_ENV} is set in this environment: a Claude subscription (Claude Pro/Max) sign-in token. MindStone doesn't offer that sign-in: Anthropic's terms don't allow third-party apps to offer Claude.ai sign-in. `
  + `It keeps working until you remove the variable. Switch to ${ANTHROPIC_SIGN_IN_ALTERNATIVES}.`;

/** The warning for an install that holds a Claude subscription sign-in. */
export const ANTHROPIC_SIGN_IN_WARNING =
  "This install holds a Claude subscription (Claude Pro/Max) sign-in. MindStone no longer offers that sign-in: Anthropic's terms don't allow third-party apps to offer Claude.ai sign-in. "
  + `It keeps working until you replace it. Switch to ${ANTHROPIC_SIGN_IN_ALTERNATIVES}; an Admin can replace it with an API key on the Console's Model providers page.`;
