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
- Run `build` with `run_in_background` and wait for the completion
  notification. Do not poll it and do not start another command that touches
  `out/` while it runs. Read the `RESULT:` line from its output file.
- Do not use `AskUserQuestion`, `ExitPlanMode` or any other tool that waits for
  the user. Nobody is there to answer.
- Do not delegate conflict resolution to subagents: a resolution needs both
  sides' history in one context.
- The session must run in a permission mode that does not stop for approval,
  such as Auto. If a command is denied, record that in the report and go to
  the skill's `finish` step instead of retrying it.
