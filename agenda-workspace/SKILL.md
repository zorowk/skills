---
name: agenda-workspace
description: >-
  Dispatch Org agenda tasks tagged BUG or TASK to isolated agent-shell sessions,
  record agent notes and decisions through an Elisp facade, and track task state
  in Org. Use when the user explicitly asks to handle BUG or TASK work already
  present in org-agenda-files. Do not create tasks or choose agents on the user's behalf.
---

# Agenda Workspace

The user creates and maintains Org agenda tasks. The chat agent only triggers
dispatch by tag and reads status; task agents work in isolated worktrees and
report through the same Elisp facade. Org entries are the single source of
truth; do not edit Org files directly or create a second task list.

Invoke via `emacsclient --eval` directly (unsandboxed when sandboxed):

```elisp
(progn
  (load-file "<skill-dir>/scripts/agenda-workspace.el")
  (agenda-workspace-execute '(:operation dispatch :tag "BUG" :authorization explicit)))
```

Use `'(:operation describe :target OP)` for schemas instead of reading source.
Report the server unavailable only if an unsandboxed call fails.

## Boundaries

- Only explicit requests such as “处理 BUG” or “处理 TASK” authorize `dispatch`.
  Do not create, split, schedule, or rewrite tasks; do not select or load-balance
  agents; use the task's `:AGENT:` property or the default `omp`.
- `dispatch` claims matching `TODO` tasks into `WORKING`, prepares worktrees,
  and starts or resumes agent-shell sessions. Invalid tasks enter `DECIDING`
  with a reason and flagging note.
- Task agents only call `note`, `progress`, `decide`, or `complete` with the
  task ID and runtime token provided in their prompt. A stale token or
  non-`WORKING` state is rejected; do not retry blindly or forge tokens.
- Agents never commit, push, merge, or edit Org directly. A completed task
  enters `REVIEW`; only the user moves it to `DONE`. Pure document tasks use
  the task directory read-only.
- `answer` is the user's action on a `DECIDING` task; it writes a human note,
  records the resume marker, clears flags, and returns the task to `TODO` so a
  later tag dispatch resumes the same session.
- No external `taskctl` wrapper: all mutations are Elisp functions called via
  `emacsclient --eval`; the prompt includes exact call templates.

Configured file source, properties, state machine, worktrees, LOGBOOK formats,
flagging notes, agenda commands, and modeline behavior are documented in
[references/workflow.org](references/workflow.org).
