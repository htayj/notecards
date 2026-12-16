(in-package #:notecards.core)

;; Preserve YAML null vs false and nested mappings through the JSON cache.
(defun json-tree (v)
  (typecase v
    (cons (let ((obj (make-hash-table :test 'equal)))
            (dolist (pair v obj) (setf (gethash (car pair) obj) (json-tree (cdr pair))))))
    (string v) (vector (map 'vector #'json-tree v))
    ((eql :false) nil) ((eql :null) 'null) (otherwise v)))
(defun yaml-tree (v)
  (typecase v
    (hash-table (loop for key being the hash-keys of v using (hash-value val) collect (cons key (yaml-tree val))))
    (string v) (vector (map 'vector #'yaml-tree v))
    (null :false) ((eql null) :null) (otherwise v)))

(defun db-resolve-ref (db ref)
  (let ((key (local-handle ref)))
    (sqlite:execute-single db (if (uuid-like-p key) "SELECT uid FROM cards WHERE uid=?"
                                 "SELECT uid FROM slug_registry WHERE handle=? AND handle_kind!='retired'") key)))
(defun row-card (row)
  (when row
    (destructuring-bind (json body path sha) row
      (card-from-fields (yaml-tree (com.inuoe.jzon:parse json)) body path sha))))
(defun db-get-card (db ref)
  (let ((key (local-handle ref)))
    (row-card (first (sqlite:execute-to-list db
      "SELECT frontmatter_json,body_md,rel_path,sha256 FROM cards WHERE uid=? OR
       uid=(SELECT uid FROM slug_registry WHERE handle=? AND handle_kind!='retired')" key key)))))
(defun matches-filter (value filter)
  (or (null filter) (member value (if (listp filter) filter (uiop:split-string filter :separator ",")) :test #'equal)))
(defun card-matches-p (c kind genre status audience)
  (and (matches-filter (card-kind c) kind) (matches-filter (card-genre c) genre)
       (matches-filter (card-status c) status) (matches-filter (card-audience c) audience)))
(defun db-list-cards (db &key kind genre status audience)
  (loop for row in (sqlite:execute-to-list db "SELECT frontmatter_json,body_md,rel_path,sha256 FROM cards ORDER BY slug")
        for c = (row-card row) when (card-matches-p c kind genre status audience) collect c))
(defun db-list-fileboxes (db) (db-list-cards db :kind "filebox"))
(defun cards-by-edge (db where arg)
  (mapcar #'row-card (sqlite:execute-to-list db
    (concatenate 'string "SELECT frontmatter_json,body_md,rel_path,sha256 FROM cards WHERE uid IN
                            (SELECT source_uid FROM links WHERE " where ") ORDER BY slug") arg)))
(defun db-box-children (db ref)
  (cards-by-edge db "resolved_target_uid=? AND rel IN ('filed-in','parent-box')" (db-resolve-ref db ref)))
(defun db-cards-for-qid (db qid) (cards-by-edge db "target_kind='entity' AND target_ref=?" qid))
(defun db-find-orphans (db)
  (remove-if (lambda (c) (or (card-parents c) (and (equal "filebox" (card-kind c))
                                                   (member (card-slug c) +system-box-slugs+ :test #'equal))))
             (db-list-cards db)))
(defun link-rows (db where &rest args)
  (loop for (src rel kind target uid traversable) in
          (apply #'sqlite:execute-to-list db
            (concatenate 'string "SELECT source_uid,rel,target_kind,target_ref,resolved_target_uid,traversable FROM links "
                         where " ORDER BY source_uid,id") args)
        collect (list :source-uid src :rel rel :target-kind (if (equal kind "card") :card :entity)
                      :target-ref target :resolved-target-uid uid :traversable (= 1 traversable))))
(defun db-all-links (db) (link-rows db ""))
(defun db-links-from (db ref) (link-rows db "WHERE source_uid=?" (db-resolve-ref db ref)))
(defun db-links-to (db ref) (link-rows db "WHERE resolved_target_uid=? OR target_ref=?" (db-resolve-ref db ref) ref))
(defun db-all-bindings (db)
  (loop for (uid qid pred val kind) in (sqlite:execute-to-list db "SELECT * FROM bindings ORDER BY card_uid,rowid")
        collect (list :card-uid uid :binding (make-literal-binding :qid qid :predicate pred :value val :kind kind))))
(defun row-foreign (row)
  (when row (destructuring-bind (path sha title type body) row
              (make-foreign-doc :rel-path path :sha256 sha :title title :doc-type type :body-md body))))
(defun db-get-foreign-doc (db path)
  (row-foreign (first (sqlite:execute-to-list db "SELECT * FROM foreign_docs WHERE rel_path=?" path))))
(defun db-list-foreign-docs (db)
  (mapcar #'row-foreign (sqlite:execute-to-list db "SELECT * FROM foreign_docs ORDER BY rel_path")))
(defun db-put-online-cache (db qid predicate value-json status cluster-version &optional (checked-at (get-universal-time)))
  (sqlite:execute-non-query db "INSERT OR REPLACE INTO online_check_cache VALUES(?,?,?,?,?,?)"
                            qid predicate value-json status cluster-version checked-at))
(defun db-get-online-cache (db qid predicate)
  (let ((row (first (sqlite:execute-to-list db "SELECT * FROM online_check_cache WHERE qid=? AND predicate=?" qid predicate))))
    (when row (loop for k in '(:qid :predicate :value-json :status :cluster-version :checked-at) for v in row append (list k v)))))

(defun db-search-fts (db query &key genre about box include-foreign (limit 10) audience kind status)
  ;; Treat symptoms as literal tokens, never SQLite query syntax.
  (let* ((words (cl-ppcre:all-matches-as-strings "[^\\s\"]+" query))
         (match (format nil "~{\"~A\"~^ ~}" words))
         (children (when box (mapcar #'card-uid (db-box-children db box))))
         (hits nil))
    (unless (and (integerp limit) (>= limit 0)) (invalid "limit" "Invalid result limit"))
    (when words
      (loop for (score . row) in (sqlite:execute-to-list db
              "SELECT bm25(card_fts),c.frontmatter_json,c.body_md,c.rel_path,c.sha256
               FROM card_fts JOIN cards c ON c.uid=card_fts.uid WHERE card_fts MATCH ? ORDER BY c.uid" match)
            for c = (row-card row) for uid = (card-uid c)
            when (and c (card-matches-p c kind genre status audience)
                      (or (null about) (member about (card-about-qids c) :test #'equal))
                      (or (null box) (member uid children :test #'equal)))
              do (push (list :card c :score score) hits))
      (when (and include-foreign (not (or genre about box kind status audience)))
        (loop for (score . row) in (sqlite:execute-to-list db
                "SELECT bm25(foreign_fts),d.* FROM foreign_fts JOIN foreign_docs d
                 ON d.rel_path=foreign_fts.rel_path WHERE foreign_fts MATCH ? ORDER BY d.rel_path" match)
              do (push (list :foreign (row-foreign row) :score score) hits))))
    (let ((count (min limit (length hits))))
      (subseq (stable-sort (nreverse hits) #'< :key (lambda (hit) (getf hit :score))) 0 count))))

(defun notefile-marker-p (dir)
  (handler-case (progn (sb-posix:lstat (merge-pathnames ".notefile.yaml" dir)) t)
    (sb-posix:syscall-error (e)
      (unless (= (sb-posix:syscall-errno e) sb-posix:enoent) (error e)))))

(defun nested-notefile-path-p (root relative-path)
  (loop for dir = (uiop:pathname-directory-pathname (source-path root relative-path))
          then (uiop:pathname-parent-directory-pathname dir)
        until (equal dir root) thereis (notefile-marker-p dir)))

(defun markdown-paths (root)
  "Read only this NoteFile, without following symlinks or descending into nested NoteFiles."
  (let ((paths nil))
    (labels ((walk (prefix)
               (let ((dir (sb-posix:opendir (concatenate 'string (namestring root) prefix))))
                 (unwind-protect
                      (loop for entry = (sb-posix:readdir dir) until (sb-alien:null-alien entry)
                            for name = (sb-posix:dirent-name entry)
                            unless (member name '("." ".." ".git" ".notecards") :test #'equal) do
                              (let* ((path (concatenate 'string prefix name))
                                     (mode (sb-posix:stat-mode (sb-posix:lstat (concatenate 'string (namestring root) path)))))
                                (cond ((sb-posix:s-isdir mode)
                                       (let ((child (concatenate 'string path "/")))
                                         (unless (notefile-marker-p (source-path root child)) (walk child))))
                                      ((and (sb-posix:s-isreg mode) (uiop:string-suffix-p path ".md")) (push path paths)))))
                   (sb-posix:closedir dir)))))
      (walk ""))
    (sort paths #'string<)))
(defun source-path (root rel) (sb-ext:parse-native-namestring (concatenate 'string (namestring root) rel)))
(defun parse-foreign (path sha text)
  (multiple-value-bind (fields body)
      (handler-case (split-frontmatter text) (notecards-validation-error () (values nil text)))
    (let ((title (field fields "title")) (type (field fields "type")))
      (make-foreign-doc :rel-path path :sha256 sha :doc-type (and (stringp type) type) :body-md body
                        :title (or (and (stringp title) title)
                                   (cl-ppcre:register-groups-bind (h) ("(?m)^# +(.+)$" body) h) path)))))

(defun check-generation (cards)
  "Validate the complete candidate graph, not just paths modified on this branch."
  (let ((ids (make-hash-table :test 'equal)))
    (dolist (c cards)
      (validate-card-record c)
      (when (and (member (card-slug c) +system-box-slugs+ :test #'equal) (not (equal "filebox" (card-kind c))))
        (invalid "NC006" "Reserved FileBox: ~A" (card-slug c)))
      (dolist (key (list* (card-uid c) (card-slug c) (append (card-aliases c) (retired-handles c))))
        (when (gethash key ids) (invalid "NC006" "Duplicate UID or handle: ~A" key))
        (setf (gethash key ids) (if (member key (retired-handles c) :test #'equal) :retired c))))
    (dolist (c cards)
      (let ((seen nil))
        (dolist (ref (card-parents c))
          (let ((parent (gethash (local-handle ref) ids)))
            (unless (and (card-record-p parent) (equal "filebox" (card-kind parent)) (not (member parent seen)))
              (invalid "NC005" "Missing, duplicate or wrong-kind parent ~A of ~A" ref (card-slug c)))
            (push parent seen)))))
    (let ((cycles (detect-filebox-cycles cards)))
      (when cycles (error 'notecards-cycle-error :code "NC005" :detail cycles)))
    ids))

(defun store-card (db c)
  (let ((uid (card-uid c)))
    (sqlite:execute-non-query db "INSERT INTO cards VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)"
      uid (card-slug c) (card-rel-path c) (card-sha256 c) (card-kind c) (card-genre c) (card-title c)
      (card-audience c) (card-status c) (if (card-read-only-p c) 1 0)
      (com.inuoe.jzon:stringify (json-tree (card-fields c))) (card-body-md c) (card-word-count c))
    (sqlite:execute-non-query db "INSERT INTO card_fts VALUES(?,?,?,?,?)"
      uid (card-title c) (card-slug c) (card-symptom c) (card-body-md c))
    (flet ((register (key kind) (sqlite:execute-non-query db "INSERT INTO slug_registry VALUES(?,?,?)" key uid kind)))
      (register (card-slug c) "active")
      (dolist (key (card-aliases c)) (register key "alias"))
      (dolist (key (retired-handles c)) (register key "retired")))
    (dolist (b (card-bindings c))
      (sqlite:execute-non-query db "INSERT INTO bindings VALUES(?,?,?,?,?)"
        uid (binding-qid b) (binding-predicate b) (binding-value b) (binding-kind b)))))
(defun store-edges (db c ids)
  (flet ((edge (rel target entity)
           (let ((dest (unless entity (gethash (local-handle target) ids))))
             (sqlite:execute-non-query db "INSERT INTO links(source_uid,rel,target_kind,target_ref,resolved_target_uid,traversable)
                                          VALUES(?,?,?,?,?,?)"
               (card-uid c) rel (if entity "entity" "card") target (when (card-record-p dest) (card-uid dest))
               (if (equal rel "browser-contains") 0 1)))))
    (dolist (l (card-links c)) (edge (link-rel l) (link-target l) (eq :entity (link-target-kind l))))
    (dolist (p (card-parents c))
      (edge (if (equal "filebox" (card-kind c)) "parent-box" "filed-in") (format-nc-ref (local-handle p)) nil))))
(defun store-foreign (db f)
  (sqlite:execute-non-query db "INSERT INTO foreign_docs VALUES(?,?,?,?,?)"
    (foreign-rel-path f) (foreign-sha256 f) (foreign-title f) (foreign-doc-type f) (foreign-body-md f))
  (sqlite:execute-non-query db "INSERT INTO foreign_fts VALUES(?,?,?)" (foreign-rel-path f) (foreign-title f) (foreign-body-md f)))

(defun refresh-generation (db dir)
  ;; Delete all stale rows before inserting any replacements: UID-preserving
  ;; moves and swaps must not depend on directory enumeration order.
  (let ((old (make-hash-table :test 'equal)) (sources (make-hash-table :test 'equal))
        (changed nil) (removed nil) (deleted 0) (path nil))
    ;; Backfill exact source and recompute derived fields for pre-existing caches.
    (loop for (rel sha uid) in (sqlite:execute-to-list db "SELECT c.rel_path,CASE WHEN s.uid IS NOT NULL THEN c.sha256 END,c.uid
                                                          FROM cards c LEFT JOIN card_sources s ON s.uid=c.uid UNION ALL
                                                          SELECT rel_path,sha256,NULL FROM foreign_docs")
          do (setf (gethash rel old) (cons sha uid)))
    (handler-case
        (progn
          (let ((manifest (load-notefile-manifest dir)))
            (sqlite:execute-non-query db
              "INSERT INTO notefile_meta VALUES ('uid',?),('id',?),('root',?)
               ON CONFLICT(key) DO UPDATE SET value=excluded.value WHERE value!=excluded.value"
              (manifest-uid manifest) (manifest-id manifest) (sb-ext:native-namestring dir)))
          (dolist (rel (markdown-paths dir))
            (setf path rel)
            (let* ((bytes (alexandria:read-file-into-byte-vector (source-path dir rel)))
                   (sha (sha256-hex bytes)) (prev (gethash rel old)))
              (remhash rel old)
              (unless (equal sha (car prev))
                (when prev (push (cons rel (cdr prev)) removed))
                (let* ((box (uiop:string-prefix-p "boxes/" rel))
                       (card (or box (uiop:string-prefix-p "cards/" rel)))
                       (text (sb-ext:octets-to-string bytes :external-format
                               (if card :utf-8 '(:utf-8 :replacement #\REPLACEMENT_CHARACTER)))))
                  (push (if card
                            (let ((c (parse-card-string text :rel-path rel :sha256 sha)))
                              (unless (and (equal (pathname-name (source-path dir rel)) (card-slug c))
                                           (equal (card-kind c) (if box "filebox" "card")))
                                (invalid "NC006" "Wrong filename or directory: ~A" rel))
                              (setf (gethash (card-uid c) sources) text)
                              c)
                            (parse-foreign rel sha text)) changed)))))
          (setf path nil)
          (maphash (lambda (rel prev) (incf deleted) (push (cons rel (cdr prev)) removed)) old)
          (loop for (rel . uid) in removed do
            (if uid (progn (sqlite:execute-non-query db "DELETE FROM card_fts WHERE uid=?" uid)
                           (sqlite:execute-non-query db "DELETE FROM cards WHERE uid=?" uid))
                (progn (sqlite:execute-non-query db "DELETE FROM foreign_fts WHERE rel_path=?" rel)
                       (sqlite:execute-non-query db "DELETE FROM foreign_docs WHERE rel_path=?" rel))))
          (when (or (some #'cdr removed) (some #'card-record-p changed))
            (let* ((new (remove-if-not #'card-record-p changed)) (cards (append new (db-list-cards db)))
                   (ids (check-generation cards)))
              (dolist (c new)
                (store-card db c)
                (sqlite:execute-non-query db "INSERT INTO card_sources VALUES(?,?)"
                                          (card-uid c) (gethash (card-uid c) sources)))
              ;; Even unchanged sources may now resolve to a different destination.
              (sqlite:execute-non-query db "DELETE FROM links")
              (dolist (c cards) (store-edges db c ids))))
          (dolist (item changed) (when (foreign-doc-p item) (store-foreign db item)))
          (list :cards (sqlite:execute-single db "SELECT count(*) FROM cards")
                :foreign (sqlite:execute-single db "SELECT count(*) FROM foreign_docs")
                :changed (length changed) :deleted deleted :errors nil))
      (error (e)
        (list :changed 0 :deleted 0 :errors (list (list :code (if (typep e 'notecards-error) (error-code e) "index")
                                  :message (princ-to-string e) :rel-path path)))))))

(defun index-notefile (root &key read-only-source)
  (declare (ignore read-only-source)) ; All indexing is source read-only.
  (with-cache-db (db root)
    (sqlite:execute-non-query db "BEGIN IMMEDIATE")
    (let ((committed nil))
      (unwind-protect
           (let ((summary (refresh-generation db (root-dir root))))
             (unless (getf summary :errors)
               (setf (getf summary :receipts-error) (sync-receipts-health db (root-dir root)))
               (sqlite:execute-non-query db "COMMIT") (setf committed t))
             summary)
        (unless committed (sqlite:execute-non-query db "ROLLBACK"))))))
(defun ensure-fresh-index (root &key read-only-source) (index-notefile root :read-only-source read-only-source))
