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

(defconst skill-org-api-version 1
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

(defun skill-org-drawer-text (name)
  "Return current entry drawer NAME's text, or nil when the drawer is absent."
  (when-let* ((drawer (skill-org-entry-drawer name)))
    (let ((begin (org-element-property :contents-begin drawer))
          (end (org-element-property :contents-end drawer)))
      (when (and begin end)
        (string-trim-right (buffer-substring-no-properties begin end))))))

(defun skill-org-insert-drawer (name content)
  "Insert Org drawer NAME containing CONTENT at point."
  (when (and content (not (string-empty-p content)))
    (insert (format ":%s:\n%s\n:END:\n"
                    name (skill-org-drawer-content content)))))

(defun skill-org-replace-drawer-content (name content)
  "Replace current entry drawer NAME with safe CONTENT using Org boundaries."
  (let ((drawer (skill-org-entry-drawer name)))
    (if drawer
        (let ((begin (or (org-element-property :contents-begin drawer)
                         (save-excursion
                           (goto-char (org-element-property :begin drawer))
                           (forward-line 1)
                           (point)))))
          (delete-region begin (or (org-element-property :contents-end drawer) begin))
          (goto-char begin)
          (when (and content (not (string-empty-p content)))
            (insert (skill-org-drawer-content content) "\n")))
      (org-back-to-heading t)
      (org-end-of-meta-data t)
      (insert (format ":%s:\n%s:END:\n" name
                      (if (and content (not (string-empty-p content)))
                          (concat (skill-org-drawer-content content) "\n")
                        ""))))))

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

(defun skill-org-find-id (id files)
  "Move to the unique heading with ID in FILES without creating an ID."
  (let ((marker (skill-org-id-marker id files)))
    (unwind-protect
        (progn
          (set-buffer (marker-buffer marker))
          (widen)
          (goto-char marker)
          (org-back-to-heading t))
      (set-marker marker nil))))

(defun skill-org-validate-tags (tags)
  "Return validated Org TAGS."
  (unless (or (null tags)
              (and (proper-list-p tags)
                   (seq-every-p
                    (lambda (tag)
                      (and (stringp tag)
                           (string-match-p "\\`[^[:space:]:]+\\'" tag)))
                    tags)))
    (user-error "TAGS must contain valid Org tag strings"))
  tags)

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

(defun skill-org-normalize-timestamp (text &optional inactive)
  "Return TEXT parsed as an Org timestamp string.

When INACTIVE is non-nil, return an inactive timestamp like
\"[2026-07-03 Fri 15:00]\".  Otherwise return an active timestamp like
\"<2026-07-03 Fri 15:00>\"."
  (unless (and (stringp text) (not (string-empty-p text)))
    (user-error "TEXT must be a non-empty string"))
  (let* ((time (org-read-date nil t text))
         (open (if inactive "[" "<"))
         (close (if inactive "]" ">")))
    (concat open (format-time-string "%Y-%m-%d %a %H:%M" time) close)))

(defun skill-org--note-timestamp ()
  "Return the header timestamp used for a new LOGBOOK note."
  (format-time-string "[%Y-%m-%d %a %H:%M]"))

(defun skill-org-add-note (text &optional prefix)
  "Append a timestamped LOGBOOK note to the current entry.

TEXT is validated with `skill-org-validate-log-note'.  PREFIX, when
non-nil, is inserted at the start of the first note line.  Return the
displayed timestamp string used for the note header."
  (setq text (skill-org-validate-log-note text))
  (let ((timestamp (skill-org--note-timestamp))
        (org-log-into-drawer t))
    (goto-char (org-log-beginning t))
    (insert "- Note taken on " timestamp " \\\\\n  "
            (or prefix "")
            (replace-regexp-in-string
             "\n" "\n  " (skill-org-drawer-content text))
            "\n")
    timestamp))

(defun skill-org-log-notes ()
  "Return notes from the current entry's LOGBOOK drawer in chronological order.

Each item is a plist with :timestamp (header timestamp string) and :text
(unindented note body).  State and clock log lines are excluded."
  (when-let* ((drawer (skill-org-entry-drawer "LOGBOOK"))
              (begin (or (org-element-property :contents-begin drawer)
                         (org-element-property :begin drawer)))
              (end (or (org-element-property :contents-end drawer) begin)))
    (let* ((content (buffer-substring-no-properties begin end))
           (lines (split-string content "\n"))
           (notes nil)
           (current nil))
      (dolist (line lines)
        (cond
         ((string-match "^- Note taken on \\(\\[[^]]+\\]\\)" line)
          (when current
            (push (nreverse current) notes))
          (setq current
                (list (list :timestamp (match-string 1 line) :text nil))))
         ((and current (string-match-p "^- " line))
          (push (nreverse current) notes)
          (setq current nil))
         (current
          (push (if (string-prefix-p "  " line) (substring line 2) line)
                current))))
      (when current
        (push (nreverse current) notes))
      (sort
       (mapcar
        (lambda (chunks)
          (let ((head (car chunks)))
            (list :timestamp (plist-get head :timestamp)
                  :text (string-trim
                         (string-join
                          (mapcar (lambda (chunk) (or chunk ""))
                                  (cdr chunks))
                          "\n")))))
        (nreverse notes))
       (lambda (left right)
         (time-less-p
          (org-time-string-to-time (plist-get left :timestamp))
          (org-time-string-to-time (plist-get right :timestamp))))))))

(defun skill-org-note-at-or-after-p (note marker-timestamp)
  "Return non-nil when NOTE's timestamp is at or after MARKER-TIMESTAMP."
  (let ((note-time (org-time-string-to-time (plist-get note :timestamp)))
        (marker-time (org-time-string-to-time marker-timestamp)))
    (not (time-less-p note-time marker-time))))

(defun skill-org-flagging-note ()
  "Return the current entry's THEFLAGGINGNOTE value, or nil."
  (org-entry-get nil "THEFLAGGINGNOTE"))

(defun skill-org-set-flagging-note (text)
  "Set the current entry's flagging note to single-line TEXT and add FLAGGED."
  (unless (and (stringp text) (not (string-empty-p (string-trim text))))
    (user-error "Flagging note must be a non-empty string"))
  (let ((encoded (replace-regexp-in-string
                  "\n" "\\\\n" (string-trim text))))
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
