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

Invoke via `emacsclient --eval` directly (unsandboxed when sandboxed):

```elisp
(progn
  (load-file "<skill-dir>/scripts/ai-git-commit.el")
  (ai-git-commit-run '(:operation OP ...)))
```

Use `(:operation describe)` to discover operations and
`(:operation describe :target OP)` for schemas.
Report the server unavailable only if an unsandboxed call fails.

Before commit/amend, inspect `context` for the exact intended paths. Use full detail
only when boundaries, risk, or independent change groups matter. Split changes when
one truthful rationale does not cover all of them.

Never invent issues, tests, products, or impact. Keep routine validation out of the
commit narrative unless the user explicitly asks to preserve it in history.

If the Emacs server is confirmed unavailable, read-only review may fall back to
scoped `git status` / `git diff`; do not bypass the facade for `commit` or
`amend` unless the user explicitly asks to proceed with plain `git`.
