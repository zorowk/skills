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

(declare-function agenda-workspace-execute "agenda-workspace" (request))
(declare-function agenda-workspace--files "agenda-workspace" ())
(declare-function agenda-workspace--mutate "agenda-workspace" (id fn))
(declare-function agenda-workspace--working-context "agenda-workspace"
                  (id token))
(declare-function agenda-workspace--set-flagging-reason "agenda-workspace"
                  (reason))
(declare-function agenda-workspace--prompt-for-task "agenda-workspace"
                  (id token context &optional resuming new-token))
(declare-function agenda-workspace--fail-task "agenda-workspace"
                  (id token reason))
(declare-function skill-org-save "skill-org" ())
(declare-function skill-org-clear-flagging-note "skill-org" ())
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
(declare-function agent-shell-status "agent-shell" (&key shell-buffer))
(declare-function agent-shell-initialized-p "agent-shell" (&key shell-buffer))
(declare-function agent-shell--insert-to-shell-buffer "agent-shell" t)
(declare-function agent-shell--resolve-config-designator "agent-shell"
                  (designator))
(declare-function skill-loader-load "skill-loader" (file api-symbol minimum))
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

(defun agenda-workspace--resolve-agent-config (identifier)
  "Return the agent-shell configuration for IDENTIFIER, or signal an error."
  (let* ((name (or identifier agenda-workspace-default-agent))
         (designator (if (symbolp name)
                         name
                       (intern (downcase (string-trim name))))))
    (unless (require 'agent-shell nil t)
      (error "agent-shell is unavailable"))
    (or (agent-shell--resolve-config-designator designator)
        (error "Agent is not configured or unavailable: %s" name))))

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

(defun agenda-workspace-runner--prepare-task (_tag)
  "Validate current TODO heading and return task info."
  (let* ((title (org-get-heading t t t t))
         (id (or (org-entry-get nil "ID") (org-id-get-create)))
         (tags (org-get-tags nil t))
         (tag (agenda-workspace-runner--task-tag tags))
         (dir-raw (org-entry-get nil "DIR"))
         (agent-raw (or (org-entry-get nil "AGENT")
                        agenda-workspace-default-agent))
         (raw-token (org-entry-get nil "AGENT_TOKEN"))
         (token (and (stringp raw-token)
                     (not (string-empty-p raw-token))
                     raw-token))
         (session (org-entry-get nil "AGENT_SESSION")))
    (let ((matches (skill-org-id-markers id (agenda-workspace--files))))
      (unwind-protect
          (unless (= (length matches) 1)
            (error "Org ID is not unique: %s" id))
        (mapc (lambda (marker) (set-marker marker nil)) matches)))
    (setq dir-raw (agenda-workspace-runner--validated-dir dir-raw))
    (let* ((config (agenda-workspace--resolve-agent-config agent-raw))
           (actual-agent (symbol-name (map-elt config :identifier)))
           (number (agenda-workspace--task-number title))
           (names (agenda-workspace--branch-suffix tag number id))
           (mode (if (and (stringp session)
                          (not (string-empty-p session)))
                     'resume
                   'new)))
      (list :id id :title title :tags tags :dir dir-raw
            :agent actual-agent :config config :mode mode
            :token (and (eq mode 'resume) token)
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

(defun agenda-workspace-runner--mark-deciding-at-point (reason)
  "Move current TODO heading to DECIDING with REASON in the flagging note."
  (atomic-change-group
    (org-todo "DECIDING")
    (agenda-workspace--set-flagging-reason reason)
    (skill-org-save))
  (skill-org-refresh-agenda)
  (agenda-workspace-runner--refresh-modeline))

(defun agenda-workspace-runner--claim-task (info batch-id)
  "Claim task INFO into WORKING before slow work.

Resume mode keeps the existing token so the restored session can keep using
the token from its history; a new token is generated when missing."
  (let* ((existing (and (eq (plist-get info :mode) 'resume)
                        (plist-get info :token)))
         (generated (not existing))
         (token (or existing (org-id-uuid))))
    (atomic-change-group
      (org-entry-put nil "AGENT" (plist-get info :agent))
      (unless existing
        (org-entry-put nil "AGENT_TOKEN" token))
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
    (plist-put info :token token)
    (plist-put info :token-generated generated)))

(defun agenda-workspace-runner--worktree-specs (dir suffix)
  "Return repository and worktree path specs for DIR with branch SUFFIX."
  (mapcar
   (lambda (repo)
     (let ((repo-path (directory-file-name repo)))
       (list :repository repo-path
             :path (agenda-workspace-runner--worktree-path
                    dir repo suffix))))
   (skill-git-source-repositories dir)))

(defun agenda-workspace-runner--task-cwd (dir title id tags)
  "Return the validated working directory for a task."
  (let* ((dir (agenda-workspace-runner--validated-dir dir))
         (tag (agenda-workspace-runner--task-tag tags))
         (number (agenda-workspace--task-number title))
         (names (agenda-workspace--branch-suffix tag number id))
         (branch (car names))
         (suffix (cdr names))
         (specs (agenda-workspace-runner--worktree-specs dir suffix)))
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

(defun agenda-workspace-runner--initialized-p (buffer)
  "Return non-nil when BUFFER's agent-shell reports initialization finished."
  (and (buffer-live-p buffer)
       (fboundp 'agent-shell-initialized-p)
       (ignore-errors (agent-shell-initialized-p :shell-buffer buffer))))

(defun agenda-workspace-runner--cancel-timer (timer)
  "Cancel TIMER when it is a live Emacs timer."
  (when (timerp timer)
    (cancel-timer timer)))

(defun agenda-workspace-runner--cancel-runtime-timers (runtime)
  "Cancel all timers stored in RUNTIME."
  (dolist (key '(:timer :settle-timer :watch-timer))
    (agenda-workspace-runner--cancel-timer (plist-get runtime key))))

(defun agenda-workspace-runner--start-timeout (id token)
  "Start the initialization timeout timer for task ID under TOKEN."
  (let ((timer (run-at-time agenda-workspace-timeout nil
                            #'agenda-workspace-runner--on-timeout
                            id token)))
    (let ((runtime (gethash id agenda-workspace-runner--tasks)))
      (when (and runtime (equal token (plist-get runtime :token)))
        (puthash id (plist-put runtime :timer timer)
                 agenda-workspace-runner--tasks)))))

(defun agenda-workspace-runner--check-session (id token buffer)
  "Check BUFFER's agent-shell status for task ID under TOKEN.

Detect failed or closed background shells that do not emit lifecycle
events: restoration failures fall back to a new session, while new-shell
failures enter DECIDING."
  (let ((runtime (gethash id agenda-workspace-runner--tasks)))
    (when (and runtime
               (equal token (plist-get runtime :token))
               (memq (plist-get runtime :phase) '(starting restoring))
               (eq buffer (plist-get runtime :buffer)))
      (cond
       ((not (buffer-live-p buffer))
        (if (eq (plist-get runtime :phase) 'restoring)
            (agenda-workspace-runner--fallback-new-session id token buffer)
          (agenda-workspace-runner--fail-runtime
           id token "agent-shell buffer closed during initialization")))
       ((and (fboundp 'agent-shell-status)
             (eq (ignore-errors
                   (agent-shell-status :shell-buffer buffer))
                 'failed))
        (if (eq (plist-get runtime :phase) 'restoring)
            (agenda-workspace-runner--fallback-new-session id token buffer)
          (agenda-workspace-runner--fail-runtime
           id token "agent-shell failed to initialize")))
       ((agenda-workspace-runner--initialized-p buffer)
        (agenda-workspace-runner--on-ready id token buffer))))))

(defun agenda-workspace-runner--start-watch (id token buffer)
  "Poll BUFFER's agent-shell status for task ID under TOKEN."
  (let ((timer (run-at-time 0.5 0.5
                            #'agenda-workspace-runner--check-session
                            id token buffer)))
    (let ((runtime (gethash id agenda-workspace-runner--tasks)))
      (when (and runtime (equal token (plist-get runtime :token)))
        (puthash id (plist-put runtime :watch-timer timer)
                 agenda-workspace-runner--tasks)))))

(defun agenda-workspace-runner--finalize-submit (runtime buffer session-id)
  "Build prompt, submit it in BUFFER, then record the session and consume the flag note."
  (let* ((id (plist-get runtime :id))
         (token (plist-get runtime :token))
         (info (plist-get runtime :info))
         (context (plist-get runtime :context))
         (resuming (eq (plist-get info :mode) 'resume))
         (prompt (agenda-workspace--prompt-for-task
                  id token context resuming
                  (plist-get info :token-generated))))
    (when (and (stringp prompt) (not (string-empty-p prompt)))
      (agent-shell--insert-to-shell-buffer
       :shell-buffer buffer :text prompt :submit t :no-focus t))
    (agenda-workspace--mutate
     id
     (lambda ()
       (agenda-workspace--working-context id token)
       (org-entry-put nil "AGENT_SESSION" session-id)
       (skill-org-clear-flagging-note)))
    prompt))

(defun agenda-workspace-runner--on-ready (id token buffer)
  "Handle session readiness for task ID under TOKEN in BUFFER."
  (let ((runtime (gethash id agenda-workspace-runner--tasks)))
    (when (and runtime
               (equal token (plist-get runtime :token))
               (memq (plist-get runtime :phase) '(starting restoring))
               (buffer-live-p buffer))
      (agenda-workspace-runner--cancel-runtime-timers runtime)
      (puthash id (plist-put (plist-put runtime :phase 'submitting)
                             :timer nil)
               agenda-workspace-runner--tasks)
      (condition-case err
          (progn
            (let ((session-id (agent-shell-session-id :shell-buffer buffer)))
              (unless (and (stringp session-id)
                           (not (string-empty-p session-id)))
                (error "agent-shell did not return a session id"))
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
          (format "Failed to prepare the session: %s"
                  (error-message-string err))))))))

(defun agenda-workspace-runner--fail-runtime (id token reason)
  "Fail task ID under TOKEN into DECIDING with REASON and drop runtime."
  (let ((runtime (gethash id agenda-workspace-runner--tasks)))
    (when (and runtime (equal token (plist-get runtime :token)))
      (agenda-workspace-runner--cancel-runtime-timers runtime)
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
        (when (and (eq (plist-get runtime :phase) 'restoring)
                   (buffer-live-p buffer))
          (agenda-workspace-runner--check-session id token buffer))
        (let ((runtime (gethash id agenda-workspace-runner--tasks)))
          (when (and runtime
                     (equal token (plist-get runtime :token))
                     (memq (plist-get runtime :phase) '(starting restoring)))
            (agenda-workspace-runner--fail-runtime
             id token "agent-shell initialization timed out")
            (when (and (buffer-live-p buffer)
                       (not (minibufferp buffer)))
              (ignore-errors (kill-buffer buffer)))))))))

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
       id token "agent ended its turn without calling decide or complete"))))

(defun agenda-workspace-runner--on-clean-up (id token)
  "Handle agent-shell clean-up event for task ID under TOKEN."
  (let ((runtime (gethash id agenda-workspace-runner--tasks)))
    (when (and runtime (equal token (plist-get runtime :token)))
      (agenda-workspace-runner--cancel-runtime-timers runtime)
      (remhash id agenda-workspace-runner--tasks)
      (agenda-workspace--fail-task id token "agent-shell buffer was closed")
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
     :on-event
     (lambda (_event)
       (let ((runtime (gethash id agenda-workspace-runner--tasks)))
         (if (and runtime
                  (equal token (plist-get runtime :token))
                  (eq (plist-get runtime :phase) 'restoring))
             (agenda-workspace-runner--fallback-new-session id token buffer)
           (agenda-workspace-runner--fail-runtime
            id token "agent-shell reported an error")))))
    (agent-shell-subscribe-to
     :shell-buffer buffer :event 'clean-up
     :on-event (lambda (_event)
                 (agenda-workspace-runner--on-clean-up id token)))))

(defun agenda-workspace-runner--fallback-new-session (id token buffer)
  "Start a new agent-shell session when resuming ID under TOKEN fails.

Used when the saved session is unavailable locally (for example after
switching machines): drop AGENT_SESSION, rotate the token so stale
callbacks are ignored, and launch a fresh session with the full prompt."
  (let ((runtime (gethash id agenda-workspace-runner--tasks)))
    (when (and runtime
               (equal token (plist-get runtime :token))
               (eq (plist-get runtime :phase) 'restoring))
      (agenda-workspace-runner--cancel-runtime-timers runtime)
      (condition-case err
          (let* ((new-token (org-id-uuid))
                 (info (plist-get runtime :info))
                 (new-info (plist-put (plist-put (copy-sequence info)
                                                 :mode 'new)
                                      :token new-token)))
            (agenda-workspace--mutate
             id
             (lambda ()
               (agenda-workspace--working-context id token)
               (org-entry-delete nil "AGENT_SESSION")
               (org-entry-put nil "AGENT_TOKEN" new-token)))
            (puthash id
                     (plist-put (plist-put runtime :token new-token)
                                :info new-info)
                     agenda-workspace-runner--tasks)
            (puthash id
                     (plist-put (plist-put (gethash id agenda-workspace-runner--tasks)
                                           :phase 'starting)
                                :buffer nil)
                     agenda-workspace-runner--tasks)
            (when (and (buffer-live-p buffer) (not (minibufferp buffer)))
              (ignore-errors (kill-buffer buffer)))
            (agenda-workspace-runner--launch id new-token)
            t)
        (error
         (agenda-workspace-runner--fail-runtime
          id token
          (format "Failed to start a new session after resume failed: %s"
                  (error-message-string err)))
         nil)))))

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
            (error "agent-shell did not return a live buffer"))
          (let ((runtime (gethash id agenda-workspace-runner--tasks)))
            (when (and runtime (equal token (plist-get runtime :token)))
              (puthash id (plist-put runtime :buffer buffer)
                       agenda-workspace-runner--tasks)))
          (agenda-workspace-runner--subscribe buffer id token info)
          (agenda-workspace-runner--start-timeout id token)
          (agenda-workspace-runner--start-watch id token buffer)
          (agenda-workspace-runner--check-session id token buffer)
          (list :status 'started :reason nil))
      (error
       (let ((reason (format "Failed to start agent-shell: %s"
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
                   (let ((reason (format "Failed to prepare the environment: %s"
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
             (agenda-workspace-runner--mark-deciding-at-point reason)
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
            (user-error "Task %s is %s; only TODO tasks can start agent-shell"
                        title (or state "unmanaged")))
          (let* ((tag (cond ((member "BUG" tags) "BUG")
                            ((member "TASK" tags) "TASK")
                            (t "TASK")))
                 (batch-id (org-id-uuid))
                 (outcome
                  (agenda-workspace-runner--dispatch-one
                   marker tag batch-id))
                 (id (plist-get outcome :id)))
            (when id
              (agenda-workspace-runner--set-batch
               (list :id batch-id :tasks (list id)
                     :markers (list (cons id (copy-marker marker))))))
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

(defun agenda-workspace-runner--task-settled (id token)
  "Drop runtime state for ID after decide or complete under TOKEN."
  (let ((runtime (gethash id agenda-workspace-runner--tasks)))
    (when (and runtime (equal token (plist-get runtime :token)))
      (agenda-workspace-runner--cancel-runtime-timers runtime)
      (remhash id agenda-workspace-runner--tasks)
      (agenda-workspace-runner--refresh-modeline))))

(defun agenda-workspace-runner--refresh-modeline ()
  "Request a mode line refresh after runtime or task state changes."
  (ignore-errors (force-mode-line-update t)))

(defun agenda-workspace-runner--set-batch (batch)
  "Install BATCH and release markers from the previous batch."
  (when-let* ((previous agenda-workspace-runner--current-batch))
    (dolist (entry (plist-get previous :markers))
      (when (markerp (cdr entry))
        (set-marker (cdr entry) nil))))
  (setq agenda-workspace-runner--current-batch batch))

(defun agenda-workspace-runner--batch-state (marker)
  "Return the Org TODO state at MARKER, or nil when unavailable."
  (when (and (markerp marker) (marker-buffer marker))
    (with-current-buffer (marker-buffer marker)
      (save-excursion
        (save-restriction
          (widen)
          (goto-char marker)
          (org-get-todo-state))))))

(defun agenda-workspace-runner-mode-line ()
  "Return the current dispatch batch progress string, or nil."
  (when-let* ((batch agenda-workspace-runner--current-batch)
              (tasks (plist-get batch :tasks))
              (markers (plist-get batch :markers)))
    (let* ((states
            (mapcar
             (lambda (id)
               (agenda-workspace-runner--batch-state
                (cdr (assoc id markers))))
             tasks))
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
        (user-error "The current agenda line has no Org task")))
   ((derived-mode-p 'org-mode)
    (save-excursion
      (condition-case nil
          (progn (org-back-to-heading t) (point-marker))
        (error (user-error "Current buffer is not on an Org heading")))))
   (t (user-error "Use this command from an Org or org-agenda buffer"))))

(defun agenda-workspace-runner--task-ref-at-point ()
  "Return task properties for the Org entry at point or agenda line."
  (let ((marker (agenda-workspace-runner--marker-at-point)))
    (unwind-protect
        (with-current-buffer (marker-buffer marker)
          (org-with-wide-buffer
           (goto-char marker)
           (org-back-to-heading t)
           (list :id (org-entry-get nil "ID")
                 :title (org-get-heading t t t t)
                 :tags (org-get-tags nil t)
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
      (user-error "Current task is missing :ID:"))
    (unless (equal (plist-get task :state) "DECIDING")
      (user-error "Current task is %s, not DECIDING"
                  (or (plist-get task :state) "unmanaged")))
    (let ((text (read-string "Answer: ")))
      (when (string-empty-p (string-trim text))
        (user-error "Answer cannot be empty"))
      (let ((result
             (agenda-workspace-execute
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
         (session (plist-get task :session)))
    (unless (and (stringp session) (not (string-empty-p session)))
      (user-error "Task has no saved agent session"))
    (unless (require 'agent-shell nil t)
      (user-error "agent-shell is unavailable"))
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
               (cwd (agenda-workspace-runner--task-cwd
                     (plist-get task :dir)
                     (plist-get task :title)
                     (plist-get task :id)
                     (plist-get task :tags)))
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
    (define-key org-agenda-mode-map (kbd "W")
                #'agenda-workspace-runner-start-at-point)
    (define-key org-agenda-mode-map (kbd "C-c C-j")
                #'agenda-workspace-runner-open-session)
    (define-key org-agenda-mode-map (kbd "C-c C-r")
                #'agenda-workspace-runner-answer-at-point))
  (setq agenda-workspace-runner--enabled t)
  t)

(provide 'agenda-workspace-runner)

;;; agenda-workspace-runner.el ends here
