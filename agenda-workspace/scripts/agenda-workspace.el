;;; agenda-workspace.el --- Org agenda task dispatch and agent workflow -*- lexical-binding: t; -*-

;;; Commentary:
;; Elisp facade for Org agenda tasks that are dispatched to isolated
;; agent-shell sessions.  Org entries remain the source of truth; runtime
;; tokens prevent stale external calls and events from changing a newer run.

;;; Code:

(require 'org)
(require 'org-id)
(require 'org-element)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defconst agenda-workspace-api-version 1
  "Support API level required by current self-loading facades.")

(let ((common (expand-file-name "../../common/scripts/"
                                (file-name-directory
                                 (or load-file-name buffer-file-name
                                     (locate-library "agenda-workspace"))))))
  (load (expand-file-name "skill-loader.el" common) nil t t)
  (skill-loader-load (expand-file-name "skill-runtime.el" common)
                     'skill-runtime-api-version 1)
  (skill-loader-load (expand-file-name "skill-org.el" common)
                     'skill-org-api-version 1))

(defconst agenda-workspace--directory
  (file-name-directory
   (or load-file-name buffer-file-name (locate-library "agenda-workspace")))
  "Directory containing the agenda-workspace facade and runner.")

(defconst agenda-workspace--facade-file
  (expand-file-name "agenda-workspace.el" agenda-workspace--directory)
  "Absolute path used by task prompts to load this facade.")

(declare-function skill-runtime-describe "../../common/scripts/skill-runtime"
                  (schemas &optional target))
(declare-function skill-runtime-measure "../../common/scripts/skill-runtime"
                  (request function))
(declare-function skill-runtime-page "../../common/scripts/skill-runtime"
                  (items offset limit total))
(declare-function skill-runtime-require-authorization
                  "../../common/scripts/skill-runtime" (request action))
(declare-function skill-runtime-result "../../common/scripts/skill-runtime"
                  (operation data &optional count status page effects error
                             verification))
(declare-function skill-runtime-signal "../../common/scripts/skill-runtime"
                  (condition message &rest properties))
(declare-function skill-runtime-validate-request
                  "../../common/scripts/skill-runtime" (schemas request))
(declare-function skill-runtime-reject-request
                  "../../common/scripts/skill-runtime" (message &rest properties))

(defvar org-agenda-files)
(declare-function skill-org-normalize-files "../../common/scripts/skill-org" (files))
(declare-function skill-org-single-line "../../common/scripts/skill-org" (value label))
(declare-function skill-org-save "../../common/scripts/skill-org" ())
(declare-function skill-org-drawer-content "../../common/scripts/skill-org" (text))
(declare-function skill-org-entry-drawer "../../common/scripts/skill-org" (name))
(declare-function skill-org-drawer-text "../../common/scripts/skill-org" (name))
(declare-function skill-org-insert-drawer "../../common/scripts/skill-org" (name content))
(declare-function skill-org-replace-drawer-content "../../common/scripts/skill-org"
                  (name content))
(declare-function skill-org-item-at-point "../../common/scripts/skill-org"
                  (&optional create-id))
(declare-function skill-org-compact-item "../../common/scripts/skill-org" (item))
(declare-function skill-org-id-markers "../../common/scripts/skill-org" (id files))
(declare-function skill-org-id-marker "../../common/scripts/skill-org" (id files))
(declare-function skill-org-find-id "../../common/scripts/skill-org" (id files))
(declare-function skill-org-validate-tags "../../common/scripts/skill-org" (tags))
(declare-function skill-org-validate-log-note "../../common/scripts/skill-org" (text))
(declare-function skill-org-normalize-timestamp "../../common/scripts/skill-org"
                  (text &optional inactive))
(declare-function skill-org-add-note "../../common/scripts/skill-org"
                  (text &optional prefix))
(declare-function skill-org-log-notes "../../common/scripts/skill-org" ())
(declare-function skill-org-flagging-note "../../common/scripts/skill-org" ())
(declare-function skill-org-set-flagging-note "../../common/scripts/skill-org" (text))
(declare-function skill-org-clear-flagging-note "../../common/scripts/skill-org" ())
(declare-function skill-org-refresh-agenda "../../common/scripts/skill-org" ())

(defgroup agenda-workspace nil
  "Org agenda task dispatch through isolated agent-shell sessions."
  :group 'org)

(defcustom agenda-workspace-default-agent "omp"
  "Default agent identifier when a task has no AGENT property."
  :type 'string
  :group 'agenda-workspace)

(defcustom agenda-workspace-query-limit 50
  "Default maximum tasks returned by `list'."
  :type 'positive-integer
  :group 'agenda-workspace)

(defcustom agenda-workspace-timeout 120
  "Seconds to wait for an agent-shell session to initialize or restore."
  :type 'positive-integer
  :group 'agenda-workspace)

(defcustom agenda-workspace-turn-grace 3
  "Seconds to wait after turn-complete before declaring a missing report."
  :type 'number
  :group 'agenda-workspace)

(defconst agenda-workspace--schemas
  `((preflight :closed t
               :summary "Validate configured Org agenda files without mutation.")
    (list :closed t
          :summary "Return a filtered page of tasks with agent-session state."
          :optional (:states :tags :limit :offset)
          :types ((:states (list-of string))
                  (:tags (list-of string))
                  (:limit (integer :min 1))
                  (:offset (integer :min 0))))
    (describe :closed t
              :summary "Return operation names or one complete schema."
              :optional (:target))
    (note :closed t
          :summary "Append a durable analysis conclusion note to the task LOGBOOK."
          :required (:id :token :text)
          :types ((:id non-empty-string) (:token non-empty-string)
                  (:text non-empty-string))
          :effects (:mutated))
    (progress :closed t
              :summary "Replace the flagging note with a temporary progress summary."
              :required (:id :token :text)
              :types ((:id non-empty-string) (:token non-empty-string)
                  (:text non-empty-string))
              :effects (:mutated))
    (decide :closed t
            :summary "Enter DECIDING and store a question for the user in the flagging note."
            :required (:id :token :text)
            :types ((:id non-empty-string) (:token non-empty-string)
                    (:text non-empty-string))
            :effects (:mutated))
    (complete :closed t
              :summary "Append the final result note to the LOGBOOK and enter REVIEW."
              :required (:id :token :text)
              :types ((:id non-empty-string) (:token non-empty-string)
                      (:text non-empty-string))
              :effects (:mutated))
    (answer :closed t
            :summary "Store the user's answer in the flagging note and return the task to TODO."
            :required (:id :text :authorization)
            :types ((:id non-empty-string) (:text non-empty-string))
            :choices ((:authorization explicit))
            :effects (:mutated)))
  "Compact request schemas for `agenda-workspace-execute'.")

(defun agenda-workspace--files ()
  "Return configured Org agenda files as expanded file names.

Resolve `org-agenda-files' through Org's own helper so string, list, and
directory entries keep Org's semantics; no second file list is maintained."
  (require 'org-agenda)
  (delete-dups (mapcar #'expand-file-name (org-agenda-files))))

(defun agenda-workspace-preflight ()
  "Return a plist describing the configured agenda workspace files."
  (let ((files (agenda-workspace--files)) errors)
    (unless files
      (push "org-agenda-files is empty" errors))
    (dolist (file files)
      (unless (file-readable-p file)
        (push (format "Org file is not readable: %s" file) errors))
      (unless (file-writable-p file)
        (push (format "Org file is not writable: %s" file) errors)))
    (list :files files :errors (nreverse errors))))

(defun agenda-workspace--snapshot ()
  "Return a compact snapshot of the current Org task heading."
  (let* ((item (skill-org-item-at-point))
         (compact (skill-org-compact-item item))
         (tags (cdr (assq 'tags item))))
    (append compact
            (list :dir (org-entry-get nil "DIR")
                  :agent (org-entry-get nil "AGENT")
                  :session (org-entry-get nil "AGENT_SESSION")
                  :flagged (and (member "FLAGGED" tags) t)
                  :flagging-note (org-entry-get nil "THEFLAGGINGNOTE")
                  :file (cdr (assq 'file item))
                  :line (cdr (assq 'line item))))))

(defun agenda-workspace--actionable-p ()
  "Return non-nil when the current heading is an Org task entry."
  (org-get-todo-state))

(defun agenda-workspace--list (request)
  "Return paginated task list for REQUEST."
  (let* ((states (plist-get request :states))
         (tags (plist-get request :tags))
         (offset (or (plist-get request :offset) 0))
         (limit (or (plist-get request :limit) agenda-workspace-query-limit))
         tasks)
    (dolist (file (agenda-workspace--files))
      (when (file-readable-p file)
        (with-current-buffer (find-file-noselect file)
          (org-with-wide-buffer
           (let (file-tasks)
             (org-map-entries
              (lambda ()
                (when (agenda-workspace--actionable-p)
                  (push (agenda-workspace--snapshot) file-tasks)))
              nil 'file)
             (setq tasks (append tasks (nreverse file-tasks))))))))
    (setq tasks
          (seq-filter
           (lambda (task)
             (let ((todo (plist-get task :todo))
                   (task-tags (plist-get task :tags)))
               (and (if states
                        (member todo states)
                      (not (member todo '("DONE" "CANCELLED"))))
                    (or (null tags)
                        (seq-every-p (lambda (tag) (member tag task-tags)) tags)))))
           tasks))
    (let ((page (skill-runtime-page tasks offset limit (length tasks))))
      (skill-runtime-result 'list (plist-get page :items)
                            (length tasks) 'ok (plist-get page :page)))))

(defun agenda-workspace--mutate (id fn)
  "Run FN on unique task ID and save the resulting Org buffer.

FN runs with point at the task heading.  Refresh agenda and modeline after
saving.  Return FN's value."
  (let ((marker (skill-org-id-marker id (agenda-workspace--files))))
    (unwind-protect
        (save-current-buffer
          (let ((result
                 (with-current-buffer (marker-buffer marker)
                   (org-with-wide-buffer
                    (goto-char marker)
                    (org-back-to-heading t)
                    (atomic-change-group
                      (prog1 (funcall fn)
                        (skill-org-save)))))))
            (skill-org-refresh-agenda)
            (when (fboundp 'agenda-workspace-runner--refresh-modeline)
              (agenda-workspace-runner--refresh-modeline))
            result))
      (set-marker marker nil))))

(defun agenda-workspace--working-context (id token)
  "Require current task ID to be WORKING with TOKEN and return its agent."
  (let ((state (org-get-todo-state))
        (actual (org-entry-get nil "AGENT_TOKEN"))
        (agent (or (org-entry-get nil "AGENT") agenda-workspace-default-agent)))
    (unless (equal state "WORKING")
      (skill-runtime-signal
       'skill-runtime-conflict
       (format "Task %s is %s, not WORKING" id (or state "unmanaged"))
       :target-type 'agenda-task :target id
       :retry 'never :required-action 'refresh-state))
    (unless (and (stringp actual) (equal actual token))
      (skill-runtime-signal
       'skill-runtime-conflict
       (format "Task %s has a stale or missing agent token" id)
       :target-type 'agenda-task :target id
       :retry 'never :required-action 'refresh-state))
    agent))

(defun agenda-workspace--task-settled (id token)
  "Notify the runner that ID finished a turn under TOKEN."
  (when (fboundp 'agenda-workspace-runner--task-settled)
    (agenda-workspace-runner--task-settled id token)))

(defun agenda-workspace--note (id token text)
  "Append TEXT as an analysis conclusion note to task ID under TOKEN."
  (agenda-workspace--mutate
   id
   (lambda ()
     (let ((agent (agenda-workspace--working-context id token)))
       (skill-org-add-note text (format "[AI:%s] [analysis] " agent))
       (agenda-workspace--snapshot)))))

(defun agenda-workspace--progress (id token text)
  "Set task ID's flagging note to TEXT under TOKEN."
  (agenda-workspace--mutate
   id
   (lambda ()
     (agenda-workspace--working-context id token)
     (skill-org-set-flagging-note text)
     (agenda-workspace--snapshot))))

(defun agenda-workspace--decide (id token text)
  "Store TEXT as the user question in the flagging note and enter DECIDING."
  (let ((snapshot
         (agenda-workspace--mutate
          id
          (lambda ()
            (agenda-workspace--working-context id token)
            (org-todo "DECIDING")
            (skill-org-set-flagging-note text)
            (agenda-workspace--snapshot)))))
    (agenda-workspace--task-settled id token)
    snapshot))

(defun agenda-workspace--complete (id token text)
  "Append final result TEXT to LOGBOOK, enter REVIEW and clear flags for task ID."
  (let ((snapshot
         (agenda-workspace--mutate
          id
          (lambda ()
            (let ((agent (agenda-workspace--working-context id token)))
              (skill-org-add-note text (format "[AI:%s] [result] " agent))
              (org-todo "REVIEW")
              (skill-org-clear-flagging-note)
              (agenda-workspace--snapshot))))))
    (agenda-workspace--task-settled id token)
    snapshot))

(defun agenda-workspace--answer (id text)
  "Store human answer TEXT in DECIDING task ID's flagging note, return to TODO.

Temporary conversation stays in the flagging note instead of LOGBOOK; the
agent-shell session keeps the conversation history and the next dispatch
resumes it by AGENT_SESSION."
  (agenda-workspace--mutate
   id
   (lambda ()
     (let ((state (org-get-todo-state)))
       (unless (equal state "DECIDING")
         (skill-runtime-signal
          'skill-runtime-conflict
          (format "Task %s is %s, not DECIDING" id (or state "unmanaged"))
          :target-type 'agenda-task :target id
          :retry 'never :required-action 'refresh-state))
       (let* ((previous (skill-org-flagging-note))
              (previous (and (stringp previous)
                             (not (string-empty-p (string-trim previous)))
                             (replace-regexp-in-string
                              "\\\\n" "\n" (string-trim previous))))
              (entry (format "User answer: %s" text))
              (note (if previous
                        (concat previous "\n\n" entry)
                      entry)))
         (skill-org-set-flagging-note note)
         (org-entry-delete nil "AGENT_TOKEN")
         (org-entry-delete nil "AGENT_RESUME")
         (org-todo "TODO")
         (agenda-workspace--snapshot))))))

(defun agenda-workspace--fail-task (id token reason)
  "Move WORKING task ID under TOKEN to DECIDING with REASON.

Do nothing when the task already left WORKING or token no longer matches."
  (condition-case nil
      (progn
        (agenda-workspace--mutate
         id
         (lambda ()
           (let ((state (org-get-todo-state))
                 (actual (org-entry-get nil "AGENT_TOKEN")))
            (when (and (equal state "WORKING")
                       (stringp actual)
                       (equal actual token))
              (org-todo "DECIDING")
              (skill-org-set-flagging-note reason)
              (agenda-workspace--snapshot)))))
        t)
    (error nil)))

(defun agenda-workspace--entry-body ()
  "Return current entry body using the Org parser.

Exclude planning lines, the property drawer, the LOGBOOK drawer, and child
subtrees; the caller gets Org's parsed entry content rather than a manual
text parse."
  (save-excursion
    (org-back-to-heading t)
    (let* ((heading (org-element-at-point))
           (beg (org-element-property :contents-begin heading))
           (end (save-excursion (outline-next-heading) (point))))
      (when (and beg end (< beg end))
        (let ((ranges
               (org-element-map (org-element-parse-buffer)
                   '(planning property-drawer drawer)
                 (lambda (element)
                   (let ((begin (org-element-property :begin element))
                         (finish (org-element-property :end element)))
                     (when
                         (and begin finish
                              (<= beg begin)
                              (<= finish end)
                              (or (not (eq (org-element-type element) 'drawer))
                                  (equal (org-element-property
                                          :drawer-name element)
                                         "LOGBOOK")))
                       (cons begin finish)))))))
          (let ((position beg)
                (chunks nil))
            (dolist (range (sort ranges (lambda (left right)
                                         (< (car left) (car right)))))
              (when (< position (car range))
                (push (buffer-substring-no-properties position (car range))
                      chunks))
              (setq position (max position (cdr range))))
            (when (< position end)
              (push (buffer-substring-no-properties position end) chunks))
            (string-trim (apply #'concat (nreverse chunks)))))))))

(defun agenda-workspace--ai-note-p (note)
  "Return non-nil when NOTE text starts with an AI agent marker."
  (string-match-p "\\`\\[AI:[^]]+\\]" (or (plist-get note :text) "")))

(defun agenda-workspace--prompt-commands (id token)
  "Return English facade call templates for ID under TOKEN."
  (let ((facade agenda-workspace--facade-file))
    (format
     (concat
      "Call the facade with emacsclient --eval and wait for the result; do not claim success on failure.\n"
      "Task ID: %s\n"
      "Token: %s\n\n"
      "Analysis conclusion (durable LOGBOOK note):\n"
      "emacsclient --eval '(progn (load-file \"%s\") (agenda-workspace-execute (list :operation (quote note) :id \"%s\" :token \"%s\" :text \"analysis conclusion\")))'\n\n"
      "Progress (temporary flagging note):\n"
      "emacsclient --eval '(progn (load-file \"%s\") (agenda-workspace-execute (list :operation (quote progress) :id \"%s\" :token \"%s\" :text \"progress summary\")))'\n\n"
      "Decision or question for the user (temporary flagging note):\n"
      "emacsclient --eval '(progn (load-file \"%s\") (agenda-workspace-execute (list :operation (quote decide) :id \"%s\" :token \"%s\" :text \"question for the user\")))'\n\n"
      "Completion (final result kept in LOGBOOK):\n"
      "emacsclient --eval '(progn (load-file \"%s\") (agenda-workspace-execute (list :operation (quote complete) :id \"%s\" :token \"%s\" :text \"final result\")))'")
     id token
     facade id token
     facade id token
     facade id token
     facade id token)))

(defun agenda-workspace--prompt (id token context &optional resuming)
  "Build the English task prompt for ID under TOKEN and CONTEXT.

When RESUMING is non-nil, agent-shell restores the session history itself;
this prompt only adds the task identity, the pending flagging note, the
execution rules, and the facade call templates."
  (org-back-to-heading t)
  (let* ((title (org-get-heading t t t t))
         (priority (org-entry-get nil "PRIORITY"))
         (tags (org-get-tags nil t))
         (scheduled (org-entry-get nil "SCHEDULED"))
         (deadline (org-entry-get nil "DEADLINE"))
         (dir (org-entry-get nil "DIR"))
         (body (agenda-workspace--entry-body))
         (notes (skill-org-log-notes))
         (user-notes (seq-remove #'agenda-workspace--ai-note-p notes))
         (ai-notes (seq-filter #'agenda-workspace--ai-note-p notes))
         (flag-note (skill-org-flagging-note))
         (flag-note (and (stringp flag-note)
                         (not (string-empty-p (string-trim flag-note)))
                         (replace-regexp-in-string
                          "\\\\n" "\n" (string-trim flag-note))))
         (worktrees (plist-get context :worktrees))
         (document-only (plist-get context :document-only))
         (rules
          (concat
           "Execution rules:\n"
           "- Do not edit Org files directly; write all state and records through the Elisp facade below.\n"
           "- Do not commit, push, merge, or reset the source repository.\n"
           "- For code tasks only modify the listed worktrees; never touch the source repository or files outside the task directory. Pure document tasks are read-only.\n"
           "- End every turn by successfully calling `decide` or `complete` (use `decide` only when you need an answer from the user).\n"
           "- Keep temporary progress and questions in the flagging note with `progress`/`decide`; use `note` only for durable analysis conclusions in LOGBOOK, and `complete` for the final result.")))
    (if resuming
        (string-join
         (delq nil
               (list
                (format "Resuming the existing agent-shell session for Org task %s." id)
                (format "Title: %s" title)
                (format "Task directory (DIR): %s" dir)
                (if flag-note
                    (format "Pending communication in the flagging note:\n%s"
                            flag-note)
                  "No pending user message in the flagging note. Continue from the restored session history.")
                rules
                (agenda-workspace--prompt-commands id token)))
         "\n\n")
      (string-join
       (delq nil
             (list
              (format "You are the execution agent for Org task %s." id)
              (format "Title: %s" title)
              (when priority (format "Priority: %s" priority))
              (when tags (format "Tags: %s" (string-join tags ", ")))
              (when scheduled (format "Scheduled: %s" scheduled))
              (when deadline (format "Deadline: %s" deadline))
              (format "Task directory (DIR): %s" dir)
              (if worktrees
                  (concat "Repositories and worktrees:\n"
                          (mapconcat
                           (lambda (entry)
                             (format "- repository: %s\n  worktree: %s"
                                     (plist-get entry :repository)
                                     (plist-get entry :worktree)))
                           worktrees "\n"))
                (if document-only
                    "This task has no Git repository: use the task directory read-only and do not modify its files."
                  "No Git repository was found."))
              (when body (concat "Task description:\n" body))
              (when flag-note
                (format "Pending communication in the flagging note:\n%s"
                        flag-note))
              (when user-notes
                (concat "User analysis and notes:\n"
                        (mapconcat
                         (lambda (note)
                           (format "[%s]\n%s"
                                   (plist-get note :timestamp)
                                   (plist-get note :text)))
                         user-notes "\n\n")))
              (when ai-notes
                (concat "Previous agent LOGBOOK records:\n"
                        (mapconcat
                         (lambda (note)
                           (format "[%s]\n%s"
                                   (plist-get note :timestamp)
                                   (plist-get note :text)))
                         ai-notes "\n\n")))
              rules
              (agenda-workspace--prompt-commands id token)))
       "\n\n"))))

(defun agenda-workspace--task-state (id)
  "Return Org TODO state for task ID, or nil when unavailable."
  (condition-case nil
      (let ((marker (skill-org-id-marker id (agenda-workspace--files))))
        (unwind-protect
            (with-current-buffer (marker-buffer marker)
              (save-excursion
                (goto-char marker)
                (org-get-todo-state)))
          (set-marker marker nil)))
    (error nil)))

;;;###autoload
(defun agenda-workspace-execute (request)
  "Execute measured agenda-workspace REQUEST through one facade entry.

Use :operation `describe' to request operation schemas when needed."
  (skill-runtime-measure
   request
   (lambda ()
     (skill-runtime-validate-request agenda-workspace--schemas request)
     (let* ((operation (plist-get request :operation))
            (schema (alist-get operation agenda-workspace--schemas)))
       (when (assq :authorization (plist-get schema :choices))
         (skill-runtime-require-authorization request operation))
       (pcase operation
         ('preflight
          (let ((data (agenda-workspace-preflight)))
            (skill-runtime-result
             operation data 1
             (if (plist-get data :errors) 'blocked 'ok))))
         ('list
          (agenda-workspace--list request))
         ('describe
          (skill-runtime-result
           operation
           (skill-runtime-describe
            agenda-workspace--schemas (plist-get request :target))))
         ('note
          (skill-runtime-result
           operation
           (agenda-workspace--note
            (plist-get request :id) (plist-get request :token)
            (plist-get request :text))
           1 nil nil (list :mutated t)))
         ('progress
          (skill-runtime-result
           operation
           (agenda-workspace--progress
            (plist-get request :id) (plist-get request :token)
            (plist-get request :text))
           1 nil nil (list :mutated t)))
         ('decide
          (skill-runtime-result
           operation
           (agenda-workspace--decide
            (plist-get request :id) (plist-get request :token)
            (plist-get request :text))
           1 nil nil (list :mutated t)))
         ('complete
          (skill-runtime-result
           operation
           (agenda-workspace--complete
            (plist-get request :id) (plist-get request :token)
            (plist-get request :text))
           1 nil nil (list :mutated t)))
         ('answer
          (skill-runtime-result
           operation
           (agenda-workspace--answer (plist-get request :id)
                                     (plist-get request :text))
           1 nil nil (list :mutated t)))
         (_ (error "Unknown agenda-workspace operation: %s" operation)))))))

(provide 'agenda-workspace)

;;; agenda-workspace.el ends here
