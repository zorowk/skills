;;; agenda-workspace-runner.el --- Dispatch, agent-shell lifecycle, agenda UI -*- lexical-binding: t; -*-

;;; Commentary:
;; Runtime half of agenda-workspace.  Loaded after Org, without starting
;; agent-shell; facade and dependencies are loaded lazily on demand.
;; Runtime state in this file is transient; Org properties are authoritative.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'map)
(require 'org)
(declare-function acp-send-response "acp" t)
(declare-function acp-make-error "acp" t)
(declare-function acp-make-fs-write-text-file-response "acp" t)
(declare-function acp-make-session-request-permission-response "acp" t)
(declare-function agent-shell--state "agent-shell" ())
(declare-function agent-shell-config-options "agent-shell" t)

(defconst agenda-workspace-runner--directory
  (file-name-directory
   (or load-file-name buffer-file-name
       (locate-library "agenda-workspace-runner")))
  "Directory containing the agenda-workspace runner and facade.")

(defvar agent-shell-prefer-viewport-interaction)
(defvar agenda-workspace-default-agent)
(defvar agent-shell-omp-acp-command)
(defvar agent-shell-antigravity-acp-command)
(defvar-local agenda-workspace-runner--read-only nil)
(defvar agenda-workspace-runner-startup-timeout 90
  "Seconds to wait for a new or restored ACP session.")
(declare-function org-agenda-get-any-marker "org-agenda" ())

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
                  (id agent mode &optional stage))
(declare-function agenda-workspace--mark-deciding-at-point "agenda-workspace"
                  (reason))
(declare-function agenda-workspace--task-stages "agenda-workspace" (task))
(declare-function agenda-workspace--current-stage "agenda-workspace"
                  (task stages))
(declare-function agenda-workspace--next-stage "agenda-workspace"
                  (task stages))
(declare-function agenda-workspace--task-by-id "agenda-workspace" (id))
(declare-function agenda-workspace--files "agenda-workspace" ())
(declare-function skill-org-id-marker "skill-org" (id files))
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
(declare-function agent-shell-insert "agent-shell"
                  t)
(declare-function agent-shell--resolve-config-designator "agent-shell"
                  (designator))
(declare-function agent-shell-unsubscribe "agent-shell" (&key subscription))
(declare-function agent-shell-interrupt "agent-shell" (&optional force))
(declare-function skill-loader-load "skill-loader" (file api-symbol minimum))

(defconst agenda-workspace-runner--agent-shell-functions
  '(agent-shell--new-shell
    agent-shell--start
    agent-shell-insert
    agent-shell--resolve-config-designator
    agent-shell-subscribe-to
    agent-shell-unsubscribe
    agent-shell-session-id
    agent-shell-buffers
    agent-shell-status
    agent-shell-initialized-p
    agent-shell-config-options
    agent-shell--state
    acp-send-response
    acp-make-error
    acp-make-fs-write-text-file-response
    acp-make-session-request-permission-response
    agent-shell-interrupt)
  "agent-shell functions required by the runner adapter.")

(defvar agenda-workspace-runner--tasks (make-hash-table :test #'equal)
  "Map task IDs to transient runtime plists.")

(defvar agenda-workspace-runner--batch nil
  "Current tag-dispatch batch plist, or nil when no batch is active.")

(defvar agenda-workspace-runner--codex-queue nil
  "FIFO queue of tasks waiting for the single codex execution slot.")

(defvar agenda-workspace-runner--draining-codex-queue nil
  "Non-nil while draining `agenda-workspace-runner--codex-queue'.")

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
  (unless (boundp 'agent-shell-incoming-request-functions)
    (error "agent-shell lacks the ACP request hook"))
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
        (agenda-workspace-runner--preferred-config)
        nil)
    (error (list (error-message-string err)))))

(defun agenda-workspace-runner--ensure-codex-ready ()
  "Require codex-acp and an authenticated codex CLI."
  (require 'agent-shell-openai nil t)
  (let ((command
         (if (boundp 'agent-shell-openai-codex-acp-command)
             (car (symbol-value 'agent-shell-openai-codex-acp-command))
           "codex-acp")))
    (unless (and (stringp command) (executable-find command))
      (error "codex-acp is unavailable; install @agentclientprotocol/codex-acp"))
    (unless (executable-find "codex")
      (error "codex CLI is unavailable"))
    (unless (zerop (call-process "codex" nil nil nil "login" "status"))
      (error "codex is not logged in; run codex login"))))

(defun agenda-workspace-runner--resolve-agent-config (identifier)
  "Return the agent-shell configuration for IDENTIFIER, or signal an error."
  (let* ((name (or identifier agenda-workspace-default-agent))
         (designator (if (symbolp name)
                         name
                       (intern (downcase (string-trim name))))))
    (agenda-workspace-runner--require-agent-shell)
    (pcase designator
      ('codex (agenda-workspace-runner--ensure-codex-ready))
      ((or 'omp 'antigravity)
       (let ((command (car (if (eq designator 'omp)
                               agent-shell-omp-acp-command
                             agent-shell-antigravity-acp-command))))
         (unless (executable-find command)
           (error "Agent command unavailable: %s" command))))
      (_ (error "Unsupported agenda agent: %s" name)))
    (or (agent-shell--resolve-config-designator designator)
        (error "Agent is not configured or unavailable: %s" name))))

(defun agenda-workspace-runner--preferred-config ()
  "Try configured agents in order only for unassigned single-stage tasks."
  (let (failures)
    (or (seq-some
         (lambda (name)
           (condition-case err
               (agenda-workspace-runner--resolve-agent-config name)
             (error (push (error-message-string err) failures) nil)))
         (delete-dups (list agenda-workspace-default-agent "omp" "codex" "antigravity")))
        (error "No available agent: %s" (string-join (nreverse failures) "; ")))))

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
  (let ((lower (downcase tag))
        (identifier (or number id)))
    (cons (format "%s/%s" lower identifier)
          (format "%s-%s" lower identifier))))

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
         (workflow (let ((value (plist-get task :workflow)))
                     (and (stringp value)
                          (not (string-empty-p (string-trim value)))
                          (string-trim value))))
         (stages (agenda-workspace--task-stages task))
         (stage (agenda-workspace--current-stage task stages))
         (next-stage (agenda-workspace--next-stage task stages))
         (config (if (or workflow (org-string-nw-p (plist-get task :agent))
                         (org-string-nw-p (plist-get task :session)))
                     (agenda-workspace-runner--resolve-agent-config
                      (plist-get stage :agent))
                   (agenda-workspace-runner--preferred-config)))
         (actual-agent (symbol-name (map-elt config :identifier))))
    (list :id id :title title :tags tags :dir dir
          :agent actual-agent :config config
          :workflow workflow :stages stages :stage stage
          :stage-id (plist-get stage :id)
          :next-stage next-stage
          :branch (plist-get identity :branch)
          :suffix (plist-get identity :suffix)
          :tag (plist-get identity :tag))))

(defun agenda-workspace-runner--prepare-task ()
  "Validate current TODO heading and return task info."
  (let* ((task (agenda-workspace--snapshot))
         (id (or (plist-get task :id) (agenda-workspace--ensure-id)))
         (task (plist-put task :id id))
         (session (plist-get task :session)))
    (unless (agenda-workspace--unique-id-at-point)
      (error "Org ID is not unique: %s" id))
    (let* ((descriptor (agenda-workspace-runner--task-descriptor task))
           (mode (if (and (stringp session)
                          (not (string-empty-p session)))
                     'resume
                   'new))
           ;; A failed first preparation also records AGENT_STAGE.
           (reuse-worktrees (not (eq (plist-get descriptor :stage)
                                     (car (plist-get descriptor :stages))))))
      (append descriptor
              (list :mode mode
                    :reuse-worktrees reuse-worktrees
                    :session (and (stringp session)
                                  (not (string-empty-p session))
                                  session))))))

(defun agenda-workspace-runner--claim-task (info)
  "Claim task INFO into WORKING before slow work."
  (agenda-workspace--claim-task
   (plist-get info :id) (plist-get info :agent) (plist-get info :mode)
   (and (plist-get info :workflow) (plist-get info :stage-id)))
  info)

(defun agenda-workspace-runner--prepare-runtime (info)
  "Register INFO before Git operations and attach the prepared context."
  (let* ((id (plist-get info :id))
         (runtime (list :id id :phase 'preparing :info info :context nil)))
    (puthash id runtime agenda-workspace-runner--tasks)
    (agenda-workspace-runner--refresh-modeline)
    (let ((context (agenda-workspace-runner--prepare-worktrees info)))
      (unless (eq runtime (gethash id agenda-workspace-runner--tasks))
        (error "Task changed during workspace preparation"))
      (plist-put runtime :context context))))

(defun agenda-workspace-runner--worktree-specs (dir suffix)
  "Return repository and worktree path specs for DIR with branch SUFFIX."
  (mapcar
   (lambda (repo)
     (let ((repo-path (directory-file-name repo)))
       (list :repository repo-path
             :path (agenda-workspace-runner--worktree-path
                    dir repo suffix))))
   (skill-git-source-repositories dir)))

(defun agenda-workspace-runner--prepare-worktrees (info)
  "Prepare worktrees for INFO and return context plist."
  (let* ((dir (plist-get info :dir))
         (branch (plist-get info :branch))
         (suffix (plist-get info :suffix))
         (reuse (or (eq (plist-get info :mode) 'resume)
                    (plist-get info :reuse-worktrees)))
         (specs (agenda-workspace-runner--worktree-specs dir suffix)))
    (if (null specs)
        (list :repositories nil :worktrees nil
              :document-only t :cwd dir)
      (let (worktrees)
        (dolist (spec specs)
          (let ((repo (plist-get spec :repository))
                (path (plist-get spec :path)))
            (if (or reuse (file-exists-p path) (file-symlink-p path))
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

(defun agenda-workspace-runner--codex-agent-p (value)
  "Return non-nil when VALUE names the codex agent."
  (and (stringp value)
       (string= (downcase (string-trim value)) "codex")))

(defun agenda-workspace-runner--runtime-agent (runtime)
  "Return the agent identifier recorded for RUNTIME."
  (or (plist-get (plist-get runtime :info) :agent)
      (plist-get (plist-get (plist-get runtime :info) :stage) :agent)))

(defun agenda-workspace-runner--codex-busy-p (&optional except-id)
  "Return non-nil if an active runtime other than EXCEPT-ID uses codex."
  (let (busy)
    (maphash
     (lambda (id runtime)
       (when (and (not (equal id except-id))
                  (not (eq (plist-get runtime :phase) 'queued))
                  (agenda-workspace-runner--codex-agent-p
                   (agenda-workspace-runner--runtime-agent runtime)))
         (setq busy t)))
     agenda-workspace-runner--tasks)
    busy))

(defun agenda-workspace-runner--codex-queue-add (id kind)
  "Queue task ID for KIND (`initial' or `stage') waiting on codex."
  (unless (seq-some (lambda (entry)
                      (and (equal (plist-get entry :id) id)
                           (eq (plist-get entry :kind) kind)))
                    agenda-workspace-runner--codex-queue)
    (setq agenda-workspace-runner--codex-queue
          (append agenda-workspace-runner--codex-queue
                  (list (list :id id :kind kind))))))

(defun agenda-workspace-runner--set-batch (ids)
  "Set the active dispatch batch to task IDs IDS and refresh progress."
  (if (null ids)
      (setq agenda-workspace-runner--batch nil)
    (let ((states (make-hash-table :test #'equal)))
      (dolist (id ids)
        (puthash id "TODO" states))
      (setq agenda-workspace-runner--batch
            (list :ids (copy-sequence ids) :states states))))
  (agenda-workspace-runner--refresh-modeline))

(defun agenda-workspace-runner--batch-set-state (id state)
  "Record task ID's STATE in the current batch, clearing finished batches."
  (when (and agenda-workspace-runner--batch id (stringp state))
    (let* ((batch agenda-workspace-runner--batch)
           (ids (plist-get batch :ids))
           (states (plist-get batch :states)))
      (when (member id ids)
        (puthash id state states)
        (when (cl-every
               (lambda (item)
                 (member (gethash item states) '("DONE" "CANCELLED")))
               ids)
          (setq agenda-workspace-runner--batch nil))
        (agenda-workspace-runner--refresh-modeline)))))

(defun agenda-workspace-runner--task-state-changed (id state)
  "Update batch progress after task ID changes to STATE."
  (if (and agenda-workspace-runner--batch id state)
      (agenda-workspace-runner--batch-set-state id state)
    (when (and agenda-workspace-runner--batch
               (member id (plist-get agenda-workspace-runner--batch :ids)))
      (agenda-workspace-runner--refresh-modeline))))

(defun agenda-workspace-runner--record-outcome (outcome)
  "Record dispatch OUTCOME in the active batch and refresh the mode line."
  (when (and agenda-workspace-runner--batch (plist-get outcome :id))
    (let ((state (pcase (plist-get outcome :status)
                   ('started "WORKING")
                   ('deciding "DECIDING")
                   ('queued "TODO")
                   (_ nil))))
      (when state
        (agenda-workspace-runner--batch-set-state
         (plist-get outcome :id) state))))
  (agenda-workspace-runner--refresh-modeline))

(defun agenda-workspace-runner--release-codex-slot ()
  "Drain queued codex work when no active runtime is using codex."
  (when (and agenda-workspace-runner--codex-queue
             (not (agenda-workspace-runner--codex-busy-p)))
    (agenda-workspace-runner--drain-codex-queue)))

(defun agenda-workspace-runner--launch-stage-runtime (id)
  "Launch the prepared next workflow stage for task ID."
  (when (gethash id agenda-workspace-runner--tasks)
    (let ((launch (agenda-workspace-runner--launch id)))
      (agenda-workspace-runner--record-outcome
       (list :id id :status (plist-get launch :status)
             :reason (plist-get launch :reason)))
      (agenda-workspace-runner--release-codex-slot))))

(defun agenda-workspace-runner-context (cwd title)
  "Return reporting and worktree details for one running task in CWD with TITLE."
  (let (matches)
    (maphash
     (lambda (id runtime)
       (let ((info (plist-get runtime :info))
             (context (plist-get runtime :context))
             (buffer (plist-get runtime :buffer)))
         (when (and (eq (plist-get runtime :phase) 'running)
                    (buffer-live-p buffer)
                    (equal title (plist-get info :title))
                    (file-equal-p cwd (plist-get context :cwd)))
           (push (list :id id :session (agent-shell-session-id :shell-buffer buffer)
                       :stage (plist-get info :stage)
                       :next-stage (plist-get info :next-stage)
                       :editable-worktrees
                       (unless (agenda-workspace-runner--read-only-p info context)
                         (mapcar (lambda (entry) (plist-get entry :worktree))
                                 (plist-get context :worktrees)))
                       :document-only (plist-get context :document-only)
                       :worktrees (plist-get context :worktrees))
                 matches))))
     agenda-workspace-runner--tasks)
    (unless (= (length matches) 1)
      (user-error "Expected one running agenda task, found %d" (length matches)))
    (unless (org-string-nw-p (plist-get (car matches) :session))
      (user-error "Running agenda task has no session"))
    (car matches)))

(defun agenda-workspace-runner--finalize-submit (runtime buffer session-id)
  "Submit the RUNTIME prompt in BUFFER and record SESSION-ID."
  (let* ((id (plist-get runtime :id))
         (info (plist-get runtime :info))
         (context (plist-get runtime :context))
         (resuming (eq (plist-get info :mode) 'resume))
         (prompt (agenda-workspace--prompt-for-task
                  id session-id context resuming)))
    (when (and (stringp prompt) (not (string-empty-p prompt)))
      (let ((agent-shell-prefer-viewport-interaction nil))
        (unless (agent-shell-insert
                 :shell-buffer buffer :text prompt :submit t :no-focus t)
          (error "agent-shell did not accept the task prompt"))))
    (agenda-workspace--submit-session id session-id)
    (message "Task %s: %s" id (if (org-string-nw-p prompt)
                                   "prompt submitted" "session restored"))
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
      (agenda-workspace-runner--cancel-timeout runtime)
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
              (agenda-workspace-runner--check-mode buffer info (plist-get runtime :context))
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
  (agenda-workspace-runner--cancel-timeout runtime)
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
    (agenda-workspace-runner--refresh-modeline)
    (agenda-workspace-runner--release-codex-slot)))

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
both for non-Codex agents.  Codex waits for mode setup at init-finished.
Verify the restored session id in `--on-ready'."
  (let ((ready-events (if (and (eq (plist-get info :mode) 'resume)
                               (not (equal (plist-get info :agent) "codex")))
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

(defun agenda-workspace-runner--cancel-timeout (runtime)
  "Cancel the startup timer owned by RUNTIME."
  (when-let* ((timer (plist-get runtime :timer)))
    (cancel-timer timer)))

(defun agenda-workspace-runner--startup-expired (id buffer)
  "Fail only the still-pending launch for ID in BUFFER."
  (when-let* ((runtime (agenda-workspace-runner--live-runtime id buffer))
              ((memq (plist-get runtime :phase) '(starting restoring))))
    (agenda-workspace-runner--fail-runtime id "Agent initialization timed out" buffer)
    (agenda-workspace-runner--stop-shell buffer)))

(defun agenda-workspace-runner--guard-request (args)
  "Decline ACP writes and non-read permission requests for protected shells."
  (let ((buffer (map-nested-elt args '(:state :buffer))))
    (when (and (buffer-live-p buffer)
               (buffer-local-value 'agenda-workspace-runner--read-only buffer))
      (let* ((request (map-elt args :acp-request))
             (id (map-elt request 'id))
             (response
              (pcase (map-elt request 'method)
                ("fs/write_text_file"
                 (acp-make-fs-write-text-file-response
                  :request-id id :error (acp-make-error
                                         :code -32603 :message "Read-only agenda task")))
                ("session/request_permission"
                 (unless (member (map-nested-elt request '(params toolCall kind))
                                 '("read" "search"))
                   (acp-make-session-request-permission-response
                    :request-id id :cancelled t))))))
        (when response
          (acp-send-response :client (map-nested-elt args '(:state :client))
                             :response response)
          t)))))

(defun agenda-workspace-runner--read-only-p (info context)
  "Return whether INFO and CONTEXT prohibit editing."
  (or (plist-get context :document-only)
      (not (plist-get (plist-get info :stage) :edits))))

(defun agenda-workspace-runner--shell-config (info context)
  "Request Codex read-only mode without changing shared config."
  (let ((config (plist-get info :config)))
    (if (and (eq (map-elt config :identifier) 'codex)
             (agenda-workspace-runner--read-only-p info context))
        (let ((local (copy-alist config)))
          (setf (alist-get :default-session-mode-id local) (lambda () "read-only"))
          local)
      config)))

(defun agenda-workspace-runner--check-mode (buffer info context)
  "Do not submit to Codex if the adapter refused read-only mode."
  (when (and (equal (plist-get info :agent) "codex")
             (agenda-workspace-runner--read-only-p info context))
    (with-current-buffer buffer
      (let ((mode (seq-find (lambda (option) (equal (map-elt option :category) "mode"))
                            (agent-shell-config-options))))
        (unless (equal "read-only" (or (map-elt mode :current-value)
                                       (map-nested-elt (agent-shell--state) '(:session :mode-id))))
          (error "Codex did not confirm read-only mode"))))))

(defun agenda-workspace-runner--protect-shell (buffer info context)
  "Apply the stage and document permission policy to BUFFER."
  (when (agenda-workspace-runner--read-only-p info context)
    (add-hook 'agent-shell-incoming-request-functions
              #'agenda-workspace-runner--guard-request)
    (with-current-buffer buffer
      (setq-local agenda-workspace-runner--read-only t))))

(defun agenda-workspace-runner--launch (id)
  "Launch or resume agent-shell for task ID."
  (let* ((runtime (gethash id agenda-workspace-runner--tasks))
         (info (plist-get runtime :info))
         (context (plist-get runtime :context))
         (mode (plist-get info :mode))
         (config (agenda-workspace-runner--shell-config info context))
         (cwd (plist-get context :cwd)))
    (plist-put runtime :phase (if (eq mode 'resume) 'restoring 'starting))
    (condition-case err
        (let* ((buffer
                (if (eq mode 'resume)
                    (agenda-workspace-runner--resume-shell
                     config cwd (plist-get info :session))
                  (agenda-workspace-runner--new-shell
                   config cwd)))
               (subscriptions nil))
          (unless (buffer-live-p buffer)
            (error "agent-shell did not return a live buffer"))
          (agenda-workspace-runner--protect-shell buffer info context)
          (when-let* ((runtime (agenda-workspace-runner--live-runtime id)))
            (setq runtime
                  (plist-put runtime :timer
                             (run-at-time agenda-workspace-runner-startup-timeout nil
                                          #'agenda-workspace-runner--startup-expired id buffer)))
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
          (if (agenda-workspace-runner--live-runtime id buffer)
              (list :status 'started :reason nil)
            (list :status 'deciding :reason "Agent initialization failed")))
      (error
       (let ((reason (format "Failed to start agent-shell: %s"
                             (error-message-string err))))
         (agenda-workspace-runner--fail-runtime id reason)
         (list :status 'deciding :reason reason))))))

(defun agenda-workspace-runner--dispatch-one (marker)
  "Dispatch the TODO task at MARKER, queueing when codex is busy."
  (with-current-buffer (marker-buffer marker)
    (save-excursion
      (goto-char marker)
      (org-back-to-heading t)
      (let ((title (org-get-heading t t t t)))
        (condition-case err
            (let ((info (agenda-workspace-runner--prepare-task)))
              (if (and (agenda-workspace-runner--codex-agent-p
                        (plist-get info :agent))
                       (agenda-workspace-runner--codex-busy-p))
                  (progn
                    (agenda-workspace-runner--codex-queue-add
                     (plist-get info :id) 'initial)
                    (list :id (plist-get info :id) :title title
                          :status 'queued
                          :reason "Waiting for the codex execution slot"))
                (goto-char marker)
                (org-back-to-heading t)
                (let ((info (agenda-workspace-runner--claim-task info)))
                  (condition-case err2
                      (progn
                        (agenda-workspace-runner--prepare-runtime info)
                        (append (list :id (plist-get info :id) :title title)
                                (agenda-workspace-runner--launch (plist-get info :id))))
                    (error
                     (let ((reason (format "Failed to prepare the environment: %s"
                                           (error-message-string err2))))
                       (agenda-workspace-runner--fail-runtime
                        (plist-get info :id) reason)
                       (list :id (plist-get info :id) :title title
                             :status 'deciding :reason reason)))))))
          (error
           (let ((reason (error-message-string err))
                 (safe-id (agenda-workspace--unique-id-at-point)))
             (goto-char marker)
             (org-back-to-heading t)
             (agenda-workspace--mark-deciding-at-point reason)
             (list :id safe-id :title title
                   :status 'deciding :reason reason))))))))

(defun agenda-workspace-runner--advance-stage (id next-stage)
  "Start NEXT-STAGE of task ID's workflow after a stage completion."
  (when-let* ((old-runtime (gethash id agenda-workspace-runner--tasks)))
    (agenda-workspace-runner--unsubscribe-runtime old-runtime)
    (remhash id agenda-workspace-runner--tasks))
  (condition-case err
      (let* ((task (agenda-workspace--task-by-id id))
             (state (plist-get task :todo)))
        (unless (equal state "WORKING")
          (error "Task %s is %s, not WORKING" id (or state "unmanaged")))
        (let* ((descriptor (agenda-workspace-runner--task-descriptor task))
               (info (append descriptor
                             (list :mode 'new :session nil
                                   :reuse-worktrees t))))
          (unless (equal (plist-get info :stage-id)
                         (plist-get next-stage :id))
            (error "Task %s stage is %s, expected %s"
                   id (plist-get info :stage-id) (plist-get next-stage :id)))
          (agenda-workspace-runner--prepare-runtime info)
          (if (and (agenda-workspace-runner--codex-agent-p
                    (plist-get info :agent))
                   (agenda-workspace-runner--codex-busy-p id))
              (progn
                (when-let* ((runtime (gethash id agenda-workspace-runner--tasks)))
                  (puthash id (plist-put runtime :phase 'queued)
                           agenda-workspace-runner--tasks))
                (agenda-workspace-runner--codex-queue-add id 'stage)
                (agenda-workspace-runner--refresh-modeline))
            (agenda-workspace-runner--launch-stage-runtime id))
          (agenda-workspace-runner--release-codex-slot)
          info))
    (error
     (let ((reason (format "Failed to start the next workflow stage: %s"
                           (error-message-string err))))
       (if (gethash id agenda-workspace-runner--tasks)
           (agenda-workspace-runner--fail-runtime id reason)
         (agenda-workspace--fail-task id reason))
       (agenda-workspace-runner--release-codex-slot)
       (list :id id :status 'deciding :reason reason)))))

(defun agenda-workspace-runner--drain-codex-queue ()
  "Start queued codex work while the codex slot is free."
  (unless agenda-workspace-runner--draining-codex-queue
    (let ((agenda-workspace-runner--draining-codex-queue t))
      (while (and agenda-workspace-runner--codex-queue
                  (not (agenda-workspace-runner--codex-busy-p)))
        (let ((entry (pop agenda-workspace-runner--codex-queue)))
          (condition-case err
              (pcase (plist-get entry :kind)
                ('initial
                 (let* ((id (plist-get entry :id))
                        (marker (ignore-errors
                                  (skill-org-id-marker
                                   id (agenda-workspace--files)))))
                   (when marker
                     (unwind-protect
                         (with-current-buffer (marker-buffer marker)
                           (org-with-wide-buffer
                            (goto-char marker)
                            (org-back-to-heading t)
                            (when (equal (org-get-todo-state) "TODO")
                              (let ((outcome
                                     (agenda-workspace-runner--dispatch-one
                                      marker)))
                                (agenda-workspace-runner--record-outcome outcome)))))
                       (set-marker marker nil)))))
                ('stage
                 (let* ((id (plist-get entry :id))
                        (runtime (gethash id agenda-workspace-runner--tasks)))
                   (when (and runtime (eq (plist-get runtime :phase) 'queued))
                     (agenda-workspace-runner--launch-stage-runtime id)))))
            (error
             (message "agenda-workspace: queued codex task failed: %s"
                      (error-message-string err)))))))))

(defun agenda-workspace-runner--tag-tasks (tag)
  "Return (ID . MARKER) entries for TODO tasks tagged TAG."
  (require 'org)
  (require 'org-id)
  (let ((target (downcase tag))
        entries)
    (dolist (file (agenda-workspace--files))
      (when (file-readable-p file)
        (with-current-buffer (find-file-noselect file)
          (org-with-wide-buffer
           (org-map-entries
            (lambda ()
              (when (and (equal (org-get-todo-state) "TODO")
                         (seq-some
                          (lambda (item)
                            (string= (downcase item) target))
                          (org-get-tags nil t)))
                (let ((id (agenda-workspace--ensure-id)))
                  (push (cons id (point-marker)) entries))))
            nil 'file)))))
    (nreverse entries)))

(defun agenda-workspace-runner-dispatch-tag (tag)
  "Dispatch every TODO task matching TAG and return outcome plists."
  (unless (member tag '("TASK" "BUG")) (user-error "Choose TASK or BUG"))
  (agenda-workspace-runner--load)
  (let* ((entries (agenda-workspace-runner--tag-tasks tag))
         (ids (mapcar #'car entries))
         outcomes)
    (agenda-workspace-runner--set-batch ids)
    (dolist (entry entries)
      (let ((marker (cdr entry)))
        (unwind-protect
            (let ((outcome (agenda-workspace-runner--dispatch-one marker)))
              (agenda-workspace-runner--record-outcome outcome)
              (push outcome outcomes))
          (set-marker marker nil))))
    (agenda-workspace-runner--refresh-modeline)
    (nreverse outcomes)))

(defun agenda-workspace-runner-sync-state ()
  "Synchronize batch progress after a manual Org TODO state change."
  (when (and agenda-workspace-runner--batch
             (derived-mode-p 'org-mode))
    (let ((id (org-entry-get nil "ID"))
          (state (org-get-todo-state)))
      (when (and (stringp id) (stringp state))
        (agenda-workspace-runner--task-state-changed id state)))))

(defun agenda-workspace-runner-start-at-point ()
  "Start or resume the TODO task at point without displaying its shell.
Use `agenda-workspace-runner-open-session' to visit it."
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
          (let ((outcome (agenda-workspace-runner--dispatch-one marker)))
            (agenda-workspace-runner--refresh-modeline)
            (pcase (plist-get outcome :status)
              ('started
               (message "Requested background agent-shell for task %s" title))
              ('deciding
               (message "Task %s entered DECIDING: %s" title
                        (or (plist-get outcome :reason) "needs attention")))
              ('queued
               (message "Task %s queued: %s" title
                        (or (plist-get outcome :reason)
                            "waiting for codex execution slot")))
              (_ (message "Task %s dispatch finished" title)))
            outcome))
      (set-marker marker nil))))

(defun agenda-workspace-runner--task-settled (id)
  "Drop runtime state for ID after decide, complete, or finish."
  (when-let* ((runtime (gethash id agenda-workspace-runner--tasks)))
    (agenda-workspace-runner--unsubscribe-runtime runtime)
    (remhash id agenda-workspace-runner--tasks))
  (agenda-workspace-runner--refresh-modeline)
  (agenda-workspace-runner--release-codex-slot))

(defun agenda-workspace-runner--refresh-modeline ()
  "Request a mode line refresh after runtime or task state changes."
  (ignore-errors (force-mode-line-update t)))

(defun agenda-workspace-runner-mode-line ()
  "Return compact batch progress or active runtime count, or nil."
  (if-let* ((batch agenda-workspace-runner--batch)
            (ids (plist-get batch :ids))
            (total (length ids))
            ((> total 0)))
      (let* ((states (plist-get batch :states))
             (doneish
              (cl-count-if
               (lambda (id)
                 (member (gethash id states)
                         '("REVIEW" "DECIDING" "DONE" "CANCELLED")))
               ids)))
        (propertize (format " ⚙ %d/%d" doneish total)
                    'face 'mode-line-emphasis))
    (let (runtimes)
      (maphash (lambda (_id runtime)
                 (unless (eq (plist-get runtime :phase) 'queued)
                   (push runtime runtimes)))
               agenda-workspace-runner--tasks)
      (when runtimes
        (propertize (format " ⚙ %d" (length runtimes))
                    'face 'mode-line-emphasis)))))

(defun agenda-workspace-runner--marker-at-point ()
  "Return the Org marker for point in an Org or agenda buffer."
  (cond
   ((derived-mode-p 'org-agenda-mode)
    (or (when-let* ((marker (org-agenda-get-any-marker))) (copy-marker marker))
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
  "Clear DECIDING flags and return the task at point to TODO.

Write your own analysis through Emacs Org note commands such as
`org-add-note' or `org-agenda-add-note'; the next resume sends new
human LOGBOOK notes after the latest AI note."
  (interactive)
  (agenda-workspace-runner--load)
  (let* ((task (agenda-workspace-runner--task-ref-at-point))
         (id (plist-get task :id)))
    (unless (and (stringp id) (not (string-empty-p id)))
      (user-error "Current task is missing :ID:"))
    (unless (equal (plist-get task :todo) "DECIDING")
      (user-error "Current task is %s, not DECIDING"
                  (or (plist-get task :todo) "unmanaged")))
    (let ((result
           (agenda-workspace-run
            (list :operation 'answer :id id
                  :authorization 'explicit))))
      (if (eq (plist-get result :status) 'ok)
          (progn
            (message "Task %s returned to TODO; record your analysis with an Org note command" id)
            result)
        (user-error "%s"
                    (or (plist-get (plist-get result :error) :message)
                        "Answer failed"))))))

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
                 (context (agenda-workspace-runner--prepare-worktrees
                           (plist-put descriptor :mode 'resume)))
                 (new-buffer (agenda-workspace-runner--resume-shell
                              (agenda-workspace-runner--shell-config descriptor context)
                              (plist-get context :cwd) session)))
            (agenda-workspace-runner--protect-shell new-buffer descriptor context)
            (pop-to-buffer new-buffer)))))))

(defun agenda-workspace-runner-cancel-at-point ()
  "Cancel the active WORKING task at point or on the agenda line.

Interrupt and close the task's agent-shell session, remove its runtime,
and move the task to DECIDING with a cancellation note.  The saved
AGENT_SESSION is kept so the next dispatch can resume or report the
cancellation through `answer' and a human LOGBOOK note."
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
      (agenda-workspace-runner--release-codex-slot)
      (message "Cancelled task %s; moved to DECIDING for user input" id))))

(provide 'agenda-workspace-runner)

;;; agenda-workspace-runner.el ends here
