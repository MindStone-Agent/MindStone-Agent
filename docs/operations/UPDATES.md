# Releases and update checks

## Releases

MindStone-Agent and the MindStone Console each publish versioned GitHub releases:
- [MindStone-Agent releases](https://github.com/MindStone-Agent/MindStone-Agent/releases)
- [MindStone Console releases](https://github.com/MindStone-Agent/mindstone-console/releases)

Every release:
- has a section in its repository's `CHANGELOG.md`;
- names the version of the other half it was tested with (the stack journey ran on that pair);
- opens its section, which is also its release note, with **What's new for you**: a short list in plain language of what an Admin gets (no issue numbers or file names), before the technical entries;
- is a pre-release while the project is in beta.

To install a release pair, pass both tags:

```bash
install-stack.sh --ref v0.2.0-beta --console-ref v0.1.0-beta
```

The installer pins each ref to the commit it installs (#461): `.env` keeps the commit as `MINDSTONE_REF` and `CONSOLE_REF`, and the ref as you gave it as `MINDSTONE_REF_NAME` and `CONSOLE_REF_NAME`. A tag or branch is looked up with `git ls-remote` on GitHub, both refs before anything is written, so one that isn't there stops the install before anything changes. A full Console commit can't be looked up that way; the clone checks it, and MindStone-Agent's ref is written to `.env` only once the clone has worked. Give a release tag, a branch or a full 40-character commit: a short commit or a `refs/...` name isn't found. A run that stops later (a download or the image build failing) can leave `.env` naming the release that run was installing; run the same command again. Running the installer again with no `--ref` uses the saved name: the ref you last gave it, or the commit the host updater last installed. So an install made from a release stays at that release's commit, and one made from a branch (`main`) moves to the branch's newest commit until an update from the Console pins it to a release. An install built from a local checkout (`--source`) ignores its ref, so it isn't looked up.

This install's version is the root `package.json`'s `version`. The gateway's `/health` and `/status` report it as `version`.

## Update checks

The gateway checks whether a newer MindStone-Agent release is published:
- **What it asks:** GitHub's releases API (`https://api.github.com/repos/<repo>/releases`).
- **When:** two minutes after it starts, then every 24 hours.
- **Which releases count:** drafts are ignored; pre-releases count.
- **What it keeps:** the answer, in `<dataDir>/admin/updates.json`. A failed check keeps the last good answer and records why it failed.

The check only reads. It downloads and installs nothing, and it sends nothing but the request itself (its user agent names the gateway's version).

The release notes are passed on as the releases API gave them: Markdown, up to 20,000 characters. A client that shows them must treat them as untrusted text. Only a release link to a `https://github.com/` page is passed on.

Settings (`updates` in the gateway config):

| Key | Default | Meaning |
|---|---|---|
| `check` | `true` | `false` turns checks off completely: no request is made, and "Check now" is refused. Use it so the install doesn't check for releases on its own. It doesn't make an install air-gapped: installing and updating still need the internet, for container base images and packages, and for the release itself unless you install from local checkouts. Anything set but `true` (such as `"false"`) counts as off, and so does an `updates` that isn't an object (`"updates": false`). A missing or unreadable config file counts as off too. While checks are off the gateway still re-reads its config on its timer, so turning checks back on needs no restart; it takes effect at the next tick (up to `intervalHours`, or 24 hours when the section isn't an object or the config couldn't be read). Restart the gateway for it to take effect at once. |
| `intervalHours` | `24` | Hours between checks, from 1 to 168. |
| `repo` | `MindStone-Agent/MindStone-Agent` | The repository whose releases are checked (`owner/name`). |

For example, to turn checks off:

```json
{ "updates": { "check": false } }
```

### Admin API

Both endpoints are admin-only, behind the same credential and role as the rest of `/admin`.

- `GET /admin/updates` answers with:
  - `current.version`: this install;
  - `check`: the settings;
  - `checkedAt`;
  - `latest`: `version`, `tag`, `url`, `publishedAt`, `prerelease`, the release `notes`, and `consoleVersion` (the Console version the notes name);
  - `updateAvailable`: true when `latest` is newer than this install;
  - `error`;
  - `installer`: `sh` or `ps1`, the installer that made the install (#357), absent when unknown.
- `POST /admin/updates/check` checks now and answers the same, and it is audited (`updates_checked`). With `check` false it answers `409`, and that refusal is audited.

**Which installer made the install (#357).** `install-stack.sh` and `install-stack.ps1` each write `MINDSTONE_INSTALLER` (`sh` or `ps1`) to the stack's `.env`, and compose passes it to the gateway, which reports it as `installer` in `GET /admin/updates`. Without the host updater, the Console's Updates card shows that installer's command for the newer release, fetching the installer at the release's own tag as it is run: `curl -fsSL https://raw.githubusercontent.com/<repo>/<tag>/install-stack.sh | bash -s -- --ref <tag> --console-ref <Console tag>` on macOS and Linux, and `& ([scriptblock]::Create((irm https://raw.githubusercontent.com/<repo>/<tag>/install-stack.ps1))) -Ref <tag> -ConsoleRef <Console tag>` on Windows (`<repo>` is the one the gateway checks for releases; `--console-ref` / `-ConsoleRef` is there only when the release notes name a Console version). An install built from local checkouts (`--source`/`--console-source`, `-Source`/`-ConsoleSource`, or a single repository with the Console in `console/`) is reported with `localSource` (#375: the installers write `MINDSTONE_LOCAL_SOURCE` to `.env` as `both`, `msa`, `console` or `0`, and compose passes it in). A half built from a checkout ignores its ref, and a half from GitHub keeps the ref saved in `.env` unless one is given, so the card gives each layout its own command, after you pull the new release into the checkout (git pull, or check out the tag): `both` (two checkouts, or one repository with the Console in `console/`) runs the installer again from the MindStone-Agent checkout with no ref (`./install-stack.sh`, or `powershell -ExecutionPolicy Bypass -File .\install-stack.ps1`); `msa` adds the Console's release (`--console-ref`/`-ConsoleRef v<version>`), since the Console is cloned at it; `console` runs the release command with `--ref`/`-Ref` only. It shows no **Update to** button: the host updater doesn't update such an install. An install made before this change reports no `localSource` until its installer runs again. For a stack started another way (no `MINDSTONE_INSTALLER`), it points at the README's update steps instead of a command. An install made before this change has no `MINDSTONE_INSTALLER` until the installer runs again.

## Updating from the Console (host updater)

An Admin can install a newer release from the Console's MindStone settings > Updates. **The host updater is on by default** (#453): `install-stack.sh` installs it on macOS and Linux unless you run it with `--without-updater`. **It never acts on its own: it only applies an Admin's request from the Console.**

- **Turning it off:** run the installer with `--without-updater`. The choice is remembered (`MINDSTONE_UPDATER_CHOSEN=off` in `.env`), and so is `--with-updater` (`on`), so a later run keeps it. `MINDSTONE_UPDATER` says what is in effect: `on`, `off` or `unavailable`.
- **Upgrading an install made by 0.3.6-beta or earlier:** an install whose installer left the updater off without you choosing (`MINDSTONE_UPDATER=off`, or no `MINDSTONE_UPDATER` at all from the oldest installers, and no choice recorded) counts as never having chosen. **Upgrading turns on the host updater, which only acts when an Admin presses Update. To keep it off, run the installer with `--without-updater`.** The installer's summary says so when it happens.
- **Where it can't run:** without `python3`, launchd (macOS) or a systemd user session (Linux), an explicit `--with-updater` fails. Otherwise an updater that is already on is left exactly as it was (the run may come from a shell without that user's session, such as `su` or cron), and the summary says it couldn't check it. One that wasn't on is `unavailable`: the installer installs the stack without it, says why, and records no choice, so a later run tries again. A launchd job that is already loaded with the same plist is left alone. If launchd or systemd won't load it (an install over SSH with no GUI session, say), an updater that was on is left as it was (a launchd job this run unloaded to load a changed plist loads again at the user's next login, and the summary says so), and one that wasn't is `unavailable`, its plist or units taken out and the gateway told. Only an explicit `--with-updater` on that run fails, after putting `MINDSTONE_UPDATER` right (left as it was if it was on, otherwise `unavailable`, its plist or units taken out; the choice stays `on`): after the stack is up, before the admin account and the summary, so running the installer again once it can load (or without the flag) finishes the install. An install built from local checkouts (`--source`, `--console-source`) has it off unless you choose it, because the updater doesn't update such an install.
- **The release checks are separate:** `updates.check: false` (gateway config) stops the gateway checking for releases on its own. It doesn't remove the updater.

It installs a small script, `<dir>/updater/mindstone-updater.sh`, that runs every minute as your user:
- **macOS:** a launchd agent (`~/Library/LaunchAgents/com.mindstone.mindstone-updater-<project>.plist`).
- **Linux:** a systemd user timer (`mindstone-updater-<project>.timer`). A user timer runs only while that user is logged in, unless lingering is on. The installer turns lingering on for the install user when it can without a password (`loginctl enable-linger`), and the summary says so, because it changes how that user's services run after logout (`loginctl disable-linger <user>` undoes it). It does this once per user: `~/.config/mindstone/linger-set` (under `$XDG_CONFIG_HOME` when that is set) records it, and if lingering is turned off later, no installer run turns it on again, in any install folder. When it can't, the summary says **Update now** works only while that user is logged in, and gives the command (`sudo loginctl enable-linger <user>`). The Console's Updates card gives the same warning.

It needs `python3`, `curl` and `docker` on the host. `install-stack.sh --without-updater` (or `--uninstall`) removes it. Windows (`install-stack.ps1`) has no updater yet ([#357](https://github.com/MindStone-Agent/MindStone-Agent/issues/357)): `-WithUpdater` there says so and installs without it, and the Updates card shows the PowerShell command instead.

**The installer's summary** says which applies: the updater is on (and acts only when an Admin presses Update), it is off by your choice, it isn't installed and why, or it was left as it was because this run couldn't check it. Its update and uninstall commands are the installed release's own installer, pinned to that release, never `main`'s.

### What an update does

1. **The admin asks.** In the Console, the Updates card's **Update to <version>** button, then the confirmation, sends `POST /admin/updates/apply` with the version. That records a request in the gateway's own data folder (`<dataDir>/admin/update-request.json`) and audits it (`update_requested`). The request is refused unless all of these hold:
   - the advanced-settings permission is on;
   - an updater has checked in within 10 minutes;
   - the version is exactly the newer release the last check found;
   - no update is already waiting or under way.

   A waiting request can be withdrawn (`DELETE /admin/updates/request`).
2. **The updater picks it up.** It reads the request with the host's docker and removes it at once, so it never runs twice. It takes only exactly `{version, requestedBy, at}` with a release version, and rejects anything else. As soon as the request is valid, the status says `running` (with the version, who asked and when), before any check that takes time, so from then on the gateway refuses another request (`409`, an update is already under way). What remains is the moment between the request leaving the gateway and that status being written, a fraction of a second.
3. **It refuses during the cooldown.** No new attempt runs within `COOLDOWN_MINUTES` (30) of the last one that reached the backup (step 5). A request refused or failed before that changed nothing, so it starts no cooldown. One that reached GitHub's API starts a short pause instead (a refusal for the cooldown or the pause itself, and a source install's failure, ask GitHub nothing and start none) (`REFUSED_PAUSE_MINUTES`, 5): each run asks GitHub's API, which allows this machine 60 requests an hour, shared with the gateway's update check, so a request repeated every minute is held to one run per pause. A request in the pause is refused ("ask again in a few minutes") without asking GitHub anything. Only one update runs at a time.
   **It installs only a newer version.** It never downgrades, and never reinstalls the same version, whatever the request says. It reads the installed version from the host's own state, not from the gateway: the commit `.env` pins (`MINDSTONE_REF`), whose root `package.json` in `MindStone-Agent/MindStone-Agent` gives the version. An install whose `.env` names a release tag instead (`v0.3.4-beta`, written by an installer from before #461) has the tag resolved to its commit in that same repository first. It then compares the two by semantic version, pre-releases included (`0.2.0` is newer than `0.2.0-beta`, and `0.2.0-alpha` is older). Anything not strictly newer ends `refused` ("… is not newer than the installed …"). If the installed version can't be read (`.env` names a branch such as `main` rather than a release, the tag can't be looked up, or the commit has no `package.json` with a semantic version), the request is refused too, never guessed, and the reason says to run the install command once with a release (`--ref v<version>`). The rollback in step 7 is the updater's own step, so it isn't subject to this check.
4. **It resolves the release by commit.** It uses only `MindStone-Agent/MindStone-Agent` and `MindStone-Agent/mindstone-console`, the repositories `install-stack.sh` builds from, never anything from the request. It checks two releases:
   - `v<version>` must be a published release, not a draft, and is resolved to its commit;
   - the MindStone Console release its notes name is checked and resolved the same way.

   The install then uses those two commits, so a tag moved later can't change what was installed.
5. **It backs up first.** Into `<dir>/backups/<time>/` (mode 700) it copies `.env`, `gateway.env`, `console.env`, `search.env`, `compose.yml`, `compose.override.yml`, `librechat.yaml` and `updater.conf`, plus the gateway's data volumes (`gateway-runtime`, `pi-agent`) as tar files, and **the Console's database** as `mongodb.archive.gz` (`mongodump --archive --gzip` inside the `mongodb` container, #453). An update never runs without the database backup: if `mongodump` is missing, fails, or writes nothing, the update stops before anything changes, and the unfinished backup is taken out again. **Only the newest 5 backups are kept** (`BACKUP_KEEP` in `updater.conf`); a folder that holds only a stopped run's log goes after 7 days. To restore the database from a backup (the stack running):

   ```bash
   cd <dir> && docker compose exec -T mongodb mongorestore --archive --gzip --drop < backups/<time>/mongodb.archive.gz
   ```
6. **It installs and checks health.** It runs that release's own `install-stack.sh` with both commits, then waits up to `HEALTH_TIMEOUT_SECONDS` (600) for the gateway's `/health` and the Console's login page.
7. **It rolls back on failure.** If the install fails or the health check doesn't pass, it runs the previous version's installer with the previous refs (from `.env`) and checks again.

   The rollback reinstalls the previous version's code. It doesn't restore the backed-up files or volumes. If the new version changed the gateway's data in a way the old one can't read, the rollback can end `rollback_failed`; restore the backup by hand then (the status names its folder).

It writes its status to `<dir>/data/update-status/status.json`. The states are `running`, `succeeded`, `rolling_back`, `rolled_back`, `rollback_failed`, `failed`, `refused` and `rejected`.
- **Backup and log:** a status from an update that started (`running` onwards) names the backup folder and the log. `failed`, `refused` and `rejected` before that carry only the reason.
- **Heartbeat:** the updater writes `updater.json` every run, and once a minute while an update runs, so the gateway never takes a long update for a silent updater.
- **Interruptions:** a run that died (a reboot, a kill) leaves `running`. The next run marks it `failed`, so the Console can ask again.
- **History:** every outcome is appended to `history.jsonl` in the same folder.
- **An install by hand:** `install-stack.sh` run by hand clears a finished status (a refusal, a failure, an update) and the 5-minute pause after a refusal, since the stack is then what that run installed, so the Updates card shows no stale line. It leaves the 30-minute cooldown after an attempt in place. The updater takes its lock for a moment every minute; if the run by hand ends just then (or a run that died left its lock: the next run takes it over at once when no process has that run's id or the machine has restarted since; if another of your processes has since taken its id, or the lock was left by an updater from before #453, after six hours, counted from when that run last touched the lock), the old line stays until the next update request, or until the installer is run again. A run under way is left alone, nothing is touched while the updater holds its lock, and the history is kept.

An install built from local checkouts (`--source`, `--console-source`) isn't updated by the updater (`failed`, with the reason). Update it with `install-stack.sh`.

That folder is mounted read-only into the gateway, so the gateway can show the status and can't write it. `GET /admin/updates` includes it as `updater`: `installed`, `lastSeen`, `status` (known fields only) and `pending`.

The rollback goes back to the commits in `.env`, which the installer pins, so it is exact. An install made by an installer from before #461 with a branch (`--ref main`) has the branch's name there instead, and the updater refuses it until the install command is run once with a release.

### An install made before #461: one step, once

On an install made by an installer from before #461 (0.3.5-beta and earlier), with a release tag (`--ref v<version>`) or with none (`main`), the **Update to** button is refused, with "the installed version can't be determined (.env pins no commit)". The host updater on that machine is the copy that installer put there, and it can't update itself, so the fix reaches it only through the installer. Run the install command for the newest release once, with `--with-updater` (and your `--dir`, if you used one):

```bash
curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/v<version>/install-stack.sh | bash -s -- --ref v<version> --console-ref v<Console version> --with-updater
```

`<version>` is the newest MindStone-Agent release and `<Console version>` the MindStone Console version its release notes name; the Console's Updates card shows both. The command keeps your secrets and data, as any re-run does, installs that release, pins both refs to their commits, puts that release's updater in place, and clears the old refusal from the Updates card. From then on, the **Update to** button installs newer releases. If you pressed **Update to** in the 30 minutes before, the old updater's cooldown from that press still holds for the rest of the 30 minutes. A self-refreshing updater, so a later fix like this needs no step by hand, is [#463](https://github.com/MindStone-Agent/MindStone-Agent/issues/463).

The updater's settings (`<dir>/updater/updater.conf`, `KEY=VALUE`):

| Key | Default | Meaning |
|---|---|---|
| `COOLDOWN_MINUTES` | `30` | Minutes after an attempt before another is taken. |
| `HEALTH_TIMEOUT_SECONDS` | `600` | How long the new version has to come up (at most 3600). |
| `REFUSED_PAUSE_MINUTES` | `5` | Minutes after a refused or early-failed request before another is taken. |
| `BACKUP_KEEP` | `5` | How many backups are kept, the newest first (at least 1). |

## Coming

- **Windows:** a host updater (a scheduled task) for `install-stack.ps1` (#357). Until then, a Windows install updates by running the installer again (see the README's A6).
