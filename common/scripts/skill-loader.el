;;; skill-loader.el --- Load matching support code for self-loading facades -*- lexical-binding: t; -*-

;;; Commentary:
;; `require'/`featurep' alone cannot establish that an already loaded library
;; implements the contract needed by a freshly loaded facade.  Verify the exact
;; file path, modification time, size, and API marker, reloading whenever any of
;; them changed while skipping redundant reloads of unchanged files.  Never
;; unload features or reset session state to refresh code.

;;; Code:

(defvar skill-loader--loaded-libraries (make-hash-table :test #'eq)
  "Map each API marker symbol to the last verified loaded file stamp.")

(defvar skill-loader--loaded-files (make-hash-table :test #'equal)
  "Map canonical file paths loaded via `skill-loader-load-file' to file stamps.")

(defvar skill-loader-force-reload nil
  "When non-nil, bypass mtime/size caching and always reload from disk.")

(defun skill-loader--file-stamp (file)
  "Return a canonical stamp plist for readable FILE, or nil when unavailable."
  (let* ((truename (file-truename (expand-file-name file)))
         (attributes (file-attributes truename)))
    (when attributes
      (list :file truename
            :mtime (file-attribute-modification-time attributes)
            :size (file-attribute-size attributes)))))

(defun skill-loader--stamp-equal-p (left right)
  "Return non-nil when file stamps LEFT and RIGHT describe the same file state."
  (and left right
       (equal (plist-get left :file) (plist-get right :file))
       (eql (plist-get left :size) (plist-get right :size))
       (time-equal-p (plist-get left :mtime) (plist-get right :mtime))))

(defun skill-loader-load-file (file)
  "Load FILE unless its canonical path, mtime, and size are unchanged.
Return non-nil when FILE was freshly loaded, or nil when satisfied from cache."
  (let* ((stamp (skill-loader--file-stamp file))
         (key (plist-get stamp :file))
         (cached (and key (gethash key skill-loader--loaded-files))))
    (if (and (not skill-loader-force-reload)
             (skill-loader--stamp-equal-p cached stamp))
        nil
      (when key
        (remhash key skill-loader--loaded-files))
      (load file nil t t)
      (when-let* ((fresh (skill-loader--file-stamp file)))
        (puthash (plist-get fresh :file) fresh skill-loader--loaded-files))
      t)))

(defun skill-loader-load (file api-symbol minimum)
  "Load exact source FILE and require API-SYMBOL to be at least MINIMUM.
Skip reloading when FILE matches the last verified path, mtime, and size for
API-SYMBOL and the current marker still satisfies MINIMUM.  When reloading,
clear the marker first so an old file cannot inherit a newer library's marker.
Native `load', `defvar' and `defcustom' retain existing session configuration."
  (let* ((stamp (skill-loader--file-stamp file))
         (cached (gethash api-symbol skill-loader--loaded-libraries))
         (cached-version (plist-get cached :version)))
    (unless (and (not skill-loader-force-reload)
                 (skill-loader--stamp-equal-p cached stamp)
                 (boundp api-symbol)
                 (integerp cached-version)
                 (eql (symbol-value api-symbol) cached-version)
                 (>= cached-version minimum))
      (remhash api-symbol skill-loader--loaded-libraries)
      (set api-symbol nil)
      (load file nil t t)
      (let ((actual (and (boundp api-symbol) (symbol-value api-symbol))))
        (unless (and (integerp actual) (>= actual minimum))
          (error "Incompatible shared library %s: %S must be at least %d, got %S"
                 file api-symbol minimum actual))
        (when-let* ((fresh (skill-loader--file-stamp file)))
          (puthash api-symbol
                   (append fresh (list :version actual))
                   skill-loader--loaded-libraries))))))

(provide 'skill-loader)

;;; skill-loader.el ends here
