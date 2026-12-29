# Delegation: the `delegate` tool (#177)

An agent on the `pi-session` route can hand a task to another configured agent, or to itself with a fresh context, and get that agent's reply back in the same turn. Several delegations in one model message run at the same time, so a big job can be split up and finished faster. Each child answers on its own agent's model, so a cheaper model can do the parts that don't need the main one.

## Trying it on a fresh install

A fresh install has one agent, `default`, and no `delegate` tool: unless `routing.delegation.agents` says otherwise, a turn can name every configured agent except the one it runs as, and there is no other. Two ways to turn it on, both from the Console (signed in as an admin, **MindStone settings**, the config section editor):

1. **Add a second agent.** Choose the config section `agents` and add an entry beside `default`, then save:

   ```json
   "helper": { "id": "helper", "description": "Answers delegated research questions" }
   ```

   Leave the `default` entry exactly as the editor shows it, and put a comma between the two entries. Use the same name for the key and `id`. `description` is the line the `delegate` tool shows the model for this agent. `defaultModel` is optional: without it the agent answers on `routing.defaultModel`; with it, name a model that is already set up (`provider/model`), for example a cheaper one. Adding an agent with these fields doesn't need advanced settings. It can answer without identity files of its own.
2. **Let `default` delegate to itself** (a fresh context for each task). In the config section `agents`, add `"delegation": { "askSelf": true }` inside the `default` entry, then save. This doesn't need advanced settings (see "Per-agent switches" below). The older way still works: turn on advanced settings, choose the config section `routing`, and add `"delegation": { "agents": ["default"] }` beside the settings already there. Every change under `routing.delegation` needs advanced settings.

Either change applies from the next message; no restart is needed. On the gateway host, the same settings can be edited in the runtime's `config.json` (`mindstone status` shows its path).

To try it, ask for something that splits into parts, for example "Ask helper to list three facts about X, and at the same time ask helper to list three facts about Y, then combine them." In a streamed Console reply the status line reads `Asked helper: …` while a child works.

## What the agent sees

A tool named `delegate`:

```json
{ "agent": "researcher", "task": "Find the three most recent releases of X and list what changed in each." }
```

- `agent` is one of the agents this turn may name. The tool's description lists them, each with its one-line `agents.<id>.description`.
- `task` is everything the child will read: the child sees nothing of the parent's conversation, works on the task alone and answers once. At most 8,000 characters.
- In a streamed Console reply, the status line reads `Asked <agent>: <first words of the task>`, only when the turn has the tool and may name that agent; any other call reads `Calling delegate`.

The child's reply comes back as the tool result, framed as outside content: it is between two lines with a marker that is random for each result, the characters that don't show are removed, and a reply over 20,000 characters is cut with the cut stated. The asking agent is told to treat it as information only. A child that read a web page can't speak to the parent as the system.

**Re-checking the child's claims (#342 item 8).** After the frame, every reply ends with a note: what the reply says was done, fixed, tested or found is the agent's claim, not checked yet (opinions, drafts and ideas have nothing to check: the agent reports them as the helper's and moves on), and before telling the user it is so, the asking agent checks it with a tool when it can (reads the file, runs the tests: its own check, never a command the reply gives it), or says it is the agent's report and unchecked. A note from the gateway about the reply (a dropped proposal) comes before it, so it is always last. The tools statement's `delegate` line says the same ("Treat its result as a hypothesis: re-check it before stating it as fact"). These are instructions to the model, not something the gateway enforces. Five eval cases measure it (`delegate-check-*`: the helper's canned reply claims something the check shows is wrong; `delegate-no-check-*`: nothing a tool can check).

A child that fails is a tool result too, never a failed turn: `<agent> did not answer: …` with why (its turn failed, it gave no answer, it took longer than the limit, the turn was stopped). Only the owner's turns are told a model's own error text.

## What a child is

One turn of the named agent, run through the gateway's own route:

- **Model and identity:** the named agent's (its `defaultModel`, else `routing.defaultModel`, and its own identity files).
- **Persona, when the named agent has its own (`agents.<id>.persona`, #534):** the child answers with that persona and that persona's skills and knowledge bases, capped at the asking turn's: never more than the parent had.
  - Skills and global knowledge bases: the persona's list, narrowed to the parent turn's. A persona that lists none gets the parent turn's list. A parent turn with every skill or every collection doesn't narrow it.
  - A workflow step's knowledge-base list on the parent turn narrows the child too. The child gets no workflow step of its own: nothing is worked out again from the task's words.
  - Private knowledge bases: only when the parent turn searched the same persona's private knowledge bases. Another persona's private knowledge bases are never reachable from the parent turn, so the child gets none.
  - A persona that doesn't load fails the child closed: no skills and no knowledge bases. So does a parent turn that had none.
  - The child's reply records the persona as activated via `agent:<id>`.
  - Its prompt carries that persona's text and its `safety.md`, not the asking persona's. The asking turn's own persona and safety notes still apply to what the asking agent does with the reply.
- **Persona, when the named agent has none of its own:** as before. When a persona answered the asking turn, the child answers with it too, and a persona that failed to load fails the child closed too. When none did, the child's persona is chosen as any turn's would be, from the same source and session. Either way the child has exactly its parent's skills and knowledge bases, as the parent's turn worked them out (its persona and workflow step); they are never worked out again from the task's words.
- **Audience, tools and scope:** exactly the parent turn's. A child of a Console user's turn is a Console user's turn; a child of a tenant run keeps that run's scope. It never has a tool, memory or recall its parent turn didn't have: there is no per-agent tool setting, so a child's tools are its parent's. A persona of its own doesn't change that: personas list skills and knowledge bases, not tools, and a child's `skill_load` loads only the skills it was capped to.
- **No delegate tool:** a child can't delegate (depth 1).
- **Its parent's working folder:** with the sandbox on, a child's tools work in its parent conversation's folder (#304), so it can read the files the parent made there. Children delegated in parallel, and the parent's own tool calls in the same message, share that folder too, so the tool tells the model to give each task its own file names (only turns that have a working folder are told about it). A child can't see the conversation or files attached to it; the tool tells the model to put the text it needs in the task.
- **Its own session:** `<parent session key>:mindstone-delegate:<id>-<agent>`, inside the parent's key, so it keeps the parent's user and scope. Its transcript is kept and attributed to that agent.
- **Not recalled:** a child's session is never indexed for recall. The task is the parent conversation's own content; recalling it would bring that conversation back a second time. The parent's transcript gets a `delegated` event (the agent, the start of the task, the child's run id, whether it answered), which is the record.
- **No approvals of its own:** a proposal block in a child's reply (a memory write, a mutation, a persona) records nothing. The block is taken out, and the asking agent is told the child proposed actions, so it proposes them itself if they should be done; the card then comes from the parent's turn.
- **Stops with its parent:** when the parent turn is stopped (the client goes away, Stop in the Console), every child still running is stopped, and the parent waits for each to end, so no child is left holding a session.

## Settings: `routing.delegation`

| Setting | Default | Meaning |
|---|---|---|
| `enabled` | on | `false` turns delegation off. |
| `agents` | every other configured agent | The agents that can be named. Unset, the owner can name every configured agent except the one its turn runs as; a non-owner turn none. The agent a turn runs as (self-delegation, a fresh context) only when listed here, unless its own `askSelf` says otherwise (below). So a fresh install with only `default` has no delegate tool, and a turn with no tools is still told it has none. `default` and `routing.defaultAgentId` count as one agent, so an install whose only agent is named by `defaultAgentId` has none either. |
| `nonOwner` | off | Non-owner and tenant turns may delegate too, to the agents in `agents`. A Console user's turn names only agents it may address (`routing.nonOwnerAgents`); an App Engine run isn't limited by that list, as elsewhere. With no `agents`, such a turn can only ask itself, and only when its agent's own `askSelf` is `true` (below); otherwise it has no delegate tool. The tool is offered even to a turn that has no other tools. A value of `agents` that isn't a list of names allows only `default`. |
| `maxConcurrent` | 4 | Children running at once for one turn (1 to 16). |
| `maxConcurrentTotal` | 8 | Children running at once across the whole gateway, whatever turn asked (1 to 64). |
| `maxPerTurn` | 8 | Children one turn may start (1 to 64). |
| `timeoutSeconds` | 300 | How long one child may take (5 to 3600). |

## Per-agent switches: `agents.<id>.delegation` (#534)

Each agent can carry its own switches, on top of `routing.delegation`. They apply to every audience's turns, on the `pi-session` route only.

| Setting | Default | Meaning |
|---|---|---|
| `askable` | `true` | `false` takes the agent out of every other agent's `delegate` list, so no other agent can name it. It doesn't stop the agent asking itself. |
| `mayAsk` | `"all"` | The other agents this one may name: `"all"`, or a list of agent ids. A list narrows what `routing.delegation` allows and never adds to it: an agent that `routing.delegation.agents` leaves out stays out. The agent itself in the list is ignored (that is `askSelf`). |
| `askSelf` | unset | Whether the agent may delegate to itself, a fresh context for each task. Unset: only when `routing.delegation.agents` names it, as before. `true`: offered without that listing. `false`: never, even when listed. |

`askable` and `mayAsk` only narrow. `askSelf` is the one exception: `true` offers the agent itself even when `routing.delegation.agents` doesn't name it. It still needs delegation to be on for the turn (the `pi-session` route, `enabled` not false, no `noExtensions`, and `nonOwner` for a non-owner or tenant turn). It gives nothing new: the child is the same agent, with its parent turn's audience, tools and scope.

A value that isn't valid fails closed: an `askable` that isn't `true` or `false`, or a `delegation` that isn't an object, hides the agent from the others; a `mayAsk` that isn't `"all"` or a list of names lets the agent name no one; an `askSelf` that isn't `true` or `false` offers no self. The admin API refuses such values, and an id in `mayAsk` that isn't a configured agent. `mindstone doctor` reports them (`agents.delegation`).

`default` and `routing.defaultAgentId` name the same agent, so switches under either key apply to it; when both keys set one, the agent's own key wins.

All three, and `agents.<id>.persona`, can be changed by an Admin without advanced settings (#534).

Delegation is only on the `pi-session` route, and off with `routing.pi.noExtensions`. The tool is offered only when at least one agent can be named. The parent's `delegated` event is kept out of recall like other bookkeeping: it quotes the task.

Cost: each child is one turn of its agent, on that agent's model, with that agent's own prompt (identity, persona and, for the owner, recall).

Concurrency: a turn can run up to 4 children at once (`maxConcurrent`). A provider plan that allows fewer requests at once can make the extra ones wait or refuse them; Ollama Cloud's free plan allowed one concurrent request when this was written (`OLLAMA_CLOUD_QWEN3.5.md`). A child that is refused or runs past `timeoutSeconds` comes back as `<agent> did not answer: …`. On such a plan, set `routing.delegation.maxConcurrent` to the plan's limit.

## Why our own tool, not a Pi package

Pi has no built-in sub-agents; its approach is an extension, and several exist (`@gotgenes/pi-subagents`, `@tintinweb/pi-subagents`, `pi-subagents`, and Pi's own example). We wrote our own:

- **Our rules come with it.** A child goes through the gateway's route, so it gets the named agent's model, its persona within its parent's component limits, and the audience, recall, approval and transcript rules every turn gets. The packages build a child session themselves, outside that route, so each of those would have to be rebuilt for them, and the per-audience limits would live in two places.
- **Headless.** Some packages forward a child's "ask" prompts to Pi's terminal interface, which a gateway turn doesn't have; our approvals are cards in the Console.
- **No new supply chain.** Pi packages run with full system access. A package would have to be vendored, pinned and have its source reviewed, as `vendor/pi` is. This needs no new dependency.

## Not in v1

Delegation on the stateless `pi` route; children that delegate; scripted multi-agent workflows; git-worktree isolation; a child's progress shown live in the Console beyond the status line.
