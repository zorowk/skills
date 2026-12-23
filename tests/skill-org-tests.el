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
      "- Note taken on [2026-12-22 Tue 10:12] \\\\ [AI:omp]\n"
      "  root cause in qt6-wayland\n"
      "  https://github.com/example/repo/pull/34\n"
     "- CLOCK: [2026-12-22 Tue 10:15]--[2026-12-22 Tue 10:20] =>  0:05\n"
     ":END:\n")
    (goto-char (point-min))
    (let* ((notes (skill-org-log-notes))
           (first (car notes)))
      (should (= (length notes) 1))
      (should (equal (plist-get first :timestamp)
                     "[2026-12-22 Tue 10:12]"))
      (should (plist-get first :ai))
      (should (equal (plist-get first :marker) "[AI:omp]"))
      (should (string-match-p "pull/34" (plist-get first :text)))
      (let ((skill-org-log-note-fill-column 40)
            (long (concat "Root cause https://github.com/example/repo/pull/34 "
                          (mapconcat (lambda (i) (format "word%d" i))
                                     (number-sequence 1 40) " "))))
        (goto-char (point-min))
        (skill-org-add-note long "[AI:omp] ")
        (let* ((added (car (last (skill-org-log-notes))))
               (lines (split-string (plist-get added :text) "\n")))
          (should (plist-get added :ai))
          (should (equal (plist-get added :marker) "[AI:omp]"))
          (should (string-match-p
                   "https://github.com/example/repo/pull/34"
                   (plist-get added :text)))
          (should (seq-every-p
                   (lambda (line)
                     (or (string-match-p "https://" line)
                         (<= (length line) 40)))
                   lines))
          (should (string-match-p ":LOGBOOK:" (buffer-string)))
          (should-not (string-match-p "  \\[AI:omp\\]"
                                      (buffer-string)))
          (let ((header
                 (seq-find (lambda (line)
                             (and (string-prefix-p "- Note taken on" line)
                                  (string-match-p "\\[AI:omp\\]"
                                                  line)))
                           (split-string (buffer-string) "\n"))))
            (should header)
            (should (string-match-p (regexp-quote "\\\\") header))))))))

(ert-deftest skill-org-flagging-note-round-trips-single-line-encoding ()
  (with-temp-buffer
    (org-mode)
    (insert "* WORKING Task\n:PROPERTIES:\n:ID: task-1\n:END:\n")
    (goto-char (point-min))
    (skill-org-set-flagging-note "line one\nline two")
    (should (member "FLAGGED" (org-get-tags nil t)))
    (should (equal (skill-org-flagging-note) "line one\\nline two"))
    (should (equal (skill-org-flagging-note t) "line one\nline two"))
    (skill-org-clear-flagging-note)
    (should-not (skill-org-flagging-note t))
    (should-not (member "FLAGGED" (org-get-tags nil t)))
    (should-not (skill-org-flagging-note))))

(ert-deftest skill-org-log-notes-checks-configured-note-heading ()
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Task\n:PROPERTIES:\n:ID: task-1\n:END:\n")
    (goto-char (point-min))
    (let ((org-log-note-headings
           '((note . "Analysis %t") (state . "State %t"))))
      (let ((timestamp (skill-org-add-note "custom heading" "[AI:omp] ")))
        (should (string-match-p "\\`\\[" timestamp))
        (let* ((notes (skill-org-log-notes))
               (note (car notes)))
          (should (= (length notes) 1))
          (should (equal (plist-get note :timestamp) timestamp))
          (should (equal (plist-get note :text) "custom heading"))
          (should (equal (plist-get note :marker) "[AI:omp]"))
          (should (plist-get note :ai)))))))
(ert-deftest skill-org-note-header-markers-distinguish-human-and-ai ()
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Task\n:PROPERTIES:\n:ID: task-1\n:END:\n")
    (goto-char (point-min))
    (skill-org-add-note "human analysis")
    (skill-org-add-note "ai result" "[AI:omp]")
    (let* ((notes (skill-org-log-notes))
           (human (seq-find
                   (lambda (note)
                     (equal (plist-get note :text) "human analysis"))
                   notes))
           (ai (seq-find
                (lambda (note)
                  (equal (plist-get note :text) "ai result"))
                notes)))
      (should (= (length notes) 2))
      (should human)
      (should ai)
      (should-not (plist-get human :ai))
      (should-not (plist-get human :marker))
      (should (plist-get ai :ai))
      (should (equal (plist-get ai :marker) "[AI:omp]"))
      (let ((header (seq-find
                     (lambda (line)
                       (string-match-p "\\[AI:omp\\]" line))
                     (split-string (buffer-string) "\n"))))
        (should header)
        (should (string-prefix-p "- Note taken on" header)))
      (with-temp-buffer
        (org-mode)
        (insert "* TODO Legacy\n"
                ":LOGBOOK:\n"
                "- Note taken on [2026-12-22 Tue 10:12] \\\\\n"
                "  [AI:omp] legacy body marker\n"
                ":END:\n")
        (let ((note (car (skill-org-log-notes))))
          (should-not (plist-get note :ai))
          (should-not (plist-get note :marker)))))))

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


(provide 'skill-org-tests)

;;; skill-org-tests.el ends here
