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

Invoke the facade with one self-loading expression:

```elisp
(progn
  (load-file "<skill-dir>/scripts/org-blog-exporter.el")
  (org-blog-exporter-run REQUEST))
```

`REQUEST` is `'(:operation OP ...)`; query `'(:operation describe)` or
`'(:operation describe :target OP)` when parameters are uncertain instead of
reading implementation source.

Run `emacsclient --eval` directly without shell wrappers so prefix approvals can
match `emacsclient --eval`. Reaching the live Emacs socket requires unsandboxed
(escalated) execution when the harness sandboxes commands; treat socket or path
access errors in a sandbox as permission restrictions rather than a stopped
server, and report the server unavailable only if the unsandboxed call fails.

`publish` exports configured public Org sources, commits generated site files, and
pushes the configured upstream. Treat that full external effect as intentional only
when the user asked to publish; an export request alone never implies publication.
