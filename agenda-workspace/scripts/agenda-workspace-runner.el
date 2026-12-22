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

(defconst agenda-workspace-runner--directory
  (file-name-directory
   (or load-file-name buffer-file-name
       (locate-library "agenda-workspace-runner")))
  "Directory containing the agenda-workspace runner and facade.")

(defvar org-agenda-mode-map)

(declare-function agenda-workspace-run "agenda-workspace" (request))
(declare-function agenda-workspace--prompt-for-task "agenda-workspace"
                  (id session context &optional resuming))
(declare-function agenda-workspace--fail-task "agenda-workspace"
                  (id reason))
(declare-function agenda-workspace--cancel-task "agenda-workspace"
                  (id reason))
(declare-function agenda-workspace--submit-session "agenda-workspace"
                  (id session))
(declare-function agenda-workspace--snapshot "agenda-workspace" ())
(declare-function agenda-workspace--task-at-marker "agenda-workspace"
                  (marker))
(declare-function agenda-workspace--ensure-id "agenda-workspace" ())
(declare-function agenda-workspace--unique-id-at-point "agenda-workspace" ())
(declare-function agenda-workspace--claim-task "agenda-workspace"
                  (id agent mode))
(declare-function agenda-workspace--mark-deciding-at-point "agenda-workspace"
                  (reason))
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
(declare-function agent-shell-status "agent-shell" (&key shell-buffer))
(declare-function agent-shell-initialized-p "agent-shell" (&key shell-buffer))
(declare-function agent-shell--insert-to-shell-buffer "agent-shell" t)
(declare-function agent-shell--resolve-config-designator "agent-shell"
                  (designator))
(declare-function agent-shell-unsubscribe "agent-shell" (&key subscription))
(declare-function agent-shell-interrupt "agent-shell" (&optional force))
(declare-function skill-loader-load "skill-loader" (file api-symbol minimum))

(defconst agenda-workspace-runner--agent-shell-functions
  '(agent-shell--new-shell
    agent-shell--start
    agent-shell--insert-to-shell-buffer
    agent-shell--resolve-config-designator
    agent-shell-subscribe-to
    agent-shell-unsubscribe
    agent-shell-session-id
    agent-shell-buffers
    agent-shell-status
    agent-shell-initialized-p
    agent-shell-interrupt)
  "agent-shell functions required by the runner adapter.")

(defvar agenda-workspace-runner--tasks (make-hash-table :test #'equal)
  "Map task IDs to transient runtime plists.")

(defvar agenda-workspace-runner--enabled nil
  "Non-nil when persistent modeline and agenda bindings are installed.")

(defconst agenda-workspace-runner--mode-line-form
  '(:eval (agenda-workspace-runner-mode-line))
  "Mode line construct showing active agenda-workspace runtimes.")

(defun agenda-workspace-runner--load ()
  "Load and validate the facade and Git helpers when needed."
  (let ((common (expand-file-name "../../common/scripts/"
                                  agenda-workspace-runner--directory)))
    (unless (fboundp 'skill-loader-load)
      (load (expand-file-name "skill-loader.el" common) nil t t))
    (skill-loader-load (expand-file-name "agenda-workspace.el"
                                         agenda-workspace-runner--directory)
                       'agenda-workspace-api-version 1)
    (skill-loader-load (expand-file-name "skill-git.el" common)
                       'skill-git-api-version 2)))

(defun agenda-workspace-runner--require-agent-shell ()
  "Load agent-shell and verify the adapter API is present."
  (unless (require 'agent-shell nil t)
    (error "agent-shell is unavailable"))
  (let ((missing (seq-remove #'fboundp
                             agenda-workspace-runner--agent-shell-functions)))
    (when missing
      (error "agent-shell is incompatible; missing: %s"
             (mapconcat #'symbol-name missing ", ")))))

(defun agenda-workspace-runner--preflight-errors ()
  "Return readiness errors for agent-shell and the default agent."
  (condition-case err
      (progn
        (agenda-workspace-runner--require-agent-shell)
        (agenda-workspace-runner--resolve-agent-config
         agenda-workspace-default-agent)
        nil)
    (error (list (error-message-string err)))))

(defun agenda-workspace-runner--resolve-agent-config (identifier)
  "Return the agent-shell configuration for IDENTIFIER, or signal an error."
  (let* ((name (or identifier agenda-workspace-default-agent))
         (designator (if (symbolp name)
                         name
                       (intern (downcase (string-trim name))))))
    (agenda-workspace-runner--require-agent-shell)
    (or (agent-shell--resolve-config-designator designator)
        (error "Agent is not configured or unavailable: %s" name))))

(defun agenda-workspace-runner--new-shell (config cwd)
  "Start a new background agent-shell with CONFIG in CWD and return its buffer."
  (agent-shell--new-shell :location cwd :config config :no-display t))

(defun agenda-workspace-runner--resume-shell (config cwd session-id)
  "Resume SESSION-ID in background agent-shell with CONFIG in CWD."
  (agent-shell--start :config config :cwd cwd
                      :session-id session-id :new-session t :no-focus t))

(defun agenda-workspace-runner--task-number (title)
  "Extract the leading numeric task identifier from TITLE."
  (when (and (stringp title)
             (string-match "\\`\\([0-9]+\\):" title))
    (match-string 1 title)))

(defun agenda-workspace-runner--branch-suffix (tag number id)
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

(defun agenda-workspace-runner--validated-dir (value)
  "Return VALUE as an existing local directory, or signal an error."
  (unless (and (stringp value)
               (not (string-empty-p (string-trim value))))
    (error "Missing :DIR: property"))
  (let ((dir (expand-file-name (string-trim value))))
    (when (file-remote-p dir)
      (error ":DIR: must be a local directory: %s" dir))
    (unless (file-directory-p dir)
      (error ":DIR: directory does not exist: %s" dir))
    dir))

(defun agenda-workspace-runner--task-tag (tags)
  "Return the single BUG or TASK tag in TAGS, or signal an error."
  (let ((bug (member "BUG" tags))
        (task (member "TASK" tags)))
    (cond ((and bug (not task)) "BUG")
          ((and task (not bug)) "TASK")
          (t (error "Task must have exactly one of :BUG: or :TASK:")))))

(defun agenda-workspace-runner--task-identity (title id tags)
  "Return tag, branch, and suffix for task TITLE, ID, and TAGS."
  (let* ((tag (agenda-workspace-runner--task-tag tags))
         (number (agenda-workspace-runner--task-number title))
         (names (agenda-workspace-runner--branch-suffix tag number id)))
    (list :tag tag :branch (car names) :suffix (cdr names))))

(defun agenda-workspace-runner--task-descriptor (task)
  "Validate facade snapshot TASK and return run fields."
  (let* ((title (plist-get task :title))
         (id (plist-get task :id))
         (tags (plist-get task :tags))
         (dir (agenda-workspace-runner--validated-dir (plist-get task :dir)))
         (identity (agenda-workspace-runner--task-identity title id tags))
         (config (agenda-workspace-runner--resolve-agent-config
                  (or (plist-get task :agent)
                      agenda-workspace-default-agent)))
         (actual-agent (symbol-name (map-elt config :identifier))))
    (list :id id :title title :tags tags :dir dir
          :agent actual-agent :config config
          :branch (plist-get identity :branch)
          :suffix (plist-get identity :suffix)
          :tag (plist-get identity :tag))))

(defun agenda-workspace-runner--prepare-task ()
  "Validate current TODO heading and return task info."
  (agenda-workspace--ensure-id)
  (let* ((task (agenda-workspace--snapshot))
         (id (plist-get task :id))
         (session (plist-get task :session)))
    (unless (agenda-workspace--unique-id-at-point)
      (error "Org ID is not unique: %s" id))
    (let ((descriptor (agenda-workspace-runner--task-descriptor task))
          (mode (if (and (stringp session)
                         (not (string-empty-p session)))
                    'resume
                  'new)))
      (append descriptor
              (list :mode mode
                    :session (and (stringp session)
                                  (not (string-empty-p session))
                                  session))))))

(defun agenda-workspace-runner--claim-task (info)
  "Claim task INFO into WORKING before slow work."
  (agenda-workspace--claim-task
   (plist-get info :id) (plist-get info :agent) (plist-get info :mode))
  (puthash (plist-get info :id)
           (list :id (plist-get info :id)
                 :phase 'preparing :buffer nil
                 :info info :context nil :subscriptions nil)
           agenda-workspace-runner--tasks)
  (agenda-workspace-runner--refresh-modeline)
  info)

(defun agenda-workspace-runner--worktree-specs (dir suffix)
  "Return repository and worktree path specs for DIR with branch SUFFIX."
  (mapcar
   (lambda (repo)
     (let ((repo-path (directory-file-name repo)))
       (list :repository repo-path
             :path (agenda-workspace-runner--worktree-path
                    dir repo suffix))))
   (skill-git-source-repositories dir)))

(defun agenda-workspace-runner--worktree-cwd (dir branch suffix)
  "Return the validated task cwd for DIR, BRANCH, and SUFFIX."
  (let ((specs (agenda-workspace-runner--worktree-specs dir suffix)))
    (if (null specs)
        dir
      (let ((paths
             (mapcar
              (lambda (spec)
                (let ((repo (plist-get spec :repository))
                      (path (plist-get spec :path)))
                  (unless (skill-git-worktree-valid-p repo path branch)
                    (error "Task worktree is not available: %s" path))
                  path))
              specs)))
        (if (= (length paths) 1) (car paths) dir)))))

(defun agenda-workspace-runner--task-cwd (dir title id tags)
  "Return the validated working directory for a task."
  (let* ((dir (agenda-workspace-runner--validated-dir dir))
         (identity (agenda-workspace-runner--task-identity title id tags)))
    (agenda-workspace-runner--worktree-cwd
     dir (plist-get identity :branch) (plist-get identity :suffix))))

(defun agenda-workspace-runner--prepare-worktrees (info)
  "Prepare worktrees for INFO and return context plist."
  (let* ((dir (plist-get info :dir))
         (branch (plist-get info :branch))
         (suffix (plist-get info :suffix))
         (reuse (eq (plist-get info :mode) 'resume))
         (specs (agenda-workspace-runner--worktree-specs dir suffix)))
    (if (null specs)
        (list :repositories nil :worktrees nil
              :document-only t :cwd dir)
      (let (worktrees)
        (dolist (spec specs)
          (let ((repo (plist-get spec :repository))
                (path (plist-get spec :path)))
            (if reuse
                (progn
                  (unless (skill-git-worktree-valid-p repo path branch)
                    (error "Existing path is not a valid worktree for this task: %s"
                           path))
                  (push (list :repository repo :worktree path
                              :branch branch :reused t :created nil)
                        worktrees))
              (skill-git-fetch-origin repo)
              (let* ((default (skill-git-default-branch repo))
                     (base (concat "origin/" default))
                     (result (skill-git-worktree-ensure
                              repo path branch base)))
                (push (list :repository repo
                            :worktree (directory-file-name
                                       (plist-get result :path))
                            :branch branch
                            :reused (plist-get result :reused)
                            :created (plist-get result :created)
                            :base (plist-get result :base))
                      worktrees)))))
        (setq worktrees (nreverse worktrees))
        (list :repositories (mapcar (lambda (spec)
                                      (plist-get spec :repository))
                                    specs)
              :worktrees worktrees
              :document-only nil
              :cwd (if (= (length worktrees) 1)
                       (plist-get (car worktrees) :worktree)
                     dir))))))

(defun agenda-workspace-runner--finalize-submit (runtime buffer session-id)
  "Build prompt, submit it in BUFFER, then record the session and consume the flag note."
  (let* ((id (plist-get runtime :id))
         (info (plist-get runtime :info))
         (context (plist-get runtime :context))
         (resuming (eq (plist-get info :mode) 'resume))
         (prompt (agenda-workspace--prompt-for-task
                  id session-id context resuming)))
    (when (and (stringp prompt) (not (string-empty-p prompt)))
      (unless (agent-shell--insert-to-shell-buffer
               :shell-buffer buffer :text prompt :submit t :no-focus t)
        (error "agent-shell did not accept the task prompt")))
    (agenda-workspace--submit-session id session-id)
    prompt))

(defun agenda-workspace-runner--live-runtime (id &optional buffer)
  "Return runtime for ID, optionally restricted to BUFFER."
  (let ((runtime (gethash id agenda-workspace-runner--tasks)))
    (and runtime
         (or (null buffer)
             (eq buffer (plist-get runtime :buffer)))
         runtime)))

(defun agenda-workspace-runner--on-ready (id buffer)
  "Handle session readiness for task ID in BUFFER."
  (let ((runtime (agenda-workspace-runner--live-runtime id buffer)))
    (when (and runtime
               (memq (plist-get runtime :phase) '(starting restoring))
               (buffer-live-p buffer))
      (puthash id (plist-put runtime :phase 'submitting)
               agenda-workspace-runner--tasks)
      (condition-case err
          (progn
            (let* ((runtime (agenda-workspace-runner--live-runtime id buffer))
                   (info (plist-get runtime :info))
                   (session-id (agent-shell-session-id :shell-buffer buffer)))
              (unless (and (stringp session-id)
                           (not (string-empty-p session-id)))
                (error "agent-shell did not return a session id"))
              (when (and (eq (plist-get info :mode) 'resume)
                         (not (equal session-id (plist-get info :session))))
                (error "agent-shell did not restore session %s (got %s)"
                       (plist-get info :session) session-id))
              (agenda-workspace-runner--finalize-submit
               runtime buffer session-id))
            (let ((runtime (agenda-workspace-runner--live-runtime id buffer)))
              (when runtime
                (puthash id (plist-put runtime :phase 'running)
                         agenda-workspace-runner--tasks)
                (agenda-workspace-runner--refresh-modeline))))
        (error
         (agenda-workspace-runner--fail-runtime
          id
          (format "Failed to prepare the session: %s"
                  (error-message-string err))
          buffer))))))

(defun agenda-workspace-runner--unsubscribe-runtime (runtime)
  "Unsubscribe agent-shell event tokens recorded in RUNTIME."
  (when (and runtime (fboundp 'agent-shell-unsubscribe))
    (let ((buffer (plist-get runtime :buffer))
          (tokens (plist-get runtime :subscriptions)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (dolist (token tokens)
            (ignore-errors
              (agent-shell-unsubscribe :subscription token))))))))

(defun agenda-workspace-runner--fail-runtime (id reason &optional buffer)
  "Fail task ID into DECIDING with REASON and drop runtime.

When BUFFER is non-nil, only handle the runtime owned by BUFFER."
  (when-let* ((runtime (agenda-workspace-runner--live-runtime id buffer)))
    (agenda-workspace-runner--unsubscribe-runtime runtime)
    (remhash id agenda-workspace-runner--tasks)
    (agenda-workspace--fail-task id reason)
    (agenda-workspace-runner--refresh-modeline)))

(defun agenda-workspace-runner--on-turn-complete (id buffer)
  "Enter DECIDING when a turn ends without decide or complete in BUFFER."
  (let ((runtime (agenda-workspace-runner--live-runtime id buffer)))
    (when (and runtime
               (eq (plist-get runtime :phase) 'running))
      (agenda-workspace-runner--fail-runtime
       id "agent ended its turn without calling decide or complete"
       buffer))))

(defun agenda-workspace-runner--on-clean-up (id buffer)
  "Handle agent-shell clean-up event for task ID in BUFFER."
  (agenda-workspace-runner--fail-runtime
   id "agent-shell buffer was closed" buffer))

(defun agenda-workspace-runner--subscribe (buffer id info)
  "Subscribe to lifecycle events of BUFFER for ID and return tokens.

Resumed shells may emit `session-restored' on success or only
`init-finished' when agent-shell falls back to a new session; listen to
both and verify the restored session id in `--on-ready'."
  (let ((ready-events (if (eq (plist-get info :mode) 'resume)
                          '(session-restored init-finished)
                        '(init-finished)))
        subscriptions)
    (dolist (event ready-events)
      (push (agent-shell-subscribe-to
             :shell-buffer buffer :event event
             :on-event (lambda (_event)
                         (agenda-workspace-runner--on-ready id buffer)))
            subscriptions))
    (push (agent-shell-subscribe-to
           :shell-buffer buffer :event 'turn-complete
           :on-event (lambda (_event)
                       (agenda-workspace-runner--on-turn-complete id buffer)))
          subscriptions)
    (push (agent-shell-subscribe-to
           :shell-buffer buffer :event 'error
           :on-event (lambda (_event)
                       (agenda-workspace-runner--fail-runtime
                        id "agent-shell reported an error" buffer)))
          subscriptions)
    (push (agent-shell-subscribe-to
           :shell-buffer buffer :event 'clean-up
           :on-event (lambda (_event)
                       (agenda-workspace-runner--on-clean-up id buffer)))
          subscriptions)
    (nreverse subscriptions)))

(defun agenda-workspace-runner--launch (id)
  "Launch or resume agent-shell for task ID."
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
                   (plist-get info :config) cwd)))
               (subscriptions nil))
          (unless (buffer-live-p buffer)
            (error "agent-shell did not return a live buffer"))
          (when-let* ((runtime (agenda-workspace-runner--live-runtime id)))
            (puthash id (plist-put runtime :buffer buffer)
                     agenda-workspace-runner--tasks))
          (setq subscriptions (agenda-workspace-runner--subscribe buffer id info))
          (when-let* ((runtime (agenda-workspace-runner--live-runtime id)))
            (puthash id (plist-put runtime :subscriptions subscriptions)
                     agenda-workspace-runner--tasks))
          (when (and (fboundp 'agent-shell-initialized-p)
                     (ignore-errors
                       (agent-shell-initialized-p :shell-buffer buffer)))
            (agenda-workspace-runner--on-ready id buffer))
          (list :status 'started :reason nil))
      (error
       (let ((reason (format "Failed to start agent-shell: %s"
                             (error-message-string err))))
         (agenda-workspace-runner--fail-runtime id reason)
         (list :status 'deciding :reason reason))))))

(defun agenda-workspace-runner--dispatch-one (marker)
  "Dispatch the TODO task at MARKER."
  (with-current-buffer (marker-buffer marker)
    (save-excursion
      (goto-char marker)
      (org-back-to-heading t)
      (let ((title (org-get-heading t t t t)))
        (condition-case err
            (let ((info (agenda-workspace-runner--prepare-task)))
              (goto-char marker)
              (org-back-to-heading t)
              (let ((info (agenda-workspace-runner--claim-task info)))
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
                              (plist-get info :id))))
                        (list :id (plist-get info :id) :title title
                              :status (plist-get launch :status)
                              :reason (plist-get launch :reason))))
                  (error
                   (let ((reason (format "Failed to prepare the environment: %s"
                                         (error-message-string err2))))
                     (agenda-workspace-runner--fail-runtime
                      (plist-get info :id) reason)
                     (list :id (plist-get info :id) :title title
                           :status 'deciding :reason reason))))))
          (error
             (let ((reason (error-message-string err))
                   (safe-id (agenda-workspace--unique-id-at-point)))
               (goto-char marker)
               (org-back-to-heading t)
               (agenda-workspace--mark-deciding-at-point reason)
             (list :id safe-id :title title
                   :status 'deciding :reason reason))))))))

(defun agenda-workspace-runner-start-at-point ()
  "Start an agent-shell session for the TODO task at point.

Intended for the `org-agenda-mode` shortcut: dispatch only the current
entry, pass its content in the initial prompt, and display the newly
started shell buffer."
  (interactive)
  (agenda-workspace-runner--load)
  (let* ((marker (agenda-workspace-runner--marker-at-point))
         (title nil)
         (state nil)
         (id nil))
    (unwind-protect
        (progn
          (with-current-buffer (marker-buffer marker)
            (org-with-wide-buffer
             (goto-char marker)
             (org-back-to-heading t)
             (setq title (org-get-heading t t t t)
                   state (org-get-todo-state)
                   id (org-entry-get nil "ID"))))
          (unless (equal state "TODO")
            (when (equal state "WORKING")
              (let* ((runtime (and (stringp id)
                                   (gethash id agenda-workspace-runner--tasks)))
                     (buffer (plist-get runtime :buffer)))
                (when (and runtime
                           (buffer-live-p buffer)
                           (eq (ignore-errors
                                 (agent-shell-status :shell-buffer buffer))
                               'failed))
                  (agenda-workspace-runner--fail-runtime
                   id "agent-shell failed to start or restore the session"
                   buffer)
                  (user-error "Task %s failed to start or restore; moved to DECIDING"
                              title))))
            (user-error "Task %s is %s; only TODO tasks can start agent-shell"
                        title (or state "unmanaged")))
          (let* ((outcome
                  (agenda-workspace-runner--dispatch-one marker))
                 (id (plist-get outcome :id)))
            (agenda-workspace-runner--refresh-modeline)
            (pcase (plist-get outcome :status)
              ('started
               (let* ((runtime (gethash id agenda-workspace-runner--tasks))
                      (shell (plist-get runtime :buffer)))
                 (when (and (buffer-live-p shell)
                            (not (get-buffer-window shell)))
                   (ignore-errors (display-buffer shell)))
                 (message "Started agent-shell for task %s and sent the entry content"
                          title)))
              ('deciding
               (message "Task %s entered DECIDING: %s" title
                        (or (plist-get outcome :reason) "needs attention")))
              (_ (message "Task %s dispatch finished" title)))
            outcome))
      (set-marker marker nil))))

(defun agenda-workspace-runner--task-settled (id)
  "Drop runtime state for ID after decide or complete."
  (when-let* ((runtime (gethash id agenda-workspace-runner--tasks)))
    (agenda-workspace-runner--unsubscribe-runtime runtime)
    (remhash id agenda-workspace-runner--tasks)
    (agenda-workspace-runner--refresh-modeline)))

(defun agenda-workspace-runner--refresh-modeline ()
  "Request a mode line refresh after runtime or task state changes."
  (ignore-errors (force-mode-line-update t)))

(defun agenda-workspace-runner-mode-line ()
  "Return a mode line summary for active task runtimes, or nil."
  (let (runtimes)
    (maphash (lambda (_id runtime) (push runtime runtimes))
             agenda-workspace-runner--tasks)
    (when runtimes
      (let ((details
             (mapconcat
              #'identity
              (sort
               (mapcar
                (lambda (runtime)
                  (format "%s %s"
                          (or (plist-get (plist-get runtime :info) :id)
                              (plist-get runtime :id))
                          (plist-get runtime :phase)))
                runtimes)
               #'string<)
              ", ")))
        (propertize (format " ⚙ %d" (length runtimes))
                    'face 'mode-line-emphasis
                    'help-echo (format "agenda-workspace active: %s" details))))))

(defun agenda-workspace-runner--marker-at-point ()
  "Return the Org marker for point in an Org or agenda buffer."
  (cond
   ((derived-mode-p 'org-agenda-mode)
    (or (org-agenda-get-any-marker)
        (user-error "The current agenda line has no Org task")))
   ((derived-mode-p 'org-mode)
    (save-excursion
      (condition-case nil
          (progn (org-back-to-heading t) (point-marker))
        (error (user-error "Current buffer is not on an Org heading")))))
   (t (user-error "Use this command from an Org or org-agenda buffer"))))

(defun agenda-workspace-runner--task-ref-at-point ()
  "Return the facade task snapshot at point or on the agenda line."
  (let ((marker (agenda-workspace-runner--marker-at-point)))
    (unwind-protect
        (agenda-workspace--task-at-marker marker)
      (set-marker marker nil))))

(defun agenda-workspace-runner--session-buffer (session)
  "Return a live agent-shell buffer with SESSION, or nil."
  (when (and (stringp session)
             (not (string-empty-p session))
             (fboundp 'agent-shell-buffers)
             (fboundp 'agent-shell-session-id))
    (seq-find
     (lambda (candidate)
       (and (buffer-live-p candidate)
            (equal session
                   (ignore-errors
                     (agent-shell-session-id :shell-buffer candidate)))))
     (ignore-errors (agent-shell-buffers)))))

(defun agenda-workspace-runner--stop-shell (buffer)
  "Interrupt running work in agent-shell BUFFER and close it."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and (derived-mode-p 'agent-shell-mode)
                 (memq (ignore-errors
                         (agent-shell-status :shell-buffer buffer))
                       '(busy blocked)))
        (ignore-errors (agent-shell-interrupt t))))
    (let ((kill-buffer-query-functions nil))
      (ignore-errors (kill-buffer buffer)))))

(defun agenda-workspace-runner-answer-at-point ()
  "Interactively answer the DECIDING task at point or on the agenda line."
  (interactive)
  (agenda-workspace-runner--load)
  (let* ((task (agenda-workspace-runner--task-ref-at-point))
         (id (plist-get task :id)))
    (unless (and (stringp id) (not (string-empty-p id)))
      (user-error "Current task is missing :ID:"))
    (unless (equal (plist-get task :todo) "DECIDING")
      (user-error "Current task is %s, not DECIDING"
                  (or (plist-get task :todo) "unmanaged")))
    (let ((text (read-string "Answer (C-q C-j for newline): ")))
      (when (string-empty-p (string-trim text))
        (user-error "Answer cannot be empty"))
      (let ((result
             (agenda-workspace-run
              (list :operation 'answer :id id :text text
                    :authorization 'explicit))))
        (if (eq (plist-get result :status) 'ok)
            (progn
              (message "Answered task %s; status returned to TODO" id)
              result)
          (user-error "%s"
                      (or (plist-get (plist-get result :error) :message)
                          "Answer failed")))))))

(defun agenda-workspace-runner-open-session ()
  "Jump to the agent-shell session buffer for the task at point."
  (interactive)
  (agenda-workspace-runner--load)
  (let* ((task (agenda-workspace-runner--task-ref-at-point))
         (id (plist-get task :id))
         (runtime (and (stringp id)
                       (gethash id agenda-workspace-runner--tasks)))
         (active (plist-get runtime :buffer))
         (session (plist-get task :session)))
    (if (buffer-live-p active)
        (pop-to-buffer active)
      (unless (and (stringp session) (not (string-empty-p session)))
        (user-error "Task has no saved agent session"))
      (unless (require 'agent-shell nil t)
        (user-error "agent-shell is unavailable"))
      (let ((buffer (agenda-workspace-runner--session-buffer session)))
        (if buffer
            (pop-to-buffer buffer)
          (let* ((descriptor
                  (agenda-workspace-runner--task-descriptor task))
                 (cwd (agenda-workspace-runner--worktree-cwd
                       (plist-get descriptor :dir)
                       (plist-get descriptor :branch)
                       (plist-get descriptor :suffix)))
                 (new-buffer (agenda-workspace-runner--resume-shell
                              (plist-get descriptor :config)
                              cwd session)))
            (pop-to-buffer new-buffer)))))))

(defun agenda-workspace-runner-cancel-at-point ()
  "Cancel the active WORKING task at point or on the agenda line.

Interrupt and close the task's agent-shell session, remove its runtime,
and move the task to DECIDING with a cancellation note.  The saved
AGENT_SESSION is kept so the next dispatch can resume or report the
cancellation through `answer'."
  (interactive)
  (agenda-workspace-runner--load)
  (let* ((task (agenda-workspace-runner--task-ref-at-point))
         (id (plist-get task :id))
         (state (plist-get task :todo))
         (session (plist-get task :session)))
    (unless (and (stringp id) (not (string-empty-p id)))
      (user-error "Current task is missing :ID:"))
    (unless (equal state "WORKING")
      (user-error "Current task is %s, not WORKING"
                  (or state "unmanaged")))
    (let* ((runtime (gethash id agenda-workspace-runner--tasks))
           (active (plist-get runtime :buffer))
           (matched (agenda-workspace-runner--session-buffer session))
           (buffers (delete-dups (delq nil (list active matched)))))
      (when runtime
        (agenda-workspace-runner--unsubscribe-runtime runtime))
      (remhash id agenda-workspace-runner--tasks)
      (dolist (buffer buffers)
        (agenda-workspace-runner--stop-shell buffer))
      (agenda-workspace--cancel-task id "Cancelled by user")
      (agenda-workspace-runner--refresh-modeline)
      (message "Cancelled task %s; moved to DECIDING for user input" id))))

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
    (define-key org-agenda-mode-map (kbd "W")
                #'agenda-workspace-runner-start-at-point)
    (define-key org-agenda-mode-map (kbd "C-c C-j")
                #'agenda-workspace-runner-open-session)
    (define-key org-agenda-mode-map (kbd "C-c C-r")
                #'agenda-workspace-runner-answer-at-point)
    (define-key org-agenda-mode-map (kbd "K")
                #'agenda-workspace-runner-cancel-at-point))
  (setq agenda-workspace-runner--enabled t)
  t)

(provide 'agenda-workspace-runner)

;;; agenda-workspace-runner.el ends here
