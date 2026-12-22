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
(declare-function skill-org-note-at-or-after-p "../../common/scripts/skill-org"
                  (note marker-timestamp))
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
          :summary "Return a filtered page of tasks with dispatch and session state."
          :optional (:states :tags :limit :offset)
          :types ((:states (list-of string))
                  (:tags (list-of string))
                  (:limit (integer :min 1))
                  (:offset (integer :min 0))))
    (describe :closed t
              :summary "Return operation names or one complete schema."
              :optional (:target))
    (dispatch :closed t
              :summary "Claim matching TODO tasks and start or resume their agent-shell sessions."
              :required (:tag :authorization)
              :types ((:tag non-empty-string))
              :choices ((:tag "BUG" "TASK") (:authorization explicit))
              :effects (:mutated))
    (note :closed t
          :summary "Append an AI analysis note to a WORKING task."
          :required (:id :token :text)
          :types ((:id non-empty-string) (:token non-empty-string)
                  (:text non-empty-string))
          :effects (:mutated))
    (progress :closed t
              :summary "Update the flagging note of a WORKING task."
              :required (:id :token :text)
              :types ((:id non-empty-string) (:token non-empty-string)
                  (:text non-empty-string))
              :effects (:mutated))
    (decide :closed t
            :summary "Record an agent decision and enter DECIDING for user input."
            :required (:id :token :text)
            :types ((:id non-empty-string) (:token non-empty-string)
                    (:text non-empty-string))
            :effects (:mutated))
    (complete :closed t
              :summary "Record the agent's final result and enter REVIEW."
              :required (:id :token :text)
              :types ((:id non-empty-string) (:token non-empty-string)
                      (:text non-empty-string))
              :effects (:mutated))
    (answer :closed t
            :summary "Record a user answer to a DECIDING task and return it to TODO."
            :required (:id :text :authorization)
            :types ((:id non-empty-string) (:text non-empty-string))
            :choices ((:authorization explicit))
            :effects (:mutated)))
  "Compact request schemas for `agenda-workspace-execute'.")

(defun agenda-workspace--files ()
  "Return configured Org agenda files as expanded file names.

Uses `org-agenda-files' as the single task source; no second file list is
maintained."
  (let ((files (cond
                ((not (boundp 'org-agenda-files)) nil)
                ((null org-agenda-files) nil)
                ((stringp org-agenda-files) (list org-agenda-files))
                ((listp org-agenda-files) org-agenda-files)
                (t (user-error "org-agenda-files must be a string or list")))))
    (delete-dups (mapcar #'expand-file-name files))))

(defun agenda-workspace--ensure-runner ()
  "Load the runner lazily when the facade needs dispatch support."
  (unless (fboundp 'agenda-workspace-runner-dispatch)
    (load (expand-file-name "agenda-workspace-runner.el"
                            agenda-workspace--directory)
          nil t t)))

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
                  :resume (org-entry-get nil "AGENT_RESUME")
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
  "Append TEXT as an AI analysis note to task ID under TOKEN."
  (agenda-workspace--mutate
   id
   (lambda ()
     (let ((agent (agenda-workspace--working-context id token)))
       (skill-org-add-note text (format "[AI:%s] [分析] " agent))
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
  "Record decision TEXT, enter DECIDING and flag task ID under TOKEN."
  (let ((snapshot
         (agenda-workspace--mutate
          id
          (lambda ()
            (let ((agent (agenda-workspace--working-context id token)))
              (skill-org-add-note text (format "[AI:%s] [决策] " agent))
              (org-todo "DECIDING")
              (skill-org-set-flagging-note text)
              (agenda-workspace--snapshot))))))
    (agenda-workspace--task-settled id token)
    snapshot))

(defun agenda-workspace--complete (id token text)
  "Record final result TEXT, enter REVIEW and clear flags for task ID."
  (let ((snapshot
         (agenda-workspace--mutate
          id
          (lambda ()
            (let ((agent (agenda-workspace--working-context id token)))
              (skill-org-add-note text (format "[AI:%s] [结果] " agent))
              (org-todo "REVIEW")
              (skill-org-clear-flagging-note)
              (agenda-workspace--snapshot))))))
    (agenda-workspace--task-settled id token)
    snapshot))

(defun agenda-workspace--answer (id text)
  "Write human answer TEXT to DECIDING task ID and return it to TODO.

Record the answer note's timestamp in AGENT_RESUME so the next dispatch
knows this TODO is an answered decision waiting for session resume."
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
       (let ((timestamp (skill-org-add-note text nil)))
         (org-entry-put nil "AGENT_RESUME" timestamp)
         (org-entry-delete nil "AGENT_TOKEN")
         (skill-org-clear-flagging-note)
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
               (let ((agent (or (org-entry-get nil "AGENT") agenda-workspace-default-agent)))
                 (skill-org-add-note reason (format "[AI:%s] [决策] " agent))
                 (org-todo "DECIDING")
                 (skill-org-set-flagging-note reason)
                 (agenda-workspace--snapshot))))))
        t)
    (error nil)))

(defun agenda-workspace--entry-body ()
  "Return current entry body without planning lines or PROPERTIES/LOGBOOK drawers."
  (save-excursion
    (org-back-to-heading t)
    (let* ((beg (save-excursion (forward-line 1) (point)))
           (end (save-excursion (outline-next-heading) (point)))
           (text (buffer-substring-no-properties beg end)))
      (with-temp-buffer
        (insert text)
        (goto-char (point-min))
        (while (re-search-forward "^SCHEDULED:.*\n?" nil t)
          (replace-match ""))
        (goto-char (point-min))
        (while (re-search-forward "^DEADLINE:.*\n?" nil t)
          (replace-match ""))
        (goto-char (point-min))
        (while (re-search-forward "^CLOSED:.*\n?" nil t)
          (replace-match ""))
        (goto-char (point-min))
        (while (re-search-forward
                "^[ \t]*:\\(?:PROPERTIES\\|LOGBOOK\\):[ \t]*$" nil t)
          (let ((start (match-beginning 0)))
            (if (re-search-forward "^[ \t]*:END:[ \t]*\n?" nil t)
                (progn
                  (delete-region start (match-end 0))
                  (goto-char start))
              (goto-char (point-max)))))
        (string-trim (buffer-string))))))

(defun agenda-workspace--ai-note-p (note)
  "Return non-nil when NOTE text starts with an AI agent marker."
  (string-match-p "\\`\\[AI:[^]]+\\]" (or (plist-get note :text) "")))

(defun agenda-workspace--prompt (id token context &optional resume-marker)
  "Build the task execution prompt for ID under TOKEN and CONTEXT.

When RESUME-MARKER is non-nil, include only notes at or after that timestamp
as the fresh user answer and new agent records for a resumed session."
  (org-back-to-heading t)
  (let* ((title (org-get-heading t t t t))
         (priority (org-entry-get nil "PRIORITY"))
         (tags (org-get-tags nil t))
         (scheduled (org-entry-get nil "SCHEDULED"))
         (deadline (org-entry-get nil "DEADLINE"))
         (dir (org-entry-get nil "DIR"))
         (body (agenda-workspace--entry-body))
         (notes (skill-org-log-notes))
         (selected-notes
          (if resume-marker
              (seq-filter
               (lambda (note)
                 (condition-case nil
                     (skill-org-note-at-or-after-p note resume-marker)
                   (error t)))
               notes)
            notes))
         (all-user-notes (seq-remove #'agenda-workspace--ai-note-p notes))
         (user-notes (seq-remove #'agenda-workspace--ai-note-p selected-notes))
         (user-notes (or user-notes
                         (and resume-marker
                              (last all-user-notes)
                              (list (car (last all-user-notes))))))
         (ai-notes (seq-filter #'agenda-workspace--ai-note-p selected-notes))
         (worktrees (plist-get context :worktrees))
         (document-only (plist-get context :document-only))
         (lines
          (delq nil
                (list
                 (format "你是 Org 任务 %s 的执行 agent。" id)
                 (format "标题：%s" title)
                 (when priority (format "优先级：%s" priority))
                 (when tags (format "标签：%s" (string-join tags ", ")))
                 (when scheduled (format "计划时间：%s" scheduled))
                 (when deadline (format "截止时间：%s" deadline))
                 (format "任务目录（DIR）：%s" dir)
                 (if worktrees
                     (concat "仓库与 worktree 映射：\n"
                             (mapconcat
                              (lambda (entry)
                                (format "- 仓库：%s\n  worktree：%s"
                                        (plist-get entry :repository)
                                        (plist-get entry :worktree)))
                              worktrees "\n"))
                   (if document-only
                       "此任务不含 Git 仓库：只读使用任务目录，不要修改其中的文件。"
                     "未发现 Git 仓库。"))
                 (when body (concat "任务说明：\n" body))
                 (when user-notes
                   (concat (if resume-marker
                               "最新用户回答与新增人工笔记："
                             "用户分析：")
                           "\n"
                           (mapconcat
                            (lambda (note)
                              (format "[%s]\n%s"
                                      (plist-get note :timestamp)
                                      (plist-get note :text)))
                            user-notes "\n\n")))
                 (when ai-notes
                   (concat "之前的 agent 记录：\n"
                           (mapconcat
                            (lambda (note)
                              (format "[%s]\n%s"
                                      (plist-get note :timestamp)
                                      (plist-get note :text)))
                            ai-notes "\n\n")))
                 "执行规则：\n- 禁止直接修改 Org 文件；所有状态与记录必须通过下面的 Elisp facade 写入。\n- 禁止 commit、push、合并或重置源仓库。\n- 代码任务只允许修改上面列出的 worktree，不要修改源仓库或任务目录外的文件；纯文档任务只读。\n- 每轮结束前必须成功调用一次 decide 或 complete；只有 decide 用于需要用户回答的决策。"
                 (format
                  "通过 emacsclient --eval 调用 facade（同步等待返回；输出失败时不要假装成功）：\n任务 ID：%s\nToken：%s\n\n注意（分析）：\nemacsclient --eval '(progn (load-file \"%s\") (agenda-workspace-execute (list :operation (quote note) :id \"%s\" :token \"%s\" :text \"分析内容\")))'\n\n进度（flagging note）：\nemacsclient --eval '(progn (load-file \"%s\") (agenda-workspace-execute (list :operation (quote progress) :id \"%s\" :token \"%s\" :text \"进度摘要\")))'\n\n决策（需要用户回答）：\nemacsclient --eval '(progn (load-file \"%s\") (agenda-workspace-execute (list :operation (quote decide) :id \"%s\" :token \"%s\" :text \"决策内容\")))'\n\n完成（结果）：\nemacsclient --eval '(progn (load-file \"%s\") (agenda-workspace-execute (list :operation (quote complete) :id \"%s\" :token \"%s\" :text \"最终结论\")))'"
                  id token
                  agenda-workspace--facade-file id token
                  agenda-workspace--facade-file id token
                  agenda-workspace--facade-file id token
                  agenda-workspace--facade-file id token)))))
    (string-join (delq nil lines) "\n\n")))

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
         ('dispatch
          (agenda-workspace--ensure-runner)
          (let ((outcomes
                 (agenda-workspace-runner-dispatch
                  (plist-get request :tag)
                  (plist-get request :authorization))))
            (skill-runtime-result
             operation outcomes (length outcomes) nil nil (list :mutated t))))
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
