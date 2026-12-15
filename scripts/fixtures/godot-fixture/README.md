# Godot fixture

A small Godot 4.8 project for trying the `godot` skill and the sandbox's Godot. It has a player, three collectibles and one passing test. It has no image or audio files: every shape is a colored rectangle, so there is no asset licence to track.

Copy this folder anywhere, `git init` and commit it, and work in the copy. Do not work in place.

## What is in it

- `scenes/main.tscn` is the main scene. Its root is `Main` (`scripts/main.gd`), with a `Player` and a `Collectibles` node that holds three `Collectible` instances.
- `scripts/collectible.gd` defines `class_name Collectible` with `signal collected` and `collect()`. A body entering it calls `collect()` and frees it.
- `scripts/main.gd` defines `class_name Main`. It has no score yet.
- `tests/test_collectible.gd` is the one test (GUT).
- `addons/gut/` is GUT 9.7.1, vendored. See `THIRD_PARTY.md`.
- Every `.gd` file has a `.gd.uid` file the engine wrote. Commit both. Never write one by hand.

The node layout is stable on purpose: a test can find the collectibles with `main.find_children("*", "Collectible", true, false)` and emit `collected` on each.

## Commands

Run all of them in the project folder, always headless.

```
godot --headless --path . --import
godot --headless --path . --quit
godot --headless --path . -s addons/gut/gut_cmdln.gd -gexit -gdisable_colors
```

A fresh clone has no `.godot/` folder (it is gitignored). GUT does not run without one: it prints `Some GUT class_names have not been imported`, runs no tests and still exits 0. Run the import first. Run it again after adding or renaming a script that has a `class_name`.

On a host with Java, Godot's first editor start can run Java's `keytool` when `JAVA_HOME` is set, and a crash there writes an `hs_err_pid*.log` into the project folder. Unset `JAVA_HOME` for the first run.

The exit code is not the verdict. Godot exits 0 on a parse error, and GUT exits 0 when it ran no tests. A good run shows `Tests` equal to `Passing Tests`, the test's name, `All tests passed`, and no line starting `SCRIPT ERROR` or `ERROR:`.

`--quit` only loads what the main scene loads, so a parse error in `scripts/main.gd` or `scripts/collectible.gd` shows there, and one in `tests/` shows only in the GUT run.

## How the engine files were made

With the official Godot 4.8 stable binary:

```
godot --headless --path . --import
```

That wrote the four `.gd.uid` files and re-saved 13 of GUT's `.import` files in the 4.8 format. A second import from a fresh `.godot/` changes nothing, and starting the editor headless (`--headless --editor --quit`) changes nothing either.

## Licence

The fixture's own files are part of MindStone Agent. GUT is MIT, by Tom "Butch" Wesley; its licence is `addons/gut/LICENSE.md`.
