---
name: agenda-workspace
description: >-
  Run Org agenda TODO entries in isolated agent-shell sessions from the
  org-agenda shortcut and record agent notes, decisions, and state in Org
  through an Elisp facade. Use when the user asks about agenda task status or
  the task-agent reporting protocol. Do not create tasks or parse Org files.
---

# Agenda Workspace

The user creates and maintains Org agenda tasks. The primary trigger is the
org-agenda shortcut `C-c C-x s` on a TODO entry: Emacs reads the entry at point
through Org APIs, starts a new agent-shell session, and sends the entry content
as the initial prompt. Chat agents must not read Org files or invoke external
commands to parse or dispatch tasks.

Query status or schemas via `emacsclient --eval` directly (unsandboxed when
sandboxed):

```elisp
(progn
  (load-file "<skill-dir>/scripts/agenda-workspace.el")
  (agenda-workspace-execute '(:operation list :tags ("BUG"))))
```

Use `'(:operation describe :target OP)` for schemas instead of reading source.
Report the server unavailable only if an unsandboxed call fails.

## Boundaries

- Triggering is done by the user from `org-agenda` with `C-c C-x s`; do not
  create, split, schedule, or rewrite tasks, and do not dispatch by scanning
  Org files from chat.
- `C-c C-x s` only accepts `TODO` entries; it claims the task into `WORKING`,
  prepares worktrees, starts or resumes its agent-shell session, and sends the
  entry's title, properties, body and LOGBOOK context. Invalid tasks enter
  `DECIDING` with a reason and flagging note.
- Task agents only call `note`, `progress`, `decide`, or `complete` with the
  task ID and runtime token provided in their prompt. A stale token or
  non-`WORKING` state is rejected; do not retry blindly or forge tokens.
- Agents never commit, push, merge, or edit Org directly. A completed task
  enters `REVIEW`; only the user moves it to `DONE`. Pure document tasks use
  the task directory read-only.
- `answer` is the user's action on a `DECIDING` task (`C-c C-r`); it writes a
  human note, records the resume marker, clears flags, and returns the task to
  `TODO` so a later shortcut press resumes the same session.
- Open an existing session with `C-c C-j`.
- No external `taskctl` wrapper: task reporting uses the Elisp facade via
  `emacsclient --eval`; the prompt includes exact call templates.

Configured file source, properties, state machine, worktrees, LOGBOOK formats,
flagging notes, agenda commands, and modeline behavior are documented in
[references/workflow.org](references/workflow.org).
