---
name: overnight-update
description: Unattended overnight update of this fork's native Windows checkout - merge upstream/dev into dev, resolve conflicts, rebuild and restart the Release client, then hibernate the PC. Use when the user invokes $overnight-update or /overnight-update, or asks to pull upstream, merge, build and then hibernate or turn off the computer while they sleep.
---

# Overnight Update

The user starts this before going to sleep and expects a built, running
client in the morning. Nobody answers questions, approves prompts or reads
the chat until morning, and that stays true if the user looks in during the
run: decide, act, and explain in the report. Every path, success or failure,
ends with `overnight-update.cmd finish`, which hibernates the PC. The
morning report is `out/overnight/report.md`.

When running in Claude Code, also read `.claude/commands/overnight-update.md`
for that host's substitutions.

## What the helper already does

`overnight-update.cmd` (`Telegram/build/overnight_update.ps1`) does every
deterministic step and prints a final `RESULT: <word>` line:

- `start` arms a guard (a scheduled task running `overnight_guard.ps1`) that
  keeps the PC awake and hibernates it at the deadline, 9 hours by default,
  even if this session stalls. Then it checks the checkout (on `dev`, no
  unfinished merge, no uncommitted tracked changes, Release rebuild
  preflight), runs `git pull --ff-only origin dev`, `git fetch upstream` and
  `git merge --no-edit upstream/dev`.
- `build` refuses an unfinished merge or a dirty tree, updates submodules and
  runs the Release rebuild helper described in `docs/rebuild-debug.md`. The
  running client is replaced only after a successful build.
- `prepare` rebuilds the dependencies whose `prepare.py` recipe changed
  (`win.bat silent` in the MSVC 14.44 environment, with the known local
  workarounds) and reconfigures `out` when the Qt version changed. It takes
  hours when Qt or WebRTC changed. A new Qt goes into its own folder, so the
  old one stays.
- `finish` appends the final state to the report and asks the guard to
  hibernate after 60 seconds.
- `status` and `cancel` are for inspection and for the user.

Do not repeat these steps by hand and do not work around a check the helper
refuses on.

## Hard rules

- Never ask a question or wait for an answer. Where another skill says to ask
  the user, take the safe choice this skill names instead.
- Never push unless the user's request says so. Then push only `dev` to
  `origin`, only after a successful build, with plain `git push origin dev`.
- Never reset, rebase, amend or force-push `dev`, and never create backup
  branches or tags.
- Never stop processes, delete locked files or change system settings.
  Rebuild dependencies only through `overnight-update.cmd prepare`.
- This is not an `ai-tdesktop` task: create, claim or publish no task records.
- Whatever happens, the last action is `overnight-update.cmd finish`.

## Request options

Read them from the user's words: "don't hibernate" or "stay on" adds
`-NoHibernate` to `start`; "push" allows the push above; "N hours" sets
`-MaxHours N` on `start`.

## Steps

1. From the repository root run `overnight-update.cmd start` with the options.
   - `merged` or `up-to-date`: go to step 3. If the merge changed
     `Telegram/build/prepare/prepare.py`, `Telegram/build/qt_version.py` or
     the `cmake` submodule, run `overnight-update.cmd prepare` first.
   - `conflicts`: go to step 2.
   - `already-running`: a guard from an earlier run is still active. Run
     `overnight-update.cmd cancel`, then `start` once more.
   - anything else: go to step 5.
2. Resolve the merge conflicts. Read `.agents/skills/rebase/SKILL.md` and use
   its way of resolving a conflict by reading the history and intent of both
   sides, with these substitutions: this is a merge, so there is no replay
   list, `ours` is our fork's `dev` and `theirs` is `upstream/dev`. The
   resolution keeps our customization, expressed in the shape upstream has
   now. `rerere` may have pre-filled a recorded resolution; review it like any
   other. Then `git add` each file, confirm that `git diff --cached --check`
   finds no conflict markers, and `git commit --no-edit`.
   If a conflict is one where the rebase skill would ask the user, or you are
   not confident in a resolution, run `git merge --abort`, record the file
   and both intents in the report, and go to step 5 without building.
3. Run `overnight-update.cmd build`. It takes minutes to hours. Run it with
   the longest wait the host allows and never start a second build while one
   is running.
   - `build-succeeded`: go to step 5.
   - `build-failed`: go to step 4.
   - anything else: fix what the message names if it is in your own merge
     work, otherwise go to step 5.
4. Read only the first errors in `out/rebuild-release.log`: search for
   ` error ` and `fatal error` instead of reading the whole log.
   - If the error is in code the merge touched, such as our fork code that no
     longer compiles against changed upstream code or a resolution mistake,
     make the smallest fix that follows `AGENTS.md`, commit it with a plain
     subject such as `Adapt <feature> to upstream changes`, and repeat step 3.
     Allow at most two fix rounds in total.
   - If it comes from outdated dependencies (CMake cannot find or match a
     library, or the merge changed `Telegram/build/prepare/prepare.py`, the
     `cmake` submodule or `Telegram/build/qt_version.py`), run
     `overnight-update.cmd prepare` with the longest wait the host allows,
     then repeat step 3. If a `prepare` stage fails, read the end of
     `out/prepare-update.log`; fix it when the fix is local and safe (an
     option `prepare.py` already offers, a missing tool you can install
     without administrator rights), otherwise record it. Allow at most two
     `prepare` rounds.
   - Record without fixing only what needs the user: administrator
     approval, a password, a locked file of a running program, or a full
     disk. Then go to step 5.
5. Append a `## Summary` section to `out/overnight/report.md`, in the language
   of the user's request, at most 15 lines: the outcome in one line, how many
   upstream commits were merged, each conflict with its file and a one-line
   resolution, each fix commit, and what the user has to do in the morning,
   such as checking the client or pushing `dev`.
6. If the user asked for a push and the build succeeded, push now.
7. Run `overnight-update.cmd finish` (with `-NoHibernate` if the user asked to
   stay on). End the turn with the summary from step 5.
