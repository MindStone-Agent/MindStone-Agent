# The use check's answer records (#199 part 1)

Numbers only: each file is one run of `scripts/probe-decision.mjs --definition experiential-weighting --record`, with
the model's digest, the commit, the set's path and sha256, the Definition's hash, and each case's answers (value and
probability). No case text.

- `calibration-sets-experiential-weighting-<digest>-<definition>-run{1,2}.json`: the calibration set, two runs on each
  digest measured (tev1 `7954dce22bc6`, nimble `6aa3fde96874`). The `depended` band is chosen from these four by
  `chooseDependedBand` (`scripts/probe-score.mjs`), and the smoke recomputes it.
- `probe-sets-experiential-weighting-<digest>-<definition>-run{1,2}.json` and
  `probe-sets-experiential-weighting-search-<digest>-<definition>-run{1,2}.json`: the acceptance sets, two runs each.
  tev1's are the records its entry in `packages/mindstone-core/src/decision/measured-digests.ts` names, and the smoke
  re-reads them against the bar. nimble's 4 acceptance records are kept as the evidence behind its unsupported status:
  it failed the no-false-use line in both groups, so it has no entry.
