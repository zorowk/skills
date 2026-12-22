;;; skill-git-worktree-tests.el --- Shared Git worktree helper tests -*- lexical-binding: t; -*-

;;; Code:

(require 'test-helper)

(skill-tests-require-magit)
(skill-tests-load "common/scripts/skill-git.el")

(defun skill-git-tests-git (directory &rest args)
  "Run Git ARGS in DIRECTORY using the shared test helper."
  (let ((default-directory (file-name-as-directory directory)))
    (apply #'skill-tests-git args)))

(defmacro skill-git-tests-with-origin (&rest body)
  "Run BODY with a local bare origin, a source repository, and ROOT."
  (declare (indent 0) (debug t))
  `(let* ((root (make-temp-file "skill-git-worktree-" t))
          (origin (expand-file-name "origin.git" root))
          (source (expand-file-name "source" root)))
     (unwind-protect
         (progn
           (make-directory origin)
           (make-directory source)
           (skill-git-tests-git origin "init" "--bare" "-q" ".")
           (skill-git-tests-git source "init" "-q")
           (skill-git-tests-git source "config" "user.name" "Skill Tests")
           (skill-git-tests-git source "config" "user.email" "tests@example.invalid")
           (skill-git-tests-git source "checkout" "-b" "main")
           (with-temp-file (expand-file-name "README.md" source)
             (insert "source\n"))
           (skill-git-tests-git source "add" "README.md")
           (skill-git-tests-git source "commit" "-q" "-m" "initial")
           (skill-git-tests-git source "remote" "add" "origin" origin)
           (skill-git-tests-git source "push" "-q" "-u" "origin" "main")
           (skill-git-tests-git origin "symbolic-ref" "HEAD" "refs/heads/main")
           (skill-git-tests-git source "remote" "set-head" "origin" "-a")
           ,@body)
       (delete-directory root t))))

(ert-deftest skill-git-fetch-and-default-branch-refuse-guessing ()
  (skill-git-tests-with-origin
    (should (skill-git-fetch-origin source))
    (should (equal (skill-git-default-branch source) "main"))
    (skill-git-tests-git source "symbolic-ref" "-d" "refs/remotes/origin/HEAD")
    (should-error (skill-git-default-branch source) :type 'error)))

(ert-deftest skill-git-worktree-ensure-creates-reuses-and-validates ()
  (skill-git-tests-with-origin
    (let* ((path (expand-file-name "source-bug-3856" root))
           (created (skill-git-worktree-ensure
                     source path "bug/3856" "origin/main")))
      (should (plist-get created :created))
      (should-not (plist-get created :reused))
      (should (equal (plist-get created :base) "origin/main"))
      (should (file-directory-p path))
      (should (skill-git-worktree-valid-p source path "bug/3856"))
      (should (skill-git-branch-exists-p source "bug/3856"))
      (should-not (skill-git-worktree-valid-p source path "bug/9999"))
      (should (seq-some
               (lambda (entry)
                 (equal (plist-get entry :path)
                        (file-name-as-directory (file-truename path))))
               (skill-git-worktree-list source)))
      (should (= 2 (length (skill-git-worktree-list source))))
      (let ((reused (skill-git-worktree-ensure
                     source path "bug/3856" "origin/main")))
        (should (plist-get reused :reused))
        (should-not (plist-get reused :created)))
      (should (equal (skill-git-source-repositories root)
                     (list (file-name-as-directory (file-truename source)))))
      (should (equal (skill-git-source-repositories source)
                     (list (file-name-as-directory (file-truename source)))))
      (skill-git-tests-git source "worktree" "remove" path)
      (should-not (file-directory-p path))
      (let ((recreated (skill-git-worktree-ensure
                        source path "bug/3856" "origin/main")))
        (should (plist-get recreated :created))
        (should-not (plist-get recreated :base))
        (should (skill-git-worktree-valid-p source path "bug/3856"))))))

(ert-deftest skill-git-worktree-ensure-refuses-conflicting-path ()
  (skill-git-tests-with-origin
    (let ((path (expand-file-name "source-task-3516" root)))
      (make-directory path)
      (with-temp-file (expand-file-name "notes.txt" path)
        (insert "keep\n"))
      (should-error (skill-git-worktree-ensure
                     source path "task/3516" "origin/main")
                    :type 'error)
      (should (file-exists-p (expand-file-name "notes.txt" path))))))

(provide 'skill-git-worktree-tests)

;;; skill-git-worktree-tests.el ends here
