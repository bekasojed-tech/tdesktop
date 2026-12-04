---
description: Merge upstream into dev overnight, rebuild the Release client and hibernate the PC
argument-hint: [push] [don't hibernate] [N hours]
allowed-tools: Bash, PowerShell, Read, Edit, Write, Grep, Glob
---

# Overnight Update

Read `.agents/skills/overnight-update/SKILL.md` completely and follow it for
this request: $ARGUMENTS

Claude Code substitutions:

- Run `overnight-update.cmd` from the repository root through the PowerShell
  tool as `.\overnight-update.cmd <command>`.
- Run `build` and `prepare` with `run_in_background` and wait for the
  completion notification. Do not poll it and do not start another command that touches
  `out/` while it runs. Read the `RESULT:` line from its output file.
- Do not use `AskUserQuestion`, `ExitPlanMode` or any other tool that waits for
  the user, and do not end a turn on a question or a list of options in
  prose. Nobody is there to answer, even if the user writes during the run.
- Do not delegate conflict resolution to subagents: a resolution needs both
  sides' history in one context.
- The session must run in a permission mode that does not stop for approval,
  such as Auto. If a command is denied, record that in the report and go to
  the skill's `finish` step instead of retrying it.
- `.claude/settings.json` pre-approves the helper commands and the git
  commands this skill needs. Keep every call within those rules so that no
  approval prompt waits overnight: run each git command on its own from the
  repository root, without `cd`, `&&`, pipes or `git -C`; edit files,
  conflicted ones included, with Edit or Write rather than scripts; read with
  Read and Grep. `out/rebuild-release.log` is UTF-16, which Grep does not
  match; read the `RESULT:` output instead, or Read the log around the line
  numbers the build output names.
