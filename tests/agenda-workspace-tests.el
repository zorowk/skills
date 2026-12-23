;;; agenda-workspace-tests.el --- Agenda workspace facade and runner tests -*- lexical-binding: t; -*-

;;; Code:

(require 'test-helper)

(require 'org-agenda)

(skill-tests-load-many
 '(
   "common/scripts/skill-runtime.el"
   "common/scripts/skill-org.el"
   "common/scripts/skill-git.el"
   "agenda-workspace/scripts/agenda-workspace.el"
   "agenda-workspace/scripts/agenda-workspace-runner.el"))

(defvar org-agenda-files)
(defvar org-todo-keywords)
(defvar org-todo-keyword-faces)

(defmacro agenda-workspace-tests-with-file (&rest body)
  "Run BODY with an isolated Org agenda file and task directory."
  (declare (indent 0) (debug t))
  `(let* ((root (make-temp-file "agenda-workspace-" t))
          (dir (expand-file-name "taskdir" root))
          (file (expand-file-name "tasks.org" root))
          (org-agenda-files (list file))
          (org-id-locations-file (expand-file-name "ids" root))
          (org-id-locations nil)
          (org-todo-keywords
           '((sequence "TODO(t)" "WORKING(w)" "DECIDING(x)" "REVIEW(r)" "|"
                       "DONE(d)" "CANCELLED(c@/!)")))
          (agenda-workspace-runner--tasks (make-hash-table :test #'equal))
          (agenda-workspace-runner--batch nil)
          (agenda-workspace-runner--codex-queue nil)
          (agenda-workspace-runner--draining-codex-queue nil)
          (org-todo-keyword-faces nil)
          (inhibit-message t)
          (message-log-max nil))
     (unwind-protect
         (progn
           (make-directory dir t)
           (with-temp-file org-id-locations-file (insert "()\n"))
           (with-temp-file file (insert "* Tasks\n"))
           ,@body)
       (dolist (path (list file org-id-locations-file))
         (when-let* ((buffer (get-file-buffer path)))
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (kill-buffer buffer)))
       (delete-directory root t))))

(defun agenda-workspace-tests-write (file content)
  "Replace FILE's contents with CONTENT, resetting any live buffer."
  (when-let* ((buffer (get-file-buffer file)))
    (with-current-buffer buffer (set-buffer-modified-p nil))
    (kill-buffer buffer))
  (with-temp-file file (insert content)))

(defun agenda-workspace-tests-error-code (result)
  "Return RESULT's structured error code."
  (plist-get (plist-get result :error) :code))

(defun agenda-workspace-tests-start-at-point (file &optional heading-regexp)
  "Run the agenda shortcut command on the first matching heading in FILE."
  (with-current-buffer (find-file-noselect file)
    (org-with-wide-buffer
     (goto-char (point-min))
     (unless (re-search-forward (or heading-regexp "^\\*+ TODO ") nil t)
       (error "No matching task heading in test file"))
     (beginning-of-line)
     (cl-letf (((symbol-function 'display-buffer)
                (lambda (&rest _) nil)))
       (agenda-workspace-runner-start-at-point)))))

(defun agenda-workspace-tests-file-text (file)
  "Return FILE's current buffer or disk text."
  (if-let* ((buffer (get-file-buffer file)))
      (with-current-buffer buffer (buffer-string))
    (with-temp-buffer (insert-file-contents file) (buffer-string))))

(defmacro agenda-workspace-tests-with-shell-stubs (vars &rest body)
  "Run BODY with shell stubs recording into VARS plist.

VARS is a symbol bound to a plist with :subscriptions, :unsubscribed,
:prompts, :launched-cwd, :resumed-session, and :shell-buffer."
  (declare (indent 1) (debug t))
  `(let* ((,vars (list :subscriptions nil :unsubscribed nil :prompts nil
                       :launched-cwd nil :resumed-session nil
                       :shell-buffer (generate-new-buffer " *aw-shell*"))))
     (unwind-protect
         (cl-letf
             (((symbol-function 'agenda-workspace-runner--require-agent-shell)
               (lambda () t))
              ((symbol-function 'agenda-workspace-runner--resolve-agent-config)
               (lambda (identifier)
                 (if (equal identifier "missing")
                     (error "Agent is not configured or unavailable: missing")
                   (list (cons :identifier
                               (intern (downcase (or identifier "omp"))))))))
              ((symbol-function 'agenda-workspace-runner--new-shell)
               (lambda (_config cwd)
                 (plist-put ,vars :launched-cwd cwd)
                 (plist-get ,vars :shell-buffer)))
              ((symbol-function 'agenda-workspace-runner--resume-shell)
               (lambda (_config cwd session)
                 (plist-put ,vars :launched-cwd cwd)
                 (plist-put ,vars :resumed-session session)
                 (plist-get ,vars :shell-buffer)))
              ((symbol-function 'agent-shell-config-options)
               (lambda () '(((:category . "mode") (:current-value . "read-only")))))
              ((symbol-function 'agent-shell-subscribe-to)
               (lambda (&rest args)
                 (plist-put ,vars :subscriptions
                            (cons args (plist-get ,vars :subscriptions)))
                 (length (plist-get ,vars :subscriptions))))
              ((symbol-function 'agent-shell-unsubscribe)
               (lambda (&rest args)
                 (plist-put ,vars :unsubscribed
                            (cons args (plist-get ,vars :unsubscribed)))))
              ((symbol-function 'agent-shell-session-id)
               (lambda (&rest _) "session-123"))
              ((symbol-function 'agent-shell-initialized-p)
               (lambda (&rest _) nil))
              ((symbol-function 'agent-shell-insert)
               (lambda (&rest args)
                 (plist-put ,vars :prompts
                            (cons args (plist-get ,vars :prompts)))
                 t)))
           ,@body)
       (when (buffer-live-p (plist-get ,vars :shell-buffer))
         (kill-buffer (plist-get ,vars :shell-buffer))))))

(defun agenda-workspace-tests-subscription (stubs event)
  "Return subscription args in STUBS for EVENT."
  (seq-find (lambda (args) (eq (plist-get args :event) event))
            (plist-get stubs :subscriptions)))

(defun agenda-workspace-tests-fire (stubs event)
  "Fire the subscribed callback in STUBS for EVENT."
  (let* ((args (agenda-workspace-tests-subscription stubs event))
         (callback (plist-get args :on-event)))
    (unless callback (error "No subscription for %S" event))
    (funcall callback nil)))

(defun agenda-workspace-tests-fire-all (stubs event)
  "Fire every subscribed callback in STUBS for EVENT."
  (dolist (args (reverse (plist-get stubs :subscriptions)))
    (when (eq (plist-get args :event) event)
      (funcall (plist-get args :on-event) nil))))

(ert-deftest agenda-workspace-body-skips-comments ()
  (with-temp-buffer
    (org-mode)
    (insert "* Task\n# WORKFLOW: [analyze|plan|verify]\n# TAG: [TASK|BUG]\n")
    (should (equal (agenda-workspace--entry-body) ""))
    (insert "Details\n#+begin_src sh\n# keep\n#+end_src\n")
    (should (equal (agenda-workspace--entry-body)
                   "Details\n#+begin_src sh\n# keep\n#+end_src"))))

(ert-deftest agenda-workspace-body-is-local-and-preserves-other-drawers ()
  (with-temp-buffer
    (org-mode)
    (insert "* Previous\n* TODO Job\nSCHEDULED: <2026-12-22 Tue>\n"
            ":PROPERTIES:\n:ID: job\n:END:\n"
            ":LOGBOOK:\nfirst\n:END:\n"
            "Before\n:NOTES:\nkeep\n:END:\n"
            ":LOGBOOK:\nsecond\n:END:\nAfter\n"
            "** Child\nchild text\n* Next\n")
    (goto-char (point-min))
    (search-forward "Before")
    (let ((original (point))
          (parse (symbol-function 'org-element-parse-buffer))
          bounds)
      (cl-letf (((symbol-function 'org-element-parse-buffer)
                 (lambda (&rest args)
                   (setq bounds (cons (point-min) (point-max)))
                   (apply parse args))))
        (should (equal (agenda-workspace--entry-body)
                       "Before\n:NOTES:\nkeep\n:END:\nAfter")))
      (should (= (point) original))
      (should-not (buffer-narrowed-p))
      (should (= (car bounds) (org-entry-beginning-position)))
      (should (= (cdr bounds) (org-entry-end-position))))))

(ert-deftest agenda-workspace-session-protocol-and-logbook ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** WORKING [#A] 3856: Scaling task :BUG:\n"
       ":PROPERTIES:\n:ID: task-1\n"
       ":DIR: " dir "\n:AGENT: omp\n:AGENT_SESSION: sess-1\n:END:\n"
       "Body with https://example.com/spec\n"
       ":LOGBOOK:\n"
       "- Note taken on [2026-12-22 Tue 09:00] \\\\\n"
       "  user analysis line\n"
       ":END:\n"
       "** WORKING [#B] 3516: Other task :TASK:\n"
       ":PROPERTIES:\n:ID: task-2\n"
       ":DIR: " dir "\n:AGENT: omp\n:AGENT_SESSION: sess-2\n:END:\n"))
    (let* ((bad (agenda-workspace-run
                 '(:operation note :id "task-1" :session "wrong" :text "nope")))
           (long-text (concat "Root cause https://github.com/example/repo/pull/34\n"
                              (make-string 1700 ?x)))
           (note (agenda-workspace-run
                  (list :operation 'note :id "task-1" :session "sess-1"
                        :text long-text))))
      (should (eq (plist-get bad :status) 'blocked))
      (should (eq (agenda-workspace-tests-error-code bad) 'conflict))
      (should (eq (plist-get note :status) 'ok))
      (should (equal (plist-get (plist-get note :data) :todo) "WORKING"))
      (let ((text (agenda-workspace-tests-file-text file)))
        (should (string-match-p "\\[AI:omp\\]" text))
        (should (string-match-p "pull/34" text))
        (should (> (length text) 1800)))
      (let ((progress (agenda-workspace-run
                       '(:operation progress :id "task-1" :session "sess-1"
                         :text "line one\nline two"))))
        (should (eq (plist-get progress :status) 'ok))
        (should (plist-get (plist-get progress :data) :flagged))
        (should (equal (plist-get (plist-get progress :data) :flagging-note)
                       "line one\nline two")))
      (let ((decide (agenda-workspace-run
                     '(:operation decide :id "task-1" :session "sess-1"
                       :text "Need user choice"))))
        (should (eq (plist-get decide :status) 'ok))
        (should (equal (plist-get (plist-get decide :data) :todo) "DECIDING"))
        (should (plist-get (plist-get decide :data) :flagged))
        (should (equal (plist-get (plist-get decide :data) :flagging-note)
                       "Need user choice"))
        (should-not (string-match-p "\\[AI:omp\\] \\[decision\\]"
                                    (agenda-workspace-tests-file-text file)))
        (let ((buffer (find-file-noselect file)))
          (with-current-buffer buffer
            (org-with-wide-buffer
             (goto-char (point-min))
             (re-search-forward "^\\*\\* DECIDING ")
             (should-not
              (seq-some (lambda (note)
                          (string-match-p "Need user choice"
                                          (plist-get note :text)))
                        (skill-org-log-notes)))))
          (kill-buffer buffer)))
      (let ((after (agenda-workspace-run
                    '(:operation note :id "task-1" :session "sess-1"
                      :text "too late"))))
        (should (eq (agenda-workspace-tests-error-code after) 'conflict)))
      (let ((complete (agenda-workspace-run
                       '(:operation complete :id "task-2" :session "sess-2"
                         :text "Result text"))))
        (should (eq (plist-get complete :status) 'ok))
        (should (equal (plist-get (plist-get complete :data) :todo) "REVIEW"))
        (should-not (plist-get (plist-get complete :data) :flagged))
        (should-not (plist-get (plist-get complete :data) :flagging-note))
        (should (string-match-p "\\[AI:omp\\]"
                                (agenda-workspace-tests-file-text file))))
      (let ((listed (agenda-workspace-run '(:operation list :tags ("BUG")))))
        (should (eq (plist-get listed :status) 'ok))
        (should (= (plist-get listed :count) 1))
        (let ((task (car (plist-get listed :data))))
          (should (equal (plist-get task :id) "task-1"))
          (should (equal (plist-get task :agent) "omp"))
          (should (equal (plist-get task :session) "sess-1"))
          (should (equal (plist-get task :todo) "DECIDING")))))))

(ert-deftest agenda-workspace-answer-clears-flags-without-note ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** DECIDING 3856: Decide :BUG:FLAGGED:\n"
       ":PROPERTIES:\n:ID: task-decide\n"
       ":DIR: " dir "\n:AGENT: omp\n:AGENT_SESSION: sess-decide\n"
       ":THEFLAGGINGNOTE: Need input\n:END:\n"))
    (let ((unauthorized
           (agenda-workspace-run
            '(:operation answer :id "task-decide"))))
      (should (eq (agenda-workspace-tests-error-code unauthorized)
                  'authorization-required)))
    (let* ((result
            (agenda-workspace-run
             '(:operation answer :id "task-decide"
               :authorization explicit)))
           (data (plist-get result :data)))
      (should (eq (plist-get result :status) 'ok))
      (should (equal (plist-get data :todo) "TODO"))
      (should-not (plist-get data :flagged))
      (should-not (plist-get data :flagging-note))
      (let ((buffer (find-file-noselect file)))
        (with-current-buffer buffer
          (org-with-wide-buffer
           (goto-char (point-min))
           (re-search-forward "^\\*\\* TODO ")
           (should (equal (org-entry-get nil "AGENT_SESSION")
                          "sess-decide"))
           (should-not (org-entry-get nil "THEFLAGGINGNOTE"))
           (should-not (member "FLAGGED" (org-get-tags nil t)))
           (should-not (skill-org-log-notes))))
        (kill-buffer buffer))
      (let ((second
             (agenda-workspace-run
              '(:operation answer :id "task-decide"
                :authorization explicit))))
        (should (eq (agenda-workspace-tests-error-code second) 'conflict)))
      (let* ((listed (agenda-workspace-run '(:operation list)))
             (task (seq-find (lambda (item)
                               (equal (plist-get item :id) "task-decide"))
                             (plist-get listed :data))))
        (should (equal (plist-get task :todo) "TODO"))
        (should-not (plist-get task :flagging-note))))))

(ert-deftest agenda-workspace-dispatch-multiple-active-tasks ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: First :BUG:\n"
       ":PROPERTIES:\n:ID: task-first\n:DIR: " dir "\n:END:\n"
       "** TODO 3516: Second :BUG:\n"
       ":PROPERTIES:\n:ID: task-second\n:DIR: " dir "\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (should (eq (plist-get (agenda-workspace-tests-start-at-point
                              file "^\\*\\* TODO 3856")
                             :status)
                  'started))
      (agenda-workspace-tests-fire stubs 'init-finished)
      (should (eq (plist-get (agenda-workspace-tests-start-at-point
                              file "^\\*\\* TODO 3516")
                             :status)
                  'started))
      (agenda-workspace-tests-fire stubs 'init-finished)
      (should (= (hash-table-count agenda-workspace-runner--tasks) 2))
      (should (string-match-p
               "⚙ 2" (or (agenda-workspace-runner-mode-line) "")))
      (let ((result
             (agenda-workspace-run
              '(:operation complete :id "task-first"
                :session "session-123" :text "first result"))))
        (should (eq (plist-get result :status) 'ok)))
      (should (= (hash-table-count agenda-workspace-runner--tasks) 1))
      (should (string-match-p
               "⚙ 1" (or (agenda-workspace-runner-mode-line) "")))
      (let ((result
             (agenda-workspace-run
              '(:operation complete :id "task-second"
                :session "session-123" :text "second result"))))
        (should (eq (plist-get result :status) 'ok)))
      (should (= (hash-table-count agenda-workspace-runner--tasks) 0))
      (should-not (agenda-workspace-runner-mode-line)))))

(ert-deftest agenda-workspace-context-edit-scope-and-session ()
  (let* ((agenda-workspace-runner--tasks (make-hash-table :test #'equal))
         (stage (list :edits t))
         (context (list :cwd default-directory :document-only nil
                        :worktrees '((:worktree "/work/task"))))
         (session "active"))
    (puthash "id" (list :phase 'running :buffer (current-buffer)
                        :info (list :title "Task" :stage stage) :context context)
             agenda-workspace-runner--tasks)
    (cl-letf (((symbol-function 'agent-shell-session-id) (lambda (&rest _) session)))
      (cl-flet ((scope () (plist-get (agenda-workspace-runner-context
                                      default-directory "Task") :editable-worktrees)))
        (should (equal (scope) '("/work/task")))
        (plist-put stage :edits nil)
        (should-not (scope))
        (plist-put stage :edits t)
        (plist-put context :document-only t)
        (should-not (scope))
        (setq session nil)
        (should-error (scope) :type 'user-error)))))

(ert-deftest agenda-workspace-dispatch-runs-new-session-and-is-idempotent ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO [#A] 3856: Scaling task :BUG:\n"
       ":PROPERTIES:\n:ID: task-3856\n:DIR: " dir "\n:END:\n"
       "Fix the scaling issue https://example.com/bug\n"
       ":LOGBOOK:\n"
       "- Note taken on [2026-12-22 Tue 09:00] \\\\\n"
       "  user pre-analysis\n"
       ":END:\n"
       "** DONE 9999: Ignored :BUG:\n"
       ":PROPERTIES:\n:ID: task-done\n:DIR: " dir "\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (let ((outcome (agenda-workspace-tests-start-at-point file)))
        (should (equal (plist-get outcome :id) "task-3856"))
        (should (eq (plist-get outcome :status) 'started))
        (should (equal (plist-get stubs :launched-cwd) dir))
        (let ((buffer (find-file-noselect file)))
          (with-current-buffer buffer
            (org-with-wide-buffer
             (goto-char (point-min))
             (re-search-forward "^\\*\\* WORKING ")
             (should (equal (org-get-todo-state) "WORKING"))
             (should (equal (org-entry-get nil "AGENT") "omp"))
             (should-not (org-entry-get nil "AGENT_TOKEN"))
             (should-not (org-entry-get nil "AGENT_SESSION")))))
        (should (agenda-workspace-tests-subscription stubs 'init-finished))
        (should (agenda-workspace-tests-subscription stubs 'turn-complete))
        (agenda-workspace-tests-fire stubs 'init-finished)
        (let* ((prompt-args (car (plist-get stubs :prompts)))
               (prompt (plist-get prompt-args :text)))
          (should (stringp prompt))
          (should (string-match-p "3856: Scaling task" prompt))
          (should (string-match-p "user pre-analysis" prompt))
          (should (string-match-p "https://example.com/bug" prompt))
          (should (string-suffix-p "Use the agenda-workspace skill." prompt))
          (dolist (fragment '("session-123" "task-3856" "Execution rules" "base64"
                              "emacsclient" "SKILL.md" "Current stage"))
            (should-not (string-search fragment prompt)))
          (let ((ctx (agenda-workspace-runner-context dir "3856: Scaling task")))
            (should (equal (plist-get ctx :id) "task-3856"))
            (should (equal (plist-get ctx :session) "session-123"))
            (should (plist-get ctx :document-only)))
          (should-error (agenda-workspace-runner-context dir "other") :type 'user-error))
        (let ((buffer (find-file-noselect file)))
          (with-current-buffer buffer
            (org-with-wide-buffer
             (goto-char (point-min))
             (re-search-forward "^\\*\\* WORKING ")
             (should (equal (org-entry-get nil "AGENT_SESSION") "session-123"))
               (let ((session (org-entry-get nil "AGENT_SESSION")))
                 (should (equal session "session-123"))
                 (should-error
                  (agenda-workspace-tests-start-at-point file "^\\*\\* WORKING ")
                  :type 'user-error)
                 (let ((complete
                        (agenda-workspace-run
                         (list :operation 'complete :id "task-3856"
                               :session session :text "finished"))))
                 (should (eq (plist-get complete :status) 'ok)))
               (should-not (gethash "task-3856"
                                    agenda-workspace-runner--tasks))))))
        (should-not (agenda-workspace-runner-mode-line))
        (should (plist-get stubs :unsubscribed))))))

(ert-deftest agenda-workspace-turn-complete-without-report-enters-deciding ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: Task :BUG:\n"
       ":PROPERTIES:\n:ID: task-3856\n:DIR: " dir "\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (agenda-workspace-tests-start-at-point file)
      (agenda-workspace-tests-fire stubs 'init-finished)
      (agenda-workspace-tests-fire stubs 'turn-complete)
      (should (plist-get stubs :unsubscribed))
      (let ((buffer (find-file-noselect file)))
        (with-current-buffer buffer
          (org-with-wide-buffer
           (goto-char (point-min))
           (re-search-forward "^\\*\\* DECIDING ")
           (should (member "FLAGGED" (org-get-tags nil t)))
           (should (string-match-p "without calling decide or complete"
                                   (or (org-entry-get nil "THEFLAGGINGNOTE") "")))
           (should-not (string-match-p "\\[AI:omp\\] \\[decision\\]"
                                       (buffer-string))))))
      (should-not (gethash "task-3856" agenda-workspace-runner--tasks)))))

(ert-deftest agenda-workspace-session-resume-uses-agent-shell-and-human-notes ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: Resume task :BUG:\n"
       ":PROPERTIES:\n:ID: task-3856\n:DIR: " dir "\n:AGENT: omp\n"
       ":AGENT_SESSION: sess-1\n"
       ":THEFLAGGINGNOTE: AI progress only\n:END:\n"
       ":LOGBOOK:\n"
       "- Note taken on [2026-12-22 Tue 10:00] \\\\ [AI:omp]\n"
       "  old analysis\n"
       "- Note taken on [2026-12-22 Tue 10:05] \\\\\n"
       "  use approach B\n"
       ":END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (cl-letf (((symbol-function 'agenda-workspace-runner--new-shell)
                 (lambda (&rest _) (error "must resume, not start new")))
                ((symbol-function 'agenda-workspace-runner--resume-shell)
                 (lambda (_config cwd session)
                   (plist-put stubs :launched-cwd cwd)
                   (plist-put stubs :resumed-session session)
                   (plist-get stubs :shell-buffer)))
                ((symbol-function 'agent-shell-session-id)
                 (lambda (&rest _) "sess-1")))
        (let ((outcome (agenda-workspace-tests-start-at-point file)))
          (should (eq (plist-get outcome :status) 'started))
          (should (equal (plist-get stubs :resumed-session) "sess-1"))
          (should (agenda-workspace-tests-subscription stubs 'session-restored))
          (should (agenda-workspace-tests-fire stubs 'session-restored))
          (let ((prompt (plist-get (car (plist-get stubs :prompts)) :text)))
            (should (equal prompt "use approach B"))
            (should-not (string-match-p "emacsclient --eval" prompt))
            (should-not (string-match-p "Execution rules" prompt))
            (should-not (string-match-p "old analysis" prompt))
            (should-not (string-match-p "AI progress only" prompt)))
          (let ((buffer (find-file-noselect file)))
            (with-current-buffer buffer
              (org-with-wide-buffer
               (goto-char (point-min))
               (re-search-forward "^\\*\\* WORKING ")
               (should (equal (org-entry-get nil "AGENT_SESSION") "sess-1"))
               (should-not (org-entry-get nil "THEFLAGGINGNOTE"))
               (should-not (member "FLAGGED" (org-get-tags nil t)))
               (should (equal (org-entry-get nil "AGENT_SESSION")
                              "sess-1"))))))))))

(ert-deftest agenda-workspace-session-resume-without-flag-note-sends-nothing ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: Idle resume :BUG:\n"
       ":PROPERTIES:\n:ID: task-idle\n:DIR: " dir "\n:AGENT: omp\n"
       ":AGENT_SESSION: sess-1\n"
       ":THEFLAGGINGNOTE: AI progress only\n:END:\n"
       ":LOGBOOK:\n"
       "- Note taken on [2026-12-22 Tue 10:00] \\\\ [AI:omp]\n"
       "  old analysis\n"
       ":END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (cl-letf (((symbol-function 'agenda-workspace-runner--new-shell)
                 (lambda (&rest _) (error "must resume, not start new")))
                ((symbol-function 'agenda-workspace-runner--resume-shell)
                 (lambda (_config _cwd session)
                   (plist-put stubs :resumed-session session)
                   (plist-get stubs :shell-buffer)))
                ((symbol-function 'agent-shell-session-id)
                 (lambda (&rest _) "sess-1")))
        (let ((outcome (agenda-workspace-tests-start-at-point file)))
          (should (eq (plist-get outcome :status) 'started))
          (should (equal (plist-get stubs :resumed-session) "sess-1"))
          (should (agenda-workspace-tests-fire stubs 'session-restored))
          (should-not (plist-get stubs :prompts))
          (with-current-buffer (find-file-noselect file)
            (org-with-wide-buffer
             (goto-char (point-min))
             (re-search-forward "^\\*\\* WORKING ")
             (should-not (org-entry-get nil "AGENT_TOKEN"))
             (should (equal (org-entry-get nil "AGENT_SESSION") "sess-1")))))))))

(ert-deftest agenda-workspace-resume-error-enters-deciding-without-new-shell ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: Resume task :BUG:\n"
       ":PROPERTIES:\n:ID: task-resume\n:DIR: " dir "\n:AGENT: omp\n"
       ":AGENT_SESSION: missing-session\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (cl-letf (((symbol-function 'agenda-workspace-runner--new-shell)
                 (lambda (&rest _) (error "must not start a new session")))
                ((symbol-function 'agenda-workspace-runner--resume-shell)
                 (lambda (_config _cwd session)
                   (plist-put stubs :resumed-session session)
                   (plist-get stubs :shell-buffer))))
        (let ((outcome (agenda-workspace-tests-start-at-point file)))
          (should (eq (plist-get outcome :status) 'started))
          (should (equal (plist-get stubs :resumed-session) "missing-session")))
        (should (agenda-workspace-tests-subscription stubs 'session-restored))
        (agenda-workspace-tests-fire stubs 'error)
        (with-current-buffer (find-file-noselect file)
          (org-with-wide-buffer
           (goto-char (point-min))
           (re-search-forward "^\\*\\* DECIDING ")
           (should (member "FLAGGED" (org-get-tags nil t)))
           (should (string-match-p "agent-shell reported an error"
                                   (or (org-entry-get nil "THEFLAGGINGNOTE") "")))
           (should (equal (org-entry-get nil "AGENT_SESSION")
                          "missing-session"))))
        (should-not (gethash "task-resume" agenda-workspace-runner--tasks))))))

(ert-deftest agenda-workspace-dispatch-validation-failures-become-deciding ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 1: Missing dir :BUG:\n"
       ":PROPERTIES:\n:ID: task-nodir\n:END:\n"
       "** TODO 2: Both tags :BUG:TASK:\n"
       ":PROPERTIES:\n:ID: task-both\n:DIR: " dir "\n:END:\n"
       "** TODO 3: Missing agent :BUG:\n"
       ":PROPERTIES:\n:ID: task-agent\n:DIR: " dir "\n:AGENT: missing\n:END:\n"
       "** TODO 4: Other tag :TASK:\n"
       ":PROPERTIES:\n:ID: task-other\n:DIR: " dir "\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (dolist (pattern '("^\\*\\* TODO 1:" "^\\*\\* TODO 2:" "^\\*\\* TODO 3:"))
        (let ((outcome (agenda-workspace-tests-start-at-point file pattern)))
          (should (eq (plist-get outcome :status) 'deciding))))
      (should-not (plist-get stubs :prompts))
      (should-not (plist-get stubs :subscriptions))
      (let ((buffer (find-file-noselect file)))
        (with-current-buffer buffer
          (dolist (id '("task-nodir" "task-both" "task-agent"))
            (goto-char (point-min))
            (org-with-wide-buffer
             (search-forward (concat ":ID: " id))
             (org-back-to-heading t)
             (should (equal (org-get-todo-state) "DECIDING"))
             (should (member "FLAGGED" (org-get-tags nil t)))
             (should (org-entry-get nil "THEFLAGGINGNOTE"))
             (should-not (string-match-p "\\[AI:omp\\] \\[decision\\]"
                                         (buffer-substring-no-properties
                                          (point) (point-max))))))
          (goto-char (point-min))
          (org-with-wide-buffer
           (search-forward ":ID: task-other")
           (org-back-to-heading t)
           (should (equal (org-get-todo-state) "TODO"))))))))

(ert-deftest agenda-workspace-worktree-path-and-reuse-rules ()
  (let* ((root (make-temp-file "agenda-workspace-paths-" t))
         (container (expand-file-name "tasks/3856" root))
         (repo-inside (expand-file-name "qt6-wayland" container))
         (repo-itself (expand-file-name "foo" root)))
    (unwind-protect
        (progn
          (make-directory repo-inside t)
          (make-directory repo-itself t)
          (should (equal (agenda-workspace-runner--worktree-path
                          repo-itself repo-itself "bug-3856")
                         (expand-file-name "foo-bug-3856" root)))
          (should (equal (agenda-workspace-runner--worktree-path
                          container repo-inside "bug-3856")
                         (expand-file-name "qt6-wayland-bug-3856" container)))
          (let* ((info (list :dir container :branch "bug/3856"
                             :suffix "bug-3856" :mode 'new))
                 (expected (expand-file-name "qt6-wayland-bug-3856" container))
                 (fetched nil))
            (cl-letf (((symbol-function 'skill-git-source-repositories)
                       (lambda (_) (list repo-inside)))
                      ((symbol-function 'skill-git-fetch-origin)
                       (lambda (_) (setq fetched t)))
                      ((symbol-function 'skill-git-default-branch)
                       (lambda (_) "main"))
                      ((symbol-function 'skill-git-worktree-ensure)
                       (lambda (_root path _branch _base)
                         (list :path path :reused nil :created t
                               :base "origin/main"))))
              (let ((context (agenda-workspace-runner--prepare-worktrees info)))
                (should fetched)
                (should (equal (plist-get context :cwd) expected))
                (should (equal (plist-get (car (plist-get context :worktrees))
                                          :worktree)
                               expected))))
            (cl-letf (((symbol-function 'skill-git-source-repositories)
                       (lambda (_) (list repo-inside)))
                      ((symbol-function 'skill-git-worktree-valid-p)
                       (lambda (_root _path _branch) t))
                      ((symbol-function 'skill-git-fetch-origin)
                       (lambda (_) (error "must not fetch on resume")))
                      ((symbol-function 'skill-git-worktree-ensure)
                       (lambda (&rest _) (error "must not create on resume"))))
              (let ((context (agenda-workspace-runner--prepare-worktrees
                              (plist-put (copy-sequence info) :mode 'resume))))
                (should (plist-get (car (plist-get context :worktrees))
                                   :reused))))
            (cl-letf (((symbol-function 'skill-git-source-repositories)
                       (lambda (_) (list repo-inside)))
                      ((symbol-function 'skill-git-worktree-valid-p)
                       (lambda (_root _path _branch) nil)))
              (should-error
               (agenda-workspace-runner--prepare-worktrees
                (plist-put (copy-sequence info) :mode 'resume)))))
          (cl-letf (((symbol-function 'skill-git-source-repositories)
                     (lambda (_) (list repo-inside)))
                    ((symbol-function 'skill-git-worktree-valid-p)
                     (lambda (_root path branch)
                       (and (equal branch "bug/3856")
                            (equal (directory-file-name path)
                                   (directory-file-name
                                    (expand-file-name "qt6-wayland-bug-3856"
                                                      container)))))))
            (let ((identity
                   (agenda-workspace-runner--task-identity
                    "3856: Task" "task-id" '("BUG"))))
              (should (equal (plist-get
                              (agenda-workspace-runner--prepare-worktrees
                               (append identity (list :dir container :mode 'resume)))
                              :cwd)
                             (expand-file-name "qt6-wayland-bug-3856"
                                               container))))))
      (delete-directory root t))))

(ert-deftest agenda-workspace-branch-prefix-always-follows-task-tag ()
  (dolist (case '(("BUG" "bug/org-id-1" "bug-org-id-1")
                  ("TASK" "task/org-id-1" "task-org-id-1")))
    (let* ((tag (car case))
           (expected-branch (cadr case))
           (expected-suffix (caddr case))
           (identity (agenda-workspace-runner--task-identity
                      "Task without a number" "org-id-1" (list tag))))
      (should (equal (plist-get identity :tag) tag))
      (should (equal (plist-get identity :branch) expected-branch))
      (should (equal (plist-get identity :suffix) expected-suffix)))))

(ert-deftest agenda-workspace-modeline-counts-active-runtimes ()
  (let ((orig (copy-hash-table agenda-workspace-runner--tasks)))
    (unwind-protect
        (progn
          (clrhash agenda-workspace-runner--tasks)
          (puthash "t1"
                   (list :id "t1" :phase 'running
                         :info (list :id "t1") :buffer nil
                         :subscriptions nil)
                   agenda-workspace-runner--tasks)
          (puthash "t2"
                   (list :id "t2" :phase 'restoring
                         :info (list :id "t2") :buffer nil
                         :subscriptions nil)
                   agenda-workspace-runner--tasks)
          (should (string-match-p
                   "⚙ 2"
                   (or (agenda-workspace-runner-mode-line) "")))
          (remhash "t2" agenda-workspace-runner--tasks)
          (should (string-match-p
                   "⚙ 1"
                   (or (agenda-workspace-runner-mode-line) "")))
          (remhash "t1" agenda-workspace-runner--tasks)
          (should-not (agenda-workspace-runner-mode-line)))
      (clrhash agenda-workspace-runner--tasks)
      (maphash (lambda (id runtime)
                 (puthash id runtime agenda-workspace-runner--tasks))
               orig))))

(ert-deftest agenda-workspace-schema-and-describe ()
  (let ((description (agenda-workspace-run '(:operation describe)))
        (unknown (agenda-workspace-run '(:operation unknown))))
    (should (eq (plist-get description :status) 'ok))
    (let ((operations (plist-get (plist-get description :data) :operations)))
      (dolist (operation '(preflight list describe note progress
                           decide complete finish dispatch answer))
        (should (memq operation operations))))
    (should (eq (agenda-workspace-tests-error-code unknown) 'invalid-request))))

(ert-deftest agenda-workspace-workflow-note-decide-answer ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** WORKING 3856: Workflow task :BUG:\n"
       ":PROPERTIES:\n:ID: workflow-task\n:DIR: " dir "\n"
       ":AGENT: omp\n:AGENT_SESSION: workflow-session\n:END:\n"))
    (let* ((note (skill-tests-workflow-call
                  #'agenda-workspace-run
                  '(:operation note :id "workflow-task"
                    :session "workflow-session"
                    :text "analysis https://example.com/spec")))
           (progress (skill-tests-workflow-call
                      #'agenda-workspace-run
                      '(:operation progress :id "workflow-task"
                        :session "workflow-session" :text "halfway")))
           (decide (skill-tests-workflow-call
                    #'agenda-workspace-run
                    '(:operation decide :id "workflow-task"
                      :session "workflow-session" :text "choose approach")))
           (answer (skill-tests-workflow-call
                    #'agenda-workspace-run
                    '(:operation answer :id "workflow-task"
                      :authorization explicit))))
      (should (eq (plist-get note :status) 'ok))
      (should (eq (plist-get progress :status) 'ok))
      (should (eq (plist-get decide :status) 'ok))
      (should (eq (plist-get answer :status) 'ok))
      (should (equal (plist-get (plist-get answer :data) :todo) "TODO"))
      (should-not (plist-get (plist-get answer :data) :flagging-note))
      (let ((buffer (find-file-noselect file)))
        (with-current-buffer buffer
          (org-with-wide-buffer
           (goto-char (point-min))
           (re-search-forward "^\\*\\* TODO ")
           (let ((notes (skill-org-log-notes)))
             (should (seq-some
                      (lambda (note)
                        (and (plist-get note :ai)
                             (string-match-p "analysis https://example.com/spec"
                                             (plist-get note :text))))
                      notes))
             (should-not (seq-some
                          (lambda (note)
                            (equal (plist-get note :text) "choose B"))
                          notes)))))
        (kill-buffer buffer))
      (skill-tests-record-workflow
       "agenda-workspace note decide answer"
       '((:name "session-scoped note" :passed t)
         (:name "flagging note updated" :passed t)
         (:name "decision enters DECIDING" :passed t)
         (:name "answer clears flags without LOGBOOK note" :passed t))))))

(ert-deftest agenda-workspace-agenda-shortcut-starts-single-entry ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: Agenda shortcut task :BUG:\n"
       ":PROPERTIES:\n:ID: shortcut-task\n:DIR: " dir "\n:END:\n"
       "Shortcut body https://example.com/shortcut\n"
       "** TODO 3516: Other task :BUG:\n"
       ":PROPERTIES:\n:ID: other-task\n:DIR: " dir "\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (cl-letf (((symbol-function 'agenda-workspace-runner--resume-shell)
                 (lambda (&rest _) (error "shortcut must start a new shell")))
                ((symbol-function 'display-buffer)
                 (lambda (&rest _) nil)))
        (with-current-buffer (find-file-noselect file)
          (org-with-wide-buffer
           (goto-char (point-min))
           (re-search-forward "^\\*\\* TODO 3856")
           (beginning-of-line)
           (let ((outcome (agenda-workspace-runner-start-at-point)))
             (should (eq (plist-get outcome :status) 'started))
             (should (equal (plist-get outcome :id) "shortcut-task"))))
          (org-with-wide-buffer
           (goto-char (point-min))
           (re-search-forward "^\\*\\* WORKING 3856")
           (should (equal (org-entry-get nil "ID") "shortcut-task"))
           (should-not (org-entry-get nil "AGENT_TOKEN"))
           (goto-char (point-min))
           (re-search-forward "^\\*\\* TODO 3516")
           (should (equal (org-entry-get nil "ID") "other-task"))))
        (should (equal (plist-get stubs :launched-cwd) dir))
        (should (agenda-workspace-tests-subscription stubs 'init-finished))
        (agenda-workspace-tests-fire stubs 'init-finished)
        (let ((prompt (plist-get (car (plist-get stubs :prompts)) :text)))
          (should (string-match-p "Agenda shortcut task" prompt))
          (should (string-match-p "Shortcut body" prompt))
          (should (string-match-p "https://example.com/shortcut" prompt)))
        (should (gethash "shortcut-task" agenda-workspace-runner--tasks))
        (let ((buffer (find-file-noselect file)))
          (with-current-buffer buffer
            (org-with-wide-buffer
             (goto-char (point-min))
             (re-search-forward "^\\*\\* WORKING 3856")
             (should (equal (org-entry-get nil "AGENT_SESSION") "session-123")))))))))

(ert-deftest agenda-workspace-agenda-mode-marker-dispatches-entry ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: Agenda line task :BUG:\n"
       ":PROPERTIES:\n:ID: agenda-line-task\n:DIR: " dir "\n:END:\n"))
    (let* ((buffer (find-file-noselect file))
           (marker (with-current-buffer buffer
                     (org-with-wide-buffer
                      (goto-char (point-min))
                      (re-search-forward "^\\*\\* TODO 3856")
                      (beginning-of-line)
                      (point-marker)))))
      (unwind-protect
          (with-temp-buffer
            (org-agenda-mode)
            (insert "  agenda entry line\n")
            (put-text-property (point-min) (point-max) 'org-hd-marker marker)
            (goto-char (point-min))
            (agenda-workspace-tests-with-shell-stubs stubs
              (let (displayed)
                (cl-letf (((symbol-function 'display-buffer)
                           (lambda (target &rest _) (push target displayed) nil)))
                  (let ((outcome (agenda-workspace-runner-start-at-point)))
                    (should (eq (plist-get outcome :status) 'started))
                    (should (equal (plist-get outcome :id) "agenda-line-task"))
                    (should (equal (plist-get stubs :launched-cwd) dir)))
                  (agenda-workspace-tests-fire stubs 'init-finished))
                (should-not (memq (plist-get stubs :shell-buffer) displayed))
                (should (plist-get (car (plist-get stubs :prompts)) :no-focus)))))
        (set-marker marker nil)))))

(ert-deftest agenda-workspace-shortcut-rejects-non-todo-state ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** WORKING 3856: Working task :BUG:\n"
       ":PROPERTIES:\n:ID: working-task\n:DIR: " dir "\n:END:\n"))
    (with-current-buffer (find-file-noselect file)
      (org-with-wide-buffer
       (goto-char (point-min))
       (re-search-forward "^\\*\\* WORKING ")
       (beginning-of-line)
       (should-error (agenda-workspace-runner-start-at-point)
                     :type 'user-error)
       (should (equal (org-get-todo-state) "WORKING"))))))

(ert-deftest agenda-workspace-answer-command-uses-org-point ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** DECIDING 3856: Decide from org :BUG: :FLAGGED:\n"
       ":PROPERTIES:\n:ID: task-answer\n:DIR: " dir "\n"
       ":THEFLAGGINGNOTE: Need input\n:END:\n"))
    (with-current-buffer (find-file-noselect file)
      (org-with-wide-buffer
       (goto-char (point-min))
       (re-search-forward "^\\*\\* DECIDING ")
       (beginning-of-line)
       (agenda-workspace-runner-answer-at-point)
       (goto-char (point-min))
       (re-search-forward "^\\*\\* TODO ")
       (should (equal (org-entry-get nil "ID") "task-answer"))
       (should-not (org-entry-get nil "THEFLAGGINGNOTE"))
       (should-not (member "FLAGGED" (org-get-tags nil t)))
       (should-not (skill-org-log-notes))))))

(ert-deftest agenda-workspace-preflight-checks-agenda-files ()
  (agenda-workspace-tests-with-file
    (cl-letf (((symbol-function 'agenda-workspace-runner--require-agent-shell)
               (lambda () t))
              ((symbol-function 'agenda-workspace-runner--resolve-agent-config)
               (lambda (_) (list (cons :identifier 'omp)))))
      (let ((ok (agenda-workspace-run '(:operation preflight))))
        (should (eq (plist-get ok :status) 'ok))
        (should (equal (plist-get (plist-get ok :data) :files)
                       (list (expand-file-name file)))))
      (let ((org-agenda-files (list (expand-file-name "missing.org" dir))))
        (let ((blocked (agenda-workspace-run '(:operation preflight))))
          (should (eq (plist-get blocked :status) 'blocked))
          (should (plist-get (plist-get blocked :data) :errors))))
       (cl-letf (((symbol-function 'agenda-workspace-runner--require-agent-shell)
                 (lambda () (error "agent-shell is unavailable"))))
         (let ((blocked (agenda-workspace-run '(:operation preflight))))
           (should (eq (plist-get blocked :status) 'blocked))
           (should (seq-some
                   (lambda (message)
                     (string-match-p "agent-shell is unavailable" message))
                   (plist-get (plist-get blocked :data) :errors)))))
      (agenda-workspace-tests-write
       file "#+TODO: TODO DONE\n* Tasks\n")
      (let ((blocked (agenda-workspace-run '(:operation preflight))))
        (should (eq (plist-get blocked :status) 'blocked))
        (should (seq-some
                 (lambda (message)
                   (string-match-p "missing TODO state WORKING" message))
                 (plist-get (plist-get blocked :data) :errors)))))))

(ert-deftest agenda-workspace-submit-failure-preserves-flag-note ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: Submit failure :BUG:FLAGGED:\n"
       ":PROPERTIES:\n:ID: task-fail\n:DIR: " dir "\n:AGENT: omp\n"
       ":THEFLAGGINGNOTE: keep this note\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (let ((outcome (agenda-workspace-tests-start-at-point file)))
        (should (eq (plist-get outcome :status) 'started)))
      (cl-letf (((symbol-function 'agent-shell-insert)
                 (lambda (&rest _) (error "insert failed"))))
        (agenda-workspace-tests-fire stubs 'init-finished))
      (with-current-buffer (find-file-noselect file)
        (org-with-wide-buffer
         (goto-char (point-min))
         (re-search-forward "^\\*\\* DECIDING ")
         (should-not (org-entry-get nil "AGENT_SESSION"))
         (let ((note (or (org-entry-get nil "THEFLAGGINGNOTE") "")))
           (should (string-match-p "keep this note" note))
           (should (string-match-p "insert failed" note))))))))

(ert-deftest agenda-workspace-submit-nil-preserves-flag-note ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: Submit nil :BUG:FLAGGED:\n"
       ":PROPERTIES:\n:ID: task-nil\n:DIR: " dir "\n:AGENT: omp\n"
       ":THEFLAGGINGNOTE: keep nil note\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (progn
        (should (eq (plist-get (agenda-workspace-tests-start-at-point file)
                               :status)
                    'started))
        (let* ((args (agenda-workspace-tests-subscription stubs 'init-finished))
               (callback (plist-get args :on-event)))
          (cl-letf (((symbol-function 'agent-shell-insert)
                     (lambda (&rest _) nil)))
            (funcall callback nil))))
      (with-current-buffer (find-file-noselect file)
        (org-with-wide-buffer
         (goto-char (point-min))
         (re-search-forward "^\\*\\* DECIDING ")
         (should-not (org-entry-get nil "AGENT_SESSION"))
         (let ((note (or (org-entry-get nil "THEFLAGGINGNOTE") "")))
           (should (string-match-p "keep nil note" note))
           (should (string-match-p "did not accept" note))))))))

(ert-deftest agenda-workspace-transport-base64-roundtrip ()
  (let ((text "中文结论 'single' \"double\"\nsecond line"))
    (should (equal (agenda-workspace--transport-decode
                    (agenda-workspace--transport-encode text))
                   text))))

(ert-deftest agenda-workspace-resume-fallback-to-new-session-enters-deciding ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: Missing session :BUG:\n"
       ":PROPERTIES:\n:ID: task-missing\n:DIR: " dir "\n:AGENT: omp\n"
       ":AGENT_SESSION: missing-session\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (cl-letf (((symbol-function 'agent-shell-session-id)
                 (lambda (&rest _) "new-session"))
                ((symbol-function 'agenda-workspace-runner--new-shell)
                 (lambda (&rest _) (error "must not call new-shell"))))
        (let ((outcome (agenda-workspace-tests-start-at-point file)))
          (should (eq (plist-get outcome :status) 'started)))
        (should (agenda-workspace-tests-subscription stubs 'session-restored))
        (should (agenda-workspace-tests-subscription stubs 'init-finished))
        (agenda-workspace-tests-fire stubs 'init-finished)
        (should-not (plist-get stubs :prompts))
        (should-not (gethash "task-missing" agenda-workspace-runner--tasks))
        (with-current-buffer (find-file-noselect file)
          (org-with-wide-buffer
           (goto-char (point-min))
           (re-search-forward "^\\*\\* DECIDING ")
           (should (string-match-p
                    "did not restore session missing-session"
                    (or (org-entry-get nil "THEFLAGGINGNOTE") "")))
           (should (equal (org-entry-get nil "AGENT_SESSION")
                          "missing-session"))))))))

(ert-deftest agenda-workspace-stale-shell-events-are-ignored ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** WORKING 1: Stale event task :BUG:\n"
       ":PROPERTIES:\n:ID: task-stale\n:DIR: " dir "\n:AGENT: omp\n"
       ":AGENT_SESSION: sess-1\n:END:\n"))
    (let ((current (generate-new-buffer " *aw-current*"))
          (stale (generate-new-buffer " *aw-stale*")))
      (unwind-protect
          (progn
            (puthash "task-stale"
                     (list :id "task-stale"
                           :phase 'running :buffer current
                           :info (list :mode 'resume :session "sess-1")
                           :context nil :subscriptions nil)
                     agenda-workspace-runner--tasks)
            (agenda-workspace-runner--on-clean-up "task-stale" stale)
            (agenda-workspace-runner--on-turn-complete "task-stale" stale)
            (agenda-workspace-runner--on-ready "task-stale" stale)
            (should (gethash "task-stale" agenda-workspace-runner--tasks))
            (with-current-buffer (find-file-noselect file)
              (org-with-wide-buffer
               (goto-char (point-min))
               (re-search-forward "^\\*\\* WORKING ")
               (should (equal (org-get-todo-state) "WORKING"))))
            (agenda-workspace-runner--on-clean-up "task-stale" current)
            (should-not (gethash "task-stale" agenda-workspace-runner--tasks))
            (with-current-buffer (find-file-noselect file)
              (org-with-wide-buffer
               (goto-char (point-min))
               (re-search-forward "^\\*\\* DECIDING ")
               (should (equal (org-get-todo-state) "DECIDING")))))
        (remhash "task-stale" agenda-workspace-runner--tasks)
        (when (buffer-live-p current) (kill-buffer current))
        (when (buffer-live-p stale) (kill-buffer stale))))))

(ert-deftest agenda-workspace-failed-runtime-open-and-recover ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** WORKING 1: Failed resume :BUG:\n"
       ":PROPERTIES:\n:ID: task-stuck\n:DIR: " dir "\n:AGENT: omp\n"
       ":AGENT_SESSION: stuck-session\n:END:\n"))
    (let ((shell (generate-new-buffer " *aw-stuck*"))
          shown)
      (unwind-protect
          (cl-letf (((symbol-function 'agent-shell-status)
                     (lambda (&rest _) 'failed))
                    ((symbol-function 'pop-to-buffer)
                     (lambda (buffer &rest _) (setq shown buffer))))
            (puthash "task-stuck"
                     (list :id "task-stuck"
                           :phase 'restoring :buffer shell
                           :info (list :mode 'resume
                                       :session "stuck-session")
                           :context nil :subscriptions nil)
                     agenda-workspace-runner--tasks)
            (with-current-buffer (find-file-noselect file)
              (org-with-wide-buffer
               (goto-char (point-min))
               (re-search-forward "^\\*\\* WORKING ")
               (beginning-of-line)
               (agenda-workspace-runner-open-session)
               (should (eq shown shell))
               (should-error (agenda-workspace-runner-start-at-point)
                             :type 'user-error)))
            (should-not (gethash "task-stuck" agenda-workspace-runner--tasks))
            (with-current-buffer (find-file-noselect file)
              (org-with-wide-buffer
               (goto-char (point-min))
               (re-search-forward "^\\*\\* DECIDING ")
               (should (string-match-p
                        "failed to start or restore"
                        (or (org-entry-get nil "THEFLAGGINGNOTE") ""))))))
        (remhash "task-stuck" agenda-workspace-runner--tasks)
        (when (buffer-live-p shell) (kill-buffer shell))))))

(ert-deftest agenda-workspace-cancel-command-stops-shell-and-enters-deciding ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** WORKING 3856: Cancel loop :BUG:FLAGGED:\n"
       ":PROPERTIES:\n:ID: task-cancel\n:DIR: " dir "\n:AGENT: omp\n"
       ":AGENT_SESSION: cancel-session\n"
       ":THEFLAGGINGNOTE: running loop\n:END:\n"))
    (let ((shell (generate-new-buffer " *aw-cancel-shell*"))
          stopped)
      (unwind-protect
          (cl-letf (((symbol-function 'agenda-workspace-runner--stop-shell)
                     (lambda (buffer) (push buffer stopped)))
                    ((symbol-function 'agenda-workspace-runner--session-buffer)
                     (lambda (_session) nil)))
            (puthash "task-cancel"
                     (list :id "task-cancel" :phase 'running :buffer shell
                           :info (list :mode 'new :session nil)
                           :context nil :subscriptions nil)
                     agenda-workspace-runner--tasks)
            (with-current-buffer (find-file-noselect file)
              (org-with-wide-buffer
               (goto-char (point-min))
               (re-search-forward "^\\*\\* WORKING ")
               (beginning-of-line)
               (agenda-workspace-runner-cancel-at-point)
               (should (eq (car stopped) shell))
               (should-error (agenda-workspace-runner-cancel-at-point)
                             :type 'user-error)))
            (should-not (gethash "task-cancel" agenda-workspace-runner--tasks))
            (with-current-buffer (find-file-noselect file)
              (org-with-wide-buffer
               (goto-char (point-min))
               (re-search-forward "^\\*\\* DECIDING ")
               (should (member "FLAGGED" (org-get-tags nil t)))
               (should (equal (org-entry-get nil "AGENT_SESSION")
                              "cancel-session"))
               (let ((note (or (org-entry-get nil "THEFLAGGINGNOTE") "")))
                 (should (string-match-p "running loop" note))
                 (should (string-match-p "Cancelled by user" note))))))
        (remhash "task-cancel" agenda-workspace-runner--tasks)
        (when (buffer-live-p shell) (kill-buffer shell))))))

(ert-deftest agenda-workspace-state-change-ignores-blockers-and-verifies ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 1: State change :BUG:\n"
       ":PROPERTIES:\n:ID: task-state\n:DIR: " dir "\n:END:\n"))
    (with-current-buffer (find-file-noselect file)
      (org-with-wide-buffer
       (goto-char (point-min))
       (re-search-forward "^\\*\\* TODO ")
       (let ((org-blocker-hook (list (lambda (&rest _) nil))))
         (agenda-workspace--set-todo-state "WORKING"))
       (should (equal (org-get-todo-state) "WORKING"))))))

(ert-deftest agenda-workspace-stop-shell-interrupts-and-kills ()
  (let ((shell (generate-new-buffer " *aw-stop-shell*"))
        interrupted)
    (cl-letf (((symbol-function 'derived-mode-p)
               (lambda (mode &rest _) (eq mode 'agent-shell-mode)))
              ((symbol-function 'agent-shell-status)
               (lambda (&rest _) 'busy))
              ((symbol-function 'agent-shell-interrupt)
               (lambda (&optional force) (setq interrupted force))))
      (agenda-workspace-runner--stop-shell shell))
    (should interrupted)
    (should-not (buffer-live-p shell))))

(ert-deftest agenda-workspace-workflow-stages-advance-and-finish ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: Plan workflow :BUG:\n"
       ":PROPERTIES:\n:ID: task-plan\n:DIR: " dir "\n:WORKFLOW: plan\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (let ((advanced nil))
        (cl-letf (((symbol-function 'agenda-workspace-runner--advance-stage)
                   (lambda (id next)
                     (setq advanced (list id (plist-get next :id))))))
          (let ((outcome (agenda-workspace-tests-start-at-point file)))
            (should (eq (plist-get outcome :status) 'started)))
          (agenda-workspace-tests-fire stubs 'init-finished)
          (let ((prompt (plist-get (car (plist-get stubs :prompts)) :text)))
            (should (equal prompt "3856: Plan workflow :BUG:\n\nUse the agenda-workspace skill."))
            (let ((ctx (agenda-workspace-runner-context dir "3856: Plan workflow")))
              (should (equal (plist-get (plist-get ctx :stage) :role) "analysis"))))
          (with-current-buffer (find-file-noselect file)
            (org-with-wide-buffer
             (goto-char (point-min))
             (re-search-forward "^\\*\\* WORKING ")
             (should (equal (org-entry-get nil "AGENT") "codex"))
             (should (equal (org-entry-get nil "AGENT_STAGE") "analysis"))
             (should (equal (org-entry-get nil "AGENT_SESSION")
                            "session-123"))))
          (let ((result
                 (agenda-workspace-run
                  '(:operation complete :id "task-plan"
                    :session "session-123" :text "analysis complete"))))
            (should (eq (plist-get result :status) 'ok))
            (should (equal (plist-get (plist-get result :data) :todo)
                           "WORKING"))
            (should (equal advanced '("task-plan" "implement"))))
          (with-current-buffer (find-file-noselect file)
            (org-with-wide-buffer
             (goto-char (point-min))
             (re-search-forward "^\\*\\* WORKING ")
             (should (equal (org-entry-get nil "AGENT") "omp"))
             (should (equal (org-entry-get nil "AGENT_STAGE") "implement"))
             (should-not (org-entry-get nil "AGENT_SESSION"))
             (should (string-match-p "\\[AI:codex\\]"
                                     (buffer-string)))))
          (with-current-buffer (find-file-noselect file)
            (org-with-wide-buffer
             (goto-char (point-min))
             (re-search-forward "^\\*\\* WORKING ")
             (org-entry-put nil "AGENT_SESSION" "session-456")))
          (let ((finished
                 (agenda-workspace-run
                  '(:operation finish :id "task-plan"
                    :session "session-456" :text "no code change needed"))))
            (should (eq (plist-get finished :status) 'ok))
            (should (equal (plist-get (plist-get finished :data) :todo)
                           "REVIEW"))
            (should (string-match-p "no code change needed"
                                    (agenda-workspace-tests-file-text file)))))))))

(ert-deftest agenda-workspace-workflow-advance-launches-next-stage ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: Plan workflow :BUG:\n"
       ":PROPERTIES:\n:ID: task-advance\n:DIR: " dir
       "\n:WORKFLOW: plan\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (agenda-workspace-tests-start-at-point file)
      (agenda-workspace-tests-fire stubs 'init-finished)
      (let ((result
             (agenda-workspace-run
              '(:operation complete :id "task-advance"
                :session "session-123" :text "analysis complete"))))
        (should (eq (plist-get result :status) 'ok)))
      (should (gethash "task-advance" agenda-workspace-runner--tasks))
      (with-current-buffer (find-file-noselect file)
        (org-with-wide-buffer
         (goto-char (point-min))
         (re-search-forward "^\\*\\* WORKING ")
         (should (equal (org-entry-get nil "AGENT") "omp"))
         (should (equal (org-entry-get nil "AGENT_STAGE") "implement"))
         (should-not (org-entry-get nil "AGENT_SESSION"))))
      (agenda-workspace-tests-fire stubs 'init-finished)
      (let* ((prompts (plist-get stubs :prompts))
             (latest (plist-get (car prompts) :text)))
        (should (>= (length prompts) 2))
        (should-not (string-search "Current stage" latest))
        (should (string-match-p "analysis complete" latest)))
      (with-current-buffer (find-file-noselect file)
        (org-with-wide-buffer
         (goto-char (point-min))
         (re-search-forward "^\\*\\* WORKING ")
         (should (equal (org-entry-get nil "AGENT_SESSION")
                        "session-123"))
         (should (equal (org-entry-get nil "AGENT_STAGE") "implement")))))))

(ert-deftest agenda-workspace-codex-unavailable-enters-deciding ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: Codex task :BUG:\n"
       ":PROPERTIES:\n:ID: task-codex\n:DIR: " dir
       "\n:WORKFLOW: analyze\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (cl-letf (((symbol-function 'agenda-workspace-runner--resolve-agent-config)
                 (lambda (identifier)
                   (if (equal identifier "codex")
                       (error "codex is not logged in")
                     (list (cons :identifier 'omp))))))
        (let ((outcome (agenda-workspace-tests-start-at-point file)))
          (should (eq (plist-get outcome :status) 'deciding)))
        (should-not (plist-get stubs :subscriptions))
        (with-current-buffer (find-file-noselect file)
          (org-with-wide-buffer
           (goto-char (point-min))
           (re-search-forward "^\\*\\* DECIDING ")
           (should (string-match-p "codex is not logged in"
                                   (or (org-entry-get nil "THEFLAGGINGNOTE")
                                       "")))))))))

(ert-deftest agenda-workspace-workflow-unknown-name-becomes-deciding ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: Bad workflow :BUG:\n"
       ":PROPERTIES:\n:ID: task-bad-workflow\n:DIR: " dir
       "\n:WORKFLOW: nope\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (let ((outcome (agenda-workspace-tests-start-at-point file)))
        (should (eq (plist-get outcome :status) 'deciding)))
      (should-not (plist-get stubs :prompts))
      (with-current-buffer (find-file-noselect file)
        (org-with-wide-buffer
         (goto-char (point-min))
         (re-search-forward "^\\*\\* DECIDING ")
         (should (string-match-p "Unknown WORKFLOW"
                                 (or (org-entry-get nil "THEFLAGGINGNOTE")
                                     ""))))))))

(ert-deftest agenda-workspace-dispatch-tag-batches-and-limits-codex ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: First analysis :BUG:\n"
       ":PROPERTIES:\n:ID: task-a\n:DIR: " dir
       "\n:WORKFLOW: analyze\n:END:\n"
       "** TODO 3516: Second analysis :BUG:\n"
       ":PROPERTIES:\n:ID: task-b\n:DIR: " dir
       "\n:WORKFLOW: analyze\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (let ((result
             (agenda-workspace-run
              '(:operation dispatch :tag "BUG" :authorization explicit))))
        (should (eq (plist-get result :status) 'ok))
        (let ((outcomes (plist-get result :data)))
          (should (= (length outcomes) 2))
          (should (equal (mapcar (lambda (item) (plist-get item :id))
                                 outcomes)
                         '("task-a" "task-b")))
          (should (equal (mapcar (lambda (item) (plist-get item :status))
                                 outcomes)
                         '(started queued)))))
      (should (= (hash-table-count agenda-workspace-runner--tasks) 1))
      (should (= (length agenda-workspace-runner--codex-queue) 1))
      (should (string-match-p
               "⚙ 0/2" (or (agenda-workspace-runner-mode-line) "")))
      (agenda-workspace-tests-fire stubs 'init-finished)
      (with-current-buffer (find-file-noselect file)
        (org-with-wide-buffer
         (goto-char (point-min))
         (re-search-forward ":ID: task-a")
         (org-back-to-heading t)
         (should (equal (org-get-todo-state) "WORKING"))
         (goto-char (point-min))
         (re-search-forward ":ID: task-b")
         (org-back-to-heading t)
         (should (equal (org-get-todo-state) "TODO"))))
      (let ((result
             (agenda-workspace-run
              '(:operation finish :id "task-a"
                :session "session-123" :text "analysis A"))))
        (should (eq (plist-get result :status) 'ok)))
      (should (= (length agenda-workspace-runner--codex-queue) 0))
      (should (= (hash-table-count agenda-workspace-runner--tasks) 1))
      (should (string-match-p
               "⚙ 1/2" (or (agenda-workspace-runner-mode-line) "")))
      (agenda-workspace-tests-fire stubs 'init-finished)
      (with-current-buffer (find-file-noselect file)
        (org-with-wide-buffer
         (goto-char (point-min))
         (re-search-forward ":ID: task-b")
         (org-back-to-heading t)
         (should (equal (org-get-todo-state) "WORKING"))
         (should (equal (org-entry-get nil "AGENT") "codex"))))
      (let ((result
             (agenda-workspace-run
              '(:operation finish :id "task-b"
                :session "session-123" :text "analysis B"))))
        (should (eq (plist-get result :status) 'ok)))
      (should (string-match-p
               "⚙ 2/2" (or (agenda-workspace-runner-mode-line) "")))
      (with-current-buffer (find-file-noselect file)
        (add-hook 'org-after-todo-state-change-hook #'agenda-workspace-runner-sync-state nil t)
        (org-with-wide-buffer
         (goto-char (point-min))
         (re-search-forward ":ID: task-a")
         (org-back-to-heading t)
         (org-todo "DONE"))
        (org-with-wide-buffer
         (goto-char (point-min))
         (re-search-forward ":ID: task-b")
         (org-back-to-heading t)
         (org-todo "DONE")))
      (should-not agenda-workspace-runner--batch)
      (should-not (agenda-workspace-runner-mode-line)))))

(ert-deftest agenda-workspace-verify-workflow-queues-codex-review ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert
       "* Tasks\n"
       "** TODO 3856: First verify :BUG:\n"
       ":PROPERTIES:\n:ID: task-v1\n:DIR: " dir
       "\n:WORKFLOW: verify\n:END:\n"
       "** TODO 3516: Second verify :BUG:\n"
       ":PROPERTIES:\n:ID: task-v2\n:DIR: " dir
       "\n:WORKFLOW: verify\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (let (buffers)
        (unwind-protect
            (progn
              (cl-letf
                  (((symbol-function 'agenda-workspace-runner--new-shell)
                    (lambda (_config _cwd)
                      (let ((buffer (generate-new-buffer " *aw-verify*")))
                        (push buffer buffers)
                        buffer))))
                (let ((result
                       (agenda-workspace-run
                        '(:operation dispatch :tag "BUG"
                          :authorization explicit))))
                  (should (eq (plist-get result :status) 'ok))
                  (should (equal (mapcar (lambda (item)
                                           (plist-get item :status))
                                         (plist-get result :data))
                                 '(started started))))
                (agenda-workspace-tests-fire-all stubs 'init-finished)
                (let ((r1 (agenda-workspace-run
                           '(:operation complete :id "task-v1"
                             :session "session-123" :text "implemented v1")))
                      (r2 (agenda-workspace-run
                           '(:operation complete :id "task-v2"
                             :session "session-123" :text "implemented v2"))))
                  (should (eq (plist-get r1 :status) 'ok))
                  (should (eq (plist-get r2 :status) 'ok)))
                (should (= (length agenda-workspace-runner--codex-queue) 1))
                (with-current-buffer (find-file-noselect file)
                  (org-with-wide-buffer
                   (goto-char (point-min))
                   (re-search-forward ":ID: task-v2")
                   (org-back-to-heading t)
                   (should (equal (org-get-todo-state) "WORKING"))
                   (should (equal (org-entry-get nil "AGENT") "codex"))
                   (should (equal (org-entry-get nil "AGENT_STAGE") "review"))))
                (agenda-workspace-tests-fire-all stubs 'init-finished)
                (let ((finish-v1
                       (agenda-workspace-run
                        '(:operation finish :id "task-v1"
                          :session "session-123" :text "approved v1"))))
                  (should (eq (plist-get finish-v1 :status) 'ok)))
                (should (= (length agenda-workspace-runner--codex-queue) 0))
                (agenda-workspace-tests-fire-all stubs 'init-finished)
                (let ((finish-v2
                       (agenda-workspace-run
                        '(:operation finish :id "task-v2"
                          :session "session-123" :text "approved v2"))))
                  (should (eq (plist-get finish-v2 :status) 'ok)))
                (should (string-match-p
                         "⚙ 2/2" (or (agenda-workspace-runner-mode-line) "")))))
          (dolist (buffer buffers)
            (when (buffer-live-p buffer)
              (kill-buffer buffer))))))))

(ert-deftest agenda-workspace-default-order-and-pinned-agent ()
  (let ((agenda-workspace-default-agent "omp") tried
        (task (list :dir temporary-file-directory :title "123: Task"
                    :id "test" :tags '("TASK"))))
    (cl-letf (((symbol-function 'agenda-workspace-runner--resolve-agent-config)
               (lambda (name)
                 (push name tried)
                 (unless (equal name "antigravity") (error "Unavailable"))
                 '((:identifier . antigravity)))))
      (should (equal (plist-get (agenda-workspace-runner--task-descriptor task) :agent)
                     "antigravity"))
      (should (equal (reverse tried) '("omp" "codex" "antigravity")))
      (setq tried nil)
      (should-error (agenda-workspace-runner--task-descriptor
                     (plist-put task :agent "codex")))
      (should (equal tried '("codex"))))))

(ert-deftest agenda-workspace-retry-partial-first-stage ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert "* TODO 12: Retry :BUG:\n:PROPERTIES:\n:ID: retry\n:DIR: " dir
              "\n:WORKFLOW: verify\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (let* ((a (expand-file-name "a" dir))
             (b (expand-file-name "b" dir))
             (fail t) fetched)
        (cl-letf (((symbol-function 'skill-git-source-repositories)
                   (lambda (_) (list a b)))
                  ((symbol-function 'skill-git-fetch-origin)
                   (lambda (repo)
                     (push repo fetched)
                     (when (and fail (equal repo b)) (error "Offline"))))
                  ((symbol-function 'skill-git-default-branch) (lambda (_) "main"))
                  ((symbol-function 'skill-git-worktree-valid-p)
                   (lambda (repo path _) (and (equal repo a) (file-directory-p path))))
                  ((symbol-function 'skill-git-worktree-ensure)
                   (lambda (_ path &rest _) (make-directory path) (list :path path))))
          (should (eq (plist-get (agenda-workspace-tests-start-at-point file "^\\* TODO") :status)
                      'deciding))
          (setq fail nil)
          (agenda-workspace--answer "retry")
          (should (eq (plist-get (agenda-workspace-tests-start-at-point file "^\\* TODO") :status)
                      'started))
          (should (equal (reverse fetched) (list a b b)))
          (should (plist-get stubs :subscriptions))
          (agenda-workspace-runner--task-settled "retry"))))))

(ert-deftest agenda-workspace-timeout-ignores-stale-shell ()
  (agenda-workspace-tests-with-file
    (with-temp-file file
      (insert "* TODO Work :TASK:\n:PROPERTIES:\n:ID: slow\n:DIR: " dir "\n:END:\n"))
    (agenda-workspace-tests-with-shell-stubs stubs
      (agenda-workspace-tests-start-at-point file "^\\* TODO")
      (agenda-workspace-runner--startup-expired "slow" (current-buffer))
      (should (gethash "slow" agenda-workspace-runner--tasks))
      (agenda-workspace-runner--startup-expired "slow" (plist-get stubs :shell-buffer))
      (should-not (gethash "slow" agenda-workspace-runner--tasks))
      (should (equal "DECIDING" (plist-get (agenda-workspace--task-by-id "slow") :todo))))))

(ert-deftest agenda-workspace-read-only-acp-is-session-local ()
  (require 'acp)
  (with-temp-buffer
    (let* ((info '(:agent "codex" :stage (:edits nil) :config ((:identifier . codex))))
           (args `((:state . ((:buffer . ,(current-buffer))))
                   (:acp-request . ((id . 1) (method . "fs/write_text_file")))))
           replies)
      (cl-letf (((symbol-function 'acp-send-response)
                 (lambda (&rest keys) (push (plist-get keys :response) replies)))
                ((symbol-function 'agent-shell-config-options)
                 (lambda () '(((:category . "mode") (:current-value . "workspace-write"))))))
        (should-not (agenda-workspace-runner--guard-request args))
        (agenda-workspace-runner--protect-shell (current-buffer) info nil)
        (should (equal "read-only" (funcall (map-elt
                                             (agenda-workspace-runner--shell-config info nil)
                                             :default-session-mode-id))))
        (should-error (agenda-workspace-runner--check-mode (current-buffer) info nil))
        (should (agenda-workspace-runner--guard-request args))
        (should (map-elt (car replies) :error))
        (setf (alist-get :acp-request args)
              '((id . 2) (method . "session/request_permission")
                (params . ((toolCall . ((kind . "execute")))))))
        (should (agenda-workspace-runner--guard-request args))
        (should (equal "cancelled" (map-nested-elt (car replies) '(:result outcome outcome))))
        (should (= 2 (length replies)))))))

(provide 'agenda-workspace-tests)

;;; agenda-workspace-tests.el ends here
