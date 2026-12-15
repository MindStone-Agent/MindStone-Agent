# Third-party code in this fixture

## GUT (Godot Unit Test)

- Where: `addons/gut/`
- Version: 9.7.1 (release `v9.7.1`, 2026-07-10)
- Source: https://github.com/bitwes/Gut, tag commit `aeb5d4f3f7f0a6c9b5e178876d6c99b791fda605`
- Archive: https://github.com/bitwes/Gut/archive/refs/tags/v9.7.1.tar.gz, SHA-256 `6da99c4e9228d9bec3fb4bd1730a487770a989f0f511dac82a2897a964613385`
- Licence: MIT, Copyright (c) 2018 Tom "Butch" Wesley. The licence is kept in `addons/gut/LICENSE.md`.

The 259 files of `addons/gut/` are the archive's, unmodified, with one difference. Godot 4.8's import re-saved 13 of the 26 `*.import` files (it adds `compress/high_quality_mode`, `mipmaps/preserve_alpha_test_coverage` and `mipmaps/alpha_test_threshold`). They are committed in that form so a fresh import changes nothing. Their hashes are recorded in `scripts/fixtures/godot-gut-9.7.1.sha256`, and `scripts/smoke-godot-fixture.sh` checks every file against it.

Godot version support: GUT 9.7.1 declares 4.7.999 as its top supported Godot version (`addons/gut/versions.json`). GUT has no release for Godot 4.8. This fixture was run on Godot 4.8 stable: the import, the `--quit` load check and the GUT run were clean and the one test passed. `GUT 0.0.0 ... is now available` printed at the end of a run is GUT's update check not knowing 4.8; it is harmless.
