;;; agenda-workspace.el --- Org agenda task dispatch and agent workflow -*- lexical-binding: t; -*-

;;; Commentary:
;; Elisp facade for Org agenda tasks that are dispatched to isolated
;; agent-shell sessions.  Org entries remain the source of truth; the
;; agent-shell session id recorded in AGENT_SESSION authorizes facade calls.

;;; Code:

(require 'org)
(require 'org-id)
(require 'org-element)
(require 'base64)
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
                     'skill-org-api-version 2))

(defconst agenda-workspace--directory
  (file-name-directory
   (or load-file-name buffer-file-name (locate-library "agenda-workspace")))
  "Directory containing the agenda-workspace facade and runner.")

(declare-function skill-runtime-describe "../../common/scripts/skill-runtime"
                  (schemas &optional target))
(declare-function skill-runtime-measure "../../common/scripts/skill-runtime"
                  (request function))
(declare-function skill-runtime-page "../../common/scripts/skill-runtime"
                  (items offset limit total))
(declare-function skill-runtime-result "../../common/scripts/skill-runtime"
                  (operation data &optional count status page effects error
                             verification))
(declare-function skill-runtime-signal "../../common/scripts/skill-runtime"
                  (condition message &rest properties))
(declare-function skill-runtime-validate-request
                  "../../common/scripts/skill-runtime" (schemas request))

(defvar org-agenda-files)
(defvar org-blocker-hook)
(defvar org-inhibit-logging)
(declare-function skill-org-normalize-files "../../common/scripts/skill-org" (files))
(declare-function skill-org-save "../../common/scripts/skill-org" ())
(declare-function skill-org-item-at-point "../../common/scripts/skill-org"
                  (&optional create-id))
(declare-function skill-org-compact-item "../../common/scripts/skill-org" (item))
(declare-function skill-org-id-marker "../../common/scripts/skill-org" (id files))
(declare-function skill-org-id-markers "../../common/scripts/skill-org" (id files))
(declare-function agenda-workspace-runner-dispatch-tag "agenda-workspace-runner"
                  (tag))
(declare-function skill-org-add-note "../../common/scripts/skill-org"
                  (text &optional prefix))
(declare-function skill-org-log-notes "../../common/scripts/skill-org" ())
(declare-function skill-org-flagging-note "../../common/scripts/skill-org" (&optional decode))
(declare-function skill-org-set-flagging-note "../../common/scripts/skill-org" (text))
(declare-function skill-org-clear-flagging-note "../../common/scripts/skill-org" ())
(declare-function skill-org-refresh-agenda "../../common/scripts/skill-org" ())

(defgroup agenda-workspace nil
  "Org agenda task dispatch through isolated agent-shell sessions."
  :group 'org)

(defcustom agenda-workspace-default-agent
  "omp"
  "First agent to try before the standard fallback order."
  :type 'string
  :group 'agenda-workspace)

(defcustom agenda-workspace-workflows
  '(("analyze" . ((:id "analysis" :agent "codex" :role "analysis" :edits nil)))
    ("plan" . ((:id "analysis" :agent "codex" :role "analysis" :edits nil)
               (:id "implement" :agent "omp" :role "implement" :edits t)))
    ("verify" . ((:id "implement" :agent "omp" :role "implement" :edits t)
                 (:id "review" :agent "codex" :role "review" :edits nil))))
  "Named multi-stage workflows selected by a task's WORKFLOW property.

Each workflow is a list of stage plists with :id, :agent, :role, and
:edits.  Tasks without WORKFLOW use a single stage with AGENT or
`agenda-workspace-default-agent'."
  :type 'alist
  :group 'agenda-workspace)

(defcustom agenda-workspace-query-limit 50
  "Default maximum tasks returned by `list'."
  :type 'positive-integer
  :group 'agenda-workspace)

(defconst agenda-workspace--schemas
  `((preflight :closed t
               :summary "Validate agenda files, required TODO states, and agent-shell readiness without mutation.")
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
          :required (:id :session :text)
          :types ((:id non-empty-string) (:session non-empty-string)
                  (:text non-empty-string))
          :effects (:mutated))
    (progress :closed t
              :summary "Replace the flagging note with a temporary progress summary."
              :required (:id :session :text)
              :types ((:id non-empty-string) (:session non-empty-string)
                      (:text non-empty-string))
              :effects (:mutated))
    (decide :closed t
            :summary "Enter DECIDING and store a question for the user in the flagging note."
            :required (:id :session :text)
            :types ((:id non-empty-string) (:session non-empty-string)
                    (:text non-empty-string))
            :effects (:mutated))
    (complete :closed t
              :summary "Append a stage result note; advance the workflow or enter REVIEW."
              :required (:id :session :text)
              :types ((:id non-empty-string) (:session non-empty-string)
                      (:text non-empty-string))
              :effects (:mutated))
    (finish :closed t
            :summary "Append a result note, skip remaining workflow stages, and enter REVIEW."
            :required (:id :session :text)
            :types ((:id non-empty-string) (:session non-empty-string)
                    (:text non-empty-string))
            :effects (:mutated))
    (dispatch :closed t
              :summary "Dispatch TODO tasks matching TAG into agent-shell sessions."
              :required (:tag :authorization)
              :types ((:tag non-empty-string))
              :choices ((:authorization explicit) (:tag "BUG" "TASK"))
              :effects (:mutated))
    (answer :closed t
            :summary "Clear the flagging note/FLAGGED and return a DECIDING task to TODO without writing LOGBOOK."
            :required (:id :authorization)
            :types ((:id non-empty-string))
            :choices ((:authorization explicit))
            :effects (:mutated)))
  "Compact request schemas for `agenda-workspace-run'.")

(defun agenda-workspace--files ()
  "Return configured Org agenda files as expanded file names.

Resolve `org-agenda-files' through Org's own helper with UNRESTRICTED
non-nil so an active agenda restriction does not hide other task files.
String, list, and directory entries keep Org's semantics."
  (require 'org-agenda)
  (skill-org-normalize-files (org-agenda-files t)))

(defconst agenda-workspace-required-todo-states
  '("WORKING" "DECIDING" "REVIEW")
  "Org TODO states required to dispatch and review agenda tasks.")

(defun agenda-workspace--file-todo-states (file)
  "Return effective TODO states for agenda FILE using Org's parser."
  (with-current-buffer (find-file-noselect file)
    (if (derived-mode-p 'org-mode)
        (copy-sequence org-todo-keywords-1)
      (error "Org agenda file is not in Org mode: %s" file))))

(defun agenda-workspace-preflight ()
  "Return a plist describing the configured agenda workspace files."
  (let ((files (agenda-workspace--files)) errors)
    (unless files
      (push "org-agenda-files is empty" errors))
    (dolist (file files)
      (unless (file-readable-p file)
        (push (format "Org file is not readable: %s" file) errors))
      (unless (file-writable-p file)
        (push (format "Org file is not writable: %s" file) errors))
      (when (file-readable-p file)
        (condition-case err
            (let ((states (agenda-workspace--file-todo-states file)))
              (dolist (required agenda-workspace-required-todo-states)
                (unless (member required states)
                  (push (format "%s is missing TODO state %s" file required)
                        errors))))
          (error
           (push (error-message-string err) errors)))))
    (cond
     ((fboundp 'agenda-workspace-runner--preflight-errors)
      (setq errors (append errors
                           (funcall 'agenda-workspace-runner--preflight-errors))))
     ((not (locate-library "agent-shell"))
      (push "agent-shell is unavailable" errors)))
    (list :files files :errors (nreverse errors))))

(defun agenda-workspace--dispatch-tag (tag)
  "Dispatch all TODO tasks tagged TAG through the runner and return outcomes."
  (unless (and (stringp tag) (not (string-empty-p (string-trim tag))))
    (user-error "TAG must be a non-empty string"))
  (unless (fboundp 'agenda-workspace-runner-dispatch-tag)
    (load (expand-file-name "agenda-workspace-runner.el"
                            agenda-workspace--directory)
          nil t t))
  (agenda-workspace-runner-dispatch-tag (string-trim tag)))

(defun agenda-workspace--snapshot ()
  "Return a compact snapshot of the current Org task heading."
  (let* ((item (skill-org-item-at-point))
         (compact (skill-org-compact-item item))
         (tags (cdr (assq 'tags item))))
    (append compact
            (list :dir (org-entry-get nil "DIR")
                  :agent (org-entry-get nil "AGENT")
                  :session (org-entry-get nil "AGENT_SESSION")
                  :workflow (org-entry-get nil "WORKFLOW")
                  :agent-stage (org-entry-get nil "AGENT_STAGE")
                  :flagged (and (member "FLAGGED" tags) t)
                  :flagging-note (skill-org-flagging-note t)
                  :file (cdr (assq 'file item))
                  :line (cdr (assq 'line item))))))

(defun agenda-workspace--task-at-marker (marker)
  "Return the task snapshot at MARKER."
  (unless (and (markerp marker) (marker-buffer marker))
    (error "Task marker is no longer available"))
  (with-current-buffer (marker-buffer marker)
    (org-with-wide-buffer
     (goto-char marker)
     (org-back-to-heading t)
     (agenda-workspace--snapshot))))

(defun agenda-workspace--task-by-id (id)
  "Return the task snapshot for ID across the managed agenda files."
  (let ((marker (skill-org-id-marker id (agenda-workspace--files))))
    (unwind-protect
        (agenda-workspace--task-at-marker marker)
      (set-marker marker nil))))

(defun agenda-workspace--normalize-workflow-stages (name stages)
  "Validate and normalize workflow NAME stage plists STAGES."
  (unless (and (listp stages) stages)
    (user-error "Workflow %s has no stages" name))
  (let ((seen (make-hash-table :test #'equal))
        (index 0)
        result)
    (dolist (stage stages)
      (unless (listp stage)
        (user-error "Workflow %s stage %d is not a plist" name index))
      (let* ((role (plist-get stage :role))
             (role (if (symbolp role) (symbol-name role) (or role "work")))
             (id (plist-get stage :id))
             (id (if (symbolp id) (symbol-name id) (or id role)))
             (agent (plist-get stage :agent))
             (agent (if (symbolp agent) (symbol-name agent) agent))
             (edits (if (plist-member stage :edits)
                        (and (plist-get stage :edits) t)
                      t)))
        (unless (and (stringp role) (not (string-empty-p role)))
          (user-error "Workflow %s stage %d has an invalid role" name index))
        (unless (and (stringp id) (not (string-empty-p id)))
          (user-error "Workflow %s stage %d has an invalid id" name index))
        (unless (and (stringp agent) (not (string-empty-p agent)))
          (user-error "Workflow %s stage %s has no agent" name id))
        (when (gethash id seen)
          (user-error "Workflow %s has duplicate stage id: %s" name id))
        (puthash id t seen)
        (push (list :id id :agent agent :role role :edits edits) result))
      (setq index (1+ index)))
    (nreverse result)))

(defun agenda-workspace--workflow-stages (workflow)
  "Return normalized stages for WORKFLOW name, or nil when unset."
  (let ((name (and (stringp workflow) (string-trim workflow))))
    (when (and name (not (string-empty-p name)))
      (let* ((pair (assoc-string name agenda-workspace-workflows t))
             (stages (cdr pair)))
        (unless pair
          (user-error "Unknown WORKFLOW: %s" name))
        (agenda-workspace--normalize-workflow-stages name stages)))))

(defun agenda-workspace--task-stages (task)
  "Return the ordered stages for task snapshot TASK."
  (or (agenda-workspace--workflow-stages (plist-get task :workflow))
      (let ((agent (plist-get task :agent)))
        (list (list :id "work"
                    :agent (if (and (stringp agent)
                                    (not (string-empty-p (string-trim agent))))
                               (string-trim agent)
                             agenda-workspace-default-agent)
                    :role "work"
                    :edits t)))))

(defun agenda-workspace--stage-index (task stages)
  "Return TASK's current stage index within STAGES."
  (let ((current (plist-get task :agent-stage)))
    (or (and (stringp current)
             (not (string-empty-p (string-trim current)))
             (cl-position (string-trim current) stages
                          :key (lambda (stage) (plist-get stage :id))
                          :test #'equal))
        0)))

(defun agenda-workspace--current-stage (task stages)
  "Return TASK's current stage plist from STAGES."
  (nth (agenda-workspace--stage-index task stages) stages))

(defun agenda-workspace--next-stage (task stages)
  "Return TASK's next stage plist from STAGES, or nil when final."
  (nth (1+ (agenda-workspace--stage-index task stages)) stages))

(defun agenda-workspace--ensure-id ()
  "Return current task ID, creating and saving one when missing."
  (let ((id nil)
        (created nil))
    (atomic-change-group
      (setq id (org-entry-get nil "ID"))
      (when (or (not (stringp id)) (string-empty-p id))
        (setq id (org-id-get-create)
              created t))
      (when created
        (skill-org-save)))
    (when created
      (agenda-workspace--after-write))
    id))

(defun agenda-workspace--unique-id-at-point ()
  "Return current heading ID when it is unique across agenda files."
  (let ((id (org-entry-get nil "ID")))
    (when (and (stringp id) (not (string-empty-p id)))
      (let ((matches (skill-org-id-markers id (agenda-workspace--files))))
        (unwind-protect
            (and (= (length matches) 1) id)
          (mapc (lambda (marker) (set-marker marker nil)) matches))))))

(defun agenda-workspace--claim-task (id agent mode &optional stage)
  "Claim task ID into WORKING for AGENT under dispatch MODE.

MODE is `new' or `resume'; new sessions clear any saved AGENT_SESSION,
resume sessions keep it.  Optional STAGE records AGENT_STAGE for a
workflow task.  Also remove obsolete AGENT_TOKEN properties."
  (agenda-workspace--mutate
   id
   (lambda ()
     (let ((state (org-get-todo-state)))
       (unless (equal state "TODO")
         (skill-runtime-signal
          'skill-runtime-conflict
          (format "Task %s is %s, not TODO" id (or state "unmanaged"))
          :target-type 'agenda-task :target id
          :retry 'never :required-action 'refresh-state)))
     (org-entry-put nil "AGENT" agent)
     (org-entry-delete nil "AGENT_TOKEN")
     (when (and (stringp stage) (not (string-empty-p stage)))
       (org-entry-put nil "AGENT_STAGE" stage))
     (when (eq mode 'new)
       (org-entry-delete nil "AGENT_SESSION"))
     (agenda-workspace--set-todo-state "WORKING")
     (agenda-workspace--snapshot))))

(defun agenda-workspace--mark-deciding-at-point (reason)
  "Move the current heading to DECIDING with REASON and return snapshot."
  (atomic-change-group
    (agenda-workspace--set-todo-state "DECIDING")
    (agenda-workspace--set-flagging-reason reason)
    (skill-org-save))
  (agenda-workspace--after-write)
  (agenda-workspace--snapshot))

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

(defun agenda-workspace--after-write (&optional id state)
  "Refresh agenda, runner batch state, and modeline after an Org mutation."
  (skill-org-refresh-agenda)
  (when (and id state
             (fboundp 'agenda-workspace-runner--task-state-changed))
    (agenda-workspace-runner--task-state-changed id state))
  (when (fboundp 'agenda-workspace-runner--refresh-modeline)
    (agenda-workspace-runner--refresh-modeline)))

(defun agenda-workspace--mutate (id fn)
  "Run FN on unique task ID and save the resulting Org buffer.

FN runs with point at the task heading.  Refresh agenda, batch state, and
modeline after saving.  Return FN's value."
  (let ((marker (skill-org-id-marker id (agenda-workspace--files))))
    (unwind-protect
        (save-current-buffer
          (let (result state)
            (with-current-buffer (marker-buffer marker)
              (org-with-wide-buffer
               (goto-char marker)
               (org-back-to-heading t)
               (atomic-change-group
                 (setq result (funcall fn)
                       state (org-get-todo-state))
                 (skill-org-save))))
            (agenda-workspace--after-write id state)
            result))
      (set-marker marker nil))))

(defun agenda-workspace--set-flagging-reason (reason)
  "Set the flagging note to REASON while preserving any existing note."
  (let ((previous (skill-org-flagging-note t)))
    (skill-org-set-flagging-note
     (if previous
         (concat previous "\n\n" reason)
       reason))))

(defun agenda-workspace--set-todo-state (state)
  "Set current heading TODO STATE without logging or blockers and verify it."
  (let ((org-blocker-hook nil)
        (org-inhibit-logging t))
    (org-todo state))
  (unless (equal (org-get-todo-state) state)
    (error "Org refused to set task state to %s" state)))

(defun agenda-workspace--require-working (id)
  "Require current task ID to be WORKING."
  (let ((state (org-get-todo-state)))
    (unless (equal state "WORKING")
      (skill-runtime-signal
       'skill-runtime-conflict
       (format "Task %s is %s, not WORKING" id (or state "unmanaged"))
       :target-type 'agenda-task :target id
       :retry 'never :required-action 'refresh-state))))

(defun agenda-workspace--working-context (id session)
  "Require current task ID to be WORKING with SESSION and return its agent."
  (agenda-workspace--require-working id)
  (let ((actual (org-entry-get nil "AGENT_SESSION"))
        (agent (or (org-entry-get nil "AGENT") agenda-workspace-default-agent)))
    (unless (and (stringp actual) (equal actual session))
      (skill-runtime-signal
       'skill-runtime-conflict
       (format "Task %s has a stale or missing agent session" id)
       :target-type 'agenda-task :target id
       :retry 'never :required-action 'refresh-state))
    agent))

(defun agenda-workspace--task-settled (id)
  "Notify the runner that ID finished a turn."
  (when (fboundp 'agenda-workspace-runner--task-settled)
    (agenda-workspace-runner--task-settled id)))

(defun agenda-workspace--note (id session text)
  "Append TEXT as an analysis conclusion note to task ID under SESSION."
  (agenda-workspace--mutate
   id
   (lambda ()
     (let ((agent (agenda-workspace--working-context id session)))
       (skill-org-add-note text (format "[AI:%s]" agent))
       (agenda-workspace--snapshot)))))

(defun agenda-workspace--progress (id session text)
  "Set task ID's flagging note to TEXT under SESSION."
  (agenda-workspace--mutate
   id
   (lambda ()
     (agenda-workspace--working-context id session)
     (skill-org-set-flagging-note text)
     (agenda-workspace--snapshot))))

(defun agenda-workspace--decide (id session text)
  "Store TEXT as the user question in the flagging note and enter DECIDING."
  (let ((snapshot
         (agenda-workspace--mutate
          id
          (lambda ()
            (agenda-workspace--working-context id session)
            (agenda-workspace--set-todo-state "DECIDING")
            (skill-org-set-flagging-note text)
            (agenda-workspace--snapshot)))))
    (agenda-workspace--task-settled id)
    snapshot))

(defun agenda-workspace--review-task (id session text)
  "Add result TEXT, enter REVIEW, and clear flags for WORKING task ID."
  (let ((snapshot
         (agenda-workspace--mutate
          id
          (lambda ()
            (let ((agent (agenda-workspace--working-context id session)))
              (skill-org-add-note text (format "[AI:%s]" agent))
              (agenda-workspace--set-todo-state "REVIEW")
              (skill-org-clear-flagging-note)
              (agenda-workspace--snapshot))))))
    (agenda-workspace--task-settled id)
    snapshot))

(defun agenda-workspace--complete (id session text)
  "Append stage result TEXT and advance task ID's workflow or enter REVIEW."
  (let (next-stage)
    (let ((snapshot
           (agenda-workspace--mutate
            id
            (lambda ()
              (let* ((agent (agenda-workspace--working-context id session))
                     (task (agenda-workspace--snapshot))
                     (stages (agenda-workspace--task-stages task))
                     (next (agenda-workspace--next-stage task stages)))
                (skill-org-add-note text (format "[AI:%s]" agent))
                (if next
                    (progn
                      (org-entry-put nil "AGENT_STAGE" (plist-get next :id))
                      (org-entry-put nil "AGENT" (plist-get next :agent))
                      (org-entry-delete nil "AGENT_SESSION")
                      (skill-org-clear-flagging-note)
                      (setq next-stage next)
                      (agenda-workspace--snapshot))
                  (agenda-workspace--set-todo-state "REVIEW")
                  (skill-org-clear-flagging-note)
                  (agenda-workspace--snapshot)))))))
      (if next-stage
          (if (fboundp 'agenda-workspace-runner--advance-stage)
              (agenda-workspace-runner--advance-stage id next-stage)
            (error "agenda-workspace runner is unavailable for workflow advancement"))
        (agenda-workspace--task-settled id))
      snapshot)))

(defun agenda-workspace--finish (id session text)
  "Append result TEXT, skip remaining workflow stages, and enter REVIEW."
  (agenda-workspace--review-task id session text))

(defun agenda-workspace--answer (id)
  "Clear flags and return DECIDING task ID to TODO without writing LOGBOOK.

The user writes any own analysis or answer through Emacs Org note commands;
AGENT_SESSION is preserved so the next dispatch resumes with new human notes."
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
       (skill-org-clear-flagging-note)
       (agenda-workspace--set-todo-state "TODO")
       (agenda-workspace--snapshot)))))

(defun agenda-workspace--finish-working (id reason strict)
  "Move WORKING task ID to DECIDING with REASON and return non-nil.

When STRICT is non-nil, signal a conflict unless the task is WORKING."
  (let ((changed nil))
    (agenda-workspace--mutate
     id
     (lambda ()
       (let ((state (org-get-todo-state)))
          (if (equal state "WORKING")
              (progn
                (agenda-workspace--set-todo-state "DECIDING")
                (agenda-workspace--set-flagging-reason reason)
                (setq changed t)
                (agenda-workspace--snapshot))
           (when strict
             (skill-runtime-signal
              'skill-runtime-conflict
              (format "Task %s is %s, not WORKING" id (or state "unmanaged"))
              :target-type 'agenda-task :target id
              :retry 'never :required-action 'refresh-state))))))
    changed))

(defun agenda-workspace--fail-task (id reason)
  "Move WORKING task ID to DECIDING with REASON.

Do nothing when the task already left WORKING."
  (condition-case err
      (progn
        (agenda-workspace--finish-working id reason nil)
        t)
    (error
     (message "agenda-workspace: failed to record failure for %s: %s"
              id (error-message-string err))
     nil)))

(defun agenda-workspace--cancel-task (id reason)
  "Cancel WORKING task ID into DECIDING with REASON."
  (agenda-workspace--finish-working id reason t))

(defun agenda-workspace--submit-session (id session)
  "Record agent-shell SESSION on WORKING task ID and clear its flagging note."
  (agenda-workspace--mutate
   id
   (lambda ()
     (agenda-workspace--require-working id)
     (org-entry-put nil "AGENT_SESSION" session)
     (skill-org-clear-flagging-note)
     (agenda-workspace--snapshot))))

(defun agenda-workspace--entry-body ()
  "Return task text without metadata, LOGBOOK drawers or child entries."
  (save-excursion
    (save-restriction
      (org-back-to-heading t)
      (narrow-to-region (point) (org-entry-end-position))
      (org-end-of-meta-data)
      (let ((start (point)) chunks)
        ;; A LOGBOOK may also occur between paragraphs.
        (org-element-map (org-element-parse-buffer 'element) '(drawer comment)
          (lambda (element)
            (when (or (eq (org-element-type element) 'comment)
                      (equal (org-element-property :drawer-name element) "LOGBOOK"))
              (let ((beg (org-element-property :begin element)))
                (when (< start beg)
                  (push (buffer-substring-no-properties start beg) chunks)))
              (setq start (max start (org-element-property :end element))))))
        (push (buffer-substring-no-properties start (point-max)) chunks)
        (string-trim (apply #'concat (nreverse chunks)))))))

(defun agenda-workspace--ai-note-p (note)
  "Return non-nil when NOTE is marked as AI-authored."
  (and (plist-get note :ai) t))

(defun agenda-workspace--pending-human-notes ()
  "Return human LOGBOOK notes added after the latest AI note."
  (let (pending
        (seen-ai nil))
    (dolist (note (reverse (skill-org-log-notes)))
      (if (agenda-workspace--ai-note-p note)
          (setq seen-ai t)
        (unless seen-ai
          (push note pending))))
    pending))

(defun agenda-workspace--transport-decode (value)
  "Decode UTF-8 base64 VALUE from the emacsclient transport template."
  (decode-coding-string (base64-decode-string value) 'utf-8))

(defun agenda-workspace--transport-encode (value)
  "Encode VALUE as UTF-8 base64 for the emacsclient transport template."
  (base64-encode-string (encode-coding-string value 'utf-8) t))

(defun agenda-workspace--prompt (_id _session _context &optional resuming)
  "Send Org content and a skill hint, or just new human notes when RESUMING."
  (org-back-to-heading t)
  (if resuming
      (let ((pending (agenda-workspace--pending-human-notes)))
        (when pending
          (mapconcat (lambda (note) (plist-get note :text))
                     pending "\n\n")))
    (let ((body (agenda-workspace--entry-body)))
      (string-join
       (delq nil
             (list (org-get-heading nil t nil t)
                   (org-entry-get nil "SCHEDULED")
                   (when-let* ((deadline (org-entry-get nil "DEADLINE")))
                     (concat "DEADLINE: " deadline))
                   (unless (string-empty-p body) body)
                   (when-let* ((notes (skill-org-log-notes)))
                     (mapconcat (lambda (note) (plist-get note :text)) notes "\n\n"))
                   "Use the agenda-workspace skill."))
       "\n\n"))))

(defun agenda-workspace--prompt-for-task (id session context &optional resuming)
  "Return the prompt for task ID under SESSION without mutating Org.

Verify the task is still WORKING (and, when RESUMING, still carries
SESSION) before building the prompt."
  (let ((marker (skill-org-id-marker id (agenda-workspace--files))))
    (unwind-protect
        (with-current-buffer (marker-buffer marker)
          (save-excursion
            (org-with-wide-buffer
             (goto-char marker)
             (org-back-to-heading t)
             (if resuming
                 (agenda-workspace--working-context id session)
               (agenda-workspace--require-working id))
             (agenda-workspace--prompt id session context resuming))))
      (set-marker marker nil))))

;;;###autoload
(defun agenda-workspace-run (request)
  "Execute measured agenda-workspace REQUEST through one facade entry.

Use :operation `describe' to request operation schemas when needed."
  (skill-runtime-measure
   request
   (lambda ()
     (skill-runtime-validate-request agenda-workspace--schemas request)
     (let* ((operation (plist-get request :operation)))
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
            (plist-get request :id) (plist-get request :session)
            (plist-get request :text))
           1 nil nil (list :mutated t)))
         ('progress
          (skill-runtime-result
           operation
           (agenda-workspace--progress
            (plist-get request :id) (plist-get request :session)
            (plist-get request :text))
           1 nil nil (list :mutated t)))
         ('decide
          (skill-runtime-result
           operation
           (agenda-workspace--decide
            (plist-get request :id) (plist-get request :session)
            (plist-get request :text))
           1 nil nil (list :mutated t)))
         ('complete
          (skill-runtime-result
           operation
           (agenda-workspace--complete
            (plist-get request :id) (plist-get request :session)
            (plist-get request :text))
           1 nil nil (list :mutated t)))
         ('finish
          (skill-runtime-result
           operation
           (agenda-workspace--finish
            (plist-get request :id) (plist-get request :session)
            (plist-get request :text))
           1 nil nil (list :mutated t)))
         ('dispatch
          (let* ((outcomes (agenda-workspace--dispatch-tag
                            (plist-get request :tag))))
            (skill-runtime-result
             operation outcomes (length outcomes) nil nil (list :mutated t))))
         ('answer
          (skill-runtime-result
           operation
           (agenda-workspace--answer (plist-get request :id))
           1 nil nil (list :mutated t)))
         (_ (error "Unknown agenda-workspace operation: %s" operation)))))))

(provide 'agenda-workspace)

;;; agenda-workspace.el ends here
