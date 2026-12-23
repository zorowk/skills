---
name: org-blog-exporter
description: >-
  Export or publish configured Org notes as static HTML through Emacs, including local resources
  and verified Git publication. Use only when the user explicitly requests export or publication.
---

# Org Blog Exporter

```text
publish? := user explicitly requests external publication
```

Invoke via `emacsclient --eval` directly (unsandboxed when sandboxed):

```elisp
(progn
  (load-file "<skill-dir>/scripts/org-blog-exporter.el")
  (org-blog-exporter-run '(:operation OP ...)))
```

Use `(:operation describe)` to discover operations and
`(:operation describe :target OP)` for schemas.
Report the server unavailable only if an unsandboxed call fails.

Treat `publish` (export, commit, and upstream push) as intentional only when the
user explicitly asks to publish; an export request alone never implies publication.
