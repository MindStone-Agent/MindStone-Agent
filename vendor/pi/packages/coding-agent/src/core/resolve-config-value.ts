/**
 * Resolve configuration values that may be shell commands, environment variables, or literals.
 * Used by auth-storage.ts and model-registry.ts.
 *
 * MindStone patch (provider key sources): this file carries a local patch, the blocks marked
 * "MindStone patch (provider key sources)". It must survive every vendor/pi update;
 * `npm run smoke:provider-key-sources` fails if it is lost. See docs/upstream/PI_BASE_STRATEGY.md.
 */

import { execSync, spawnSync } from "child_process";
import { getShellConfig } from "../utils/shell.ts";

// Cache for shell command results (persists for process lifetime)
const commandResultCache = new Map<string, string | undefined>();
const ENV_VAR_NAME_RE = /^[A-Za-z_][A-Za-z0-9_]*$/;
const ENV_VAR_NAME_PREFIX_RE = /^[A-Za-z_][A-Za-z0-9_]*/;

type TemplatePart = { type: "literal"; value: string } | { type: "env"; name: string };

type ConfigValueReference = { type: "command"; config: string } | { type: "template"; parts: TemplatePart[] };

function appendLiteral(parts: TemplatePart[], value: string): void {
	if (!value) return;
	const previousPart = parts[parts.length - 1];
	if (previousPart?.type === "literal") {
		previousPart.value += value;
		return;
	}
	parts.push({ type: "literal", value });
}

function parseConfigValueTemplate(config: string): TemplatePart[] {
	const parts: TemplatePart[] = [];
	let index = 0;

	while (index < config.length) {
		const dollarIndex = config.indexOf("$", index);
		if (dollarIndex < 0) {
			appendLiteral(parts, config.slice(index));
			break;
		}

		appendLiteral(parts, config.slice(index, dollarIndex));
		const nextChar = config[dollarIndex + 1];

		if (nextChar === "$" || nextChar === "!") {
			appendLiteral(parts, nextChar);
			index = dollarIndex + 2;
			continue;
		}

		if (nextChar === "{") {
			const endIndex = config.indexOf("}", dollarIndex + 2);
			if (endIndex < 0) {
				appendLiteral(parts, "$");
				index = dollarIndex + 1;
				continue;
			}

			const name = config.slice(dollarIndex + 2, endIndex);
			if (ENV_VAR_NAME_RE.test(name)) {
				parts.push({ type: "env", name });
			} else {
				appendLiteral(parts, config.slice(dollarIndex, endIndex + 1));
			}
			index = endIndex + 1;
			continue;
		}

		const match = config.slice(dollarIndex + 1).match(ENV_VAR_NAME_PREFIX_RE);
		if (match) {
			parts.push({ type: "env", name: match[0] });
			index = dollarIndex + 1 + match[0].length;
			continue;
		}

		appendLiteral(parts, "$");
		index = dollarIndex + 1;
	}

	return parts;
}

function parseConfigValueReference(config: string): ConfigValueReference {
	if (config.startsWith("!")) {
		return { type: "command", config };
	}

	return { type: "template", parts: parseConfigValueTemplate(config) };
}

function resolveEnvConfigValue(name: string, env?: Record<string, string>): string | undefined {
	return env?.[name] || process.env[name] || undefined;
}

function getTemplateEnvVarNames(parts: TemplatePart[]): string[] {
	const names: string[] = [];
	for (const part of parts) {
		if (part.type !== "env" || names.includes(part.name)) continue;
		names.push(part.name);
	}
	return names;
}

function resolveTemplate(parts: TemplatePart[], env?: Record<string, string>): string | undefined {
	let resolved = "";
	for (const part of parts) {
		if (part.type === "literal") {
			resolved += part.value;
			continue;
		}
		const envValue = resolveEnvConfigValue(part.name, env);
		if (envValue === undefined) return undefined;
		resolved += envValue;
	}
	return resolved;
}

// MindStone patch (provider key sources): an optional host policy over which values may be resolved.
// Without one (upstream Pi), every value resolves as before.
/**
 * What a config value is: one parseConfigValueReference doesn't read as a template, a reference to an environment
 * variable (and its value), or a template with no variable at all: a literal (and its text, unescaped), which a host
 * policy may check too (the stored secret ownership rule).
 */
export type ConfigValueSource = { kind: "bang" } | { kind: "env"; name: string; value?: string } | { kind: "literal"; value: string };

/** Whose value is resolved: the provider the key or header value belongs to. Every caller in Pi names it. */
export type ConfigValueContext = { providerId: string };

export interface ConfigValuePolicy {
	/** Whether a value from this source may be resolved for this provider (context is undefined when a caller names none). */
	allows(source: ConfigValueSource, context: ConfigValueContext | undefined): boolean;
	/**
	 * The error for a refused value. It is given the field's description, the source and the provider; for a literal,
	 * its text too, which the message must never include.
	 */
	refusal(
		description: string,
		source: { kind: "bang" } | { kind: "env"; name: string } | { kind: "literal"; value: string },
		context: ConfigValueContext | undefined,
	): string;
}

/** A value the host policy refused. Its message names the field, never the value. */
export class ConfigValueRefusedError extends Error {
	constructor(message: string) {
		super(message);
		this.name = "ConfigValueRefusedError";
	}
}

let configValuePolicy: ConfigValuePolicy | undefined;

/** Install (or, with undefined, remove) the host policy. Process-wide. */
export function setConfigValuePolicy(policy: ConfigValuePolicy | undefined): void {
	configValuePolicy = policy;
}

/** This hook names the provider to the policy (ConfigValueContext); a host checks for it before installing a policy that needs it. */
export const configValuePolicyNamesProvider = true;

/** This hook asks the policy about literal values too ({ kind: "literal" }); a host checks for it before installing a policy that needs it. */
export const configValuePolicySeesLiterals = true;

function refusedConfigValueSource(
	config: string,
	env?: Record<string, string>,
	context?: ConfigValueContext,
): { kind: "bang" } | { kind: "env"; name: string } | { kind: "literal"; value: string } | undefined {
	const policy = configValuePolicy;
	if (!policy) return undefined;
	const reference = parseConfigValueReference(config);
	if (reference.type === "command") return policy.allows({ kind: "bang" }, context) ? undefined : { kind: "bang" };
	const names = getTemplateEnvVarNames(reference.parts);
	for (const name of names) {
		if (!policy.allows({ kind: "env", name, value: resolveEnvConfigValue(name, env) }, context)) return { kind: "env", name };
	}
	if (names.length === 0) {
		const value = resolveTemplate(reference.parts, env) ?? "";
		if (value.trim() !== "" && !policy.allows({ kind: "literal", value }, context)) return { kind: "literal", value };
	}
	return undefined;
}

/** Whether a host policy is installed. */
export function hasConfigValuePolicy(): boolean {
	return configValuePolicy !== undefined;
}

/** Whether the host policy lets this value be resolved for this provider (always true without a policy). */
export function isConfigValueAllowed(config: string, env?: Record<string, string>, context?: ConfigValueContext): boolean {
	return refusedConfigValueSource(config, env, context) === undefined;
}
// End MindStone patch (provider key sources).

export function getConfigValueEnvVarName(config: string): string | undefined {
	const reference = parseConfigValueReference(config);
	if (reference.type !== "template") return undefined;
	return reference.parts.length === 1 && reference.parts[0]?.type === "env" ? reference.parts[0].name : undefined;
}

export function getConfigValueEnvVarNames(config: string): string[] {
	const reference = parseConfigValueReference(config);
	return reference.type === "template" ? getTemplateEnvVarNames(reference.parts) : [];
}

export function getMissingConfigValueEnvVarNames(config: string, env?: Record<string, string>): string[] {
	return getConfigValueEnvVarNames(config).filter((name) => resolveEnvConfigValue(name, env) === undefined);
}

export function isCommandConfigValue(config: string): boolean {
	return parseConfigValueReference(config).type === "command";
}

export function isConfigValueConfigured(config: string, env?: Record<string, string>): boolean {
	return getMissingConfigValueEnvVarNames(config, env).length === 0;
}

/**
 * Resolve a config value (API key, header value, etc.) to an actual value.
 * - If starts with "!", executes the rest as a shell command and uses stdout (cached)
 * - Interpolates "$ENV_VAR" or "${ENV_VAR}" references with the named environment variable
 * - In non-command values, "$$" escapes a literal "$" and "$!" escapes a literal "!"
 * - Otherwise treats the value as a literal
 */
// MindStone patch (provider key sources): `context` names the provider, for the host policy.
export function resolveConfigValue(
	config: string,
	env?: Record<string, string>,
	context?: ConfigValueContext,
): string | undefined {
	// MindStone patch (provider key sources): a refused value resolves to nothing.
	if (refusedConfigValueSource(config, env, context)) return undefined;
	const reference = parseConfigValueReference(config);
	if (reference.type === "command") {
		return executeCommand(reference.config);
	}
	return resolveTemplate(reference.parts, env);
}

function executeWithConfiguredShell(command: string): { executed: boolean; value: string | undefined } {
	try {
		const { shell, args, commandTransport } = getShellConfig();
		const commandFromStdin = commandTransport === "stdin";
		const result = spawnSync(shell, commandFromStdin ? args : [...args, command], {
			encoding: "utf-8",
			input: commandFromStdin ? command : undefined,
			timeout: 10000,
			stdio: [commandFromStdin ? "pipe" : "ignore", "pipe", "ignore"],
			shell: false,
			windowsHide: true,
		});

		if (result.error) {
			const error = result.error as NodeJS.ErrnoException;
			if (error.code === "ENOENT") {
				return { executed: false, value: undefined };
			}
			return { executed: true, value: undefined };
		}

		if (result.status !== 0) {
			return { executed: true, value: undefined };
		}

		const value = (result.stdout ?? "").trim();
		return { executed: true, value: value || undefined };
	} catch {
		return { executed: false, value: undefined };
	}
}

function executeWithDefaultShell(command: string): string | undefined {
	try {
		const output = execSync(command, {
			encoding: "utf-8",
			timeout: 10000,
			stdio: ["ignore", "pipe", "ignore"],
		});
		return output.trim() || undefined;
	} catch {
		return undefined;
	}
}

function executeCommandUncached(commandConfig: string): string | undefined {
	const command = commandConfig.slice(1);
	return process.platform === "win32"
		? (() => {
				const configuredResult = executeWithConfiguredShell(command);
				return configuredResult.executed ? configuredResult.value : executeWithDefaultShell(command);
			})()
		: executeWithDefaultShell(command);
}

function executeCommand(commandConfig: string): string | undefined {
	if (commandResultCache.has(commandConfig)) {
		return commandResultCache.get(commandConfig);
	}

	const result = executeCommandUncached(commandConfig);
	commandResultCache.set(commandConfig, result);
	return result;
}

/**
 * Resolve all header values using the same resolution logic as API keys.
 */
// MindStone patch (provider key sources): `context` names the provider, for the host policy.
export function resolveConfigValueUncached(
	config: string,
	env?: Record<string, string>,
	context?: ConfigValueContext,
): string | undefined {
	// MindStone patch (provider key sources): a refused value resolves to nothing.
	if (refusedConfigValueSource(config, env, context)) return undefined;
	const reference = parseConfigValueReference(config);
	if (reference.type === "command") {
		return executeCommandUncached(reference.config);
	}
	return resolveTemplate(reference.parts, env);
}

// MindStone patch (provider key sources): `context` names the provider, for the host policy.
export function resolveConfigValueOrThrow(
	config: string,
	description: string,
	env?: Record<string, string>,
	context?: ConfigValueContext,
): string {
	// MindStone patch (provider key sources): a refused value is an error naming the field, never the value.
	const refused = refusedConfigValueSource(config, env, context);
	if (refused && configValuePolicy) throw new ConfigValueRefusedError(configValuePolicy.refusal(description, refused, context));
	const resolvedValue = resolveConfigValueUncached(config, env, context);
	if (resolvedValue !== undefined) {
		return resolvedValue;
	}

	const reference = parseConfigValueReference(config);
	if (reference.type === "command") {
		throw new Error(`Failed to resolve ${description} from shell command: ${reference.config.slice(1)}`);
	}

	if (reference.type === "template") {
		const missingEnvVars = getMissingConfigValueEnvVarNames(config, env);
		if (missingEnvVars.length === 1) {
			throw new Error(`Failed to resolve ${description} from environment variable: ${missingEnvVars[0]}`);
		}
		if (missingEnvVars.length > 1) {
			throw new Error(`Failed to resolve ${description} from environment variables: ${missingEnvVars.join(", ")}`);
		}
	}

	throw new Error(`Failed to resolve ${description}`);
}

/**
 * Resolve all header values using the same resolution logic as API keys.
 */
export function resolveHeaders(
	headers: Record<string, string> | undefined,
	env?: Record<string, string>,
	// MindStone patch (provider key sources): names the provider, for the host policy.
	context?: ConfigValueContext,
): Record<string, string> | undefined {
	if (!headers) return undefined;
	const resolved: Record<string, string> = {};
	for (const [key, value] of Object.entries(headers)) {
		const resolvedValue = resolveConfigValue(value, env, context);
		if (resolvedValue) {
			resolved[key] = resolvedValue;
		}
	}
	return Object.keys(resolved).length > 0 ? resolved : undefined;
}

export function resolveHeadersOrThrow(
	headers: Record<string, string> | undefined,
	description: string,
	env?: Record<string, string>,
	// MindStone patch (provider key sources): names the provider, for the host policy.
	context?: ConfigValueContext,
): Record<string, string> | undefined {
	if (!headers) return undefined;
	const resolved: Record<string, string> = {};
	for (const [key, value] of Object.entries(headers)) {
		resolved[key] = resolveConfigValueOrThrow(value, `${description} header "${key}"`, env, context);
	}
	return Object.keys(resolved).length > 0 ? resolved : undefined;
}

/** Clear the config value command cache. Exported for testing. */
export function clearConfigValueCache(): void {
	commandResultCache.clear();
}
