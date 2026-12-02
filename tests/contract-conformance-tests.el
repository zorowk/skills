;;; contract-conformance-tests.el --- Split skill tests -*- lexical-binding: t; -*-

;;; Code:

(require 'test-helper)

(skill-tests-load-many
 '(
   "common/scripts/skill-runtime.el"
   "common/scripts/skill-git.el"
   "emacs-code-navigator/scripts/emacs-code-navigator.el"
   "emacs-gtd-assistant/scripts/emacs-gtd-assistant.el"
   "denote-scribe/scripts/denote-scribe.el"
   "org-blog-exporter/scripts/org-blog-exporter.el"
   "git-commit/scripts/ai-git-commit.el"))

(defvar denote-scribe-notes-directory)
(defvar denote-scribe-git-directory)
(defvar emacs-gtd-directory)
(defvar emacs-gtd-file)
(defvar org-id-locations-file)
(defvar skill-git-message-column)
(defvar skill-runtime-api-version)
(defvar org-blog-exporter--recoveries)

(defconst skill-contract-test-facades
  '((:name navigator
     :call emacs-code-navigator-query
     :required-operations
     (symbols region imenu file-state workspace-symbol xref locate locate-many
              diagnostics))
    (:name gtd
     :call emacs-gtd-execute
     :required-operations (preflight)
     :paged-operations (list))
    (:name denote
     :call denote-scribe-run
     :required-operations (preflight)
     :paged-operations (list))
    (:name blog
     :call org-blog-exporter-run
     :paged-operations (export publish))
    (:name git
     :call ai-git-commit-run
     :required-operations (commit amend)))
  "Facade entry points and cross-facade contract expectations.")

(defconst skill-contract-test-destructive-requests
  '((:facade gtd :operation delete
     :request (:operation delete :id "sample"))
    (:facade blog :operation publish
     :request (:operation publish))
    (:facade git :operation commit
     :request (:operation commit)))
  "Representative destructive requests that must fail before effects.")

(defconst skill-contract-test-metric-fields
  '(:metrics-version :elapsed-ms :request-characters :request-field-count
    :payload-characters :base-response-characters :result-count :truncated
    :degraded :resolved-source)
  "Required fields in every facade metrics plist.")

(defun skill-contract-test-facade (name)
  "Return the registered facade named NAME."
  (or (seq-find
       (lambda (facade) (eq (plist-get facade :name) name))
       skill-contract-test-facades)
      (error "Unknown test facade: %s" name)))

(defun skill-contract-test-call (facade request)
  "Call FACADE with REQUEST."
  (funcall (plist-get facade :call) request))

(defun skill-contract-test-schema (facade operation)
  "Return FACADE schema for OPERATION."
  (plist-get
   (plist-get
    (skill-contract-test-call
     facade (list :operation 'describe :target operation))
    :data)
   :schema))

(defun skill-contract-test-proper-plist-p (value)
  "Return non-nil when VALUE is a proper keyword plist."
  (and (proper-list-p value)
       (zerop (% (length value) 2))
       (cl-loop for (key _) on value by #'cddr always (keywordp key))))

(defun skill-contract-test-assert-success-envelope (result operation)
  "Assert RESULT is a standard successful envelope for OPERATION."
  (should (= (plist-get result :protocol-version) 2))
  (should (eq (plist-get result :status) 'ok))
  (should (eq (plist-get result :operation) operation))
  (should (natnump (plist-get result :count)))
  (should (plist-member result :data))
  (let ((metrics (plist-get result :metrics)))
    (should (skill-contract-test-proper-plist-p metrics))
    (dolist (field skill-contract-test-metric-fields)
      (should (plist-member metrics field)))))

(defun skill-contract-test-destructive-request (entry)
  "Return the complete unauthorized request for destructive ENTRY."
  (let ((request (copy-tree (plist-get entry :request))))
    (if (eq (plist-get entry :facade) 'git)
        (append request skill-contract-tests-message-spec)
      request)))

(ert-deftest facade-schemas-expose-high-value-value-constraints ()
  (let* ((navigator
          (plist-get
           (plist-get
            (emacs-code-navigator-query
             '(:operation describe :target locate))
            :data)
           :schema))
         (commit
          (plist-get
           (plist-get
            (ai-git-commit-run '(:operation describe :target commit))
            :data)
           :schema))
         (capture
          (plist-get
           (plist-get
            (denote-scribe-run '(:operation describe :target capture))
            :data)
           :schema))
         (publish
          (plist-get
           (plist-get
            (org-blog-exporter-run
             '(:operation describe :target publish))
            :data)
           :schema)))
    (should (assq :kind (plist-get navigator :choices)))
    (should (assq :risk (plist-get commit :choices)))
    (should (assq :validation (plist-get commit :types)))
    (should
     (= (plist-get (plist-get commit :output-constraints)
                   :maximum-line-width)
        100))
    (should (assq :authorization (plist-get capture :choices)))
    (should (plist-get publish :verification))))

(ert-deftest skill-facades-describe-with-standard-envelope ()
  (dolist (facade skill-contract-test-facades)
    (let ((result
           (skill-contract-test-call facade '(:operation describe))))
      (skill-contract-test-assert-success-envelope result 'describe)
      (let ((description (plist-get result :data)))
        (should (plist-get description :operations))))))

(ert-deftest skill-facades-return-structured-invalid-requests ()
  (dolist (facade skill-contract-test-facades)
    (let* ((result
            (skill-contract-test-call facade '(:operation unknown)))
           (error-data (plist-get result :error)))
      (skill-contract-tests-assert-failure
       result 'needs-input 'invalid-request)
      (dolist (field '(:code :message :retry :required-action))
        (should (plist-member error-data field)))
      (should (equal (plist-get error-data :field-path) '(:operation))))))

(ert-deftest facade-operation-schemas-carry-elisp-owned-guidance ()
  (dolist (facade skill-contract-test-facades)
    (let* ((description
            (plist-get
             (skill-contract-test-call facade '(:operation describe))
             :data))
           (operations (plist-get description :operations))
           (catalog (plist-get description :catalog)))
      (should (equal operations (mapcar (lambda (item)
                                          (plist-get item :operation))
                                        catalog)))
      (should (seq-every-p
               (lambda (item) (stringp (plist-get item :summary)))
               catalog))
      (dolist (operation operations)
        (let ((schema (skill-contract-test-schema facade operation)))
          (should (stringp (plist-get schema :summary))))))))

(ert-deftest facade-schemas-expose-migrated-core-operations ()
  (dolist (facade skill-contract-test-facades)
    (let ((operations
           (plist-get
            (plist-get
             (skill-contract-test-call facade '(:operation describe))
             :data)
            :operations)))
      (dolist (operation (plist-get facade :required-operations))
        (should (memq operation operations))))))

(ert-deftest facade-paginated-operations-declare-continuation-inputs ()
  (dolist (facade skill-contract-test-facades)
    (dolist (operation (plist-get facade :paged-operations))
      (let ((optional
             (plist-get
              (skill-contract-test-schema facade operation)
              :optional)))
        (should (memq :offset optional))
        (should (memq :limit optional))))))

(ert-deftest facade-effect-declarations-use-one-uniform-shape ()
  (dolist (facade skill-contract-test-facades)
    (let ((operations
           (plist-get
            (plist-get
             (skill-contract-test-call facade '(:operation describe))
             :data)
            :operations)))
      (dolist (operation operations)
        (when-let* ((effects
                    (plist-get
                     (skill-contract-test-schema facade operation)
                     :effects)))
          (should (proper-list-p effects))
          (should (seq-every-p #'symbolp effects))
          (should (= (length effects)
                     (length (delete-dups (copy-sequence effects))))))))))

(ert-deftest effectful-facade-operations-require-explicit-authorization ()
  (dolist (facade skill-contract-test-facades)
    (let ((operations
           (plist-get
            (plist-get
             (skill-contract-test-call facade '(:operation describe))
             :data)
            :operations)))
      (dolist (operation operations)
        (let ((schema (skill-contract-test-schema facade operation)))
          (when (plist-get schema :effects)
            (should (memq :authorization (plist-get schema :required)))
            (should (equal (assq :authorization (plist-get schema :choices))
                           '(:authorization explicit)))))))))

(ert-deftest preflight-operations-return-standard-envelopes ()
  (let* ((root (make-temp-file "skill-preflight-" t))
         (notes (expand-file-name "notes" root))
         (gtd (expand-file-name "gtd" root))
         (emacs-gtd-directory gtd)
         (emacs-gtd-file "gtd.org")
         (org-id-locations-file (expand-file-name "org-id-locations" root))
         (denote-scribe-notes-directory notes)
         (denote-scribe-git-directory root))
    (unwind-protect
        (progn
          (dolist (directory (list notes gtd))
            (make-directory directory))
          (with-temp-file (expand-file-name emacs-gtd-file gtd)
            (insert "* Tasks\n"))
          (with-temp-file org-id-locations-file (insert "()\n"))
          (dolist (result
                   (list (denote-scribe-run '(:operation preflight))
                         (emacs-gtd-execute '(:operation preflight))))
            (should (memq (plist-get result :status) '(ok blocked)))
            (should (eq (plist-get result :operation) 'preflight))
            (should (plist-member result :data))))
      (delete-directory root t))))

(ert-deftest removed-compatibility-symbols-stay-absent ()
  (dolist (symbol '(treeland-commit-context treeland-commit-format
                    treeland-commit-run denote-scribe-git-hywiki-state))
    (should-not (fboundp symbol)))
  (dolist (symbol '(treeland-commit-fill-column
                    treeland-commit-maximum-column
                    treeland-commit-context-maximum-characters
                    treeland-commit-compact-maximum-characters
                    denote-scribe-hywiki-commit-interval
                    denote-scribe-hywiki-commit-marker))
    (should-not (boundp symbol)))
  (should-not (featurep 'treeland-commit)))

(ert-deftest destructive-facades-require-authorization-before-effects ()
  (dolist (entry skill-contract-test-destructive-requests)
    (let* ((facade
            (skill-contract-test-facade (plist-get entry :facade)))
           (operation (plist-get entry :operation))
           (schema (skill-contract-test-schema facade operation))
           (authorization
            (assq :authorization (plist-get schema :choices)))
           (result
            (skill-contract-test-call
             facade (skill-contract-test-destructive-request entry))))
      (should (memq :authorization (plist-get schema :required)))
      (should (equal authorization '(:authorization explicit)))
      (should (plist-get schema :effects))
      (skill-contract-tests-assert-failure
       result 'needs-input 'authorization-required)
      (should-not (plist-get result :effects)))))

(ert-deftest facade-public-schemas-reject-unknown-fields ()
  (dolist (facade skill-contract-test-facades)
    (let* ((catalog (skill-contract-test-call facade '(:operation describe)))
           (operations (plist-get (plist-get catalog :data) :operations)))
      (dolist (operation operations)
        (should (plist-get (skill-contract-test-schema facade operation) :closed)))
      (let* ((result (skill-contract-test-call
                      facade '(:operation describe :target-operation context)))
             (failure (plist-get result :error)))
        (skill-contract-tests-assert-failure result 'needs-input 'invalid-request)
        (should (equal (plist-get failure :field-path)
                       '("describe" :target-operation)))
        (should (memq :target (plist-get failure :expected)))
        (should-not (plist-get result :effects)))
      (let ((result (skill-contract-test-call
                     facade '(:operation describe :target describe))))
        (should (eq (plist-get result :status) 'ok))
        (should (eq (plist-get (plist-get result :data) :operation) 'describe))))))

(ert-deftest facade-public-requests-reject-conflicting-duplicate-fields ()
  (dolist (facade skill-contract-test-facades)
    (dolist (request '((:operation describe :operation publish)
                       (:operation describe :target describe :target nonexistent)
                       (:operation describe :authorization explicit :authorization nil)))
      (let ((result (skill-contract-test-call facade request)))
        (skill-contract-tests-assert-failure result 'needs-input 'invalid-request)
        (should (eq (plist-get (plist-get result :error) :expected) 'unique-key))
        (should-not (plist-get result :effects))))))

(ert-deftest facade-pagination-and-boolean-parameters-fail-before-domain-work ()
  (dolist (entry '((gtd (:operation list :limit "three"))
                   (gtd (:operation list :limit 0))
                   (gtd (:operation list :offset -1))
                   (gtd (:operation list :include-done yes))
                   (gtd (:operation list :states (1)))
                   (gtd (:operation list :tags "tag"))
                   (gtd (:operation resolve :query 3))
                   (denote (:operation list :limit "three"))
                   (denote (:operation list :offset -1))
                   (blog (:operation export :authorization explicit :limit "three"))
                   (blog (:operation publish :authorization explicit :offset -1))
                   (blog (:operation resume :authorization explicit
                          :recovery-token "fixture" :full yes))
                   (git (:operation context :full yes))))
    (ert-info ((format "Malformed request: %S" entry))
      (let ((result (skill-contract-test-call
                     (skill-contract-test-facade (car entry)) (cadr entry))))
        (skill-contract-tests-assert-failure result 'needs-input 'invalid-request)
        (should-not (plist-get result :effects)))))
  (dolist (facade skill-contract-test-facades)
    (let ((catalog (skill-contract-test-call facade '(:operation describe))))
      (dolist (operation (plist-get (plist-get catalog :data) :operations))
        (let* ((schema (skill-contract-test-schema facade operation))
               (fields (plist-get schema :optional)))
          (dolist (field '(:offset :limit :full :include-done))
            (when (memq field fields)
              (should (assq field (plist-get schema :types))))))))))

(ert-deftest facade-reload-refreshes-already-loaded-support-code ()
  (dolist (file '("emacs-code-navigator/scripts/emacs-code-navigator.el"
                  "emacs-gtd-assistant/scripts/emacs-gtd-assistant.el"
                  "denote-scribe/scripts/denote-scribe.el"
                  "git-commit/scripts/ai-git-commit.el"
                  "org-blog-exporter/scripts/org-blog-exporter.el"))
    (let ((skill-loader--loaded-libraries (make-hash-table :test #'eq)))
      (cl-letf (((symbol-function 'skill-runtime-describe)
                 (lambda (&rest _) (error "Stale runtime was used")))
                ((symbol-function 'skill-git-push)
                 (lambda (&rest _) (error "Stale Git helper was used"))))
        (skill-tests-load file)
        (should (plist-get (skill-runtime-describe '((sample :summary "Sample")) 'sample) :request-template))
        (should-error (skill-runtime-validate-request
                       '((sample :summary "Sample")) '(:operation sample :operation other))
                      :type 'skill-runtime-invalid-request)
        (when (or (string-prefix-p "git-commit/" file)
                  (string-prefix-p "org-blog-exporter/" file))
          (should (string-match-p "configured upstream" (documentation 'skill-git-push))))))))

(ert-deftest facade-support-reload-preserves-user-options-and-recovery-state ()
  (let ((saved-column skill-git-message-column)
        (skill-loader-force-reload t)
        (org-blog-exporter--recoveries '(("existing-token" :stage push))))
    (unwind-protect
        (progn
          (setq skill-git-message-column 87)
          (skill-tests-load "org-blog-exporter/scripts/org-blog-exporter.el")
          (should (= skill-git-message-column 87))
          (should (equal org-blog-exporter--recoveries '(("existing-token" :stage push)))))
      (setq skill-git-message-column saved-column))))

(ert-deftest facade-loader-caches-unchanged-files-and-reloads-on-change ()
  (let* ((root (make-temp-file "skill-loader-cache-" t))
         (first (expand-file-name "first.el" root))
         (second (expand-file-name "second.el" root))
         (facade (expand-file-name "facade.el" root))
         (skill-loader--loaded-libraries (make-hash-table :test #'eq))
         (skill-loader--loaded-files (make-hash-table :test #'equal))
         (original-load (symbol-function 'load))
         (load-count 0)
         (test-marker 'skill-loader-test--api-version)
         (test-value 'skill-loader-test--value))
    (unwind-protect
        (progn
          (with-temp-file first
            (insert "(defconst skill-loader-test--api-version 1)\n"
                    "(setq skill-loader-test--value 'v1)\n"))
          (with-temp-file second
            (insert "(defconst skill-loader-test--api-version 1)\n"
                    "(setq skill-loader-test--value 'v2)\n"))
          (with-temp-file facade
            (insert "(setq skill-loader-test--value 'facade-1)\n"))
          (cl-letf (((symbol-function 'load)
                     (lambda (file &rest args)
                       (setq load-count (1+ load-count))
                       (apply original-load file args))))
            (skill-loader-load first test-marker 1)
            (should (= load-count 1))
            (should (eq (symbol-value test-value) 'v1))
            ;; Unchanged file hits cache without reloading.
            (skill-loader-load first test-marker 1)
            (should (= load-count 1))
            ;; Modified content invalidates cache and reloads.
            (with-temp-file first
              (insert "(defconst skill-loader-test--api-version 1)\n"
                      "(setq skill-loader-test--value 'v1-updated)\n"))
            (skill-loader-load first test-marker 1)
            (should (= load-count 2))
            (should (eq (symbol-value test-value) 'v1-updated))
            ;; Switching to another file for the same API marker reloads.
            (skill-loader-load second test-marker 1)
            (should (= load-count 3))
            (should (eq (symbol-value test-value) 'v2))
            ;; General file loader caches unchanged facade files and reloads on change.
            (should (eq (skill-loader-load-file facade) t))
            (should (= load-count 4))
            (should-not (skill-loader-load-file facade))
            (should (= load-count 4))
            (with-temp-file facade
              (insert "(setq skill-loader-test--value 'facade-2-changed)\n"))
            (should (eq (skill-loader-load-file facade) t))
            (should (= load-count 5))
            (should (eq (symbol-value test-value) 'facade-2-changed))))
      (makunbound test-marker)
      (makunbound test-value)
      (delete-directory root t))))

(ert-deftest facade-loader-rejects-missing-and-obsolete-api-markers ()
  (let ((file (make-temp-file "skill-old-support-" nil ".el")))
    (unwind-protect
        (dolist (definition '("(provide 'skill-runtime)\n"
                              "(defconst skill-runtime-api-version 0)\n"))
          (with-temp-file file (insert definition))
          (setq skill-runtime-api-version 99)
          (should-error (skill-loader-load file 'skill-runtime-api-version 1))
          (should-not (equal skill-runtime-api-version 99)))
      (delete-file file)
      (skill-tests-load "common/scripts/skill-runtime.el"))))

(provide 'contract-conformance-tests)

;;; contract-conformance-tests.el ends here
