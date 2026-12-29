/**
 * Provider sign-in and key setup for the CLI (#497): `mindstone auth login`
 * and the setup wizard's key options both come through setupProviderAuth,
 * which refuses what MindStone doesn't offer before anything else, a dry run
 * included. Kept apart from index.ts, which runs the CLI when it is loaded.
 */
import { spawn } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { stdin as input, stdout as output } from "node:process";
import { literalConfigValue, providerAuthSetupRefusal, runtimePathsFromEnv, type MindStonePrompter, type MindStoneProviderAuthSetupRequest } from "@mindstone-agent/core";
import { piLoginInteraction, providerLoginRuntime } from "./pi-login.js";

function openAuthUrl(url: string): boolean {
  if (!url) return false;
  try {
    const command = process.platform === "darwin" ? "open" : process.platform === "win32" ? "cmd" : "xdg-open";
    const args = process.platform === "win32" ? ["/c", "start", "", url] : [url];
    const child = spawn(command, args, { detached: true, stdio: "ignore" });
    child.unref();
    return true;
  } catch {
    return false;
  }
}

async function runProviderOAuthLogin(prompter: MindStonePrompter, providerId: string): Promise<string> {
  if (!input.isTTY || !output.isTTY) {
    throw new Error("Provider OAuth login requires an interactive terminal. For automated setup, use env-var or API-key auth.");
  }

  const paths = runtimePathsFromEnv();
  const authPath = join(paths.piAgentDir, "auth.json");
  mkdirSync(dirname(authPath), { recursive: true, mode: 0o700 });

  // Under the gateway's provider key source policy (GHSA-95v5-rhf2-g45c), like every other Pi runtime.
  const runtime = await providerLoginRuntime(paths.root, paths.piAgentDir);

  await prompter.note(
    [
      `MindStone will connect ${providerId} now using the embedded Pi OAuth provider.`,
      `Credential target: ${authPath}`,
      "This does not use your global Pi auth file.",
    ].join("\n"),
    "Connect account",
  );

  await runtime.login(providerId, "oauth", piLoginInteraction(prompter, { write: (text) => output.write(text), openUrl: openAuthUrl }));

  return `Connected ${providerId}. Credentials saved in isolated auth file: ${authPath}`;
}

export async function setupProviderAuth(
  prompter: MindStonePrompter,
  request: MindStoneProviderAuthSetupRequest,
  options: { dryRun?: boolean } = {},
): Promise<string | undefined> {
  const paths = runtimePathsFromEnv();
  const authPath = join(paths.piAgentDir, "auth.json");

  // Only the sign-ins MindStone offers, and no Claude sign-in token as a key (#497); checked before a dry run too.
  const refusal = providerAuthSetupRefusal(request);
  if (refusal) throw new Error(refusal);

  if (request.mode === "login") {
    if (options.dryRun) {
      return [
        `MindStone would start embedded subscription/OAuth login for ${request.providerId}.`,
        `Credential target: ${authPath}`,
        "Global Pi auth is not used.",
      ].join("\n");
    }
    return runProviderOAuthLogin(prompter, request.providerId);
  }

  if (options.dryRun) {
    return request.mode === "env"
      ? `MindStone would store ${request.providerId} auth reference in isolated auth.json: $${request.envVar}`
      : `MindStone would store ${request.providerId} API key in isolated auth.json.`;
  }

  mkdirSync(dirname(authPath), { recursive: true, mode: 0o700 });
  const existing = existsSync(authPath) ? JSON.parse(readFileSync(authPath, "utf-8")) as Record<string, unknown> : {};
  existing[request.providerId] = request.mode === "env"
    ? { type: "api_key", key: `$${request.envVar}` }
    // Pi reads auth.json keys as templates (a leading "!" runs a command, "$VAR" reads the environment): a pasted
    // key is stored escaped, as POST /admin/auth stores one, so it is used exactly as typed.
    : { type: "api_key", key: literalConfigValue(request.apiKey) };
  writeFileSync(authPath, `${JSON.stringify(existing, null, 2)}\n`, { encoding: "utf-8", mode: 0o600 });
  return request.mode === "env"
    ? `Stored ${request.providerId} auth reference in isolated auth.json: $${request.envVar}`
    : `Stored ${request.providerId} API key in isolated auth.json.`;
}
