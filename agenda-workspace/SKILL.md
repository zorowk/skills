---
name: agenda-workspace
description: >-
  Run Org agenda TODO entries in isolated agent-shell sessions from the
  org-agenda shortcut and record agent conclusions and state in Org through an
  Elisp facade. Use when the user asks about agenda task status or the
  task-agent reporting protocol. Do not create tasks or parse Org files.
---

# Agenda Workspace

The user creates and maintains Org agenda tasks. The entry point is the
org-agenda shortcut `W` on a TODO entry; Emacs claims the task, starts or
restores its agent-shell session, and sends the prompt. Chat agents only query
status and schemas through the Elisp facade:

```elisp
(progn
  (load-file "<skill-dir>/scripts/agenda-workspace.el")
  (agenda-workspace-run '(:operation list :tags ("BUG"))))
```

Use `'(:operation describe :target OP)` for schemas. Report the server
unavailable only if an unsandboxed `emacsclient --eval` fails.

## Boundaries

- Do not create, split, schedule, or rewrite tasks from chat, and do not scan
  Org files to dispatch work.
- Task agents report only through the facade operations `note`, `progress`,
  `decide`, and `complete` with the task ID and agent-shell session ID from
  their prompt.
- Agents never commit, push, merge, or edit Org directly; the user reviews and
  closes tasks.
- LOGBOOK holds durable conclusions and results; temporary conversation stays
  in the flagging note. Session history and restoration belong to agent-shell.
- `W` starts or restores a task session, `C-c C-j` opens the session buffer,
  `C-c C-r` answers a `DECIDING` task, and `K` cancels a `WORKING` task's
  running session and moves it to `DECIDING`. Several tasks may be active at
  once; the mode line counts active runtimes.

File source, properties, states, operations, and data conventions are in
[references/workflow.org](references/workflow.org).
