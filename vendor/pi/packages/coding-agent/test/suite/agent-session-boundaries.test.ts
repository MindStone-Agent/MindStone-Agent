import type { AgentTool } from "@earendil-works/pi-agent-core";
import { fauxAssistantMessage, fauxToolCall } from "@earendil-works/pi-ai";
import { Type } from "typebox";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createHarness, getAssistantTexts, getMessageText, type Harness } from "./harness.ts";

function deferred(): { promise: Promise<void>; resolve: () => void } {
	let resolve = () => {};
	const promise = new Promise<void>((done) => {
		resolve = done;
	});
	return { promise, resolve };
}

describe("AgentSession actionable boundaries", () => {
	const harnesses: Harness[] = [];

	afterEach(() => {
		while (harnesses.length > 0) harnesses.pop()?.cleanup();
	});

	it("commits a retain-none turn_end compaction and explicitly continues once", async () => {
		let handled = false;
		const observedIds: string[] = [];
		const requests: string[] = [];
		const harness = await createHarness({
			extensionFactories: [
				(pi) => {
					pi.on("turn_end", (event) => {
						observedIds.push(event.messageEntryId);
						if (handled) return;
						handled = true;
						return {
							entries: [
								{
									type: "compaction",
									summary: "exact handoff",
									firstKeptEntryId: null,
									details: { source: "test" },
								},
							],
							continue: true,
						};
					});
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([
			fauxAssistantMessage("discarded response"),
			(context) => {
				requests.push(JSON.stringify(context.messages));
				return fauxAssistantMessage("continued from handoff");
			},
		]);

		await harness.session.prompt("discarded prompt");

		const compaction = harness.sessionManager.getEntries().find((entry) => entry.type === "compaction");
		expect(compaction).toMatchObject({ type: "compaction", summary: "exact handoff" });
		if (compaction?.type !== "compaction") throw new Error("expected compaction");
		expect(compaction.firstKeptEntryId).toBe(compaction.id);
		expect(requests).toHaveLength(1);
		expect(requests[0]).toContain("exact handoff");
		expect(requests[0]).not.toContain("discarded prompt");
		expect(requests[0]).not.toContain("discarded response");
		expect(observedIds).toHaveLength(2);
		expect(harness.eventsOfType("agent_settled")).toHaveLength(1);
	});

	it.each(["steering", "follow-up", "both"] as const)(
		"preserves %s queue scheduling around a turn_end handoff",
		async (queueKind) => {
			let handled = false;
			const requests: string[] = [];
			const harness = await createHarness({
				extensionFactories: [
					(pi) => {
						pi.on("turn_end", () => {
							if (handled) return;
							handled = true;
							if (queueKind === "steering" || queueKind === "both") {
								pi.sendUserMessage("queued steering", { deliverAs: "steer" });
							}
							if (queueKind === "follow-up" || queueKind === "both") {
								pi.sendUserMessage("queued follow-up", { deliverAs: "followUp" });
							}
							return {
								entries: [{ type: "compaction", summary: "exact handoff", firstKeptEntryId: null }],
								continue: true,
							};
						});
					},
				],
			});
			harnesses.push(harness);
			harness.setResponses([
				fauxAssistantMessage("first"),
				(context) => {
					requests.push(JSON.stringify(context.messages));
					return fauxAssistantMessage("second");
				},
				(context) => {
					requests.push(JSON.stringify(context.messages));
					return fauxAssistantMessage("third");
				},
			]);

			await harness.session.prompt("start");

			expect(requests[0]).toContain("exact handoff");
			if (queueKind === "steering") {
				expect(harness.faux.state.callCount).toBe(2);
				expect(requests[0]).toContain("queued steering");
				expect(requests[0]).not.toContain("queued follow-up");
			} else if (queueKind === "follow-up") {
				expect(harness.faux.state.callCount).toBe(2);
				expect(requests[0]).toContain("queued follow-up");
			} else {
				expect(harness.faux.state.callCount).toBe(3);
				expect(requests[0]).toContain("queued steering");
				expect(requests[0]).not.toContain("queued follow-up");
				expect(requests[1]).toContain("queued follow-up");
			}
		},
	);

	it("keeps a boundary replacement verbatim through threshold compaction", async () => {
		let handled = false;
		const requests: string[] = [];
		const instruction = "EXACT-REPLACEMENT-INSTRUCTION ".repeat(100);
		const harness = await createHarness({
			models: [{ id: "faux-1", contextWindow: 2_000, maxTokens: 100 }],
			settings: { compaction: { enabled: true, keepRecentTokens: 1, reserveTokens: 0 } },
			extensionFactories: [
				(pi) => {
					pi.on("turn_end", (event, ctx) => {
						if (handled) return;
						handled = true;
						const user = [...ctx.sessionManager.getBranch()]
							.reverse()
							.find((entry) => entry.type === "message" && entry.message.role === "user");
						if (!user) throw new Error("missing user entry");
						return {
							entries: [
								{ type: "context_edit", targetId: user.id, replacement: { content: instruction } },
								{ type: "context_edit", targetId: event.messageEntryId, replacement: null },
								{ type: "custom", customType: "bookkeeping", data: { source: "test" } },
							],
							continue: true,
						};
					});
					pi.on("session_before_compact", (event) => ({
						compaction: {
							summary: "older history summary",
							firstKeptEntryId: event.preparation.firstKeptEntryId,
							tokensBefore: event.preparation.tokensBefore,
						},
					}));
				},
			],
		});
		harnesses.push(harness);
		harness.sessionManager.appendMessage({ role: "user", content: "older input", timestamp: Date.now() - 2 });
		harness.sessionManager.appendMessage(fauxAssistantMessage("older answer", { timestamp: Date.now() - 1 }));
		harness.session.refreshContext();
		harness.setResponses([
			fauxAssistantMessage("answered original input"),
			(context) => {
				requests.push(JSON.stringify(context.messages));
				return fauxAssistantMessage("answered replacement");
			},
		]);

		await harness.session.prompt("original input");

		expect(harness.eventsOfType("compaction_start").length).toBeGreaterThan(0);
		expect(requests).toHaveLength(1);
		expect(requests[0]).toContain("EXACT-REPLACEMENT-INSTRUCTION");
	});

	it("keeps boundary input verbatim through threshold compaction when metadata follows it", async () => {
		let handled = false;
		const requests: string[] = [];
		const instruction = "EXACT-UNSENT-INSTRUCTION ".repeat(100);
		const harness = await createHarness({
			models: [{ id: "faux-1", contextWindow: 2_000, maxTokens: 100 }],
			settings: { compaction: { enabled: true, keepRecentTokens: 1, reserveTokens: 0 } },
			extensionFactories: [
				(pi) => {
					pi.on("turn_end", () => {
						if (handled) return;
						handled = true;
						return {
							entries: [
								{
									type: "custom_message",
									customType: "next-work",
									content: instruction,
									display: false,
								},
								{ type: "custom", customType: "bookkeeping", data: { source: "test" } },
							],
							continue: true,
						};
					});
					pi.on("session_before_compact", (event) => ({
						compaction: {
							summary: "older history summary",
							firstKeptEntryId: event.preparation.firstKeptEntryId,
							tokensBefore: event.preparation.tokensBefore,
						},
					}));
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([
			fauxAssistantMessage("first"),
			(context) => {
				requests.push(JSON.stringify(context.messages));
				return fauxAssistantMessage("second");
			},
		]);

		await harness.session.prompt("old input ".repeat(500));

		expect(harness.eventsOfType("compaction_start").length).toBeGreaterThan(0);
		expect(requests).toHaveLength(1);
		expect(requests[0]).toContain("EXACT-UNSENT-INSTRUCTION");
	});

	it("refreshes canonical context before publishing boundary entry notifications", async () => {
		let handled = false;
		const snapshots: string[] = [];
		const harness = await createHarness({
			extensionFactories: [
				(pi) => {
					pi.on("turn_end", () => {
						if (handled) return;
						handled = true;
						return {
							entries: [
								{ type: "custom", customType: "metadata", data: true },
								{
									type: "custom_message",
									customType: "visible-context",
									content: "committed context",
									display: true,
								},
							],
						};
					});
				},
			],
		});
		harnesses.push(harness);
		harness.session.subscribe((event) => {
			if (event.type === "entry_appended") snapshots.push(JSON.stringify(harness.session.messages));
		});
		harness.setResponses([fauxAssistantMessage("done")]);

		await harness.session.prompt("start");

		expect(snapshots).toHaveLength(2);
		expect(snapshots.every((snapshot) => snapshot.includes("committed context"))).toBe(true);
	});

	it("continues from an agent_before_settle custom message before final settlement", async () => {
		let requested = false;
		const requests: string[] = [];
		const harness = await createHarness({
			extensionFactories: [
				(pi) => {
					pi.on("agent_before_settle", () => {
						if (requested) return;
						requested = true;
						return {
							entries: [
								{
									type: "custom_message",
									customType: "test-continuation",
									content: "continue now",
									display: false,
								},
							],
							continue: true,
						};
					});
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([
			fauxAssistantMessage("first"),
			(context) => {
				requests.push(JSON.stringify(context.messages));
				return fauxAssistantMessage("second");
			},
		]);

		await harness.session.prompt("start");

		expect(requests[0]).toContain("continue now");
		expect(harness.sessionManager.getEntries()).toContainEqual(
			expect.objectContaining({ type: "custom_message", customType: "test-continuation", display: false }),
		);
		expect(harness.eventsOfType("agent_start")).toHaveLength(2);
		expect(harness.eventsOfType("agent_settled")).toHaveLength(1);
	});

	it("persists custom context queued by agent_end before pre-settlement continuation", async () => {
		let firstRun = true;
		let continued = false;
		const requests: string[] = [];
		const harness = await createHarness({
			extensionFactories: [
				(pi) => {
					pi.on("agent_end", () => {
						if (!firstRun) return;
						firstRun = false;
						pi.sendMessage(
							{ customType: "agent-end-context", content: "queued after agent end", display: false },
							{ triggerTurn: false },
						);
					});
					pi.on("agent_before_settle", (event) => {
						if (continued) return;
						continued = true;
						expect(JSON.stringify(event.context.pendingMessages)).toContain("queued after agent end");
						expect(JSON.stringify(event.context.contextMessages)).not.toContain("queued after agent end");
						return { continue: true };
					});
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([
			fauxAssistantMessage("first"),
			(context) => {
				requests.push(JSON.stringify(context.messages));
				return fauxAssistantMessage("second");
			},
		]);

		await harness.session.prompt("start");

		expect(requests[0]).toContain("queued after agent end");
		expect(harness.sessionManager.getEntries()).toContainEqual(
			expect.objectContaining({ type: "custom_message", customType: "agent-end-context" }),
		);
	});

	it("keeps a pre-settlement follow-up deferred until the explicit continuation would stop", async () => {
		let handled = false;
		const requests: string[] = [];
		const harness = await createHarness({
			extensionFactories: [
				(pi) => {
					pi.on("agent_before_settle", () => {
						if (handled) return;
						handled = true;
						pi.sendUserMessage("queued follow-up", { deliverAs: "followUp" });
						return {
							entries: [
								{
									type: "custom_message",
									customType: "boundary",
									content: "boundary context",
									display: false,
								},
							],
							continue: true,
						};
					});
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([
			fauxAssistantMessage("first"),
			(context) => {
				requests.push(JSON.stringify(context.messages));
				return fauxAssistantMessage("second");
			},
			(context) => {
				requests.push(JSON.stringify(context.messages));
				return fauxAssistantMessage("follow-up response");
			},
		]);

		await harness.session.prompt("start");

		expect(harness.faux.state.callCount).toBe(3);
		expect(requests[0]).toContain("boundary context");
		expect(requests[0]).not.toContain("queued follow-up");
		expect(requests[1]).toContain("queued follow-up");
	});

	it("defers runs started by agent_settled handlers until every settled handler completes", async () => {
		let triggered = false;
		const lifecycle: string[] = [];
		const harness = await createHarness({
			extensionFactories: [
				(pi) => {
					pi.on("agent_start", () => {
						lifecycle.push("start");
					});
					pi.on("agent_settled", (_event, ctx) => {
						lifecycle.push(`settled-first:${ctx.isIdle()}`);
						if (triggered) return;
						triggered = true;
						pi.sendMessage(
							{ customType: "settled-trigger", content: "start later", display: false },
							{ triggerTurn: true },
						);
					});
					pi.on("agent_settled", (_event, ctx) => {
						lifecycle.push(`settled-second:${ctx.isIdle()}`);
					});
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([fauxAssistantMessage("first"), fauxAssistantMessage("second")]);

		await harness.session.prompt("start");

		expect(lifecycle).toEqual([
			"start",
			"settled-first:true",
			"settled-second:true",
			"start",
			"settled-first:true",
			"settled-second:true",
		]);
	});

	it("does not let an invalid explicit continuation suppress natural tool continuation", async () => {
		const tool: AgentTool = {
			name: "noop",
			label: "Noop",
			description: "Noop",
			parameters: Type.Object({}),
			execute: async () => ({ content: [{ type: "text", text: "done" }], details: {} }),
		};
		const harness = await createHarness({
			tools: [tool],
			extensionFactories: [
				(pi) => {
					pi.on("turn_end", (event, ctx) => {
						const user = [...ctx.sessionManager.getBranch()]
							.reverse()
							.find((entry) => entry.type === "message" && entry.message.role === "user");
						if (!user) throw new Error("missing user entry");
						return {
							entries: [user.id, event.messageEntryId, ...event.toolResultEntryIds].map((targetId) => ({
								type: "context_edit" as const,
								targetId,
								replacement: null,
							})),
							continue: true,
						};
					});
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([
			fauxAssistantMessage(fauxToolCall("noop", {}), { stopReason: "toolUse" }),
			fauxAssistantMessage("must not run"),
		]);

		await harness.session.prompt("start");

		expect(harness.faux.state.callCount).toBe(2);
	});

	it("dispatches actionable turn_end for synthetic run failures", async () => {
		let turnEnds = 0;
		const harness = await createHarness({
			extensionFactories: [
				(pi) => {
					pi.on("turn_end", (event) => {
						turnEnds++;
						expect(event.outcome).toBe("error");
						return { entries: [{ type: "custom", customType: "failure-boundary", data: true }] };
					});
				},
			],
		});
		harnesses.push(harness);
		harness.session.agent.prepareRequest = () => {
			throw new Error("request preparation failed");
		};

		await harness.session.prompt("start");

		expect(turnEnds).toBe(1);
		expect(harness.faux.state.callCount).toBe(0);
		expect(harness.sessionManager.getEntries()).toContainEqual(
			expect.objectContaining({ type: "custom", customType: "failure-boundary" }),
		);
	});

	it("does not compact from usage belonging to a boundary-omitted assistant", async () => {
		let handled = false;
		const harness = await createHarness({
			models: [{ id: "faux-1", contextWindow: 10_000, maxTokens: 100 }],
			settings: { compaction: { enabled: true, keepRecentTokens: 1, reserveTokens: 300 } },
			extensionFactories: [
				(pi) => {
					pi.on("message_end", (event) => {
						if (event.message.role !== "assistant") return;
						return {
							message: {
								...event.message,
								usage: { ...event.message.usage, input: 9_800, output: 1, totalTokens: 9_801 },
							},
						};
					});
					pi.on("turn_end", (event) => {
						if (handled) return;
						handled = true;
						return {
							entries: [{ type: "context_edit", targetId: event.messageEntryId, replacement: null }],
						};
					});
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([fauxAssistantMessage("short response")]);

		await harness.session.prompt("small prompt");

		expect(harness.eventsOfType("compaction_start")).toEqual([]);
		expect(harness.session.getContextUsage()?.tokens).toBeLessThan(2_000);
	});

	it("does not trigger successful-response overflow from usage captured before a boundary edit", async () => {
		let handled = false;
		const harness = await createHarness({
			models: [{ id: "faux-1", contextWindow: 5_000, maxTokens: 100 }],
			settings: { compaction: { enabled: true, keepRecentTokens: 1, reserveTokens: 0 } },
			extensionFactories: [
				(pi) => {
					pi.on("message_end", (event) => {
						if (event.message.role !== "assistant") return;
						return {
							message: {
								...event.message,
								usage: { ...event.message.usage, input: 5_100, output: 1, totalTokens: 5_101 },
							},
						};
					});
					pi.on("turn_end", (_event, ctx) => {
						if (handled) return;
						handled = true;
						const user = [...ctx.sessionManager.getBranch()]
							.reverse()
							.find((entry) => entry.type === "message" && entry.message.role === "user");
						if (!user) throw new Error("missing user entry");
						return { entries: [{ type: "context_edit", targetId: user.id, replacement: null }] };
					});
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([fauxAssistantMessage("done")]);

		await harness.session.prompt("large input that is later omitted");

		expect(harness.eventsOfType("compaction_start")).toEqual([]);
		expect(harness.session.getContextUsage()?.tokens).toBeLessThan(2_000);
	});

	it("does not trigger threshold compaction from post-edit usage captured before a later compaction", async () => {
		const harness = await createHarness({
			models: [{ id: "faux-1", contextWindow: 10_000, maxTokens: 100 }],
			settings: { compaction: { enabled: true, keepRecentTokens: 1, reserveTokens: 0 } },
		});
		harnesses.push(harness);
		const userId = harness.sessionManager.appendMessage({
			role: "user",
			content: "small input",
			timestamp: Date.now() - 3,
		});
		harness.sessionManager.appendContextEdit(userId, { content: "edited input" });
		const response = fauxAssistantMessage("answer", { timestamp: Date.now() - 2 });
		response.usage = { ...response.usage, input: 50_000, output: 1, totalTokens: 50_001 };
		harness.sessionManager.appendMessage(response);
		harness.sessionManager.appendCompaction("small summary", userId, 50_001);
		harness.session.refreshContext();
		const runAutoCompaction = vi.spyOn(
			harness.session as unknown as {
				_runAutoCompaction: (reason: "overflow" | "threshold", willRetry: boolean) => Promise<boolean>;
			},
			"_runAutoCompaction",
		);
		const checkCompaction = (
			harness.session as unknown as {
				_checkCompaction: (message: ReturnType<typeof fauxAssistantMessage>) => Promise<boolean>;
			}
		)._checkCompaction.bind(harness.session);
		const error = fauxAssistantMessage("", {
			stopReason: "error",
			errorMessage: "invalid_api_key",
			timestamp: Date.now() + 1_000,
		});

		await checkCompaction(error);

		expect(runAutoCompaction).not.toHaveBeenCalled();
	});

	it("does not treat retained pre-compaction assistant usage as post-compaction usage", async () => {
		const harness = await createHarness();
		harnesses.push(harness);
		const retained = fauxAssistantMessage("retained");
		retained.usage = { ...retained.usage, input: 10_000, totalTokens: 10_001 };
		const retainedId = harness.sessionManager.appendMessage(retained);
		harness.sessionManager.appendCompaction("summary", retainedId, 10_001);
		harness.session.refreshContext();

		expect(harness.session.getContextUsage()?.tokens).toBeNull();
	});

	it("persists custom context sent during pre-settlement before continuing", async () => {
		let handled = false;
		const requests: string[] = [];
		const harness = await createHarness({
			extensionFactories: [
				(pi) => {
					pi.on("agent_before_settle", () => {
						if (handled) return;
						handled = true;
						pi.sendMessage(
							{ customType: "pending-boundary", content: "persist before continue", display: false },
							{ triggerTurn: false },
						);
						return { continue: true };
					});
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([
			fauxAssistantMessage("first"),
			(context) => {
				requests.push(JSON.stringify(context.messages));
				return fauxAssistantMessage("second");
			},
		]);

		await harness.session.prompt("start");

		expect(harness.faux.state.callCount).toBe(2);
		expect(requests[0]).toContain("persist before continue");
		expect(harness.sessionManager.getEntries()).toContainEqual(
			expect.objectContaining({ type: "custom_message", customType: "pending-boundary" }),
		);
	});

	it("does not consume queued input when pre-settlement drafts leave system-only context", async () => {
		let handled = false;
		const harness = await createHarness({
			extensionFactories: [
				(pi) => {
					pi.on("agent_before_settle", (_event, ctx) => {
						if (handled) return;
						handled = true;
						pi.sendUserMessage("still queued", { deliverAs: "followUp" });
						const targets = ctx.sessionManager
							.getBranch()
							.flatMap((entry) =>
								entry.type === "message" &&
								(entry.message.role === "user" ||
									entry.message.role === "assistant" ||
									entry.message.role === "toolResult")
									? [entry.id]
									: [],
							);
						return {
							entries: targets.map((targetId) => ({
								type: "context_edit" as const,
								targetId,
								replacement: null,
							})),
							continue: true,
						};
					});
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([fauxAssistantMessage("first"), fauxAssistantMessage("must not run")]);

		await harness.session.prompt("start");

		expect(harness.faux.state.callCount).toBe(1);
		expect(harness.session.pendingMessageCount).toBe(1);
	});

	it("commits pre-settlement drafts but suppresses continuation when aborted during the hook", async () => {
		const started = deferred();
		const release = deferred();
		const harness = await createHarness({
			extensionFactories: [
				(pi) => {
					pi.on("agent_before_settle", async () => {
						started.resolve();
						await release.promise;
						return {
							entries: [{ type: "custom", customType: "committed-after-abort", data: true }],
							continue: true,
						};
					});
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([fauxAssistantMessage("first"), fauxAssistantMessage("must not run")]);

		const prompt = harness.session.prompt("start");
		await started.promise;
		const abort = harness.session.abort();
		release.resolve();
		await Promise.all([prompt, abort]);

		expect(harness.faux.state.callCount).toBe(1);
		expect(harness.sessionManager.getEntries()).toContainEqual(
			expect.objectContaining({ type: "custom", customType: "committed-after-abort", data: true }),
		);
		expect(harness.eventsOfType("agent_settled")).toHaveLength(1);
	});
});

describe("durable length recovery", () => {
	const harnesses: Harness[] = [];

	afterEach(() => {
		while (harnesses.length > 0) harnesses.pop()?.cleanup();
	});

	it("keeps truncated tool attempts in context for the natural next turn", async () => {
		let executed = false;
		const requests: string[] = [];
		const tool: AgentTool = {
			name: "unsafe_truncated_tool",
			label: "Unsafe truncated tool",
			description: "Must not execute from a length response",
			parameters: Type.Object({ value: Type.String() }),
			execute: async () => {
				executed = true;
				return { content: [{ type: "text", text: "executed" }], details: {} };
			},
		};
		const harness = await createHarness({ tools: [tool] });
		harnesses.push(harness);
		harness.setResponses([
			fauxAssistantMessage(fauxToolCall("unsafe_truncated_tool", { value: "partial" }), {
				stopReason: "length",
			}),
			(context) => {
				requests.push(JSON.stringify(context.messages));
				return fauxAssistantMessage("completed natural continuation");
			},
		]);

		await harness.session.prompt("start");

		expect(executed).toBe(false);
		expect(harness.faux.state.callCount).toBe(2);
		expect(requests[0]).toContain("may be truncated");
		expect(harness.sessionManager.getEntries().some((entry) => entry.type === "context_edit")).toBe(false);
	});

	it("resets length recovery after a successful intermediate assistant turn", async () => {
		const tool: AgentTool = {
			name: "noop",
			label: "Noop",
			description: "Noop",
			parameters: Type.Object({}),
			execute: async () => ({ content: [{ type: "text", text: "done" }], details: {} }),
		};
		const harness = await createHarness({
			models: [{ id: "faux-1", contextWindow: 1000, maxTokens: 100 }],
			settings: { compaction: { keepRecentTokens: 1, reserveTokens: 0 } },
			tools: [tool],
			extensionFactories: [
				(pi) => {
					pi.on("session_before_compact", (event) => ({
						compaction: {
							summary: "recovered input",
							firstKeptEntryId: event.preparation.firstKeptEntryId,
							tokensBefore: event.preparation.tokensBefore,
						},
					}));
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([
			fauxAssistantMessage("first partial", { stopReason: "length" }),
			fauxAssistantMessage(fauxToolCall("noop", {}), { stopReason: "toolUse" }),
			() => fauxAssistantMessage("second partial", { stopReason: "length", timestamp: Date.now() + 1_000 }),
			() => fauxAssistantMessage("completed second recovery", { timestamp: Date.now() + 2_000 }),
		]);

		await harness.session.prompt("x".repeat(5000));

		const omittedIds = harness.sessionManager
			.getEntries()
			.filter((entry) => entry.type === "context_edit")
			.map((entry) => entry.targetId);
		const lengthResponses = harness.sessionManager
			.getEntries()
			.filter(
				(entry) =>
					entry.type === "message" && entry.message.role === "assistant" && entry.message.stopReason === "length",
			);
		expect(lengthResponses).toHaveLength(2);
		expect(omittedIds).toEqual(expect.arrayContaining(lengthResponses.map((entry) => entry.id)));
		expect(harness.faux.state.callCount).toBe(3);
	});

	it("gives a distinct queued follow-up its own length-recovery budget", async () => {
		let queued = false;
		const harness = await createHarness({
			models: [{ id: "faux-1", contextWindow: 1000, maxTokens: 100 }],
			settings: { compaction: { keepRecentTokens: 1, reserveTokens: 0 } },
			extensionFactories: [
				(pi) => {
					pi.on("session_before_compact", (event) => ({
						compaction: {
							summary: "recovered input",
							firstKeptEntryId: event.preparation.firstKeptEntryId,
							tokensBefore: event.preparation.tokensBefore,
						},
					}));
					pi.on("agent_end", (event) => {
						if (queued || !event.messages.some((message) => getMessageText(message) === "first recovered"))
							return;
						queued = true;
						pi.sendUserMessage("distinct follow-up", { deliverAs: "followUp" });
					});
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([
			fauxAssistantMessage("first partial", { stopReason: "length" }),
			fauxAssistantMessage("first recovered"),
			() => fauxAssistantMessage("follow-up partial", { stopReason: "length", timestamp: Date.now() + 1_000 }),
			() => fauxAssistantMessage("follow-up recovered", { timestamp: Date.now() + 2_000 }),
		]);

		await harness.session.prompt("x".repeat(5000));

		const lengthIds = harness.sessionManager
			.getEntries()
			.flatMap((entry) =>
				entry.type === "message" && entry.message.role === "assistant" && entry.message.stopReason === "length"
					? [entry.id]
					: [],
			);
		const omitted = harness.sessionManager
			.getEntries()
			.flatMap((entry) => (entry.type === "context_edit" ? [entry.targetId] : []));
		expect(lengthIds).toHaveLength(2);
		expect(omitted).toEqual(expect.arrayContaining(lengthIds));
		expect(harness.faux.state.callCount).toBe(4);
	});

	it("finishes retry bookkeeping when a retry receives a nonretryable error", async () => {
		const harness = await createHarness({
			settings: { retry: { enabled: true, maxRetries: 2, baseDelayMs: 1 } },
		});
		harnesses.push(harness);
		harness.setResponses([
			fauxAssistantMessage("", { stopReason: "error", errorMessage: "overloaded_error" }),
			fauxAssistantMessage("", { stopReason: "error", errorMessage: "invalid_api_key" }),
		]);

		await harness.session.prompt("start");

		expect(harness.faux.state.callCount).toBe(2);
		expect(harness.eventsOfType("auto_retry_end")).toContainEqual(
			expect.objectContaining({ success: false, attempt: 1, finalError: "invalid_api_key" }),
		);
	});

	it("omits a recoverable projected replacement by its source entry ID", async () => {
		const harness = await createHarness({
			models: [{ id: "faux-1", contextWindow: 1_000, maxTokens: 100 }],
			settings: { compaction: { enabled: true, keepRecentTokens: 1, reserveTokens: 0 } },
			extensionFactories: [
				(pi) => {
					pi.on("session_before_compact", () => ({ cancel: true }));
				},
			],
		});
		harnesses.push(harness);
		harness.sessionManager.appendMessage({ role: "user", content: "x".repeat(5_000), timestamp: Date.now() - 2 });
		const partial = fauxAssistantMessage("original partial", {
			stopReason: "length",
			timestamp: Date.now() - 1,
		});
		const partialId = harness.sessionManager.appendMessage(partial);
		harness.sessionManager.appendContextEdit(partialId, {
			content: [{ type: "text", text: "edited partial" }],
		});
		harness.session.refreshContext();
		harness.setResponses([fauxAssistantMessage("new answer")]);

		await harness.session.prompt("next prompt");

		const edits = harness.sessionManager.getEntries().filter((entry) => entry.type === "context_edit");
		expect(edits.filter((entry) => entry.targetId === partialId).at(-1)?.replacement).toBeNull();
		expect(
			harness.sessionManager
				.buildSessionProjection()
				.messages.some((message) => getMessageText(message) === "edited partial"),
		).toBe(false);
	});

	it("recovers an explicit overflow error after a retained boundary replacement", async () => {
		let replaced = false;
		let overflowId: string | undefined;
		const harness = await createHarness({
			models: [{ id: "faux-1", contextWindow: 1_000, maxTokens: 100 }],
			settings: { compaction: { enabled: true, keepRecentTokens: 1, reserveTokens: 0 } },
			extensionFactories: [
				(pi) => {
					pi.on("turn_end", (event) => {
						if (replaced || event.outcome !== "error") return;
						replaced = true;
						overflowId = event.messageEntryId;
						return {
							entries: [
								{
									type: "context_edit",
									targetId: event.messageEntryId,
									replacement: { content: [{ type: "text", text: "retained error" }] },
								},
							],
						};
					});
					pi.on("session_before_compact", (event) => ({
						compaction: {
							summary: "recovered overflow",
							firstKeptEntryId: event.preparation.firstKeptEntryId,
							tokensBefore: event.preparation.tokensBefore,
						},
					}));
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([
			fauxAssistantMessage("retained error", { stopReason: "error", errorMessage: "prompt is too long" }),
			fauxAssistantMessage("recovered"),
		]);

		await harness.session.prompt("x".repeat(5_000));

		expect(harness.faux.state.callCount).toBe(2);
		expect(overflowId).toBeDefined();
		const edits = harness.sessionManager.getEntries().filter((entry) => entry.type === "context_edit");
		expect(edits.filter((entry) => entry.targetId === overflowId).at(-1)?.replacement).toBeNull();
	});

	it("keeps follow-up work behind an automatic error retry", async () => {
		let queued = false;
		const requests: string[] = [];
		const lifecycle: string[] = [];
		const harness = await createHarness({
			settings: { retry: { enabled: true, maxRetries: 2, baseDelayMs: 1 } },
			extensionFactories: [
				(pi) => {
					pi.on("turn_end", (event) => {
						if (queued || event.outcome !== "error") return;
						queued = true;
						pi.sendUserMessage("queued follow-up", { deliverAs: "followUp" });
					});
				},
			],
		});
		harnesses.push(harness);
		harness.session.subscribe((event) => {
			if (event.type === "agent_end" || event.type === "auto_retry_start") lifecycle.push(event.type);
		});
		harness.setResponses([
			fauxAssistantMessage("", { stopReason: "error", errorMessage: "overloaded_error" }),
			(context) => {
				requests.push(JSON.stringify(context.messages));
				return fauxAssistantMessage("retry recovered");
			},
			(context) => {
				requests.push(JSON.stringify(context.messages));
				return fauxAssistantMessage("follow-up completed");
			},
		]);

		await harness.session.prompt("start");

		expect(harness.faux.state.callCount).toBe(3);
		expect(requests[0]).not.toContain("queued follow-up");
		expect(requests[1]).toContain("queued follow-up");
		expect(lifecycle.slice(0, 2)).toEqual(["agent_end", "auto_retry_start"]);
	});

	it("marks the exhausted retry run as final", async () => {
		const harness = await createHarness({
			settings: { retry: { enabled: true, maxRetries: 1, baseDelayMs: 1 } },
		});
		harnesses.push(harness);
		harness.setResponses([
			fauxAssistantMessage("", { stopReason: "error", errorMessage: "overloaded_error" }),
			fauxAssistantMessage("", { stopReason: "error", errorMessage: "overloaded_error" }),
		]);

		await harness.session.prompt("start");

		expect(harness.eventsOfType("agent_end").map((event) => event.willRetry)).toEqual([true, false]);
		expect(harness.eventsOfType("auto_retry_end")).toContainEqual(
			expect.objectContaining({ success: false, attempt: 1 }),
		);
	});

	// MindStone patch (overflow recovery): a failed recovery summary falls back to a cut without a model call.
	it("keeps omissions and retries after a no-model fallback when recovery compaction fails", async () => {
		const harness = await createHarness({
			models: [{ id: "faux-1", contextWindow: 1000, maxTokens: 100 }],
			settings: {
				compaction: { keepRecentTokens: 1, reserveTokens: 0 },
				retry: { enabled: false, maxRetries: 0, baseDelayMs: 1 },
			},
		});
		harnesses.push(harness);
		harness.setResponses([
			fauxAssistantMessage("partial response", { stopReason: "length" }),
			fauxAssistantMessage("summary failed", { stopReason: "error", errorMessage: "summary failed" }),
			// Built when requested, after the fallback, so its timestamp is the one a real reply would carry.
			async () => {
				await new Promise((done) => setTimeout(done, 2));
				return fauxAssistantMessage("answered after fallback");
			},
			// The answer still fills this 1,000-token window, so it is compacted afterwards without a retry.
			fauxAssistantMessage("follow-up summary"),
		]);

		await harness.session.prompt("x".repeat(5000));

		const entries = harness.sessionManager.getEntries();
		expect(entries.some((entry) => entry.type === "context_edit")).toBe(true);
		const compaction = entries.find((entry) => entry.type === "compaction");
		expect(compaction?.type === "compaction" ? compaction.details : undefined).toMatchObject({
			fallback: { reason: "summarization_failed", shortenedMessages: 1 },
		});
		expect(
			entries.some((entry) => entry.type === "message" && getMessageText(entry.message) === "partial response"),
		).toBe(true);
		expect(
			harness.sessionManager
				.buildSessionProjection()
				.messages.some((message) => getMessageText(message) === "partial response"),
		).toBe(false);
		expect(harness.faux.state.callCount).toBe(4);
		expect(
			entries.some(
				(entry) => entry.type === "message" && getMessageText(entry.message) === "answered after fallback",
			),
		).toBe(true);
		expect(harness.eventsOfType("compaction_end").map((event) => [event.reason, event.willRetry])).toEqual([
			["overflow", true],
			["overflow", false],
		]);
	});

	// MindStone patch (overflow recovery): recovery stops when the retries keep overflowing.
	/**
	 * Every request is refused as over the window: the turn's requests as an overflow error, summary
	 * requests as a plain error. Each reply is built when it is requested, at least 2 ms after the one
	 * before, so its timestamp is newer than the compaction entries written in between, unless
	 * `stampTurn` gives the refusal a timestamp of its own.
	 */
	function refuseEveryRequest(calls: Array<"turn" | "summary">, stampTurn?: () => number | undefined) {
		return async (context: unknown) => {
			await new Promise((done) => setTimeout(done, 2));
			if (JSON.stringify(context).includes("context summarization assistant")) {
				calls.push("summary");
				return fauxAssistantMessage("", { stopReason: "error", errorMessage: "summary failed" });
			}
			calls.push("turn");
			const timestamp = stampTurn?.();
			return fauxAssistantMessage("", {
				stopReason: "error",
				errorMessage: "prompt too long; exceeded max context length by 1000 tokens",
				...(timestamp !== undefined ? { timestamp } : {}),
			});
		};
	}

	type FallbackSummary = { keepWindowShare: number; targetTokens: number; providerScale: number };

	function fallbackDetails(harness: Harness): FallbackSummary[] {
		return harness.sessionManager
			.getEntries()
			.flatMap((entry) =>
				entry.type === "compaction" && (entry.details as { fallback?: unknown } | undefined)?.fallback
					? [(entry.details as { fallback: FallbackSummary }).fallback]
					: [],
			);
	}

	/** The latest compaction entry's timestamp on the branch, in milliseconds. */
	function latestCompactionTimestamp(harness: Harness): number | undefined {
		const compaction = harness.sessionManager
			.getBranch()
			.filter((entry) => entry.type === "compaction")
			.at(-1);
		return compaction ? new Date(compaction.timestamp).getTime() : undefined;
	}

	it("stops after three fallbacks when every retry overflows", async () => {
		const harness = await createHarness({
			models: [{ id: "faux-1", contextWindow: 100000, maxTokens: 100 }],
			settings: {
				compaction: { keepRecentTokens: 1, reserveTokens: 0 },
				retry: { enabled: false, maxRetries: 0, baseDelayMs: 1 },
			},
		});
		harnesses.push(harness);
		const calls: Array<"turn" | "summary"> = [];
		harness.setResponses(Array.from({ length: 30 }, () => refuseEveryRequest(calls)));

		await harness.session.prompt("x".repeat(1_000_000));

		// Each fallback cuts deeper, to half the share of the one before, and there are three of them.
		const fallbacks = fallbackDetails(harness);
		expect(fallbacks.map((fallback) => fallback.keepWindowShare)).toEqual([0.6, 0.3, 0.15]);
		expect(fallbacks.map((fallback) => fallback.targetTokens)).toEqual([60000, 30000, 15000]);
		// The turn and one retry after each fallback, then recovery stops.
		expect(calls.filter((call) => call === "turn")).toHaveLength(4);
		const ends = harness.eventsOfType("compaction_end");
		expect(ends.at(-1)).toMatchObject({
			reason: "overflow",
			willRetry: false,
			errorMessage:
				"Context overflow recovery failed after compacting and retrying, including 3 cuts without a model call. Try reducing context or switching to a larger-context model.",
		});
	});

	it("keeps recovering when a retry is refused in the same millisecond as the fallback", async () => {
		const harness = await createHarness({
			models: [{ id: "faux-1", contextWindow: 100000, maxTokens: 100 }],
			settings: {
				compaction: { keepRecentTokens: 1, reserveTokens: 0 },
				retry: { enabled: false, maxRetries: 0, baseDelayMs: 1 },
			},
		});
		harnesses.push(harness);
		const calls: Array<"turn" | "summary"> = [];
		// A reply's timestamp is set when its request starts, and a fallback's retry goes out at once, so the
		// retry can start in the very millisecond the fallback's compaction entry was written.
		const latestCompactionTime = (): number | undefined => latestCompactionTimestamp(harness);
		harness.setResponses(Array.from({ length: 30 }, () => refuseEveryRequest(calls, latestCompactionTime)));

		await harness.session.prompt("x".repeat(1_000_000));

		expect(fallbackDetails(harness).map((fallback) => fallback.keepWindowShare)).toEqual([0.6, 0.3, 0.15]);
		expect(calls.filter((call) => call === "turn")).toHaveLength(4);
		expect(harness.eventsOfType("compaction_end").at(-1)).toMatchObject({
			willRetry: false,
			errorMessage: expect.any(String),
		});
	});

	it("keeps recovering when a retry starts in the same millisecond as a model-summary compaction", async () => {
		const read: AgentTool = {
			name: "read",
			label: "Read",
			description: "Read a file",
			parameters: Type.Object({}),
			// About 75,000 tokens: under the window, so no threshold compaction, but over the fallback's 60 percent.
			execute: async () => ({ content: [{ type: "text", text: "r".repeat(300_000) }], details: {} }),
		};
		const harness = await createHarness({
			models: [{ id: "faux-1", contextWindow: 100000, maxTokens: 100 }],
			tools: [read],
			settings: {
				compaction: { keepRecentTokens: 1, reserveTokens: 0 },
				retry: { enabled: false, maxRetries: 0, baseDelayMs: 1 },
			},
		});
		harnesses.push(harness);
		const calls: Array<"turn" | "summary"> = [];
		let turnRequests = 0;
		// The turn reads a large file and is refused as over the window. The model summary succeeds and keeps the
		// tool round, so the retry after it is refused too. That retry starts in the millisecond the summary's
		// compaction entry was written: a reply carries its request's start time, and the retry goes out as soon
		// as the entry is written. The fallback then replaces the tool result without a model call, and the retry
		// after it answers.
		harness.setResponses(
			Array.from({ length: 10 }, () => async (context: unknown) => {
				await new Promise((done) => setTimeout(done, 2));
				if (JSON.stringify(context).includes("context summarization assistant")) {
					calls.push("summary");
					return fauxAssistantMessage("summary of the request");
				}
				calls.push("turn");
				turnRequests += 1;
				if (turnRequests === 1) return fauxAssistantMessage(fauxToolCall("read", {}), { stopReason: "toolUse" });
				if (turnRequests === 4) return fauxAssistantMessage("answered after the cut");
				const timestamp = turnRequests === 3 ? latestCompactionTimestamp(harness) : undefined;
				return fauxAssistantMessage("", {
					stopReason: "error",
					errorMessage: "prompt too long; exceeded max context length by 1000 tokens",
					...(timestamp !== undefined ? { timestamp } : {}),
				});
			}),
		);

		await harness.session.prompt("read the big file");

		const compactions = harness.sessionManager.getEntries().filter((entry) => entry.type === "compaction");
		// The model summary, then a fallback for the retry refused in the summary's own millisecond.
		expect(compactions).toHaveLength(2);
		expect(compactions[0]?.type === "compaction" ? compactions[0].details : undefined).not.toHaveProperty("fallback");
		expect(fallbackDetails(harness)).toHaveLength(1);
		expect(calls).toEqual(["turn", "turn", "summary", "turn", "turn"]);
		expect(
			harness.sessionManager
				.getEntries()
				.some((entry) => entry.type === "message" && getMessageText(entry.message) === "answered after the cut"),
		).toBe(true);
		expect(harness.eventsOfType("compaction_end").filter((event) => event.errorMessage !== undefined)).toEqual([]);
	});

	// MindStone patch (overflow recovery): a provider scale learned on one model is not used for another.
	/**
	 * A session on faux-1 that learned a provider scale two ways: a context extension reports 4 for each faux-1
	 * request, and a faux-1 reply on the branch counted 2.5 times characters/4. Then the session switches to
	 * faux-2, whose provider has reported nothing yet. Both models have a 100,000-token window. The first turn is
	 * about 30,000 characters/4 tokens, the second about 2,000.
	 */
	async function sessionSwitchedAfterLearningScale(): Promise<Harness> {
		const harness = await createHarness({
			models: [
				{ id: "faux-1", contextWindow: 100000, maxTokens: 1000 },
				{ id: "faux-2", contextWindow: 100000, maxTokens: 1000 },
			],
			settings: {
				// A summary covers the first turn and keeps the second whole.
				compaction: { keepRecentTokens: 1000, reserveTokens: 2000 },
				retry: { enabled: false, maxRetries: 0, baseDelayMs: 1 },
			},
			extensionFactories: [
				(pi) => {
					pi.on("context", (_event, ctx) => (ctx.model?.id === "faux-1" ? { providerScale: 4 } : undefined));
				},
			],
		});
		harnesses.push(harness);
		harness.setResponses([fauxAssistantMessage("first answer")]);
		await harness.session.prompt(`first question ${"a".repeat(120_000)}`);
		const first = harness.getModel("faux-1")!;
		harness.sessionManager.appendMessage({
			role: "user",
			content: [{ type: "text", text: `second question ${"b".repeat(8_000)}` }],
			timestamp: Date.now(),
		});
		const reply = fauxAssistantMessage("second answer");
		harness.sessionManager.appendMessage({
			...reply,
			api: first.api,
			provider: first.provider,
			model: first.id,
			// About 32,000 characters/4 tokens were sent; the provider counted 2.5 times that.
			usage: { ...reply.usage, input: 80_000, totalTokens: 80_000 },
		});
		harness.session.agent.state.messages = harness.sessionManager.buildSessionContext().messages;
		await harness.session.setModel(harness.getModel("faux-2")!);
		return harness;
	}

	it("sizes a summary after a model switch by the new model's count, not the old model's", async () => {
		const harness = await sessionSwitchedAfterLearningScale();
		let summaryRequests = 0;
		harness.setResponses(
			Array.from({ length: 10 }, () => () => {
				summaryRequests += 1;
				return fauxAssistantMessage(`summary part ${summaryRequests}`);
			}),
		);

		await harness.session.compact();

		// The first turn's 30,000 tokens fit one request at faux-2's scale of 1 (about 57,000 a request). Faux-1's
		// scale, 2.5 from its reply or 4 from the extension, leaves at most about 23,000 and sends it in parts.
		expect(summaryRequests).toBe(1);
	});

	it("sizes a fallback after a model switch by the new model's count, not the old model's", async () => {
		const harness = await sessionSwitchedAfterLearningScale();
		harness.setResponses(
			Array.from({ length: 10 }, () => async (context: unknown) => {
				await new Promise((done) => setTimeout(done, 2));
				if (JSON.stringify(context).includes("context summarization assistant")) {
					return fauxAssistantMessage("", { stopReason: "error", errorMessage: "summary failed" });
				}
				if (JSON.stringify(context).includes("[Context overflow fallback]"))
					return fauxAssistantMessage("answered");
				return fauxAssistantMessage("", {
					stopReason: "error",
					errorMessage: "prompt too long; exceeded max context length by 1000 tokens",
				});
			}),
		);

		await harness.session.prompt(`third question ${"c".repeat(300_000)}`);

		// Faux-2 has no reply with usage yet and the extension reported nothing for it, so the fallback uses 1.
		expect(fallbackDetails(harness).map((fallback) => fallback.providerScale)).toEqual([1]);
		expect(getAssistantTexts(harness).at(-1)).toBe("answered");
	});

	it("does not apply a fallback that would only shorten an earlier fallback's summary again", async () => {
		const harness = await createHarness({
			models: [{ id: "faux-1", contextWindow: 1000, maxTokens: 100 }],
			settings: {
				compaction: { keepRecentTokens: 1, reserveTokens: 0 },
				retry: { enabled: false, maxRetries: 0, baseDelayMs: 1 },
			},
		});
		harnesses.push(harness);
		const calls: Array<"turn" | "summary"> = [];
		harness.setResponses(Array.from({ length: 30 }, () => refuseEveryRequest(calls)));

		await harness.session.prompt("x".repeat(5000));

		// The first fallback shortens the request; after that there is nothing left to cut, so recovery stops
		// instead of re-shortening the first fallback's summary and sending the same context again.
		expect(fallbackDetails(harness)).toHaveLength(1);
		expect(calls.filter((call) => call === "turn")).toHaveLength(2);
		// The failure names only the one cut that was applied.
		expect(harness.eventsOfType("compaction_end").at(-1)).toMatchObject({
			willRetry: false,
			errorMessage:
				"Context overflow recovery failed after compacting and retrying, including 1 cut without a model call. Try reducing context or switching to a larger-context model.",
		});
	});
});
