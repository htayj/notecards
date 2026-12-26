(in-package #:notecards.core)

;; Linux flock locks the open file description, serializing threads as well as
;; processes; closing the descriptor also releases on exceptional exit.
(sb-alien:define-alien-routine ("flock" %flock) sb-alien:int
  (fd sb-alien:int) (operation sb-alien:int))
(defun lock-exclusive (fd path)
  (loop until (zerop (%flock fd 2))
        unless (= sb-posix:eintr (sb-alien:get-errno))
          do (invalid "lock" "Cannot lock ~A" path)))

(defvar *workspace-write-observer* nil)
(defvar *workspace-written-paths* nil)

(defun note-workspace-write (relative-path)
  (when *workspace-write-observer*
    (pushnew relative-path *workspace-written-paths* :test #'equal)))

(defun dr-mirror-p (root)
  (handler-case (progn (sb-posix:lstat (merge-pathnames ".dr-mirror.json" root)) t)
    (sb-posix:syscall-error (e)
      (unless (= sb-posix:enoent (sb-posix:syscall-errno e)) (error e)))))

(defun ensure-workspace-writable (dir)
  (when (dr-mirror-p dir)
    (error 'notecards-read-only-error :code "read-only"
           :detail "Refusing to mutate read-only DR mirror; write to NOTECARDS_URL instead")))

(defun call-with-workspace-lock (root fn)
  (let* ((dir (root-dir root)) (root-fd (sb-posix:open dir sb-posix:o-rdonly)))
    (unwind-protect
         (progn
           ;; Acquire the inode lock first, independent of HOME, XDG, or path aliases.
           (lock-exclusive root-fd dir)
           (ensure-workspace-writable dir)
           (let* ((path (ensure-private-cache-dir (write-lock-path-for-root dir)))
                  (fd (sb-posix:open path (logior sb-posix:o-creat sb-posix:o-rdwr sb-posix:o-nofollow) #o600)))
             (unwind-protect
                  (progn
                    (lock-exclusive fd path)
                    (let ((*workspace-written-paths* nil) (completed nil))
                      (unwind-protect
                           (multiple-value-prog1 (funcall fn) (setf completed t))
                        (when (and *workspace-write-observer* *workspace-written-paths*)
                          (funcall *workspace-write-observer* dir (nreverse *workspace-written-paths*)
                                   (not completed))))))
               (sb-posix:close fd))))
      (sb-posix:close root-fd))))
(defmacro with-workspace-lock ((root) &body body)
  `(call-with-workspace-lock ,root (lambda () ,@body)))

(defun conflict (detail) (error 'notecards-conflict-error :code "conflict" :detail detail))
(defun check-digest (path expected)
  (let ((actual (and (probe-file path) (sha256-file-hex path))))
    (unless (and actual (equal expected actual)) (conflict actual))))
(defun target-mode (path)
  (handler-case
      (let ((mode (sb-posix:stat-mode (sb-posix:lstat path))))
        (unless (sb-posix:s-isreg mode) (invalid "path" "Not a regular file: ~A" path))
        (logand #o7777 mode))
    (sb-posix:syscall-error (e)
      (if (= sb-posix:enoent (sb-posix:syscall-errno e)) #o644 (error e)))))

(defun write-file-atomic (path text &key no-replace expected-sha256)
  (let* ((target (ensure-directories-exist path)) (dir (uiop:pathname-directory-pathname target))
         (mode (if no-replace #o644 (target-mode target)))
         (temp (merge-pathnames (format nil ".nc-~A.tmp" (make-uuid-v7)) dir))
         (fd (sb-posix:open temp (logior sb-posix:o-creat sb-posix:o-excl sb-posix:o-wronly) #o600)))
    (unwind-protect
         (progn
           (let ((out (sb-sys:make-fd-stream fd :output t :element-type '(unsigned-byte 8) :auto-close nil)))
             (setf fd nil)
             (with-open-stream (stream out)
               (write-sequence (utf8 text) stream) (finish-output stream)
               (sb-posix:fchmod (sb-sys:fd-stream-fd stream) mode)
               (sb-posix:fsync (sb-sys:fd-stream-fd stream))))
           (when expected-sha256 (check-digest target expected-sha256))
           (if no-replace
               ;; link(2) publishes the fsynced inode iff target does not exist.
               (handler-case (progn (sb-posix:link temp target) (sb-posix:unlink temp))
                 (sb-posix:syscall-error (e)
                   (if (= sb-posix:eexist (sb-posix:syscall-errno e)) (conflict (namestring target)) (error e))))
               (sb-posix:rename temp target))
           (setf temp nil)
           (let ((parent (sb-posix:open dir sb-posix:o-rdonly)))
             (unwind-protect (sb-posix:fsync parent) (sb-posix:close parent)))
           target)
      (when fd (sb-posix:close fd))
      (when temp (handler-case (sb-posix:unlink temp) (sb-posix:syscall-error () nil))))))

(defun save-promotion-receipts (db root)
  (let ((path (merge-pathnames "receipts.yaml" root)))
    (write-file-atomic path
     (serialize-yaml-document
      (list (cons "receipts"
                  (map 'vector (lambda (row)
                                 (loop for key in +receipt-columns+
                                       collect (cons (receipt-column-name key) (getf row key))))
                       (db-list-promotion-receipts db))))))
    (note-workspace-write "receipts.yaml")))

(defmacro with-receipt-checkpoint ((db root) &body body)
  ;; Caller holds the workspace lock. Publish the authoritative snapshot before
  ;; committing the derivative SQL changes, and before the next upstream write.
  `(sqlite:with-transaction ,db
     (multiple-value-prog1 (progn ,@body)
       (save-promotion-receipts ,db (root-dir ,root))
       (mark-durable-receipts ,db))))

(defun require-index (root)
  (let ((failure (first (getf (index-notefile root) :errors))))
    (when failure (invalid (getf failure :code) "~A" (getf failure :message)))))
(defun require-card (db ref)
  (or (db-get-card db ref) (error 'notecards-not-found-error :code "not-found" :detail ref)))
(defun new-card-path (c)
  (format nil "~A/~A.md"
          (cond ((equal "filebox" (card-kind c)) "boxes")
                ((card-genre c) (format nil "cards/~As" (card-genre c))) (t "cards/drafts"))
          (card-slug c)))
(defun safe-writer-path (dir rel)
  ;; Only internally generated or freshly scanned paths. Refuse symlinked
  ;; ancestors even when a directory has not yet been populated.
  (let ((path (source-path dir rel)))
    (loop for parent = (uiop:pathname-directory-pathname path) then (uiop:pathname-parent-directory-pathname parent)
          until (equal parent dir) do
            (unless (and (uiop:subpathp parent dir) (or (not (probe-file parent)) (equal parent (truename parent))))
              (invalid "path" "Unsafe NoteFile path ~A" path)))
    path))
(defun card-local-refs (card)
  (append (card-parents card)
          (loop for link in (card-links card) when (eq :card (link-target-kind link)) collect (link-target link))
          (extract-inline-links (card-body-md card))))

(defun resolving-handles (card)
  (when card (list* (card-uid card) (card-slug card) (card-aliases card))))

(defun publish-card (dir db c previous)
  (let* ((path (safe-writer-path dir (if previous (card-rel-path previous) (new-card-path c))))
         (others (if previous (remove (card-uid previous) (db-list-cards db) :test #'equal :key #'card-uid)
                     (db-list-cards db)))
         (ids (check-generation (cons c others)))
         (removed (set-difference (resolving-handles previous) (resolving-handles c) :test #'equal)))
    (dolist (ref (card-local-refs c))
      (unless (card-record-p (gethash (local-handle ref) ids))
        (invalid "NC006" "Missing target ~A on ~A" ref (card-slug c))))
    ;; Only an inbound link to a removed handle can newly break in an untouched card.
    (when removed
      (dolist (source others)
        (dolist (ref (card-local-refs source))
          (when (member (local-handle ref) removed :test #'equal)
            (invalid "NC006" "Removing target ~A would break a link on ~A" ref (card-slug source))))))
    (let ((text (serialize-card-record c)))
      (parse-card-string text) ; never publish an unreadable generation
      (write-file-atomic path text :no-replace (null previous) :expected-sha256 (and previous (card-sha256 previous)))
      (note-workspace-write (if previous (card-rel-path previous) (new-card-path c))))
    (require-index dir)
    (require-card db (card-uid c))))

(defun create-card! (root &rest args &key card title slug (kind "card") filed-in box &allow-other-keys)
  (let ((dir (root-dir root)))
    (with-workspace-lock (dir)
      (require-index dir)
      (with-cache-db (db dir)
        (let* ((record (or card (apply #'make-card-record :slug (or slug (slugify-title (or title "")))
                                        (alexandria:remove-from-plist args :slug :box :card))))
               (default-box (and (null card) (equal kind "card") (null filed-in)
                                 (not (member :filed-in args)) (db-get-card db "to-be-filed") "to-be-filed")))
          (when (or box default-box)
            (if (equal "filebox" (card-kind record)) (setf (card-parent-boxes record) (list box))
                (setf (card-filed-in record) (list (or box default-box)))))
          (validate-card-record record)
          (publish-card dir db record nil))))))

(defun modify-card (root ref expected force fn)
  (let ((dir (root-dir root)))
    (with-workspace-lock (dir)
      (require-index dir)
      (with-cache-db (db dir)
        (let* ((old (require-card db ref)) (path (safe-writer-path dir (card-rel-path old)))
               (current (parse-card-file path :rel-path (card-rel-path old))))
          (unless (and (equal (card-sha256 old) (card-sha256 current))
                       (or (not expected) (equal expected (card-sha256 current))))
            (conflict (card-sha256 current)))
          (when (and (not force) (or (card-read-only-p current) (equal "human" (card-audience current))))
            (error 'notecards-read-only-error :code "read-only" :detail (card-slug current)))
          (let ((new (funcall fn current db)))
            (unless (and (equal (card-uid old) (card-uid new)) (equal (card-slug old) (card-slug new))
                         (equal (card-kind old) (card-kind new)))
              (invalid "NC006" "Cannot change UID, slug or kind in update"))
            (publish-card dir db new old)))))))

(defun update-card! (root ref &rest changes &key expected-sha256 force-override card &allow-other-keys)
  (unless (nonblank-p expected-sha256) (invalid "expected-sha256" "Missing required expected SHA-256"))
  (modify-card root ref expected-sha256 force-override
    (lambda (old db)
      (declare (ignore db))
      (let ((new (or card old)))
        (loop for (key value) on changes by #'cddr do
          (case key
            ((:card :expected-sha256 :force-override))
            (:title (setf (card-title new) value)) (:body-md (setf (card-body-md new) value))
            (:status (setf (card-status new) value)) (:audience (setf (card-audience new) value))
            (:read-only-p (setf (card-read-only-p new) value)) (:genre (setf (card-genre new) value))
            (:symptom (setf (card-symptom new) value)) (:severity (setf (card-severity new) value))
            (:verification (setf (card-verification new) value)) (:preconditions (setf (card-preconditions new) value))
            (:decided-at (setf (card-decided-at new) value)) (:occurred-at (setf (card-occurred-at new) value))
            (:resolved-p (setf (card-resolved-p new) value)) (:alternatives-rejected (setf (card-alternatives-rejected new) value))
            (:aliases (setf (card-aliases new) value)) (:author-agent (setf (card-author-agent new) value))
            (:filed-in (setf (card-filed-in new) value)) (:parent-boxes (setf (card-parent-boxes new) value))
            (:links (setf (card-links new) value)) (:bindings (setf (card-bindings new) value))
            (otherwise (invalid "validation" "Unsupported update field ~A" key))))
        new))))

(defun link-card! (root source rel target &key remove expected-sha256 force-override)
  (modify-card root source expected-sha256 force-override
    (lambda (c db)
      (declare (ignore db))
      (let ((existing (find-if (lambda (l) (and (equal rel (link-rel l)) (equal target (link-target l)))) (card-links c))))
        (cond (remove
               (unless existing (error 'notecards-not-found-error :code "not-found" :detail target))
               (setf (card-links c) (remove existing (card-links c))))
              (existing (invalid "NC006" "Duplicate link ~A" target))
              (t (setf (card-links c) (append (card-links c) (list (make-card-link :rel rel :target target))))))) c)))

(defun change-filing (root child parent remove expected force)
  (modify-card root child expected force
    (lambda (c db)
      (let* ((box (require-card db parent)) (parents (card-parents c))
             (existing (find (card-uid box) parents :test #'equal :key (lambda (p) (db-resolve-ref db p)))))
        (unless (equal "filebox" (card-kind box)) (invalid "NC005" "Not a FileBox: ~A" parent))
        (when (and remove (not existing))
          (error 'notecards-not-found-error :code "not-found" :detail parent))
        (when (and existing (not remove)) (invalid "NC005" "Duplicate filing: ~A" parent))
        (let ((new (if remove (remove existing parents :test #'equal) (append parents (list (card-slug box))))))
          (if (equal "filebox" (card-kind c)) (setf (card-parent-boxes c) new) (setf (card-filed-in c) new)))) c)))
(defun file-card! (root child parent &key expected-sha256 force-override)
  (change-filing root child parent nil expected-sha256 force-override))
(defun unfile-card! (root child parent &key expected-sha256 force-override)
  (change-filing root child parent t expected-sha256 force-override))

(defun extract-section-diff (path section &key genre)
  "Return an addition-only unified diff and proposed draft; do no file I/O except reading PATH."
  (let* ((text (read-utf8 path)) (title (trim-space (cl-ppcre:regex-replace "^## +" section "")))
         (start nil) (end nil))
    (map-prose-lines
     (lambda (line pos)
       (when (and (not end) (matches "^#{1,2} +" line))
         (cond (start (setf end pos))
               ((equal (trim-space line) (format nil "## ~A" title))
                (setf start (min (length text) (+ pos (length line) 1))))))) text)
    (unless start (error 'notecards-not-found-error :code "section" :detail section))
    (let* ((body (subseq text start end))
           (card (validate-card-record (make-card-record :title title :genre genre :slug (slugify-title title)
                                                         :body-md (if (uiop:string-suffix-p body (string #\Newline)) body
                                                                      (concatenate 'string body (string #\Newline))))))
           (content (serialize-card-record card)))
      (setf (card-rel-path card) (new-card-path card))
      (values (with-output-to-string (out)
                (format out "--- /dev/null~%+++ b/~A~%@@ -0,0 +1,~D @@~%" (card-rel-path card) (count #\Newline content))
                (with-input-from-string (in content)
                  (loop for line = (read-line in nil) while line do (format out "+~A~%" line)))) card))))
