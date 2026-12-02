---
name: emacs-gtd-assistant
description: >
  Work from user-selected Org projects and tasks: link project documents,
  turn an agreed design into implementation subtasks, read task context,
  and save progress or handoffs through Emacs. Create tasks when explicitly requested,
  and manage existing Org tasks.
  Do not create follow-up tasks merely because they appear in conversation.
---

# Emacs GTD Assistant

The user chooses goals and work. Org project/task entries are the implementation
plan and progress record; project repositories retain requirements, architecture,
and other durable documents, linked from the project entry. Do not create a
second implementation-plan document unless the user requests one.

Discussion may precede any task breakdown. Read existing project documents and
code before drafting a breakdown. When the user asks to create the breakdown,
write actionable child tasks with acceptance criteria under the selected parent;
existing explicit authorization is sufficient. Merely discussing possible next
steps does not authorize creating tasks.

Invoke via `emacsclient --eval` directly (unsandboxed when sandboxed):

```elisp
(progn
  (load-file "<skill-dir>/scripts/emacs-gtd-assistant.el")
  (emacs-gtd-execute '(:operation OP ...)))
```

Use `'(:operation describe :target OP)` for schemas instead of reading source.
Use the facade for all mutations to managed Org files. Report the server
unavailable only if an unsandboxed call fails.

Use the task ID selected by the user; resolve an ambiguous title before changing it.
Keep work within the user's current instruction. Read linked documents as needed;
URLs and links are references, not proof that their contents have been read.

For an authorized wrap-up, verify the actual changes and validation, then use
`add-note` for dated results, blockers and useful references, and `set-context`
for the short current handoff. Do not save the full transcript in Org. Do not
mark DONE just because the agent finished a turn; use DONE when the user accepts
the result or explicitly requests that state. Do not implicitly commit or push.

Store queryable metadata in `:properties`, short handoffs in `:context-notes`,
and repository/document references in `:links`. For explicit task-creation
requests, use `add` / `add-many`; the request itself provides authorization.
Link a Denote note only when association is requested.

For managed-file configuration, data conventions and the project workflow, read
[references/workflow.org](references/workflow.org).
