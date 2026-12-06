# Releases and update checks

## Releases

MindStone-Agent and the MindStone Console each publish versioned GitHub releases:
- [MindStone-Agent releases](https://github.com/MindStone-Agent/MindStone-Agent/releases)
- [MindStone Console releases](https://github.com/MindStone-Agent/mindstone-console/releases)

Every release:
- has a section in its repository's `CHANGELOG.md`;
- names the version of the other half it was tested with (the stack journey ran on that pair);
- is a pre-release while the project is in beta.

To install a release pair, pass both tags:

```bash
install-stack.sh --ref v0.2.0-beta --console-ref v0.1.0-beta
```

This install's version is the root `package.json`'s `version`.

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
| `check` | `true` | `false` turns checks off completely: no request is made, and "Check now" is refused. Use it for air-gapped installs. Anything set but `true` (such as `"false"`) counts as off, and so does an `updates` that isn't an object (`"updates": false`). A missing or unreadable config file counts as off too. While checks are off the gateway still re-reads its config on its timer, so turning checks back on needs no restart; it takes effect at the next tick (up to `intervalHours`, or 24 hours when the section isn't an object or the config couldn't be read). Restart the gateway for it to take effect at once. |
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
  - `error`.
- `POST /admin/updates/check` checks now and answers the same, and it is audited (`updates_checked`). With `check` false it answers `409`, and that refusal is audited.

## Not yet

- **Console notice:** an "Update available" notice for admins in the Console.
- **One-click update:** an admin-only update by an opt-in host updater, with a backup, a health check and rollback.
