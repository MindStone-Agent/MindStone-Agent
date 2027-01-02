# Memory consolidation measurements (#199 part 2)

The records at the top of this folder are the first measurement's: calibration and acceptance runs of tev1 and nimble on each set, numbers only. Their `set.path` names the sets where they stood then (`scripts/probe-sets/` and `scripts/calibration-sets/`). Those four sets have since moved byte for byte to `scripts/dev-sets/memory-consolidation/` (`acceptance/` and `calibration/`) as the DEV sets; each record matches its set by `set.sha256`, which is unchanged.

`round2/` holds the next measurement's calibration records, the acceptance and held-out records, and each measured run's attempt marker (kind `memory-consolidation-attempt`: the Definition, the set's sha256, the digest and the UTC start; no case data). See `docs/refactor/MEMORY_STRATEGY.md`, "A measured run".

`round2-dev/variants/` holds the variants' runs on the DEV sets (`probe-decision.mjs --set <DEV set> --variant <slot> --record scripts/measurements/memory_consolidation/round2-dev/variants`), numbers only; `--select-variant` reads them. A variant's run records only into `round2-dev/variants` itself, and any other run is refused a `--record` of that folder.
