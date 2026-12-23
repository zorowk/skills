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

## Running task agents

When an Org entry asks you to use agenda-workspace, first query the running
session via emacsclient. Substitute your original absolute working directory
and the exact plain heading title without priority, tags or TODO keyword.
Quote both as Elisp strings.

```elisp
(agenda-workspace-runner-context "/absolute/launch/directory" "Task title")
```

Stop if the lookup fails or the session is missing. Use the returned :id and
:session for all reports. Only edit listed worktrees when :stage permits
:edits and :document-only is nil. Never modify source repositories or reset.
Analysis is read-only and records a plan with note. Implementation runs
relevant tests. Review is read-only and uses decide for unresolved findings.
End each turn with a successful complete (stage result), decide (question),
or finish (skip remaining stages). Use the facade above with this request shape:

```elisp
(agenda-workspace-run '(:operation complete :id "ID" :session "SESSION" :text "Result"))
```

## Boundaries

- Do not create, split, schedule, or rewrite tasks from chat. Do not scan Org
  files directly; `dispatch` performs tag selection inside Emacs.
- For unassigned tasks the runner tries omp, codex, then antigravity during
  preflight. Explicit AGENT, WORKFLOW stages and existing sessions stay pinned.
  Never add automatic review stages.
- Task agents call `note`, `progress`, `decide`, `complete`, or `finish` with
  the task ID and session ID from the running session. Only WORKING tasks accept them.
- Agents never commit, push, merge, or edit Org directly; the user reviews and
  closes tasks. Workflows advance through `complete`; `finish` skips remaining
  stages into REVIEW.
- LOGBOOK marks AI authorship only on the note header line after `\\`:
  `- Note taken on [...] \\ [AI:<agent>]`. Human notes have no marker. Inserted
  notes wrap to `skill-org-log-note-fill-column` (default 72) while keeping
  links intact. Temporary progress/questions stay in `THEFLAGGINGNOTE`/`FLAGGED`.
- Resuming agent-shell sends only new human LOGBOOK notes added after the latest
  AI note, without any wrapper prefix; AI notes and flagging-note text are never
  sent back as user input. `answer` only clears the flagging note/FLAGGED and
  returns the task to TODO; the user writes their own analysis with Emacs Org
  note commands (`org-add-note`/`org-agenda-add-note`).
- The org-agenda shortcut `W` starts or restores a single task session;
  `dispatch` handles a tag batch and forces at most one concurrent codex stage.

File properties, states, workflows, operations, and data conventions are in
[references/workflow.org](references/workflow.org).
