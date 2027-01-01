---
name: mac-janitor
description: Review and free disk space on a Mac with Mac Janitor's CLI. Use when the user says the disk is full, asks to clean their Mac or free space, asks what takes up space or what they can delete, mentions "storage" or "Developer takes so much", shares a disk usage screenshot, or asks why Mac Janitor did not clean something (a worktree, node_modules, a simulator, a cache).
---

# Mac Janitor disk review

Mac Janitor's rules remove dev leftovers they can prove are safe. Your job is the rest: items a
guard kept, folders no rule covers, and things only the user can decide. You look, sort and ask.
Mac Janitor does every deletion.

## The CLI

```sh
J="/Applications/Mac Janitor.app/Contents/MacOS/MacJanitor"
[ -x "$J" ] || J="$(command -v janitor)"
```

`"$J" --help` prints every command and flag, `"$J" version` the version. Mac Janitor 1.0.9 and older
open the app on these and never exit, so do not run them there; read the version with
`defaults read "/Applications/Mac Janitor.app/Contents/Info" CFBundleShortVersionString`.

Every command below takes `--json`. Planning commands take about a minute (they fetch git remotes and ask
`gh` about PRs); run them once and reuse the output.

| Command | What it gives |
|---|---|
| `"$J" skips --json` | `keptBytes`, `groups` by cause (`pinned`, `inUse`, `liveThread`, `launchAgent`, `linked`, `needsLook`) with an action each, then items a run keeps, the reason, holders (process, pid, kind: `cwd`, `open-file`, `executable`, `launch-agent`, command line, and `standing: stale` for an orphaned idle process) and worktree git/PR facts |
| `"$J" unknown --min-gb 1 --json` | large folders no category covers, with size and last change |
| `"$J" plan --json` | what the next run removes anyway; no need to review these |
| `"$J" inspect <path> --json` | one path: category, verdict, pinned, holders, git/PR state, matched items inside |
| `"$J" remove <path> --yes --json` | removes one item through the run's guards, salvage and log |
| `"$J" remove <path> --uncovered --yes --reason "<why>" --json` | moves a path no rule covers into a quarantine, deleted after 24 hours |
| `"$J" pin <path>` / `unpin <path>` | keep a path for good, or stop keeping it |
| `"$J" stop-holders <path> [--pid <n>]` | lists the stale holders of a path; stops the pids named |

`bytes` is what removing the path alone frees. `du` also counts blocks shared with APFS clones and
hard links elsewhere, so it can show several times more; quote `bytes`.

## What Mac Janitor leaves alone

Check these yourself, since they can be large and no rule removes them:

| Item | Look with | Advice |
|---|---|---|
| Simulator runtimes (5-10 GB each) | `xcrun simctl runtime list` | keep the newest one or two; the user runs `xcrun simctl runtime delete <id>` |
| Android NDKs and build-tools | `du -sh ~/Library/Android/sdk/{ndk,build-tools}/*` | keep the exact versions current projects use (React Native 0.79 to 0.88: NDK 27.1.12297006; Android Gradle plugin 9 default: 28.2.13676358); Gradle downloads missing ones |
| `~/.konan`, `~/.serverless`, old Node versions in `~/.nvm/versions/node`, games, app data | `du -sh <path>` | the user decides |

- Keep `~/Library/Developer/Xcode/Archives`: it is needed to read crash reports.
- Android system images are covered: a run removes those no emulator uses. Ask about a `ps16k` one
  (16 KB page size testing) and `pin` it if the user wants it kept.

## Steps

1. Run `df -h ~`, then `skips --json` and `unknown --min-gb 1 --json`, and check the table above.
2. Check each candidate with the tool that knows it:
   - Holders: `ps -o pid,etime,command -p <pid>`. An idle shell or a dead dev server differs from an
     editor with unsaved work.
   - Worktrees and checkouts: `git -C <path> status --short`, `git -C <path> log -1 --format=%cr`,
     `git -C <path> rev-list --count @{u}..` and `gh pr view <branch> --json state,mergedAt`.
   - Simulators: `xcrun simctl list devices booted`. A booted, idle simulator is never removed while
     booted.
   - Unknown folders: `ls -la`, `du -sh <path>/* | sort -h | tail`, and what made it (a tool's
     cache, a download, a project).
3. Sort every item into one of three lists, one line each with size, reason and what
   deleting it costs (a rebuild, a download, nothing), biggest first:
   - **Safe**: a rule would take it once the holder is gone, or it is plainly regenerable.
   - **Needs the user**: unpushed work, open PRs, media, anything you cannot prove is regenerable.
   - **Keep**: in active use, or the user's own data.
4. Show the lists and ask which to act on. Act only on what the user confirms:
   - Item in a category: `"$J" remove <path> --yes --json`. If it refuses, report the reason; do
     not work around it.
   - Booted simulator: ask, then `xcrun simctl shutdown <udid>`; a later run or `remove` takes it
     once it is idle long enough.
   - Holder process: ask before stopping anything; name the pid and command. Once the user agrees,
     `"$J" stop-holders <path> --pid <n> --json` stops a stale one (SIGTERM, then SIGKILL after 10 s).
   - Something the user wants kept: `"$J" pin <path>`.
5. End with what was freed (`df -h ~` again) and a short list of repeated patterns that could
   become rules (for example "`~/.t3/projects/*/out/DerivedData` older than 7 days").

## Rules

- Never delete with `rm`, `trash`, `git worktree remove` or `simctl delete`. Only `janitor remove`,
  and only after the user confirms that item.
- Simulator runtimes, NDKs and build-tools match no category, so plain `janitor remove` refuses them.
  Give the user the exact command to run; do not run it yourself.
- Never stop a process or shut down a simulator without asking.
- `unknown` folders match no category, so plain `remove` refuses them. Tell the user what each is;
  only for one the user names, use `remove <path> --uncovered --yes --reason "<the user's words>"`.
  It refuses checkouts, pinned and held paths, and the item stays in the quarantine for 24 hours.
- Without Full Disk Access for the terminal, Desktop, Documents and Downloads are skipped; the
  `issues` list says so.
