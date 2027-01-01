# Agent defaults: what every turn is told

Whatever persona, skills or identity an agent has, every turn on the gateway's `pi-session` route also gets a short statement about the tools it has and how to work with them. It is the same for the Admin's agent, a User's agent and a turn with no tools, apart from the parts that depend on the tools. This page describes that text. Personas ([PERSONAS.md](PERSONAS.md)) and skills ([SKILLS.md](SKILLS.md)) add to it; they don't replace it.

The text is built in `packages/mindstone-gateway/src/pi-tools-statement-extension.ts` (`toolsStatement`), just before the turn starts, from the tools the turn really has.

## What is in it

**Which tools the turn has.**
- With tools, it says "The tools you can call in this conversation are exactly these: …", that no other tool exists, and that an administrator decides which tools a conversation has.
- With none, it says so: no shell, no file access, no web access.
- An owner is told that an admin can turn tools on in the MindStone Console. Anyone else is told to ask an administrator.
- In neither case does the agent bring up its tools unless a request needs one.

**When to use each tool.** Each tool the turn has gets one line.
- For example, `read` is for "when the answer depends on what it says", and `share_file` is for giving the user a file.
- Turns with a tool that does work or can check it (`bash`, `read`, `write`, `edit`, `delegate`, `share_file`) are also told to check before they claim something is done.

**Build the usable thing (#902), on Console turns only.** When the user asks for something they'll use, such as a tracker, calculator, form, game or planner, the agent is told to build the working thing instead of describing it. Only a turn the Console sent for a signed-in person gets these lines, the Admin's and a User's alike. A turn counts as the Console's when it carries the Console's user and role headers, on the OpenAI chat completions or Responses route. Teams, email and the other connectors, the CLI, the webchat page and its REST routes (`/chat/*`), RPC, a request with no Console headers and a delegated agent don't get them: a page in a code block is no use in a channel, where a text answer (a checklist, say) is the right one, and their statement is exactly what it was before. What the agent is told to build depends on the turn's tools:

| The turn has | The agent is told to |
|---|---|
| `write` and `share_file` (the Admin's chats with shell tools in the sandbox) | write one self-contained file (an interactive HTML page when it is meant to be clicked or filled in, with its CSS and script inside it and nothing loaded from outside), run what it can to check it, and give it to the user with `share_file` |
| `write` without `share_file`, on the owner's own turn (shell tools on the server) | the same file, then tell the user where it saved it (the owner can reach the server's path) |
| anything else: no `write`, or `write` without `share_file` on anyone else's turn (a User's agent, a conversation with no tools) | give one complete, self-contained HTML page in a single `html` code block in the reply, with one line on saving it as a `.html` file and opening it in a browser |

Every Console turn is also told to:
- leave details the user didn't give (names, sizes) editable in what it makes, instead of asking first;
- not answer with a text version instead;
- keep the reply short: what it made and how to use it, not the steps it took;
- check counts, arithmetic and rules before stating them.

A question, an explanation or advice is answered as before: the build lines are for a request to make something. The examples are interactive things on purpose: a schedule or a checklist reads fine as text.

**What the user gets:**
- **With `share_file`:** a download link in the chat. A page downloads as a `.html` file that the person opens in their browser from their own disk. The Console saves it rather than showing it: [FILES.md](FILES.md) says how. Only Console Admins can download files for now.
- **Without it:** the page is in the reply as code, which the Console shows as a code block, not as a live page.

## Which turns don't get it

The build lines are added on Console turns only (above). The rest of the statement is added on every turn of the `pi-session` route. A configured install runs on it: the setup wizard writes `routing.mode: "pi-session"`. The other routing modes don't get it:
- `pi`;
- `mock` and `placeholder` (an install that isn't set up yet).

An install whose own system prompt replaces Pi's keeps that prompt, and the statement is added after it.

## Known limits

- **A file needs `write` and a way to reach it.** With `share_file` it is handed over. Without it, only the owner's own turn (shell tools on the server) is told to write the file and say where it is, because the owner can reach the server's path. Anyone else's turn that can write but can't share is told to put the page in its reply, not to leave a file they can't reach.
- **Teams turns with tools don't get the file variant yet.** An agent with tools can share a file in Teams, but Teams file delivery isn't measured for this. A follow-up card covers it.

## Checking it

- `npm run smoke:tools-statement`: the text for each kind of turn, including the build lines (rows B1 to B12): live Console turns for a User, an owner with `read` and an owner with `write`, and the same owner with `read` and `write` through a request with no Console headers, the webchat page and a connector (loopback, the path Teams and email take), none of which gets the build lines.
- `npm run smoke:agent-defaults-mutation`: breaks each build rule and the `.html` download's headers in turn. Each break must fail the row named for it.
- Whether a model follows the text is measured, not assumed. The measurement plan for #902 runs the same request on two models, with and without tools, against the current release and this change, plus a held-out set of everyday requests.
