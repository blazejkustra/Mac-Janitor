<img src="./assets/logo.svg" width="80" />

# Mac Janitor

Mac Janitor clears the leftovers that coding agents and dev tools pile up on your Mac. Running agents in parallel means a git worktree per task, each with its own node_modules and build output, plus Docker images, caches and scratch folders. Mac Janitor finds the finished ones, shows you every item, and skips anything a running process still has open.

<img src="./site/assets/demo-poster.jpg" alt="The Mac Janitor menu-bar panel: 25.6 GB can be freed, with each category as a tile" />

[![Download for macOS](https://img.shields.io/badge/Download_for_macOS-000000?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/blazejkustra/Mac-Janitor/releases/latest/download/MacJanitor.dmg)
[![Visit website](https://img.shields.io/badge/Visit_website-ffffff?style=for-the-badge&logo=safari&logoColor=black)](https://blazejkustra.github.io/Mac-Janitor/)

macOS 13 or later, Apple silicon and Intel.

## Install

Open the DMG, drag Mac Janitor to Applications and open it. The setup window walks through
**Full Disk Access** (so it can look in Desktop, Documents, Downloads and the Trash) and asks whether
to clean on a schedule. Automatic cleaning stays off until you turn it on.

From 1.0.2 on, Mac Janitor updates itself: it checks once a day and asks before installing.

## Use

| | |
|---|---|
| Click the menu-bar icon | See what can be freed, by category |
| Click a category | See every item, with its project, size and reason |
| Pin an item | Keep it for good, along with everything inside it |
| Click **Kept** | See what cleans leave alone, grouped by what keeps it, with what would free each group |
| **Clean** | Remove what is listed, after one confirmation |
| **Esc** | Back to the overview |

Settings hold the schedule, which categories run and how long each waits. Mac Janitor notifies you
when free space drops below 10 GB (at most every 6 hours), and can start a clean as soon as space
runs low instead of at the next hourly check.

## Use with an AI agent

Mac Janitor's CLI lets an agent (Claude Code, T3 Code) review what the rules leave alone: items a
guard kept, booted simulators, big folders no category covers. The agent removes things only through
`janitor remove`, which applies the same guards, salvage and log as a run.

The CLI is the app's own executable:

```sh
"/Applications/Mac Janitor.app/Contents/MacOS/MacJanitor" skips
ln -s "/Applications/Mac Janitor.app/Contents/MacOS/MacJanitor" ~/.local/bin/janitor   # optional
```

| Command | |
|---|---|
| `janitor plan` | what a run would remove, with sizes and reasons |
| `janitor skips` | what a run keeps, grouped by cause with what would free each group, and the processes holding each item |
| `janitor unknown [--min-gb N]` | large folders in the home folder no category covers |
| `janitor inspect <path>` | everything Mac Janitor knows about one path |
| `janitor remove <path> --yes` | remove one item, only if a run would remove it now |
| `janitor remove <path> --uncovered` | remove a path no rule covers, after a confirmation (or `--yes --reason <text>`) and the same holder, pin and checkout guards; it waits in a quarantine for 24 hours before it is deleted |
| `janitor pin <path>` / `unpin <path>` | keep a path for good, or stop keeping it |
| `janitor stop-holders <path> --pid <n>` | stop a stale process holding a path: orphaned, idle for 12 hours, no terminal, no launchd job |
| `janitor help` / `version` | print the usage, also with `--help` after any command, or the version |

Each command but the last takes `--json`. To install the Claude Code skill that walks an agent through a review:

```sh
mkdir -p ~/.claude/skills/mac-janitor
curl -fsSL https://raw.githubusercontent.com/blazejkustra/Mac-Janitor/main/skill/mac-janitor/SKILL.md \
  -o ~/.claude/skills/mac-janitor/SKILL.md
```

`./install/install.sh` offers the same when building from source. Then ask the agent to "free up
disk space" or "check why X was not cleaned".

## What it removes

Things a build, an install or a download makes again, once they have sat unused: old worktrees,
their node_modules, build output in idle projects, unused caches, test and browser leftovers in temp
folders, Docker images, Android emulators, agent scratch folders and old items in the Trash. Large forgotten files go to the Trash, and only when
you pick them.

## What it never removes

Anything a running app has open, anything a LaunchAgent points to, anything you pin, unpushed
commits, or your documents, photos and music. Uncommitted changes in a worktree are saved to a patch
first.

<details>
<summary>Every rule in detail</summary>

### What it removes

| What | When |
|---|---|
| `node_modules` in worktrees | the worktree is untouched for 3 days |
| A worktree, whole | merged into main with nothing left to push (and idle 1 day), or its PR is open and it is untouched for 3 days, or it is untouched for 14 days |
| Docker images | no container uses them and they arrived locally over 7 days ago |
| Android emulators (AVDs) | unused for 7 days |
| iOS simulator devices | shut down, and unused for 7 days (`lastUsedAt` from `simctl`) or their runtime is gone; deleted with `xcrun simctl delete` |
| Agent scratch folders: Claude Code sessions (`/private/tmp/claude-<uid>/<project>/<session>`) and each folder in `scratchRoots` (T3 Code threads in `~/.t3/scratch`) | untouched for 3 days, and no unarchived T3 thread works in it |
| Inside a live scratch session over 10 GB (`scratchSessionBudgetGB`): folders in its `scratchpad` (or in the thread folder) | untouched for 6 hours (`scratchSubfolderIdleHours`), oldest first until the session fits; in a git checkout only its build output goes |
| Android system images | no AVD uses them and no emulator read them for 7 days |
| Build output, each beside the file that shows what made it: `node_modules`, `.next`, `.nuxt`, `.svelte-kit`, `.turbo`, `.parcel-cache`, `.angular` (`package.json`); `Pods` (`Podfile`); Gradle `build`, `.gradle`, `.cxx`; Xcode `build` (a project); SwiftPM `.build`; Cargo, Maven and sbt `target`, `.bloop`, `.metals`; CMake `build`, `out`, `cmake-build-*` (`CMakeLists.txt`); Meson `build`, `builddir`; Python `.venv`, `venv`, `.tox`, `.nox`, `.mypy_cache` (`pyproject.toml`, `requirements.txt`, `setup.py`, `setup.cfg`, `Pipfile`); .NET `bin`, `obj` (`*.csproj`, `*.fsproj`, `*.vbproj`); Elixir and Erlang `_build`, Mix `deps`; Haskell `.stack-work`, `dist-newstyle`; Zig `.zig-cache`, `zig-cache`, `zig-out`; Dart and Flutter `.dart_tool`, `build` (`pubspec.yaml`); Elm `elm-stuff` | it sits in a git checkout outside hidden folders (the folders in `projectRoots`, `~/.t3/projects` by default, are searched though hidden), git ignores everything in it, and neither it nor that checkout changed for 5 days |
| Xcode DerivedData anywhere those searches reach, such as a `-derivedDataPath` folder, found by the `info.plist` Xcode writes in it: its `Build`, `Index.noindex`, `ModuleCache.noindex` and other folders Xcode makes again (logs and test results stay) | nothing in it written and Xcode did not open it for 5 days, and no running `xcodebuild` builds into it |
| Cache entries: each entry in `~/Library/Caches`, Xcode DerivedData and DeviceSupport, CoreSimulator caches, the pnpm store, Gradle caches, `~/.cache`, `~/.npm/_npx`, pub, bun and yarn caches, the `/var/folders` cache folder | nothing in it written or read for 7 days; `com.apple.*` entries are left to macOS |
| A folder in `~/Library/Developer/Xcode/DerivedData` whose project was deleted (the `WorkspacePath` in its `info.plist`) | nothing in it written or read for 24 hours; a project that cannot be read or sits under `/Volumes` does not count as deleted |
| Temp leftovers: entries in `$TMPDIR` (browser profiles such as `cdp*`, `playwright_*` and `com.google.Chrome.*` and test runner folders from 1 MB, anything else from 50 MB), Chromium code-sign clones in `/var/folders/.../X/*.code_sign_clone/`, and `/private/var/tmp/com.apple.CoreSimulator.SimDevice.<UDID>` folders whose simulator is in no device set | nothing in it written or read for 24 hours (a clone: an hour old), and no running process has it open, works in it or names it on its command line; `com.apple.*` entries, sockets and links stay |
| Entries of shared caches some build uses every day: clang and Xcode module caches, CocoaPods pods, SwiftPM repositories and artifacts | that entry unused for 30 days (`sharedCacheIdleDays`) |
| Playwright browsers in `~/Library/Caches/ms-playwright` | no live Playwright install (`.links`) names them, Playwright's own rule, and unused for a day |
| npm, pnpm, uv and Homebrew caches still in use | cleaned once a week by the tool itself (`npm cache verify`, `pnpm store prune`, `uv cache prune`, `brew cleanup --prune=30`), never while that tool runs; the whole cache goes once unused for 7 days |
| Items in the Trash | trashed over 7 days ago |
| Stale large files (over 0.5 GB) in the home folder, outside hidden folders, `~/Library` and packages; disk images and git packs are left alone | untouched (not even read) for 60 days. Only removed when picked in the applet, and then moved to the Trash |

Build output never includes worktree `node_modules`, or those of a repo with worktrees: the
worktree rules own them. Nor anything outside a git checkout or in a hidden folder or package:
editor extensions, tool installs (mise, yarn and bun globals) and SDKs ship `node_modules` that
no build makes again. Build output and large files are found in one walk of the visible home
folder, skipping `~/Library`, the Trash and the cache folders.

No walk enters `~/Music` or `~/Pictures` (media libraries). The Trash, Desktop, Documents and
Downloads take Full Disk Access: add `Mac Janitor.app` under System Settings > Privacy & Security >
Full Disk Access (the setup window opens that pane and shows when the grant lands). Previews, cleans
and scheduled runs all run the app's own executable, so that one entry covers them. Without it a run
skips those folders and reports an issue; it never makes macOS ask. It also leaves alone the caches
of Apple daemons that macOS then closes to it, such as `~/Library/Caches/familycircled`. `build-app.sh` signs the app with
your Apple Development or Developer ID certificate (or `MACJANITOR_SIGN_IDENTITY`), so the grant
survives rebuilds; signed ad hoc, every rebuild is a new app to macOS.

A size is what removing that item alone frees, so a clean frees at least the sum it shows. Blocks
shared with an APFS clone or a hard link outside the item are left out (pnpm clones packages from
its store, so a worktree's `node_modules` often frees far less than `du` or Finder shows), and blocks
shared only inside it count once. The size limits in these rules use the same number, except the one
for large files, which is file length. Docker images show the size Docker reports. Volumes that do
not track clones show allocated bytes. Local Time Machine snapshots hold removed files until macOS
deletes the snapshot.

Removing a big tree costs one metadata update per file, minutes for millions of them. A clean
from the applet therefore plans only the targets it acts on, without measuring them again, renames each into
`~/Library/Application Support/MacJanitor/purge` and returns; a detached `rm` frees the space
afterwards. Scheduled runs empty that folder themselves, so their report shows what they freed.

Worktrees are found by walking the home folder, skipping mounted volumes, `~/Library`,
the Trash, `~/.cocoapods` (spec repos of a million files) and `node_modules`: those
registered with any repo there, plus plain copies in
`<repo>-worktrees`. A worktree whose `.git` file points nowhere is never removed
whole, only its `node_modules`: its repo may have moved (the run reports the
`git worktree repair` that reconnects it) or sit where the run cannot read. The PR
rules need a GitHub remote. The main checkout and branches are never removed.

"Untouched" is the newest file modification time in the worktree, ignoring
`node_modules`, plus its git `HEAD` and `index`. Directory times are ignored, so
removing `node_modules` does not restart the clock.

### What it never removes

- Anything a running process has open or as its working directory (`lsof`). The one exception:
  a merged worktree with nothing left to push goes even while a process (often a forgotten
  shell) has its working directory in it; that process is left in a deleted folder. The same
  worktree also goes while the watchman daemon still watches it; janitor runs
  `watchman watch-del` on its roots first.
- A watchman watch with no subscriber keeps nothing in use, in any category: watchman keeps every
  root it ever watched long after Metro or Jest quit. Before removing a folder that holds such a
  root, janitor runs `watchman watch-del` on it. A watch someone subscribes to still counts as use.
- Anything a LaunchAgent plist mentions.
- Anything in the keep list (the pin in the applet).
- A `node_modules` that another checkout's `node_modules` symlinks into, unless that
  checkout is itself idle or going (donor checkouts). Symlinked `node_modules` are
  never removed themselves: they free nothing.
- A git checkout of some other repo sitting in a worktree folder, or anything containing a checkout
  or a mounted volume.
- A worktree whose submodules hold commits no remote has, changes or untracked files: they live in
  the worktree's git dir and salvage cannot keep them.
- A worktree with over 50 MB of untracked files, too much to salvage.
- Running emulators, booted simulators, and images used by any container, including Docker Desktop's own.

Before a git worktree goes (plain copies get no salvage), uncommitted changes are saved as a patch, untracked files
up to 50 MB as a tarball, both in `~/Library/Application Support/MacJanitor/salvage/`
for 14 days. A commit that no branch or remote holds gets a
`refs/janitor/<name>-<time>` ref. Ignored files (build output, but also `.env.local`
or `.claude/settings.local.json`) are not kept.

</details>

## Build from source

```sh
./install/install.sh                    # build build/Mac Janitor.app and open it
swift test
.build/release/janitor run --dry-run    # print the plan, delete nothing
swift run MacJanitor --snapshot /tmp/shots
./scripts/release.sh                    # universal, Developer ID-signed, notarized DMG in release/
```

Releases: bump `VERSION`, push a `v<version>` tag, and `.github/workflows/release.yml` drafts a
release with the notarized DMG. It needs the `MACOS_CERT_P12`, `MACOS_CERT_PASSWORD`, `ASC_KEY_ID`,
`ASC_ISSUER_ID` and `ASC_KEY_P8` (App Store Connect API key) secrets. `./scripts/release.sh --adhoc`
makes an unsigned test DMG. The DMG window's layout lives in `install/dmg/`, and
`python3 scripts/dmg-background.py` redraws its background after a change there.

<details>
<summary>Layout and files</summary>

- `Sources/JanitorCore` - rules, guards, config, the run report
- `Sources/JanitorCLI` - `janitor run ...` and the agent commands, shared by the CLI and the app's headless mode
- `skill/mac-janitor` - the Claude Code skill for agent-led disk reviews
- `Sources/janitor` - the CLI, for developers
- `Sources/MacJanitor` - the menu-bar app; `MacJanitor run ...` is the CLI
- `assets/` - `logo.svg` and `menubar.svg` are the masters; `swift scripts/icons.swift build` makes the
  app icon, menu-bar glyph and site icons from them
- `site/` - the website; serve it with `python3 -m http.server -d site`. `scripts/site-photos.sh` builds
  its hero photos, and a `site/assets/demo.mp4` dropped in place enables the video

`./install/uninstall.sh` removes the LaunchAgent that older developer installs wrote.

The report of the last real run is `~/Library/Application Support/MacJanitor/last-run.json`,
one line per run goes to `history.jsonl` beside it, and every action is logged to
`~/Library/Logs/mac-janitor.log`.

Settings live in `~/Library/Application Support/MacJanitor/config.json`, which holds
only the keys that differ from the defaults in `Sources/JanitorCore/Config.swift`,
e.g. `{"paused": true, "openPRIdleDays": 5, "disabled": ["avd"]}`. The applet edits it.

</details>
