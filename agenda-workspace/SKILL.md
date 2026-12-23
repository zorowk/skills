---
name: agenda-workspace
description: >-
  Run user-created Org agenda TODO entries in isolated agent-shell sessions,
  including optional codex analysis/review workflows, and record agent state and
  conclusions in Org through an Elisp facade. Use when the user asks to dispatch
  tagged agenda tasks or about task-agent reporting.
---

# Agenda Workspace

The user creates and maintains Org agenda tasks. Chat agents query status or
schemas and may dispatch explicit tagged work through the Elisp facade. Task
agents report only through the facade using their task ID and agent-shell
session ID.

Invoke via `emacsclient --eval` directly (unsandboxed when sandboxed):

```elisp
(progn
  (load-file "<skill-dir>/scripts/agenda-workspace.el")
  (agenda-workspace-run '(:operation describe)))
```

Dispatch tagged tasks only when the user explicitly asks to process/fix that
tag:

```elisp
(agenda-workspace-run
 '(:operation dispatch :tag "BUG" :authorization explicit))
```

Use `'(:operation describe :target OP)` for schemas. Report the server
unavailable only if an unsandboxed call fails.

## Boundaries

- Do not create, split, schedule, or rewrite tasks from chat. Do not scan Org
  files directly; `dispatch` performs tag selection inside Emacs.
- For unassigned tasks the runner tries omp, codex, then antigravity during
  preflight. Explicit AGENT, WORKFLOW stages and existing sessions stay pinned.
  Never add automatic review stages.
- Task agents call `note`, `progress`, `decide`, `complete`, or `finish` with
  the task ID and session ID from their prompt. Only WORKING tasks accept them.
- Agents never commit, push, merge, or edit Org directly; the user reviews and
  closes tasks. Workflows advance through `complete`; `finish` skips remaining
  stages into REVIEW.
- LOGBOOK holds durable AI-marked conclusions (`[AI:<agent>] [analysis]`,
  `[result]`); temporary progress/questions stay in `THEFLAGGINGNOTE`/`FLAGGED`.
- The org-agenda shortcut `W` starts or restores a single task session;
  `dispatch` handles a tag batch and forces at most one concurrent codex stage.

File properties, states, workflows, operations, and data conventions are in
[references/workflow.org](references/workflow.org).
