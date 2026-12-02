---
name: denote-scribe
description: >-
  Capture confirmed technical or research conversations as Denote reasoning notes, optionally
  link Org GTD tasks when requested. Use when the user explicitly asks to record
  persistent Denote knowledge.
---

# Denote Scribe

Use Denote for durable reasoning notes.
Project-specific requirements and architecture belong in the project repository;
implementation tasks and progress belong in Org, linked to the relevant documents.
Capture cross-project knowledge in Denote when the user wants to preserve it.

Invoke the facade with one self-loading expression:

```elisp
(progn
  (load-file "<skill-dir>/scripts/denote-scribe.el")
  (denote-scribe-run REQUEST))
```

`REQUEST` is `'(:operation OP ...)`; query `'(:operation describe)` or
`'(:operation describe :target OP)` when parameters are uncertain instead of
reading implementation source.

Run `emacsclient --eval` directly without shell wrappers so prefix approvals can
match `emacsclient --eval`. Reaching the live Emacs socket requires unsandboxed
(escalated) execution when the harness sandboxes commands; treat socket or path
access errors in a sandbox as permission restrictions rather than a stopped
server, and report the server unavailable only if the unsandboxed call fails.

## Capture and quality

Create an Org `:body-file` with a concrete title and string keywords.
Apply critical thinking: distinguish evidence from inference, consider material
counter-evidence and alternatives, and qualify conclusions by uncertainty and scope.
Keep sources traceable. Choose a readable structure for the content; no fixed
headings, mandatory concept extraction, or full deliberation transcript.

An explicit request to save agreed content authorizes `capture(authorization=explicit)`.
If the content is not yet agreed, propose it before saving. Do not proactively suggest GTD tasks.
When the user explicitly requests task creation or association, use
`emacs-gtd-assistant`; use `link-gtd` only for requested Denote backlinks.

Preserve sources and existing note links. Use `git-commit` for explicitly requested
commits; saving a note does not authorize committing or pushing.
