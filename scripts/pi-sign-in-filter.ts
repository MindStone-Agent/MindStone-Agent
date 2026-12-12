/**
 * Subscription sign-ins in Pi run on its own (`scripts/pi-agent`, #497).
 *
 * MindStone offers only ChatGPT Plus/Pro sign-in (`openai-codex`). Anthropic's
 * terms don't allow third-party apps to offer Claude.ai sign-in, and the other
 * sign-ins Pi has (GitHub Copilot, Kimi, xAI, Meta, OpenRouter, Radius) wait
 * for a terms check. `scripts/pi-agent` loads this extension, which takes the
 * sign-in (OAuth) method off every other provider when a session starts, so
 * Pi's `/login` list offers only `openai-codex`. API keys are untouched.
 *
 * Kept in step with SUBSCRIPTION_SIGN_IN_PROVIDERS in
 * packages/mindstone-core/src/provider/subscription-sign-in.ts (checked by
 * scripts/smoke-claude-sign-in-removed.sh). Pi's own code (vendor/pi) is
 * unchanged; the gateway, `mindstone chat` and the TUI never load this file.
 */

const OFFERED_SIGN_INS = new Set(["openai-codex"]);

/** Pi's built-in providers that have a sign-in method (vendor/pi/packages/ai/src/providers). */
const KNOWN_SIGN_IN_PROVIDERS = ["anthropic", "github-copilot", "kimi-coding", "meta", "openrouter", "openrouter-images", "radius", "xai"];

type Provider = { id: string; auth?: { oauth?: unknown } & Record<string, unknown> } & Record<string, unknown>;
type Registry = { getAll(): Array<{ provider: string }>; getProvider(id: string): Provider | undefined };
type Api = {
  on(event: "session_start", handler: (event: unknown, ctx: { modelRegistry: Registry }) => void | Promise<void>): unknown;
  registerProvider(provider: Provider): void;
};

export default function signInFilter(pi: Api): void {
  pi.on("session_start", (_event, ctx) => {
    const ids = new Set<string>(KNOWN_SIGN_IN_PROVIDERS);
    for (const model of ctx.modelRegistry.getAll()) ids.add(model.provider);
    for (const id of ids) {
      if (OFFERED_SIGN_INS.has(id)) continue;
      const provider = ctx.modelRegistry.getProvider(id);
      if (!provider?.auth?.oauth) continue;
      const { oauth: _removed, ...auth } = provider.auth;
      pi.registerProvider({ ...provider, auth });
    }
  });
}
