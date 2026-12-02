---
name: git-commit
description: >-
  Inspect or review Git changes, generate evidence-backed commit messages, and perform explicitly
  requested commit or amend operations. Use when the user asks to review changes, prepare a commit
  message, commit, or amend.
---

# Git Commit

```text
truthful-commit? := one message accurately describes every included change
                    AND no change needs a materially different rationale
```

A feature and its focused tests can form one truthful commit. An unrelated
documentation cleanup bundled with that feature cannot.

Invoke the facade with one self-loading expression:

```elisp
(progn
  (load-file "<skill-dir>/scripts/ai-git-commit.el")
  (ai-git-commit-run REQUEST))
```

`REQUEST` is `'(:operation OP ...)`; query `'(:operation describe)` or
`'(:operation describe :target OP)` when parameters are uncertain instead of
reading implementation source.

Run `emacsclient --eval` directly without shell wrappers so prefix approvals can
match `emacsclient --eval`. Reaching the live Emacs socket requires unsandboxed
(escalated) execution when the harness sandboxes commands; treat socket or path
access errors in a sandbox as permission restrictions rather than a stopped
server, and report the server unavailable only if the unsandboxed call fails.

Before commit/amend, inspect `context` for the exact intended paths. Use full detail
only when boundaries, risk, or independent change groups matter. Split changes when
one truthful rationale does not cover all of them.

Never invent issues, tests, products, or impact. Keep routine validation out of the
commit narrative unless the user explicitly asks to preserve it in history.

## Emacs-server fallback

When the Emacs server is confirmed unavailable after an unsandboxed `emacsclient`
call, read-only review and diff inspection may fall back to scoped `git status`
and `git diff` commands while noting the facade was unavailable. Do not silently
bypass the facade for `commit` or `amend`; report the server unavailable and
commit with plain `git` only if the user explicitly asks to proceed without the
facade.
