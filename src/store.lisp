(in-package #:notecards.core)

(defvar *state-directory* nil)

(defun cache-dir-for-root (root)
  (let* ((dir (root-dir root)) (uid (manifest-uid (load-notefile-manifest dir)))
         (tag (subseq (sha256-hex (namestring dir)) 0 16))
         (state (or *state-directory* (uiop:getenvp "NOTECARDS_STATE_DIR")))
         (xdg (uiop:getenvp "XDG_CACHE_HOME"))
         (base (cond (state
                      (unless (uiop:absolute-pathname-p state)
                        (invalid "cache" "NOTECARDS_STATE_DIR must be an absolute path"))
                      (uiop:ensure-directory-pathname state))
                     ((and xdg (uiop:absolute-pathname-p xdg)) (uiop:ensure-directory-pathname xdg))
                     (t (merge-pathnames ".cache/" (user-homedir-pathname)))))
         (cache (merge-pathnames (format nil "notecards/~A-~A/" uid tag) base)))
    ;; Check before mkdir, including existing symlinks in the cache prefix.
    (loop for ancestor = cache then (uiop:pathname-parent-directory-pathname ancestor)
          for actual = (probe-file ancestor) when actual do
            (when (uiop:subpathp actual dir) (invalid "cache" "Cache would be inside NoteFile: ~A" cache))
            (return))
    cache))
(defun cache-db-path-for-root (root) (merge-pathnames "cache.sqlite" (cache-dir-for-root root)))
(defun write-lock-path-for-root (root) (merge-pathnames "write.lock" (cache-dir-for-root root)))

(defun ensure-cache-schema (db)
  (unless (= 3 (sqlite:execute-single db "PRAGMA user_version"))
    (sqlite:execute-non-query db "BEGIN IMMEDIATE")
    (let ((done nil))
      (unwind-protect
           (progn
             (unless (= 3 (sqlite:execute-single db "PRAGMA user_version"))
               (initialize-cache-schema db)
               (sqlite:execute-non-query db "PRAGMA user_version=3"))
             (sqlite:execute-non-query db "COMMIT")
             (setf done t))
        (unless done (sqlite:execute-non-query db "ROLLBACK"))))))

(defun initialize-cache-schema (db)
  ;; Invalidate foreign indexes from the previous column layout. Preserve all
  ;; legacy receipts until they can be included in a durable receipt snapshot.
  (sqlite:execute-non-query db "DROP TABLE IF EXISTS foreign_fts")
  (sqlite:execute-non-query db "DROP TABLE IF EXISTS foreign_docs")
  (dolist (ddl
            '("CREATE TABLE IF NOT EXISTS notefile_meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)"
              "CREATE TABLE IF NOT EXISTS cards(
                 uid TEXT PRIMARY KEY,slug TEXT UNIQUE NOT NULL,rel_path TEXT UNIQUE NOT NULL,
                 sha256 TEXT NOT NULL,kind TEXT,genre TEXT,title TEXT,audience TEXT,status TEXT,
                 read_only INTEGER,frontmatter_json TEXT NOT NULL,body_md TEXT NOT NULL,word_count INTEGER)"
              "CREATE TABLE IF NOT EXISTS slug_registry(
                 handle TEXT PRIMARY KEY,uid TEXT REFERENCES cards ON DELETE CASCADE,
                 handle_kind TEXT NOT NULL CHECK(handle_kind IN ('active','alias','retired')))"
              "CREATE TABLE IF NOT EXISTS card_sources(
                 uid TEXT PRIMARY KEY REFERENCES cards ON DELETE CASCADE,raw TEXT NOT NULL)"
              "CREATE VIRTUAL TABLE IF NOT EXISTS card_fts USING fts5(
                 uid UNINDEXED,title,slug,symptom,body_md,tokenize='porter unicode61')"
              "CREATE TABLE IF NOT EXISTS links(
                 id INTEGER PRIMARY KEY,source_uid TEXT REFERENCES cards ON DELETE CASCADE,rel TEXT,
                 target_kind TEXT CHECK(target_kind IN ('card','entity')),target_ref TEXT,
                 resolved_target_uid TEXT,traversable INTEGER DEFAULT 1)"
              "CREATE INDEX IF NOT EXISTS links_source ON links(source_uid)"
              "CREATE INDEX IF NOT EXISTS links_target ON links(resolved_target_uid)"
              "CREATE INDEX IF NOT EXISTS links_ref ON links(target_ref)"
              "CREATE TABLE IF NOT EXISTS bindings(
                 card_uid TEXT REFERENCES cards ON DELETE CASCADE,qid TEXT,predicate TEXT,bound_value TEXT,kind TEXT)"
              "CREATE TABLE IF NOT EXISTS foreign_docs(
                 rel_path TEXT PRIMARY KEY,sha256 TEXT NOT NULL,title TEXT,doc_type TEXT,body_md TEXT)"
              "CREATE VIRTUAL TABLE IF NOT EXISTS foreign_fts USING fts5(
                 rel_path UNINDEXED,title,body_md,tokenize='porter unicode61')"
              "CREATE TABLE IF NOT EXISTS online_check_cache(
                 qid TEXT,predicate TEXT,value_json TEXT,status TEXT,cluster_version INTEGER,checked_at INTEGER,
                 PRIMARY KEY(qid,predicate))"
              "CREATE TABLE IF NOT EXISTS promotion_receipts(
                 op_id TEXT PRIMARY KEY, card_uid TEXT NOT NULL, card_slug TEXT NOT NULL,
                 git_rev TEXT NOT NULL, cluster_id TEXT NOT NULL, cluster_version INTEGER,
                 fact_id TEXT, justification_id TEXT, actor TEXT, disposition TEXT,
                 status TEXT CHECK(status IN ('pending','committed','superseded','failed')),
                 created_at TEXT, updated_at TEXT, detail_json TEXT)"
              "CREATE INDEX IF NOT EXISTS promotion_receipts_card ON promotion_receipts(card_uid,status)"))
    (sqlite:execute-non-query db ddl)))

(defparameter +receipt-columns+
  '(:op-id :card-uid :card-slug :git-rev :cluster-id :cluster-version :fact-id
    :justification-id :actor :disposition :status :created-at :updated-at :detail-json))

(defun receipt-column-name (key)
  (substitute #\_ #\- (string-downcase (symbol-name key))))

(defun load-receipt-rows (root)
  (let* ((path (merge-pathnames "receipts.yaml" root))
         (fd (handler-case (sb-posix:open path (logior sb-posix:o-rdonly sb-posix:o-nofollow sb-posix:o-nonblock))
               (sb-posix:syscall-error (e)
                 (unless (= sb-posix:enoent (sb-posix:syscall-errno e)) (error e))))))
    (when fd
      (unwind-protect
           (progn
             (unless (sb-posix:s-isreg (sb-posix:stat-mode (sb-posix:fstat fd)))
               (invalid "receipts" "receipts.yaml must be a regular file"))
             (with-open-stream (in (sb-sys:make-fd-stream fd :input t :external-format :utf-8 :auto-close nil))
               (setf fd nil)
               (let* ((data (parse-yaml-document (uiop:slurp-stream-string in)))
                      (rows (field data "receipts"))
                      (keys (mapcar #'receipt-column-name +receipt-columns+))
                      (seen (make-hash-table :test 'equal)))
                 (unless (and (= (length data) 1) (vectorp rows) (not (stringp rows)))
                   (invalid "receipts" "Expected a receipts sequence in receipts.yaml"))
                 (values
                  (loop for row across rows for i from 1 collect
                    (progn
                      (check-item-fields row keys)
                      (let* ((values (mapcar (lambda (k) (let ((v (field row k))) (unless (eq v :null) v))) keys))
                             (id (first values)) (detail (car (last values))))
                        (unless (and (uuid-like-p id) (not (gethash id seen)) (uuid-like-p (second values))
                                     (valid-slug-p (third values)) (nonblank-p (fourth values)) (valid-cluster-p (fifth values))
                                     (or (null (sixth values)) (typep (sixth values) '(integer 0)))
                                     (every (lambda (v) (or (null v) (stringp v))) (nthcdr 6 values))
                                     (member (nth 10 values) '("pending" "committed" "superseded" "failed") :test #'equal)
                                     (stringp (nth 11 values)) (stringp (nth 12 values))
                                     (or (null detail)
                                         (hash-table-p
                                          ;; mallet:suppress no-ignore-errors -- jzon signals type-error and arithmetic errors alongside json-error; any unparseable detail_json is invalid
                                          (ignore-errors (com.inuoe.jzon:parse detail)))))
                          (invalid "receipts" "Invalid or duplicate receipt at row ~D" i))
                        (setf (gethash id seen) t)
                        values)))
                  t))))
        (when fd (sb-posix:close fd))))))

(defun mark-durable-receipts (db)
  (sqlite:execute-non-query db "INSERT OR IGNORE INTO notefile_meta VALUES ('durable_receipts','1')"))

(defun sync-promotion-receipts (db root)
  (multiple-value-bind (rows found) (load-receipt-rows root)
    (let ((durable (sqlite:execute-single db "SELECT value FROM notefile_meta WHERE key='durable_receipts'")))
      (when (and durable (not found))
        (invalid "receipts" "receipts.yaml missing; restore from Git or reset explicitly"))
      (when found
        (when durable
          (let ((ids (make-hash-table :test 'equal)))
            (dolist (row rows) (setf (gethash (first row) ids) t))
            (dolist (row (sqlite:execute-to-list db "SELECT op_id FROM promotion_receipts WHERE status='pending'"))
              (unless (gethash (first row) ids)
                (invalid "receipts" "receipts.yaml omits pending receipt ~A; restore from Git or reset explicitly" (first row))))))
        (mark-durable-receipts db)
        (unless (equal rows (sqlite:execute-to-list db "SELECT * FROM promotion_receipts ORDER BY created_at,op_id"))
          (sqlite:execute-non-query db "DELETE FROM promotion_receipts")
          (dolist (row rows)
            (apply #'sqlite:execute-non-query db "INSERT INTO promotion_receipts VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)" row)))))))

(defun sync-receipts-health (db root)
  ;; Isolate rewrites of the derived receipts table from the card generation.
  ;; On failure retain the last good receipts and commit a health diagnostic.
  (sqlite:execute-non-query db "SAVEPOINT receipt_sync")
  (let ((failure (handler-case (progn (sync-promotion-receipts db root) nil)
                   (error (e)
                     (sqlite:execute-non-query db "ROLLBACK TO receipt_sync")
                     (format nil "receipts.yaml: ~A" e)))))
    (sqlite:execute-non-query db "RELEASE receipt_sync")
    (if failure
        (sqlite:execute-non-query db "INSERT OR REPLACE INTO notefile_meta VALUES ('receipts_error',?)" failure)
        (sqlite:execute-non-query db "DELETE FROM notefile_meta WHERE key='receipts_error'"))
    failure))

(defun receipts-health-error (db)
  (sqlite:execute-single db "SELECT value FROM notefile_meta WHERE key='receipts_error'"))

(defun require-healthy-receipts (db)
  (let ((failure (receipts-health-error db)))
    (when failure (invalid "receipts" "~A" failure))))

(defun receipt-time ()
  (local-time:format-timestring nil (local-time:now) :timezone local-time:+utc-zone+))

(defun db-put-promotion-receipt (db &key op-id card-uid card-slug git-rev cluster-id cluster-version
                                     fact-id justification-id actor disposition (status "pending") detail-json)
  (let ((now (receipt-time)))
    (sqlite:execute-non-query db "INSERT INTO promotion_receipts VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)"
                              op-id card-uid card-slug git-rev cluster-id cluster-version fact-id
                              justification-id actor disposition status now now detail-json))
  op-id)

(defun db-list-promotion-receipts (db &key card-uid status op-id)
  (loop for row in (sqlite:execute-to-list db
                     "SELECT * FROM promotion_receipts WHERE (? IS NULL OR card_uid=?)
                      AND (? IS NULL OR status=?) AND (? IS NULL OR op_id=?) ORDER BY created_at,op_id"
                     card-uid card-uid status status op-id op-id)
        collect (loop for key in +receipt-columns+
                      for value in row append (list key value))))

(defun db-update-promotion-receipt (db op-id &key status cluster-version fact-id justification-id disposition detail-json)
  (sqlite:execute-non-query db
    "UPDATE promotion_receipts SET status=COALESCE(?,status),cluster_version=COALESCE(?,cluster_version),
     fact_id=COALESCE(?,fact_id),justification_id=COALESCE(?,justification_id),
     disposition=COALESCE(?,disposition),detail_json=COALESCE(?,detail_json),updated_at=? WHERE op_id=?"
    status cluster-version fact-id justification-id disposition detail-json (receipt-time) op-id))

(defun ensure-private-cache-dir (path)
  (let* ((dir (uiop:pathname-directory-pathname path))
         (native (string-right-trim "/" (sb-ext:native-namestring dir))))
    (ensure-directories-exist (uiop:pathname-parent-directory-pathname dir))
    (handler-case (sb-posix:mkdir native #o700)
      (sb-posix:syscall-error (e)
        (unless (= sb-posix:eexist (sb-posix:syscall-errno e)) (error e))))
    ;; Do not chmod through a symlink or change another user's directory.
    (let ((fd (sb-posix:open native (logior sb-posix:o-rdonly sb-posix:o-nofollow))))
      (unwind-protect
           (let ((stat (sb-posix:fstat fd)))
             (unless (and (sb-posix:s-isdir (sb-posix:stat-mode stat))
                          (= (sb-posix:stat-uid stat) (sb-posix:geteuid)))
               (invalid "cache" "Unsafe cache directory ~A" dir))
             (unless (= #o700 (logand #o7777 (sb-posix:stat-mode stat)))
               (sb-posix:fchmod fd #o700)))
        (sb-posix:close fd))))
  path)

(defun checked-cache-path (root)
  (let ((path (cache-db-path-for-root root)))
    (dolist (suffix '("" "-wal" "-shm" "-journal"))
      (let ((file (concatenate 'string (sb-ext:native-namestring path) suffix)))
        (handler-case
            (let ((stat (sb-posix:lstat file)))
              (unless (and (sb-posix:s-isreg (sb-posix:stat-mode stat)) (= 1 (sb-posix:stat-nlink stat)))
                (invalid "cache" "Unsafe cache file ~A" file)))
          (sb-posix:syscall-error (e) (unless (= sb-posix:enoent (sb-posix:syscall-errno e)) (error e))))))
    (ensure-private-cache-dir path)))

(defun call-with-cache-db (root fn)
  (let* ((path (checked-cache-path root))
         (db (sqlite:connect (sb-ext:native-namestring path))))
    (unwind-protect
         (progn
           (dolist (sql '("PRAGMA busy_timeout=5000" "PRAGMA journal_mode=WAL"
                          "PRAGMA synchronous=FULL" "PRAGMA foreign_keys=ON"))
             (sqlite:execute-single db sql))
           (ensure-cache-schema db)
           (funcall fn db))
      (sqlite:disconnect db))))
(defmacro with-cache-db ((db root) &body body)
  `(call-with-cache-db ,root (lambda (,db) ,@body)))
