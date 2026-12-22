;;; skill-org-tests.el --- Shared Org helper tests -*- lexical-binding: t; -*-

;;; Code:

(require 'test-helper)

(skill-tests-load-many
 '(
   "common/scripts/skill-runtime.el"
   "common/scripts/skill-org.el"))

(ert-deftest skill-org-log-notes-preserve-multiline-links-and-skip-log-lines ()
  (with-temp-buffer
    (org-mode)
    (insert
     "* TODO Task\n"
     ":PROPERTIES:\n:ID: task-1\n:END:\n"
     ":LOGBOOK:\n"
     "- State \"TODO\" from \"WORKING\"     [2026-12-22 Tue 10:00] \\\\\n"
     "- Note taken on [2026-12-22 Tue 10:12] \\\\\n"
     "  [AI:omp] [分析] root cause in qt6-wayland\n"
     "  https://github.com/example/repo/pull/34\n"
     "- CLOCK: [2026-12-22 Tue 10:15]--[2026-12-22 Tue 10:20] =>  0:05\n"
     ":END:\n")
    (goto-char (point-min))
    (let* ((notes (skill-org-log-notes))
           (first (car notes)))
      (should (= (length notes) 1))
      (should (equal (plist-get first :timestamp)
                     "[2026-12-22 Tue 10:12]"))
      (should (string-match-p "\\[AI:omp\\] \\[分析\\]" (plist-get first :text)))
      (should (string-match-p "pull/34" (plist-get first :text)))
      (let ((long (concat "[AI:omp] [结果] " (make-string 2000 ?x))))
        (goto-char (point-min))
        (skill-org-add-note long "[AI:omp] [结果] ")
        (let ((added (car (last (skill-org-log-notes)))))
          (should (string-prefix-p "[AI:omp] [结果] " (plist-get added :text)))
          (should (> (length (plist-get added :text)) 2000))
          (should (string-match-p ":LOGBOOK:" (buffer-string))))))))

(ert-deftest skill-org-flagging-note-round-trips-single-line-encoding ()
  (with-temp-buffer
    (org-mode)
    (insert "* WORKING Task\n:PROPERTIES:\n:ID: task-1\n:END:\n")
    (goto-char (point-min))
    (skill-org-set-flagging-note "line one\nline two")
    (should (member "FLAGGED" (org-get-tags nil t)))
    (should (equal (skill-org-flagging-note) "line one\\nline two"))
    (skill-org-clear-flagging-note)
    (should-not (member "FLAGGED" (org-get-tags nil t)))
    (should-not (skill-org-flagging-note))))

(ert-deftest skill-org-drawers-ignore-source-examples-and-child-entries ()
  (with-temp-buffer
    (org-mode)
    (insert "* Parent\n"
            "#+begin_src text\n:CONTEXT:\nexample only\n:END:\n#+end_src\n"
            ":CONTEXT:\nreal context\n:END:\n"
            "** Child\n:CONTEXT:\nchild context\n:END:\n")
    (goto-char (point-min))
    (should (equal (skill-org-drawer-text "CONTEXT") "real context"))
    (skill-org-replace-drawer-content "CONTEXT" "updated")
    (goto-char (point-min))
    (should (equal (skill-org-drawer-text "CONTEXT") "updated"))
    (should (string-match-p (regexp-quote "example only") (buffer-string)))
    (re-search-forward "^\\*\\* Child")
    (beginning-of-line)
    (should (equal (skill-org-drawer-text "CONTEXT") "child context"))
    (skill-org-replace-drawer-content "CONTEXT" nil)
    (should-not (skill-org-drawer-text "CONTEXT"))
    (goto-char (point-min))
    (should (equal (skill-org-drawer-text "CONTEXT") "updated"))))

(ert-deftest skill-org-id-lookup-reports-missing-and-ambiguous-results ()
  (let* ((root (make-temp-file "skill-org-ids-" t))
         (file (expand-file-name "tasks.org" root)))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "* One\n:PROPERTIES:\n:ID: shared\n:END:\n"
                    "* Two\n:PROPERTIES:\n:ID: shared\n:END:\n"))
          (should-error (skill-org-id-marker "shared" (list file))
                        :type 'skill-runtime-ambiguous)
          (should-error (skill-org-id-marker "missing" (list file))
                        :type 'skill-runtime-not-found)
          (should-error (skill-org-single-line "a\nb" "TITLE")
                        :type 'user-error))
      (when-let* ((buffer (get-file-buffer file))) (kill-buffer buffer))
      (delete-directory root t))))

(ert-deftest skill-org-id-markers-preserve-caller-point-and-narrowing ()
  (let* ((root (make-temp-file "skill-org-point-" t))
         (file (expand-file-name "tasks.org" root)))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "* One\n:PROPERTIES:\n:ID: one\n:END:\n"
                    "* Two\n:PROPERTIES:\n:ID: two\n:END:\n"))
          (with-current-buffer (find-file-noselect file)
            (goto-char (point-min))
            (search-forward "Two")
            (beginning-of-line)
            (narrow-to-region (point-min) (point-max))
            (let ((position (point))
                  (minimum (point-min))
                  (maximum (point-max)))
              (let ((markers (skill-org-id-markers "one" (list file))))
                (should (= (length markers) 1))
                (set-marker (car markers) nil))
              (should (= (point) position))
              (should (= (point-min) minimum))
              (should (= (point-max) maximum)))))
      (when-let* ((buffer (get-file-buffer file))) (kill-buffer buffer))
      (delete-directory root t))))

(ert-deftest skill-org-note-timestamps-compare-correctly ()
  (should (skill-org-note-at-or-after-p
           '(:timestamp "[2026-12-22 Tue 10:12]" :text "x")
           "[2026-12-22 Tue 10:12]"))
  (should (skill-org-note-at-or-after-p
           '(:timestamp "[2026-12-22 Tue 11:00]" :text "x")
           "[2026-12-22 Tue 10:12]"))
  (should-not (skill-org-note-at-or-after-p
               '(:timestamp "[2026-12-22 Tue 10:00]" :text "x")
               "[2026-12-22 Tue 10:12]")))

(provide 'skill-org-tests)

;;; skill-org-tests.el ends here
