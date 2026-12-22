;;; agenda-workspace-runner.el --- Dispatch, agent-shell lifecycle, agenda UI -*- lexical-binding: t; -*-

;;; Commentary:
;; Runtime half of agenda-workspace.  Loaded at Emacs init without loading
;; Org or agent-shell; facade and dependencies are loaded lazily on demand.
;; Runtime state in this file is transient; Org properties are authoritative.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'map)

(defconst agenda-workspace-runner-api-version 1
  "Support API level required by current self-loading facades.")

(defconst agenda-workspace-runner--directory
  (file-name-directory
   (or load-file-name buffer-file-name
       (locate-library "agenda-workspace-runner")))
  "Directory containing the agenda-workspace runner and facade.")

(defvar org-agenda-mode-map)
(defvar agent-shell--state)

(declare-function agenda-workspace-execute "agenda-workspace" (request))
(declare-function agenda-workspace--files "agenda-workspace" ())
(declare-function agenda-workspace--mutate "agenda-workspace" (id fn))
(declare-function agenda-workspace--prompt "agenda-workspace"
                  (id token context &optional resume-marker))
(declare-function agenda-workspace--fail-task "agenda-workspace"
                  (id token reason))
(declare-function agenda-workspace--task-state "agenda-workspace" (id))
(declare-function skill-org-save "skill-org" ())
(declare-function skill-org-add-note "skill-org" (text &optional prefix))
(declare-function skill-org-set-flagging-note "skill-org" (text))
(declare-function skill-org-refresh-agenda "skill-org" ())
(declare-function skill-org-id-markers "skill-org" (id files))
(declare-function skill-git-source-repositories "skill-git" (directory))
(declare-function skill-git-fetch-origin "skill-git" (root &optional remote))
(declare-function skill-git-default-branch "skill-git" (root &optional remote))
(declare-function skill-git-worktree-ensure "skill-git"
                  (root path branch base))
(declare-function skill-git-worktree-valid-p "skill-git"
                  (root path branch))

(declare-function agent-shell--new-shell "agent-shell" t)
(declare-function agent-shell--start "agent-shell" t)
(declare-function agent-shell-subscribe-to "agent-shell" t)
(declare-function agent-shell-session-id "agent-shell" t)
(declare-function agent-shell-buffers "agent-shell" t)
(declare-function agent-shell--insert-to-shell-buffer "agent-shell" t)
(declare-function agent-shell--resolved-agent-configs "agent-shell" ())
(declare-function skill-runtime-signal "skill-runtime"
                  (condition message &rest properties))

(defvar agenda-workspace-runner--tasks (make-hash-table :test #'equal)
  "Map task IDs to transient runtime plists.")

(defvar agenda-workspace-runner--current-batch nil
  "Current modeline batch plist (:id ID :tasks (ID...)).")

(defvar agenda-workspace-runner--enabled nil
  "Non-nil when persistent modeline and agenda bindings are installed.")

(defconst agenda-workspace-runner--mode-line-form
  '(:eval (agenda-workspace-runner-mode-line))
  "Mode line construct showing the current dispatch batch.")

(defun agenda-workspace-runner--load ()
  "Load facade and Git helpers when runtime entry points need them."
  (unless (fboundp 'agenda-workspace-execute)
    (load (expand-file-name "agenda-workspace.el"
                            agenda-workspace-runner--directory)
          nil t t))
  (unless (fboundp 'skill-git-worktree-ensure)
    (let ((common (expand-file-name "../../common/scripts/"
                                    agenda-workspace-runner--directory)))
      (load (expand-file-name "skill-loader.el" common) nil t t)
      (skill-loader-load (expand-file-name "skill-git.el" common)
                         'skill-git-api-version 2))))

(defun agenda-workspace--resolve-agent-config (identifier)
  "Return the agent-shell configuration for IDENTIFIER, or signal an error."
  (let* ((name (or identifier agenda-workspace-default-agent))
         (designator (if (symbolp name)
                         name
                       (intern (downcase (string-trim name))))))
    (unless (require 'agent-shell nil t)
      (error "agent-shell 不可用"))
    (or (seq-find (lambda (config)
                    (eq (map-elt config :identifier) designator))
                  (agent-shell--resolved-agent-configs))
        (error "agent 未配置或不可用：%s" name))))

(defun agenda-workspace-runner--new-shell (config cwd)
  "Start a new background agent-shell with CONFIG in CWD and return its buffer."
  (agent-shell--new-shell :location cwd :config config :no-display t))

(defun agenda-workspace-runner--resume-shell (config cwd session-id)
  "Resume SESSION-ID in background agent-shell with CONFIG in CWD."
  (agent-shell--start :config config :cwd cwd
                      :session-id session-id :new-session t :no-focus t))

(defun agenda-workspace--task-number (title)
  "Extract the leading numeric task identifier from TITLE."
  (when (and (stringp title)
             (string-match "\\`\\([0-9]+\\):" title))
    (match-string 1 title)))

(defun agenda-workspace--branch-suffix (tag number id)
  "Return (BRANCH . SUFFIX) for task TAG, NUMBER, and ID."
  (if number
      (let ((lower (downcase tag)))
        (cons (format "%s/%s" lower number)
              (format "%s-%s" lower number)))
    (cons (format "task/%s" id)
          (format "task-%s" id))))

(defun agenda-workspace-runner--worktree-path (dir repository suffix)
  "Return worktree path for REPOSITORY under DIR with SUFFIX.

If DIR itself is the repository, create the worktree beside it; otherwise
create it inside DIR named <repo>-<suffix>."
  (let* ((dir-name (file-name-as-directory (expand-file-name dir)))
         (repo-name (file-name-as-directory (expand-file-name repository)))
         (same (equal (file-truename dir-name) (file-truename repo-name)))
         (base-name (file-name-nondirectory (directory-file-name repo-name)))
         (parent (if same
                     (directory-file-name
                      (file-name-directory (directory-file-name repo-name)))
                   (directory-file-name dir-name))))
    (expand-file-name (concat base-name "-" suffix) parent)))

(defun agenda-workspace-runner--prepare-task (tag)
  "Validate current TODO heading for dispatch by TAG and return task info."
  (let* ((title (org-get-heading t t t t))
         (id (or (org-entry-get nil "ID") (org-id-get-create)))
         (tags (org-get-tags nil t))
         (dir-raw (org-entry-get nil "DIR"))
         (agent-raw (or (org-entry-get nil "AGENT")
                        agenda-workspace-default-agent))
         (resume (org-entry-get nil "AGENT_RESUME"))
         (session (org-entry-get nil "AGENT_SESSION")))
    (let ((bug (member "BUG" tags))
          (task (member "TASK" tags)))
      (unless (or (and bug (not task)) (and task (not bug)))
        (error "任务必须且只能具有 :BUG: 或 :TASK: 之一")))
    (let ((matches (skill-org-id-markers id (agenda-workspace--files))))
      (unwind-protect
          (unless (= (length matches) 1)
            (error "Org ID 不唯一：%s" id))
        (mapc (lambda (marker) (set-marker marker nil)) matches)))
    (unless (and (stringp dir-raw)
                 (not (string-empty-p (string-trim dir-raw))))
      (error "缺少 :DIR: 属性"))
    (let ((dir (expand-file-name (string-trim dir-raw))))
      (when (file-remote-p dir)
        (error ":DIR: 必须是本地目录：%s" dir))
      (unless (file-directory-p dir)
        (error ":DIR: 目录不存在：%s" dir))
      (setq dir-raw dir))
    (let* ((config (agenda-workspace--resolve-agent-config agent-raw))
           (actual-agent (symbol-name (map-elt config :identifier)))
           (number (agenda-workspace--task-number title))
           (names (agenda-workspace--branch-suffix tag number id))
           (mode (if (and (stringp resume) (not (string-empty-p resume))
                          (stringp session) (not (string-empty-p session)))
                     'resume
                   'new)))
      (list :id id :title title :tags tags :dir dir-raw
            :agent actual-agent :config config :mode mode
            :resume (and (stringp resume)
                         (not (string-empty-p resume))
                         resume)
            :session (and (stringp session)
                          (not (string-empty-p session))
                          session)
            :branch (car names) :suffix (cdr names) :tag tag))))

(defun agenda-workspace-runner--unique-id-at-point ()
  "Return current heading ID when it is unique across agenda files."
  (let ((id (org-entry-get nil "ID")))
    (when (and (stringp id) (not (string-empty-p id)))
      (let ((matches (skill-org-id-markers id (agenda-workspace--files))))
        (unwind-protect
            (and (= (length matches) 1) id)
          (mapc (lambda (marker) (set-marker marker nil)) matches))))))

(defun agenda-workspace-runner--mark-deciding-at-point (reason agent)
  "Move current TODO heading to DECIDING with REASON and flag it."
  (atomic-change-group
    (skill-org-add-note reason (format "[AI:%s] [决策] " agent))
    (org-todo "DECIDING")
    (skill-org-set-flagging-note reason)
    (skill-org-save))
  (skill-org-refresh-agenda)
  (agenda-workspace-runner--refresh-modeline))

(defun agenda-workspace-runner--claim-task (info batch-id)
  "Claim task INFO into WORKING with a fresh token before slow work."
  (let ((token (org-id-uuid)))
    (atomic-change-group
      (org-entry-put nil "AGENT" (plist-get info :agent))
      (org-entry-put nil "AGENT_TOKEN" token)
      (when (eq (plist-get info :mode) 'new)
        (org-entry-delete nil "AGENT_SESSION"))
      (org-todo "WORKING")
      (skill-org-save))
    (skill-org-refresh-agenda)
    (puthash (plist-get info :id)
             (list :id (plist-get info :id) :token token
                   :phase 'preparing :buffer nil
                   :timer nil :settle-timer nil :batch batch-id
                   :info info :context nil)
             agenda-workspace-runner--tasks)
    (agenda-workspace-runner--refresh-modeline)
    (plist-put info :token token)))

(defun agenda-workspace-runner--prepare-worktrees (info)
  "Prepare worktrees for INFO and return context plist."
  (let* ((dir (plist-get info :dir))
         (branch (plist-get info :branch))
         (suffix (plist-get info :suffix))
         (reuse (eq (plist-get info :mode) 'resume))
         (repos (skill-git-source-repositories dir)))
    (if (null repos)
        (list :repositories nil :worktrees nil
              :document-only t :cwd dir)
      (let (worktrees)
        (dolist (repo repos)
          (let* ((repo-path (directory-file-name repo))
                 (path (agenda-workspace-runner--worktree-path
                        dir repo suffix)))
            (if reuse
                (progn
                  (unless (skill-git-worktree-valid-p repo path branch)
                    (error "已有路径不是本任务的有效 worktree：%s" path))
                  (push (list :repository repo-path :worktree path
                              :branch branch :reused t :created nil)
                        worktrees))
              (skill-git-fetch-origin repo)
              (let* ((default (skill-git-default-branch repo))
                     (base (concat "origin/" default))
                     (result (skill-git-worktree-ensure
                              repo path branch base)))
                (push (list :repository repo-path
                            :worktree (directory-file-name
                                       (plist-get result :path))
                            :branch branch
                            :reused (plist-get result :reused)
                            :created (plist-get result :created)
                            :base (plist-get result :base))
                      worktrees)))))
        (setq worktrees (nreverse worktrees))
        (list :repositories (mapcar #'directory-file-name repos)
              :worktrees worktrees
              :document-only nil
              :cwd (if (= (length worktrees) 1)
                       (plist-get (car worktrees) :worktree)
                     dir))))))

(defun agenda-workspace-runner--initialized-p (buffer)
  "Return non-nil when BUFFER's agent-shell state reports init-finished."
  (and (buffer-live-p buffer)
       (local-variable-p 'agent-shell--state buffer)
       (let ((state (buffer-local-value 'agent-shell--state buffer)))
         (and state (map-elt state :init-finished)))))

(defun agenda-workspace-runner--cancel-timer (timer)
  "Cancel TIMER when it is a live Emacs timer."
  (when (timerp timer)
    (cancel-timer timer)))

(defun agenda-workspace-runner--start-timeout (id token)
  "Start the initialization timeout timer for task ID under TOKEN."
  (let ((timer (run-at-time agenda-workspace-timeout nil
                            #'agenda-workspace-runner--on-timeout
                            id token)))
    (let ((runtime (gethash id agenda-workspace-runner--tasks)))
      (when (and runtime (equal token (plist-get runtime :token)))
        (puthash id (plist-put runtime :timer timer)
                 agenda-workspace-runner--tasks)))))

(defun agenda-workspace-runner--finalize-submit (runtime buffer session-id)
  "Write session id, build prompt, clear resume marker, and submit in BUFFER."
  (let* ((id (plist-get runtime :id))
         (token (plist-get runtime :token))
         (info (plist-get runtime :info))
         (context (plist-get runtime :context))
         (resume (and (eq (plist-get info :mode) 'resume)
                      (plist-get info :resume)))
         (prompt nil))
    (setq prompt
          (agenda-workspace--mutate
           id
           (lambda ()
             (let ((state (org-get-todo-state))
                   (actual (org-entry-get nil "AGENT_TOKEN")))
               (unless (and (equal state "WORKING")
                            (stringp actual)
                            (equal actual token))
                 (skill-runtime-signal
                  'skill-runtime-conflict
                  (format "任务 %s 已离开 WORKING 或 token 已过期" id)
                  :target-type 'agenda-task :target id
                  :retry 'never :required-action 'refresh-state))
               (let ((text (agenda-workspace--prompt id token context resume)))
                 (org-entry-put nil "AGENT_SESSION" session-id)
                 (org-entry-delete nil "AGENT_RESUME")
                 text)))))
    (agent-shell--insert-to-shell-buffer
     :shell-buffer buffer :text prompt :submit t :no-focus t)
    prompt))

(defun agenda-workspace-runner--on-ready (id token buffer)
  "Handle session readiness for task ID under TOKEN in BUFFER."
  (let ((runtime (gethash id agenda-workspace-runner--tasks)))
    (when (and runtime
               (equal token (plist-get runtime :token))
               (memq (plist-get runtime :phase) '(starting restoring))
               (buffer-live-p buffer))
      (agenda-workspace-runner--cancel-timer (plist-get runtime :timer))
      (puthash id (plist-put (plist-put runtime :phase 'submitting)
                             :timer nil)
               agenda-workspace-runner--tasks)
      (condition-case err
          (progn
            (let ((session-id (agent-shell-session-id :shell-buffer buffer)))
              (unless (and (stringp session-id)
                           (not (string-empty-p session-id)))
                (error "agent-shell 未返回 session id"))
              (agenda-workspace-runner--finalize-submit
               (gethash id agenda-workspace-runner--tasks)
               buffer session-id))
            (let ((runtime (gethash id agenda-workspace-runner--tasks)))
              (when (and runtime (equal token (plist-get runtime :token)))
                (puthash id (plist-put runtime :phase 'running)
                         agenda-workspace-runner--tasks)
                (agenda-workspace-runner--refresh-modeline))))
        (error
         (agenda-workspace-runner--fail-runtime
          id token
          (format "准备会话失败：%s" (error-message-string err))))))))

(defun agenda-workspace-runner--fail-runtime (id token reason)
  "Fail task ID under TOKEN into DECIDING with REASON and drop runtime."
  (let ((runtime (gethash id agenda-workspace-runner--tasks)))
    (when (and runtime (equal token (plist-get runtime :token)))
      (agenda-workspace-runner--cancel-timer (plist-get runtime :timer))
      (agenda-workspace-runner--cancel-timer (plist-get runtime :settle-timer))
      (remhash id agenda-workspace-runner--tasks)
      (agenda-workspace--fail-task id token reason)
      (agenda-workspace-runner--refresh-modeline))))

(defun agenda-workspace-runner--on-timeout (id token)
  "Handle initialization timeout for task ID under TOKEN."
  (let ((runtime (gethash id agenda-workspace-runner--tasks)))
    (when (and runtime
               (equal token (plist-get runtime :token))
               (memq (plist-get runtime :phase) '(starting restoring)))
      (let ((buffer (plist-get runtime :buffer)))
        (agenda-workspace-runner--fail-runtime
         id token "agent-shell 初始化超时")
        (when (and (buffer-live-p buffer)
                   (not (minibufferp buffer)))
          (ignore-errors (kill-buffer buffer)))))))

(defun agenda-workspace-runner--on-turn-complete (id token)
  "Start the settle grace timer after an agent turn completes."
  (let ((runtime (gethash id agenda-workspace-runner--tasks)))
    (when (and runtime
               (equal token (plist-get runtime :token))
               (eq (plist-get runtime :phase) 'running))
      (agenda-workspace-runner--cancel-timer (plist-get runtime :settle-timer))
      (let ((timer (run-at-time agenda-workspace-turn-grace nil
                                #'agenda-workspace-runner--on-settle-timeout
                                id token)))
        (puthash id (plist-put runtime :settle-timer timer)
                 agenda-workspace-runner--tasks)))))

(defun agenda-workspace-runner--on-settle-timeout (id token)
  "Enter DECIDING when a turn ended without decide or complete."
  (let ((runtime (gethash id agenda-workspace-runner--tasks)))
    (when (and runtime
               (equal token (plist-get runtime :token))
               (eq (plist-get runtime :phase) 'running))
      (agenda-workspace-runner--fail-runtime
       id token "agent 结束本轮但未调用 decide 或 complete"))))

(defun agenda-workspace-runner--on-clean-up (id token)
  "Handle agent-shell clean-up event for task ID under TOKEN."
  (let ((runtime (gethash id agenda-workspace-runner--tasks)))
    (when (and runtime (equal token (plist-get runtime :token)))
      (agenda-workspace-runner--cancel-timer (plist-get runtime :timer))
      (agenda-workspace-runner--cancel-timer (plist-get runtime :settle-timer))
      (remhash id agenda-workspace-runner--tasks)
      (agenda-workspace--fail-task id token "agent-shell buffer 已关闭")
      (agenda-workspace-runner--refresh-modeline))))

(defun agenda-workspace-runner--subscribe (buffer id token info)
  "Subscribe to lifecycle events of BUFFER for ID under TOKEN."
  (let ((ready-event (if (eq (plist-get info :mode) 'resume)
                        'session-restored
                      'init-finished)))
    (agent-shell-subscribe-to
     :shell-buffer buffer :event ready-event
     :on-event (lambda (_event)
                 (agenda-workspace-runner--on-ready id token buffer)))
    (agent-shell-subscribe-to
     :shell-buffer buffer :event 'turn-complete
     :on-event (lambda (_event)
                 (agenda-workspace-runner--on-turn-complete id token)))
    (agent-shell-subscribe-to
     :shell-buffer buffer :event 'error
     :on-event (lambda (_event)
                 (agenda-workspace-runner--fail-runtime
                  id token "agent-shell 报告错误")))
    (agent-shell-subscribe-to
     :shell-buffer buffer :event 'clean-up
     :on-event (lambda (_event)
                 (agenda-workspace-runner--on-clean-up id token)))))

(defun agenda-workspace-runner--launch (id token)
  "Launch or resume agent-shell for task ID under TOKEN."
  (let* ((runtime (gethash id agenda-workspace-runner--tasks))
         (info (plist-get runtime :info))
         (context (plist-get runtime :context))
         (mode (plist-get info :mode))
         (cwd (plist-get context :cwd)))
    (condition-case err
        (let* ((buffer
                (if (eq mode 'resume)
                    (agenda-workspace-runner--resume-shell
                     (plist-get info :config) cwd (plist-get info :session))
                  (agenda-workspace-runner--new-shell
                   (plist-get info :config) cwd))))
          (unless (buffer-live-p buffer)
            (error "agent-shell 未返回有效 buffer"))
          (let ((runtime (gethash id agenda-workspace-runner--tasks)))
            (when (and runtime (equal token (plist-get runtime :token)))
              (puthash id (plist-put runtime :buffer buffer)
                       agenda-workspace-runner--tasks)))
          (agenda-workspace-runner--subscribe buffer id token info)
          (agenda-workspace-runner--start-timeout id token)
          (when (and (eq mode 'new)
                     (agenda-workspace-runner--initialized-p buffer))
            (agenda-workspace-runner--on-ready id token buffer))
          (list :status 'started :reason nil))
      (error
       (let ((reason (format "启动 agent-shell 失败：%s"
                             (error-message-string err))))
         (agenda-workspace-runner--fail-runtime id token reason)
         (list :status 'deciding :reason reason))))))

(defun agenda-workspace-runner--dispatch-one (marker tag batch-id)
  "Dispatch the TODO task at MARKER for TAG in BATCH-ID."
  (with-current-buffer (marker-buffer marker)
    (save-excursion
      (goto-char marker)
      (org-back-to-heading t)
      (let ((title (org-get-heading t t t t))
            (agent agenda-workspace-default-agent))
        (condition-case err
            (let ((info (agenda-workspace-runner--prepare-task tag)))
              (setq agent (plist-get info :agent))
              (goto-char marker)
              (org-back-to-heading t)
              (let ((info (agenda-workspace-runner--claim-task info batch-id)))
                (condition-case err2
                    (let ((context
                           (agenda-workspace-runner--prepare-worktrees info)))
                      (let ((runtime (gethash (plist-get info :id)
                                              agenda-workspace-runner--tasks)))
                        (puthash (plist-get info :id)
                                 (plist-put
                                  (plist-put runtime :context context)
                                  :phase
                                  (if (eq (plist-get info :mode) 'resume)
                                      'restoring
                                    'starting))
                                 agenda-workspace-runner--tasks))
                      (let ((launch
                             (agenda-workspace-runner--launch
                              (plist-get info :id) (plist-get info :token))))
                        (list :id (plist-get info :id) :title title
                              :status (plist-get launch :status)
                              :reason (plist-get launch :reason))))
                  (error
                   (let ((reason (format "准备环境失败：%s"
                                         (error-message-string err2))))
                     (agenda-workspace-runner--fail-runtime
                      (plist-get info :id) (plist-get info :token) reason)
                     (list :id (plist-get info :id) :title title
                           :status 'deciding :reason reason))))))
          (error
           (let ((reason (error-message-string err))
                 (safe-id (agenda-workspace-runner--unique-id-at-point)))
             (goto-char marker)
             (org-back-to-heading t)
             (agenda-workspace-runner--mark-deciding-at-point reason agent)
             (list :id safe-id :title title
                   :status 'deciding :reason reason))))))))

(defun agenda-workspace-runner-start-at-point ()
  "Start an agent-shell session for the TODO task at point.

Intended for the `org-agenda-mode` shortcut: dispatch only the current
entry, pass its content in the initial prompt, and optionally display the
newly started shell buffer."
  (interactive)
  (agenda-workspace-runner--load)
  (let* ((marker (agenda-workspace-runner--marker-at-point))
         (title nil)
         (state nil)
         (tags nil))
    (unwind-protect
        (progn
          (with-current-buffer (marker-buffer marker)
            (org-with-wide-buffer
             (goto-char marker)
             (org-back-to-heading t)
             (setq title (org-get-heading t t t t)
                   state (org-get-todo-state)
                   tags (org-get-tags nil t))))
          (unless (equal state "TODO")
            (user-error "任务 %s 当前状态是 %s，只有 TODO 可以启动 agent-shell"
                        title (or state "无")))
          (let* ((tag (cond ((member "BUG" tags) "BUG")
                            ((member "TASK" tags) "TASK")
                            (t "TASK")))
                 (batch-id (org-id-uuid))
                 (outcome
                  (agenda-workspace-runner--dispatch-one
                   marker tag batch-id))
                 (id (plist-get outcome :id)))
            (when id
              (setq agenda-workspace-runner--current-batch
                    (list :id batch-id :tasks (list id))))
            (agenda-workspace-runner--refresh-modeline)
            (pcase (plist-get outcome :status)
              ('started
               (let* ((runtime (gethash id agenda-workspace-runner--tasks))
                      (shell (plist-get runtime :buffer)))
                 (when (and (buffer-live-p shell)
                            (not (get-buffer-window shell)))
                   (ignore-errors (display-buffer shell)))
                 (message "已为任务 %s 启动 agent-shell 并发送条目内容" title)))
              ('deciding
               (message "任务 %s 进入 DECIDING：%s" title
                        (or (plist-get outcome :reason) "需要处理")))
              (_ (message "任务 %s 派发完成" title)))
            outcome))
      (set-marker marker nil))))

(defun agenda-workspace-runner--task-settled (id token)
  "Drop runtime state for ID after decide or complete under TOKEN."
  (let ((runtime (gethash id agenda-workspace-runner--tasks)))
    (when (and runtime (equal token (plist-get runtime :token)))
      (agenda-workspace-runner--cancel-timer (plist-get runtime :timer))
      (agenda-workspace-runner--cancel-timer (plist-get runtime :settle-timer))
      (remhash id agenda-workspace-runner--tasks)
      (agenda-workspace-runner--refresh-modeline))))

(defun agenda-workspace-runner--refresh-modeline ()
  "Request a mode line refresh after runtime or task state changes."
  (ignore-errors (force-mode-line-update t)))

(defun agenda-workspace-runner-mode-line ()
  "Return the current dispatch batch progress string, or nil."
  (when-let* ((batch agenda-workspace-runner--current-batch)
              (tasks (plist-get batch :tasks))
              (tasks (copy-sequence tasks)))
    (let* ((states (mapcar #'agenda-workspace--task-state tasks))
           (finished
            (seq-every-p
             (lambda (state)
               (or (null state)
                   (member state '("DONE" "CANCELLED"))))
             states)))
      (unless finished
        (let ((done
               (seq-count
                (lambda (state)
                  (not (equal state "WORKING")))
                states)))
          (propertize (format " ⚙ %d/%d" done (length tasks))
                      'face 'mode-line-emphasis))))))

(defun agenda-workspace-runner--marker-at-point ()
  "Return the Org marker for point in an Org or agenda buffer."
  (cond
   ((derived-mode-p 'org-agenda-mode)
    (or (org-agenda-get-any-marker)
        (user-error "当前 agenda 行没有 Org 任务")))
   ((derived-mode-p 'org-mode)
    (save-excursion
      (condition-case nil
          (progn (org-back-to-heading t) (point-marker))
        (error (user-error "当前 buffer 不在 Org 标题上")))))
   (t (user-error "请在 Org 或 org-agenda buffer 中使用"))))

(defun agenda-workspace-runner--task-ref-at-point ()
  "Return task properties for the Org entry at point or agenda line."
  (let ((marker (agenda-workspace-runner--marker-at-point)))
    (unwind-protect
        (with-current-buffer (marker-buffer marker)
          (org-with-wide-buffer
           (goto-char marker)
           (org-back-to-heading t)
           (list :id (org-entry-get nil "ID")
                 :session (org-entry-get nil "AGENT_SESSION")
                 :state (org-get-todo-state)
                 :agent (or (org-entry-get nil "AGENT")
                            agenda-workspace-default-agent)
                 :dir (org-entry-get nil "DIR"))))
      (set-marker marker nil))))

(defun agenda-workspace-runner-answer-at-point ()
  "Interactively answer the DECIDING task at point or on the agenda line."
  (interactive)
  (agenda-workspace-runner--load)
  (let* ((task (agenda-workspace-runner--task-ref-at-point))
         (id (plist-get task :id)))
    (unless (and (stringp id) (not (string-empty-p id)))
      (user-error "当前任务缺少 :ID:"))
    (unless (equal (plist-get task :state) "DECIDING")
      (user-error "当前任务状态是 %s，不是 DECIDING"
                  (or (plist-get task :state) "无")))
    (let ((text (read-string "回答: ")))
      (when (string-empty-p (string-trim text))
        (user-error "回答不能为空"))
      (let ((result
             (agenda-workspace-execute
              (list :operation 'answer :id id :text text
                    :authorization 'explicit))))
        (if (eq (plist-get result :status) 'ok)
            (progn
              (message "已回答任务 %s，状态已回到 TODO" id)
              result)
          (user-error "%s"
                      (or (plist-get (plist-get result :error) :message)
                          "回答失败")))))))

(defun agenda-workspace-runner-open-session ()
  "Jump to the agent-shell session buffer for the task at point."
  (interactive)
  (agenda-workspace-runner--load)
  (let* ((task (agenda-workspace-runner--task-ref-at-point))
         (session (plist-get task :session)))
    (unless (and (stringp session) (not (string-empty-p session)))
      (user-error "任务没有已保存的 agent session"))
    (unless (require 'agent-shell nil t)
      (user-error "agent-shell 不可用"))
    (let ((buffer
           (seq-find
            (lambda (candidate)
              (and (buffer-live-p candidate)
                   (equal session
                          (ignore-errors
                            (agent-shell-session-id :shell-buffer candidate)))))
            (agent-shell-buffers))))
      (if buffer
          (pop-to-buffer buffer)
        (let* ((config (agenda-workspace--resolve-agent-config
                        (plist-get task :agent)))
               (dir (plist-get task :dir))
               (cwd (if (and (stringp dir)
                             (file-directory-p (expand-file-name dir)))
                        (expand-file-name dir)
                      user-emacs-directory))
               (new-buffer (agenda-workspace-runner--resume-shell
                            config cwd session)))
          (pop-to-buffer new-buffer))))))

(defun agenda-workspace-runner-enable ()
  "Install the persistent modeline segment and org-agenda bindings."
  (setq global-mode-string
        (append (delete agenda-workspace-runner--mode-line-form
                        (cond
                         ((null global-mode-string) nil)
                         ((listp global-mode-string) global-mode-string)
                         (t (list global-mode-string))))
                (list agenda-workspace-runner--mode-line-form)))
  (with-eval-after-load 'org-agenda
    (define-key org-agenda-mode-map (kbd "C-c C-x s")
                #'agenda-workspace-runner-start-at-point)
    (define-key org-agenda-mode-map (kbd "C-c C-j")
                #'agenda-workspace-runner-open-session)
    (define-key org-agenda-mode-map (kbd "C-c C-r")
                #'agenda-workspace-runner-answer-at-point))
  (setq agenda-workspace-runner--enabled t)
  t)

(provide 'agenda-workspace-runner)

;;; agenda-workspace-runner.el ends here
