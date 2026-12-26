(in-package #:notecards.serve)

(defstruct notefile-entry
  id root manifest error
  (export-lock (bordeaux-threads:make-lock "NoteFile bundle export")))
(defstruct notefile-registry
  data-dir state-dir default-id
  (lock (bordeaux-threads:make-lock "NoteFile registry"))
  (entries (make-hash-table :test 'equal)))

(defun lstat-mode (path)
  (handler-case (sb-posix:stat-mode (sb-posix:lstat path))
    (sb-posix:syscall-error (e)
      (unless (= sb-posix:enoent (sb-posix:syscall-errno e)) (error e)))))

(defun directory-entry-name (root)
  (string-right-trim "/" (sb-ext:native-namestring root)))

(defun real-directory-p (dir)
  (let ((mode (lstat-mode (directory-entry-name dir))))
    (and mode (sb-posix:s-isdir mode))))

(defun checked-manifest (dir &optional id)
  (let ((mode (lstat-mode (merge-pathnames ".notefile.yaml" dir))))
    (unless (and mode (sb-posix:s-isreg mode))
      (notecards.core::invalid "manifest" "Missing or unsafe manifest in ~A" dir)))
  (let ((manifest (load-notefile-manifest dir)))
    (when (and id (not (equal id (manifest-id manifest))))
      (notecards.core::invalid "manifest" "Directory and manifest NoteFile IDs differ in ~A" dir))
    manifest))

(defun registry-entries (registry)
  (bordeaux-threads:with-lock-held ((notefile-registry-lock registry))
    (sort (alexandria:hash-table-values (notefile-registry-entries registry))
          #'string< :key #'notefile-entry-id)))

(defun registry-default (registry)
  (or (notefile-registry-default-id registry)
      (let ((first (find-if #'notefile-entry-manifest (registry-entries registry))))
        (when first (notefile-entry-id first)))))

(defun registry-find (registry id)
  (bordeaux-threads:with-lock-held ((notefile-registry-lock registry))
    (gethash id (notefile-registry-entries registry))))

(defun check-registry-entry (registry entry)
  (when (notefile-entry-error entry)
    (notecards.core::invalid "manifest" "~A; repair the NoteFile and restart the server" (notefile-entry-error entry)))
  (let ((registered (notefile-entry-manifest entry)) (dir (notefile-entry-root entry)))
    (unless (and (real-directory-p dir) (equal dir (truename dir)))
      (notecards.core::invalid "manifest" "NoteFile directory moved: ~A" dir))
    (let ((current (checked-manifest dir (and (notefile-registry-data-dir registry) (manifest-id registered)))))
      (unless (and (equal (manifest-id current) (manifest-id registered))
                   (equal (manifest-uid current) (manifest-uid registered)))
        (notecards.core::invalid "manifest" "NoteFile identity changed; restart the server"))
      current)))

(defun open-registry (root data-dir default-id state-dir)
  (when (or (and root data-dir) (not (or root data-dir)))
    (notecards.core::invalid "serve" "Specify one of --root or --data-dir"))
  (when (and default-id (not (valid-notefile-id-p default-id)))
    (notecards.core::invalid "serve" "Invalid default NoteFile ID"))
  (let* ((state (when state-dir (uiop:ensure-directory-pathname state-dir)))
         (data (when data-dir (uiop:ensure-directory-pathname (uiop:ensure-absolute-pathname data-dir (uiop:getcwd)))))
         (registry (make-notefile-registry :data-dir data :state-dir state :default-id default-id)))
    (when (and state (not (uiop:absolute-pathname-p state)))
      (notecards.core::invalid "serve" "State directory must be absolute"))
    (when (and data (not (real-directory-p data)))
      (notecards.core::invalid "serve" "Data directory must exist and must not be a symlink"))
    (when data (setf data (truename data) (notefile-registry-data-dir registry) data))
    (flet ((register (entry)
             (setf (gethash (notefile-entry-id entry) (notefile-registry-entries registry)) entry)))
      (if root
          (let* ((dir (notecards.core::root-dir root)) (m (checked-manifest dir)) (id (manifest-id m)))
            (register (make-notefile-entry :id id :root dir :manifest m))
            (setf (notefile-registry-default-id registry) id))
          ;; Walk via directory entries, not wildcard pathnames, and never follow a child symlink.
          (let ((fd (sb-posix:opendir data)))
            (unwind-protect
                 (loop for entry = (sb-posix:readdir fd) until (sb-alien:null-alien entry)
                       for id = (sb-posix:dirent-name entry)
                       when (valid-notefile-id-p id) do
                         (let ((dir (merge-pathnames (concatenate 'string id "/") data)))
                           (handler-case
                               (when (and (real-directory-p dir) (notecards.core::notefile-marker-p dir))
                                 (register (make-notefile-entry :id id :root dir :manifest (checked-manifest dir id))))
                             (error (e)
                               (format *error-output* "~&notecards serve: warning: NoteFile ~A is unhealthy: ~A~%" id e)
                               (register (make-notefile-entry :id id :root dir :error (princ-to-string e)))))))
              (sb-posix:closedir fd)))))
    (when (and data default-id (not (registry-find registry default-id)))
      (format *error-output* "~&notecards serve: warning: default NoteFile ~A does not exist yet~%" default-id))
    registry))

(defun git-command (root &rest args)
  (uiop:run-program (list* "git" "-C" (namestring root) "-c"
                           (concatenate 'string "safe.directory=" (directory-entry-name root))
                           "--literal-pathspecs" args)
                    :output :string :error-output :string))

(defun git-head (root)
  (when (real-directory-p (merge-pathnames ".git/" root))
    (let ((out
            ;; mallet:suppress no-ignore-errors -- git may be absent on PATH or have an unborn HEAD; return nil on any failure
            (ignore-errors (git-command root "rev-parse" "--verify" "HEAD"))))
      (when out (notecards.core::trim-space (string-right-trim '(#\Newline) out))))))

(defun seed-notefile (dir id cluster clusters description author)
  (flet ((put (path text) (write-file-atomic (merge-pathnames path dir) text :no-replace t)))
    (put ".gitignore" (format nil ".nc-*.tmp~%"))
    (put ".notefile.yaml"
         (serialize-yaml-document `(("notefile_version" . 1) ("uid" . ,(make-uuid-v7)) ("id" . ,id)
                                    ("default_cluster" . ,cluster) ("allowed_clusters" . ,(coerce clusters 'vector))
                                    ,@(when description `(("description" . ,description))))))
    (loop for (slug title parents) in '(("contents" "Contents" nil) ("to-be-filed" "To Be Filed" ("contents"))) do
      (put (format nil "boxes/~A.md" slug)
           (serialize-card-record (make-card-record :kind "filebox" :slug slug :title title :parent-boxes parents
                                                    :status "active" :audience "shared"))))
    (when author
      (git-command dir "init" "-b" "main")
      (git-command dir "add" "--" ".")
      (git-command dir "-c" (concatenate 'string "user.name=" (car author))
                   "-c" (concatenate 'string "user.email=" (cdr author))
                   "-c" "commit.gpgsign=false" "-c" "core.hooksPath=/dev/null"
                   "commit" "-m" "notecards: seed NoteFile"))
    (notecards.core::require-index dir)
    (make-notefile-entry :id id :root dir :manifest (checked-manifest dir id))))

(defun registry-create (registry id cluster clusters description author)
  ;; The caller validates all wire fields before any filesystem work.
  (let* ((data (notefile-registry-data-dir registry))
         (dir (merge-pathnames (concatenate 'string id "/") data)))
    (bordeaux-threads:with-lock-held ((notefile-registry-lock registry))
      (unless (and (real-directory-p data) (equal data (truename data)))
        (notecards.core::conflict "NoteFile data directory moved"))
      (when (gethash id (notefile-registry-entries registry))
        (notecards.core::conflict "NoteFile already exists"))
      (handler-case (sb-posix:mkdir (directory-entry-name dir) #o700)
        (sb-posix:syscall-error (e)
          (if (= sb-posix:eexist (sb-posix:syscall-errno e))
              (notecards.core::conflict "NoteFile already exists or path is unsafe") (error e)))))
    (let ((entry nil))
      (unwind-protect
           (progn
             (setf entry (seed-notefile dir id cluster clusters description author))
             (bordeaux-threads:with-lock-held ((notefile-registry-lock registry))
               (setf (gethash id (notefile-registry-entries registry)) entry)))
        (unless entry (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))))
