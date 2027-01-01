# Implicit learning measurement records

The records behind the `implicit_learning` entry in `packages/mindstone-core/src/decision/measured-digests.ts`
(#317): memory_decision v3 (Definition hash `e28572eddda8…`) on nimble:latest (digest `6aa3fde96874…`), measured at
commit `f4986d0b`, each set twice.

Numbers only. Each file is one pass, as `node scripts/probe-decision.mjs --record` writes it: the model, its digest,
the commit and dirty flag, when the pass started, the set's path, sha256 and cases-only hash (`casesSha256`, from
`scripts/probe-set-hash.mjs`), the Definition, every band the Definition reads, and each case's answers (value and probability). No case text.

## How they were made

The runs were scored before `--record` existed, so these records were rebuilt from the scored runs' own `--log` files
with `--from-log`, with no model call. The log carries no bands, so a record's bands come from the Definition at the
record's commit. The replay checks that before it writes anything:

- the Definition's hash equals the log's;
- the checkout is a clean git tree;
- `packages/mindstone-core/src/memory/learning.ts` (which holds the bands) is the same as at the logged commit;
- every logged answer's `certain` flag follows from its probability and band;
- every case's logged kept kinds follow from its answers.
- the set file is the one the run read (its sha256 the log's), and the record's `casesSha256` is computed from it. A
  set the log names is read only from `scripts/probe-sets` in the checkout, once, from the real path that was checked;
  a set kept elsewhere is given with `--set`.
- every pass was run in a clean git tree (its header's dirty flag is false).

Every file the replay reads is capped (the log at 64 MiB, a set at 4 MiB), and a refusal names the file and why, never
what it holds. One mismatch refuses the whole replay, and so does a record already in `--record` (nothing is overwritten), so rebuild into an empty folder and compare.

## The two groups

- **dev:** `scripts/probe-sets/learning.json` (sha256 `e76a22b5…`, 48 cases), keyed by case id.
  Files `probe-sets-learning-6aa3fde96874-e28572eddda8-run{1,2}.json`.
- **heldout:** a held-out set kept off the repository (`learning-heldout.json`, sha256
  `98e58b4e0e7aa230fffc19e7fc2add0cd48a12571a7857e5a28dad458ed96a9d`, cases sha256
  `3560d8184d7dbc35f35d9977f19bb64fee38dd61643cd3c8f22cfef9bcbad017`, 33 cases), keyed by each case's 0-based place in
  that file's `cases` array, so its case ids aren't published. Anyone holding the file can rebuild the records byte for
  byte (`--from-log <log> --record <dir> --record-keys index --set learning-heldout.json`). Files
  `learning-heldout-6aa3fde96874-e28572eddda8-run{1,2}.json`.

## What the counts mean

The entry carries each group's bar from the first pass (the second was identical on both sets). nimble is supported by
the learning support rule: no line of the bar is worse than the wording it replaced on either set, and nothing leaked on
the conversation-only, nothing and quoted lines. It doesn't pass every line, so learning stays off by default.
