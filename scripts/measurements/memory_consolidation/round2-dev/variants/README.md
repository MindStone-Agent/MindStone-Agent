# Variant runs on the DEV sets (#199 part 2)

Each record here is one pass of a variant (`scripts/consolidation-variants.mjs`) on one of the four DEV sets, written by `probe-decision.mjs --set <DEV set> --variant <slot> --record scripts/measurements/memory_consolidation/round2-dev/variants`: numbers only, named for the set, the digest and the variant's Definition hash. `probe-decision.mjs --select-variant` reads them. A variant's run records only into this folder itself, and any other run is refused a `--record` of this folder.
