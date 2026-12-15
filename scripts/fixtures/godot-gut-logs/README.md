Godot 4.8 stable and GUT 9.7.1 output, captured from runs on the fixture with the official macOS arm64 build. Two edits
were made to the captured text: the user's app-data path (a macOS run prints `.../Library/Application Support/Godot/app_userdata/...`)
was replaced with a Linux-style placeholder (`/home/sandbox/.local/share/godot/app_userdata/...`), and `parse-main-import.log` keeps only
the first line and the error lines of the import (the progress lines are dropped). scripts/smoke-godot-fixture.sh runs the verdict
functions of scripts/lib/godot-checks.sh against them: `good.log` must pass, the others must fail. Notes on what each shows:

- `good.log`: a real pass.
- `no-import.log`: a fresh clone, no import. GUT prints the class_names error, runs nothing, and the process exits 0.
- `failing-test.log`: a failing assertion (the process exits 1; the summary has `Passing Tests none`).
- `parse-main-import.log`, `parse-main-quit.log`: a parse error in `scripts/main.gd`. Both processes exit 0.
- `parse-test-quit.log`: a parse error only in `tests/`. `--quit` prints nothing wrong.
- `parse-test-gut.log`: the same error in a GUT run: it prints `SCRIPT ERROR`, then `All tests passed!`, and exits 0.
