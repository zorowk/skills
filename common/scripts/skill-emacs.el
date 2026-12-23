;;; skill-emacs.el --- Optional Emacs integrations for local skills -*- lexical-binding: t; -*-

;;; Code:

(declare-function emacs-code-navigator-agent-shell-enable "agent-shell-code-context" ())
(declare-function agenda-workspace-runner-mode-line "agenda-workspace-runner" ())

(defun skill-emacs--require (feature file directories)
  "Load optional FEATURE from the first matching FILE in DIRECTORIES."
  (when-let* ((path (locate-file file directories)))
    (condition-case err
        (require feature path)
      (error (message "Cannot load %s: %s" path (error-message-string err))
             nil))))

(defun skill-emacs-enable (directories)
  "Load integrations from DIRECTORIES when their host packages are ready."
  (with-eval-after-load 'org
    (when (skill-emacs--require 'agenda-workspace-runner
                                "agenda-workspace/scripts/agenda-workspace-runner.el"
                                directories)
      (unless (listp global-mode-string)
        (setq global-mode-string (list global-mode-string)))
      (add-to-list 'global-mode-string '(:eval (agenda-workspace-runner-mode-line)) t)))
  (with-eval-after-load 'agent-shell
    (when (skill-emacs--require 'agent-shell-code-context
                                "emacs-code-navigator/scripts/agent-shell-code-context.el"
                                directories)
      (emacs-code-navigator-agent-shell-enable))))

(provide 'skill-emacs)
;;; skill-emacs.el ends here
