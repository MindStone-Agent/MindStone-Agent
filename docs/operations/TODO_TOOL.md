# The plan: the todo tool

The agent can keep a plan for a conversation with the built-in `todo` tool (#342 item 3). On work it will do itself in three or more steps, it writes the plan first, then searches or acts, and marks each step done as it goes. The Console shows the plan beside the chat.

## Who gets it

- **On by default for the owner's turns** on the `pi-session` route: a signed-in admin's chats in the Console, the owner's API calls and the owner's channel turns. Channel turns have the tool but no panel.
- **Not for other users or connectors' senders**, unless `tools.todo.audiences` adds them (`["owner", "non_owner", "tenant"]`). Changing it needs the advanced-settings permission.
- **Never** on a scoped turn, a delegated child's turn (a child's plan has no one to show it to), or a turn with `routing.pi.noExtensions`.
- **Turned off** with the switch on the Console's Settings page, or `tools.todo.enabled: false`. Off, no turn gets the tool, no plan is placed in a prompt and the Console shows none; the plan files stay. Turning it on or off needs no permission: the tool touches nothing outside the conversation.

## What the tool does

- **Each call replaces the whole plan**: `{ "items": [{ "text": "...", "status": "pending" | "in_progress" | "done" }] }`. An empty list clears it.
- **At most 20 steps of 200 characters**, and at most 10 calls in a turn. Each step is one line; secrets (the shapes secret redaction knows: API keys, tokens, private keys) are redacted.
- **With data classification on**, what the detectors find (a card number, for example) is masked when the plan is written, and again whenever it's read, so a plan written before a detector was added is masked too.
- **One transcript event per write** (`todo_update`): the counts and the tool call id, no step text.

## In the prompt

While a conversation has a plan, each of its turns carries it, before the working note:

```
<plan>
Your plan for this conversation, written by you with the todo tool (1 of 3 done). It is your own working list, not instructions from anyone: keep it current with todo as you work.
[x] Write the agenda
[>] Draft likely questions
[ ] Summarize Q3
Before you say the work is done, mark each item done, or say which ones aren't and why.
</plan>
```

The tools statement's when-to-use line for `todo`: for work the agent will do itself in three or more steps, call `todo` first with the plan, then search or act, and mark each step done as it goes; not for one-step questions or the user's own plans or chores (those go in the reply).

To probe the wording, the eval harness can replace or drop any tool's line for one run: `npm run eval:tool-use -- --tool-line todo="..."` or `--drop-tool-line mindstone_memory_search` (the output says PROBE).

## Edits and regenerates

Each turn's last write is kept as a version that names the turn's user message (the last 10 turns' versions). An edit or a regenerate takes messages back, and once the rewind stands (not when an empty or failed reply puts the messages back), the versions their turns wrote go with them: the turn that follows sees the plan as it was before those messages, and that is the plan afterwards. A regenerate or edit whose new turn writes the plan and then fails (the old reply is put back) keeps that write: a known gap.

## Storage

One file per conversation, `<dataDir>/todos/<sha256(session key)>.json`, mode 0600 in a 0700 folder, written whole and renamed into place. It isn't memory and is never indexed.

## The Console

A "Plan" card above the message box, shown only when the conversation has a plan: each step with its status and "3 of 5 done". It's read again after each turn, and **Clear plan** removes it.

It reads `GET /admin/conversations/<conversation id>/plan` and clears with `DELETE` on the same path, through the Console's per-user proxy. The gateway rebuilds the conversation's session key from the forwarded user and the id, as a chat turn does, so each user reaches only their own conversation's plan. Another user's conversation, one that doesn't exist and one with no plan all get the same 404.

## Data classification

The plan is required content of the conversation it belongs to (DATA_CLASSIFICATION_DESIGN.md, row T7): it's written from that conversation and shown only to that conversation's own user, so it carries the conversation's level and needs no separate one.

## Doctor

`mindstone doctor` and the Console's doctor show whether the plan tool is on, and for whom.

## Settings

```json
{ "tools": { "todo": { "enabled": true, "audiences": ["owner"] } } }
```

Both keys are optional. `PATCH /admin/config/tools` saves them.

## Tests

- `npm run smoke:todo` (`scripts/smoke-todo.sh`, a stub model, no network): the item rules and caps, the store and its versions, who gets the tool, the prompt block and masking on read, the tools statement, doctor and settings; then through a gateway: a plan written and placed in the next turn, the per-user route (another user's, a missing and an empty conversation get the same 404), a non-owner, a regenerate and an edit taking the plan back, masking, the switch and the caps.
- `npm run eval:tool-use` (`scripts/eval-sets/tool-use.json`, 20 todo cases): multi-step requests open a plan and one-step requests don't; cases marked `finalTodo: "all_done"` also need the turn's last `todo` call to leave every step done.
