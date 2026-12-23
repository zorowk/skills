---
name: agenda-workspace
description: >-
  Query or dispatch Org agenda tasks and report work from agent-shell sessions.
---

# Agenda Workspace

Use `emacsclient --eval` directly (unsandboxed when sandboxed):

```elisp
(progn
  (load-file "<skill-dir>/scripts/agenda-workspace.el")
  (agenda-workspace-run '(:operation OP ...)))
```

Use `(:operation describe)` to discover operations and
`(:operation describe :target OP)` for schemas. Dispatch only tags the
user explicitly requests. Leave Org editing and task creation to the user.

In a task session, first call this with the launch directory and plain title:

```elisp
(agenda-workspace-runner-context "/absolute/launch/directory" "Task title")
```

Follow the returned stage and edit only within `:editable-worktrees`.
Never commit, push, merge or reset. Use the returned `:id` and `:session`
for reports. End each turn with a successful `complete` (stage result),
`decide` (user input needed), or `finish` (skip remaining stages).
