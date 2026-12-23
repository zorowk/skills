---
name: emacs-code-navigator
description: >-
  Use for code questions targeting a project/Git file with a line number (saved or unsaved), or
  depending on live Emacs buffers, cursor context, unsaved edits, diagnostics, definitions,
  references, or explicit single- and multi-project navigation. Prefer live evidence when editor
  state matters. Do not use for general concept explanations unrelated to editor or project state.
---

# Emacs Code Navigator

```text
run?  := (project/Git file + line in request)
         OR answer depends on live Emacs or project-navigation evidence
live? := unsaved state OR cursor context OR session-backed capability
```

Do not re-query `context` when an attached `[live-emacs-code-context]` already
suffices; call the facade when no snapshot is attached or deeper navigation is
needed. Use built-in file tools for whole-file reads or edits once located.

Invoke via `emacsclient --eval` directly (unsandboxed when sandboxed):

```elisp
(progn
  (load-file "<skill-dir>/scripts/emacs-code-navigator.el")
  (emacs-code-navigator-query '(:operation OP ...)))
```

Use `(:operation describe)` to discover operations and
`(:operation describe :target OP)` for schemas.
Report the server unavailable only if an unsandboxed call fails.

## Operation selection

```text
unsaved buffer                   -> source=live
saved content                    -> source=disk
one exact name                   -> symbol(:name)
several exact names              -> symbols(:names)
uncertain name or pattern        -> capability
uncertain project backend        -> locate
multiple explicit roots          -> locate-many(roots in user order)
```

Let `auto` retain the live-session default. Read `:provenance` before combining
results with disk evidence; call `file-state` when live and disk may differ. Use
`:full t` only when complete Help facets matter. Treat projects independently;
never assume xref or clangd crosses roots.

## Live-session boundaries

Do not run this facade in batch Emacs as a substitute for the user's session.
When the server is unavailable, use direct filesystem reads for `search`,
`files`, and saved `region` work. Report live Help, xref, workspace symbols,
Eldoc/Eglot, and Flymake as unavailable; never silently replace them with batch
results. Diagnostics are evidence, not a search backend; request them only when relevant.
