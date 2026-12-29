// Every regular expression on the reply-streaming path, timed on adversarial input (#416 PM ruling, after a
// guard written against superlinear input turned out exponential itself: `(?:[ \t]{0,3}>[ \t]?){33}` on
// `> > > …`). Used by scripts/smoke-persona-proposal-perf.sh.
//
// The patterns are found in the source, not listed by hand, so a new one can't be left out: every pattern
// literal, and every module-level `new RegExp(...)`, reachable from the streaming entry points (the stream
// filter, the part trim, the classifier's exported functions, the gateway-note stripper), following calls
// within each file and into proposal-blocks.ts. A pattern built at load time must be registered in
// `PROPOSAL_PATTERNS` or `GATEWAY_NOTE_PATTERNS`, or the check fails naming it.
//
// Each pattern runs (all matches for a global one) on long runs of every character it names and of every
// pair of them, each ended by a character none of them matches, on runs of whole tokens it could repeat as
// a group (an opener, a quote or list marker, a fence) ended by a word, and on spaced and tabbed quotes 30, 60 and
// 120 deep, at two sizes. The slower of the two must stay under a fixed bound, and the larger size must take
// at most 2.5 times the smaller where it takes a millisecond or more (a quadratic pattern takes 4 times). An exponential one is caught first, at
// small depths, before it can stall the check.
import { readFileSync } from "node:fs";
import ts from "typescript";

export type Pattern = { file: string; line: number; name: string; re: RegExp };

export async function streamingPatterns(root: string): Promise<{ patterns: Pattern[]; unregistered: string[] }> {
  const blocks = await import(`${root}/packages/mindstone-core/src/channels/proposal-blocks.ts`);
  const notes = await import(`${root}/packages/mindstone-core/src/channels/gateway-notes.ts`);
  const registered: Record<string, RegExp> = blocks.PROPOSAL_PATTERNS ?? {};
  const inlineRegistered: Record<string, readonly RegExp[]> = { "gateway-notes.ts": notes.GATEWAY_NOTE_PATTERNS ?? [] };
  const found: Pattern[] = [];
  const unregistered: string[] = [];
  const collect = (file: string, roots: string[]) => {
    const path = `${root}/packages/mindstone-core/src/channels/${file}`;
    const source = ts.createSourceFile(path, readFileSync(path, "utf8"), ts.ScriptTarget.Latest, true);
    const functions = new Map<string, ts.Node>();
    const constants = new Map<string, ts.VariableDeclaration>();
    for (const statement of source.statements) {
      if ((ts.isFunctionDeclaration(statement) || ts.isClassDeclaration(statement)) && statement.name) functions.set(statement.name.text, statement);
      if (ts.isVariableStatement(statement)) {
        for (const declaration of statement.declarationList.declarations) {
          if (!ts.isIdentifier(declaration.name)) continue;
          constants.set(declaration.name.text, declaration);
          if (declaration.initializer && (ts.isArrowFunction(declaration.initializer) || ts.isFunctionExpression(declaration.initializer))) functions.set(declaration.name.text, declaration);
        }
      }
    }
    const lineOf = (node: ts.Node) => source.getLineAndCharacterOfPosition(node.getStart()).line + 1;
    const todo: ts.Node[] = roots.map((name) => functions.get(name)).filter((node): node is ts.Node => Boolean(node));
    if (todo.length !== roots.length) unregistered.push(`${file}: an entry point is missing (${roots.join(", ")})`);
    const seen = new Set<ts.Node>();
    const seenConstants = new Set<string>();
    while (todo.length) {
      const node = todo.pop()!;
      if (seen.has(node)) continue;
      seen.add(node);
      const walk = (child: ts.Node): void => {
        if (child.kind === ts.SyntaxKind.RegularExpressionLiteral) {
          const text = (child as ts.RegularExpressionLiteral).text;
          const slash = text.lastIndexOf("/");
          found.push({ file, line: lineOf(child), name: text.length > 70 ? `${text.slice(0, 67)}...` : text, re: new RegExp(text.slice(1, slash), text.slice(slash + 1)) });
        } else if (ts.isNewExpression(child) && ts.isIdentifier(child.expression) && child.expression.text === "RegExp") {
          const list = inlineRegistered[file];
          if (list?.length) list.forEach((re, index) => found.push({ file, line: lineOf(child), name: `built pattern ${index + 1}: /${re.source.slice(0, 50)}/`, re }));
          else unregistered.push(`${file}:${lineOf(child)} (a new RegExp no list registers)`);
        } else if (ts.isIdentifier(child)) {
          const name = child.text;
          if (functions.has(name) && functions.get(name) !== node) todo.push(functions.get(name)!);
          else if (constants.has(name) && !seenConstants.has(name)) {
            seenConstants.add(name);
            const declaration = constants.get(name)!;
            const init = declaration.initializer;
            if (init && ts.isNewExpression(init) && ts.isIdentifier(init.expression) && init.expression.text === "RegExp") {
              if (registered[name]) found.push({ file, line: lineOf(declaration), name, re: registered[name]! });
              else unregistered.push(`${file}:${lineOf(declaration)} ${name}`);
            } else if (init) todo.push(init);
          }
        }
        ts.forEachChild(child, walk);
      };
      walk(node);
    }
  };
  collect("proposal-blocks.ts", ["splitProposalBlocks", "readableEnd", "lastLineBreak", "stripTrailingOpeners", "trimEndOf"]);
  collect("approval.ts", ["ReplyStreamFilter", "assistantPartText"]);
  collect("gateway-notes.ts", ["stripGatewayNotes"]);
  const unique = new Map<string, Pattern>();
  for (const pattern of found) unique.set(`${pattern.file}:${pattern.line}:${pattern.re.source}:${pattern.re.flags}`, pattern);
  return { patterns: [...unique.values()], unregistered };
}

const cpu = () => {
  const usage = process.threadCpuUsage();
  return (usage.user + usage.system) / 1000;
};
function run(re: RegExp, text: string): void {
  if (re.global || re.sticky) {
    let count = 0;
    for (const _ of text.matchAll(new RegExp(re.source, re.flags.includes("g") ? re.flags : `${re.flags}g`))) if (++count > 1e6) break;
  } else re.test(text);
}
/** CPU milliseconds, the best of three. */
export function time(re: RegExp, text: string): number {
  let best = Infinity;
  for (let attempt = 0; attempt < 3; attempt += 1) {
    const start = cpu();
    run(re, text);
    best = Math.min(best, cpu() - start);
  }
  return best;
}

/** The adversarial inputs for a pattern, each a function of the size. */
export function adversarialInputs(re: RegExp): Array<[string, (size: number) => string]> {
  const characters = new Set<string>([" ", "\t", ">", "`", "~", "[", "{", "-", "#", "\n", "\r", "a", "1", ".", "|", "\\", "("]);
  for (const char of re.source.replace(/\\[rnt]/g, (escape) => ({ "\\r": "\r", "\\n": "\n", "\\t": "\t" })[escape]!)) if (/[^\w]/.test(char) && char.charCodeAt(0) < 127) characters.add(char);
  const list = [...characters];
  const inputs: Array<[string, (size: number) => string]> = [];
  for (const char of list) inputs.push([`a run of ${JSON.stringify(char)}`, (size) => `${char.repeat(size)}\u0001`]);
  for (const a of list) for (const b of list) if (a !== b) inputs.push([`a run of ${JSON.stringify(a + b)}`, (size) => `${(a + b).repeat(size / 2)}\u0001`]);
  for (const depth of [30, 60, 120]) {
    const lines = (marker: string) => (size: number) => Array.from({ length: Math.max(1, Math.floor(size / (depth * 2 + 5))) }, () => `${marker.repeat(depth)}deep`).join("\n");
    inputs.push([`"> " quotes ${depth} deep`, lines("> ")]);
    inputs.push([`">\\t" quotes ${depth} deep`, lines(">\t")]);
    inputs.push([`" >" quotes ${depth} deep`, lines(" >")]);
  }
  // Runs of whole tokens a pattern can repeat as a group, then a word (#416 review: `(?:opener)+$` restarted at
  // every opener of a run and was quadratic, which no run of one or two characters shows).
  for (const token of ["```mindstone-memory-proposal", "~~~ js mindstone-persona-proposal", " ```mindstone-skill-proposal {", "```mindstone-memory-proposal ", "> ", "- ", "1. ", "```", "``` x", "mindstone-memory-proposal"]) {
    inputs.push([`a run of ${JSON.stringify(token)}, then a word`, (size) => `${token.repeat(Math.max(1, Math.ceil(size / token.length)))} x`]);
  }
  inputs.push(["spaces, then a proposal opener", (size) => `${" ".repeat(size)}\`\`\`mindstone-persona-proposal`]);
  inputs.push(["backticks, then most of a name", (size) => `${"`".repeat(size)}mindstone-persona-x`]);
  return inputs;
}

/** A pattern's slowest input at `size` and `2 * size`, and its worst doubling ratio (where the time is measurable). */
export function measure(re: RegExp, size: number): { exponential?: string; slowest: { input: string; small: number; large: number }; ratio: { input: string; value: number } } {
  // A spaced quote at depths 16, 18 and 20 on one line: growing more than 3 times for every two levels is exponential.
  const depths = [16, 18, 20].map((depth) => time(re, `${"> ".repeat(depth)}deep`));
  if (depths[2]! > 1 && depths[2]! / Math.max(depths[1]!, 0.01) > 3 && depths[1]! / Math.max(depths[0]!, 0.01) > 3) {
    return { exponential: `"> " x 16 / 18 / 20 on one line took ${depths.map((value) => value.toFixed(2)).join(" / ")} ms`, slowest: { input: "", small: 0, large: Infinity }, ratio: { input: "", value: Infinity } };
  }
  let slowest = { input: "", small: 0, large: 0 };
  let ratio = { input: "", value: 0 };
  for (const [input, make] of adversarialInputs(re)) {
    const small = time(re, make(size));
    const large = time(re, make(2 * size));
    if (large > slowest.large) slowest = { input, small, large };
    // Below a millisecond the ratio is noise (a pattern with a match at every position allocates, and a garbage
    // collection lands in one run or the other); a quadratic pattern takes tens of milliseconds at these sizes.
    if (large >= 1 && large / Math.max(small, 0.25) > ratio.value) ratio = { input, value: large / Math.max(small, 0.25) };
  }
  return { slowest, ratio };
}
