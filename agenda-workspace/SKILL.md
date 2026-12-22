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
org-agenda shortcut `W` on a TODO entry: Emacs reads the entry at point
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

- Triggering is done by the user from `org-agenda` with `W`; do not
  create, split, schedule, or rewrite tasks, and do not dispatch by scanning
  Org files from chat.
- `W` only accepts `TODO` entries. Without `AGENT_SESSION` it starts a new
  agent-shell session and sends a full English prompt with the title,
  properties, body, LOGBOOK (user analysis and kept conclusions), pending
  flagging note, worktree mapping, rules, and call templates. With
  `AGENT_SESSION` it lets agent-shell restore the session history and sends
  only the pending flagging note; if the note is empty nothing is sent. If
  restore fails (for example on another machine without the session), it falls
  back to a new session with the full prompt. Invalid tasks enter `DECIDING`
  with a reason and flagging note.
- Task agents only call `note`, `progress`, `decide`, or `complete` with the
  task ID and runtime token provided in their prompt. A stale token or
  non-`WORKING` state is rejected; do not retry blindly or forge tokens.
- Agents never commit, push, merge, or edit Org directly. A completed task
  enters `REVIEW`; only the user moves it to `DONE`. Pure document tasks use
  the task directory read-only.
- `answer` is the user's action on a `DECIDING` task (`C-c C-r`); it appends
  the user's answer to the flagging note and returns the task to `TODO` without
  writing LOGBOOK. LOGBOOK holds durable analysis conclusions (`note`) and
  final results (`complete`); temporary conversation (progress, questions,
  answers) stays in the flagging note and is cleared when the session resumes.
- Open an existing session with `C-c C-j`.
- No external `taskctl` wrapper: task reporting uses the Elisp facade via
  `emacsclient --eval`; the prompt includes exact call templates.

Configured file source, properties, state machine, worktrees, LOGBOOK formats,
flagging notes, agenda commands, and modeline behavior are documented in
[references/workflow.org](references/workflow.org).
