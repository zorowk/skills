;;; skill-org.el --- Shared Org helpers for local skills -*- lexical-binding: t; -*-

;;; Commentary:
;; Marker-safe Org entry lookup, drawer boundaries, LOGBOOK notes, flagging
;; notes, and timestamp validation shared by Org-oriented skills.  Callers
;; configure which Org files are managed and keep all mutations inside Emacs.

;;; Code:

(require 'org)
(require 'org-id)
(require 'org-element)
(require 'seq)
(require 'subr-x)

(defconst skill-org-api-version 2
  "Support API level required by self-loading Org facades.
Raise this level when a facade needs a newer validation or execution contract.")

(declare-function skill-runtime-signal "../../common/scripts/skill-runtime"
                  (condition message &rest properties))

(defun skill-org-normalize-files (files)
  "Return FILES as a unique list of absolute Org file names."
  (unless (proper-list-p files)
    (user-error "Org files must be a list"))
  (delete-dups (mapcar #'expand-file-name files)))

(defun skill-org-single-line (value label)
  "Return non-empty single-line VALUE or signal an error naming LABEL."
  (unless (and (stringp value)
               (not (string-empty-p value))
               (not (string-match-p "[\n\r]" value)))
    (user-error "%s must be a non-empty single-line string" label))
  value)

(defun skill-org-save ()
  "Save the current Org buffer when it has unsaved changes."
  (when (buffer-modified-p)
    (save-buffer)))

(defun skill-org-drawer-content (text)
  "Return TEXT safe for insertion inside an Org drawer."
  (replace-regexp-in-string
   "^\\([*:][^\n]*\\)$" ",\\1"
   (string-trim-right (substring-no-properties text))))

(defun skill-org-entry-drawer (name)
  "Return the Org drawer NAME belonging to the current entry, not its children."
  (save-excursion
    (org-back-to-heading t)
    (let ((heading (point)))
      (save-restriction
        (org-narrow-to-subtree)
        (org-element-map (org-element-parse-buffer) 'drawer
          (lambda (drawer)
            (when (and (equal name (org-element-property :drawer-name drawer))
                       (= heading (org-element-property
                                   :begin (org-element-lineage drawer 'headline))))
              drawer))
          nil t)))))

(defun skill-org-item-at-point (&optional create-id)
  "Return an alist snapshot for the Org heading at point.

Create an ID only when CREATE-ID is non-nil."
  (let* ((components (org-heading-components))
         (todo (nth 2 components))
         (priority (nth 3 components))
         (title (nth 4 components))
         (id (if create-id
                 (org-id-get-create)
               (org-entry-get (point) "ID")))
         (tags (org-get-tags nil t))
         (line (line-number-at-pos))
         (outline (org-get-outline-path t)))
    `((id . ,id)
      (todo . ,todo)
      (priority . ,(and priority (char-to-string priority)))
      (title . ,(substring-no-properties title))
      (scheduled . ,(org-entry-get (point) "SCHEDULED"))
      (deadline . ,(org-entry-get (point) "DEADLINE"))
      (tags . ,tags)
      (file . ,(buffer-file-name))
      (line . ,line)
      (outline . ,outline))))

(defun skill-org-compact-item (item)
  "Return the user-relevant subset of Org ITEM as a plist."
  (let (result)
    (dolist (mapping '((id . :id) (todo . :todo) (priority . :priority)
                       (title . :title) (scheduled . :scheduled)
                       (deadline . :deadline) (tags . :tags)
                       (outline . :outline)))
      (let ((value (cdr (assq (car mapping) item))))
        (when value
          (setq result (append result (list (cdr mapping) value))))))
    result))

(defun skill-org-id-markers (id files)
  "Return markers at every heading in FILES whose ID property equals ID.

The caller owns the returned markers and must release them."
  (skill-org-single-line id "ID")
  (let (matches)
    (dolist (file (skill-org-normalize-files files))
      (when (file-readable-p file)
        (with-current-buffer (find-file-noselect file)
          (save-excursion
            (org-with-wide-buffer
             (org-map-entries
              (lambda ()
                (when (equal (org-entry-get nil "ID" nil) id)
                  (push (point-marker) matches)))
              nil 'file))))))
    (nreverse matches)))

(defun skill-org-id-marker (id files)
  "Return a marker for the unique heading with ID across FILES.

The caller owns the marker and must release it.  Signal a structured
`skill-runtime-not-found' or `skill-runtime-ambiguous' failure otherwise."
  (let ((matches (skill-org-id-markers id files)))
    (unless (= (length matches) 1)
      (mapc (lambda (marker) (set-marker marker nil)) matches)
      (skill-runtime-signal
       (if matches 'skill-runtime-ambiguous 'skill-runtime-not-found)
       (format "Expected one managed Org entry with ID %s; found %d"
               id (length matches))
       :target-type 'org-id :target id))
    (car matches)))

(defun skill-org-validate-log-note (text)
  "Return validated non-empty multiline log-note TEXT.

Notes are preserved as-is apart from surrounding whitespace; links and
multiline content are never truncated."
  (unless (stringp text)
    (user-error "NOTE must be a string"))
  (let ((trimmed (string-trim text)))
    (when (string-empty-p trimmed)
      (user-error "NOTE must not be empty"))
    trimmed))

(defun skill-org--note-heading (&optional time)
  "Return the configured LOGBOOK note heading formatted at TIME."
  (let ((template (or (cdr (assq 'note org-log-note-headings)) "%t"))
        (time (or time (current-time))))
    (org-replace-escapes
     template
     (list (cons "%u" (user-login-name))
           (cons "%U" (or user-full-name ""))
           (cons "%t" (format-time-string
                       (org-time-stamp-format 'long 'inactive) time))
           (cons "%T" (format-time-string
                       (org-time-stamp-format 'long nil) time))
           (cons "%d" (format-time-string
                       (org-time-stamp-format nil 'inactive) time))
           (cons "%D" (format-time-string
                       (org-time-stamp-format nil nil) time))))))

(defcustom skill-org-log-note-fill-column 72
  "Column used to wrap inserted LOGBOOK note lines.
Long unbreakable tokens such as URLs are left intact."
  :type 'positive-integer
  :group 'org)

(defun skill-org--note-heading-regexp ()
  "Return a regexp matching the configured LOGBOOK note heading prefix."
  (let ((template (or (cdr (assq 'note org-log-note-headings)) "%t")))
    (concat "\\`"
            (replace-regexp-in-string
             " +" " +"
             (org-replace-escapes
              (regexp-quote template)
              (list (cons "%t" org-ts-regexp-inactive)
                    (cons "%T" org-ts-regexp)
                    (cons "%d" org-ts-regexp-inactive)
                    (cons "%D" org-ts-regexp)
                    (cons "%u" ".*?")
                    (cons "%U" ".*?")))))))

(defun skill-org--note-timestamp-from-heading (heading)
  "Return the timestamp string embedded in HEADING, or nil."
  (when (or (string-match org-ts-regexp-inactive heading)
            (string-match org-ts-regexp heading))
    (match-string 0 heading)))

(defun skill-org--fill-log-note (text)
  "Wrap prose in TEXT to `skill-org-log-note-fill-column'."
  (with-temp-buffer
    (text-mode)
    (setq-local fill-column skill-org-log-note-fill-column)
    (insert text)
    (fill-region (point-min) (point-max))
    (buffer-string)))

(defun skill-org-add-note (text &optional prefix)
  "Append a timestamped LOGBOOK note to the current entry.

TEXT is validated with `skill-org-validate-log-note' and wrapped to
`skill-org-log-note-fill-column'.  PREFIX, when non-nil, is placed on
the note header line after the Org line break (for example
\"[AI:omp] [analysis]\").  Return the displayed timestamp string."
  (setq text (skill-org-validate-log-note text))
  (setq text (skill-org--fill-log-note text))
  (let* ((time (current-time))
         (heading (skill-org--note-heading time))
         (marker (and (stringp prefix) (string-trim prefix)))
         (marker (and marker (not (string-empty-p marker)) marker))
         (org-log-into-drawer t))
    (goto-char (org-log-beginning t))
    (insert "- " heading " \\\\"
            (if marker (concat " " marker) "")
            "\n  "
            (replace-regexp-in-string
             "\n" "\n  " (skill-org-drawer-content text))
            "\n")
    (or (skill-org--note-timestamp-from-heading heading) heading)))

(defun skill-org-log-notes ()
  "Return notes from the current entry's LOGBOOK drawer in chronological order.

Each item is a plist with :timestamp (header timestamp string) and :text
(unindented note body).  Uses `org-element' items and `org-log-note-headings'
for the heading format; state and clock log lines are excluded."
  (when-let* ((drawer (skill-org-entry-drawer "LOGBOOK"))
              (heading-regexp (skill-org--note-heading-regexp)))
    (let (notes)
      (org-element-map drawer 'item
        (lambda (item)
          (let ((begin (org-element-property :begin item))
                (contents-begin (org-element-property :contents-begin item))
                (contents-end (org-element-property :contents-end item)))
            (when (and begin contents-begin contents-end)
              (let* ((indent (save-excursion
                               (goto-char contents-begin)
                               (current-column)))
                     (raw (buffer-substring-no-properties
                           contents-begin contents-end))
                     (lines (split-string raw "\n"))
                     (header (car lines))
                     (body (cdr lines))
                     (timestamp (and (string-match heading-regexp header)
                                     (skill-org--note-timestamp-from-heading
                                      header))))
                (when timestamp
                  (let* ((tail (string-trim
                                (substring header (match-end 0))))
                         (marker
                          (cond
                           ((string-empty-p tail) nil)
                           ((string-prefix-p "\\\\" tail)
                            (let ((value (string-trim (substring tail 2))))
                              (unless (string-empty-p value) value)))
                           (t tail)))
                         (text
                          (string-trim
                           (mapconcat
                            (lambda (line)
                              (if (and (> indent 0)
                                       (string-prefix-p
                                        (make-string indent ?\s) line))
                                  (substring line indent)
                                line))
                            body "\n")))
                         (ai
                          (and marker
                               (string-match-p
                                "\\`\\[AI:[^]]+\\]" marker))))
                    (push
                     (list :timestamp timestamp
                           :text text
                           :marker marker
                           :ai (and ai t))
                     notes))))))))
      (sort (nreverse notes)
            (lambda (left right)
              (time-less-p
               (org-time-string-to-time (plist-get left :timestamp))
               (org-time-string-to-time (plist-get right :timestamp))))))))

(defun skill-org-flagging-note (&optional decode)
  "Read THEFLAGGINGNOTE, returning its stored value unless DECODE is non-nil.
With DECODE, restore newlines and return nil for blank notes."
  (let ((note (org-entry-get nil "THEFLAGGINGNOTE")))
    (if decode
        (when (org-string-nw-p note)
          (string-replace "\\n" "\n" (string-trim note)))
      note)))

(defun skill-org-set-flagging-note (text)
  "Set the current entry's flagging note to single-line TEXT and add FLAGGED."
  (unless (and (stringp text) (not (string-empty-p (string-trim text))))
    (user-error "Flagging note must be a non-empty string"))
  (let ((encoded (string-replace "\n" "\\n" (string-trim text))))
    (org-entry-put nil "THEFLAGGINGNOTE" encoded)
    (org-toggle-tag "FLAGGED" 'on))
  (skill-org-flagging-note))

(defun skill-org-clear-flagging-note ()
  "Remove the current entry's flagging note and FLAGGED tag."
  (org-entry-delete nil "THEFLAGGINGNOTE")
  (when (member "FLAGGED" (org-get-tags nil t))
    (org-toggle-tag "FLAGGED" 'off))
  t)

(defun skill-org-refresh-agenda ()
  "Refresh every open Org agenda buffer without raising refresh errors."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (and (derived-mode-p 'org-agenda-mode)
                 (fboundp 'org-agenda-redo))
        (ignore-errors (org-agenda-redo))))))

(provide 'skill-org)

;;; skill-org.el ends here
