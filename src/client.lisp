(in-package #:notecards.client)

(defstruct (remote-client (:constructor %make-remote-client)) url notefile agent)

(defun read-bearer-token-file (path)
  (let ((fd (handler-case
                (sb-posix:open path (logior sb-posix:o-rdonly sb-posix:o-nofollow sb-posix:o-nonblock))
              (sb-posix:syscall-error (e)
                (unless (= sb-posix:enoent (sb-posix:syscall-errno e))
                  (notecards.core::invalid "remote" "Cannot open bearer token file ~A (symlinks are not allowed): ~A" path e))))))
    (when fd
      (unwind-protect
           (let* ((stat (sb-posix:fstat fd)) (mode (sb-posix:stat-mode stat)))
             (unless (and (sb-posix:s-isreg mode) (= (sb-posix:stat-uid stat) (sb-posix:geteuid))
                          (zerop (logand mode #o077)))
               (notecards.core::invalid "remote" "Bearer token file ~A must be a regular file owned by the effective user with no group or other permissions" path))
             (with-open-stream (in (sb-sys:make-fd-stream fd :input t :external-format :utf-8 :auto-close nil))
               (setf fd nil)
               (string-trim '(#\Space #\Tab #\Return #\Newline) (uiop:slurp-stream-string in))))
        (when fd (sb-posix:close fd))))))

(defun load-bearer-token ()
  (let ((token (or (read-bearer-token-file (or (uiop:getenvp "NOTECARDS_TOKEN_FILE")
                                               (merge-pathnames ".config/notecards/token" (user-homedir-pathname))))
                   (uiop:getenvp "NOTECARDS_WRITE_TOKEN"))))
    (when (and token (not (cl-ppcre:scan "\\A[A-Za-z0-9._~+/-]+=*\\z" token)))
      (notecards.core::invalid "remote" "Invalid NoteCards bearer token"))
    token))

(defun make-remote-client (&key url notefile agent)
  (let ((base (string-right-trim "/" (or url (uiop:getenvp "NOTECARDS_URL") "http://127.0.0.1:7071")))
        (id (or notefile (uiop:getenvp "NOTECARDS_NOTEFILE")))
        (actor (or agent (uiop:getenvp "NOTECARDS_AGENT"))))
    (unless (cl-ppcre:scan "(?i)\\Ahttps?://(?:[a-z0-9.-]+|\\[[a-f0-9:]+\\])(?::[0-9]+)?\\z" base)
      (notecards.core::invalid "remote" "Expected an HTTP(S) origin for NOTECARDS_URL"))
    (when (and id (not (valid-notefile-id-p id))) (notecards.core::invalid "remote" "Invalid NoteFile ID"))
    (when (and actor (not (cl-ppcre:scan "\\A[A-Za-z0-9][A-Za-z0-9_.@/-]{0,63}\\z" actor)))
      (notecards.core::invalid "remote" "Invalid NoteCards agent name"))
    (%make-remote-client :url base :notefile id :agent actor)))

(defun url-component (text)
  (with-output-to-string (out)
    (loop for byte across (notecards.core::utf8 text)
          for c = (code-char byte)
          do (if (or (<= 48 byte 57) (<= 65 byte 90) (<= 97 byte 122) (find c "-_.~"))
                 (write-char c out) (format out "%~2,'0X" byte)))))

(defun with-query (path params)
  (format nil "~A~@[?~{~A~^&~}~]" path
          (loop for (key . val) in params when val collect
            (format nil "~A=~A" key (url-component (if (eq val t) "true" (princ-to-string val)))))))

(defun remote-path (client endpoint &key notefile)
  (let ((id (or notefile (remote-client-notefile client))))
    (if id (format nil "/api/v1/notefiles/~A~@[~A~]" id (and endpoint (concatenate 'string "/" endpoint)))
        (format nil "/api/v1/~A" (or endpoint "notefile")))))

(defun remote-request (client method path &key query data raw stream allow-failure protocol-version
                                                (authenticate (or (not (eq method :get))
                                                                  (equal path "/api/v1/auth/verify")
                                                                  (and (uiop:string-suffix-p path "/export")
                                                                       (equal "bundle" (cdr (assoc "format" query :test #'equal)))))))
  (let ((url (concatenate 'string (remote-client-url client) (with-query path query)))
        (content (when data (if (stringp data) data (com.inuoe.jzon:stringify data)))))
    (labels ((send (token retry)
               (handler-case
                   (multiple-value-bind (body status headers)
                       (dex:request url :method method :max-redirects 0 :connect-timeout 5 :read-timeout 60
                                    :proxy nil :force-string (not stream) :want-stream stream
                                    :use-connection-pool nil :keep-alive nil
                                    :headers (append (list (cons "Accept" (if stream "application/octet-stream" "application/json")))
                                                     (when data '(("Content-Type" . "application/json; charset=utf-8")))
                                                     (when token (list (cons "Authorization" (concatenate 'string "Bearer " token))))
                                                     (when protocol-version (list (cons "MCP-Protocol-Version" protocol-version)))
                                                     (when (remote-client-agent client)
                                                       (list (cons "X-NoteCards-Agent" (remote-client-agent client)))))
                                    :content content)
                     (values (if (or stream raw (= status 202)) body (com.inuoe.jzon:parse body)) status headers))
                 (dexador.error:http-request-failed (e)
                   (let* ((status (dexador.error:response-status e)) (body (dexador.error:response-body e))
                          (bearer (when (and retry (= status 401))
                                    (unwind-protect (load-bearer-token)
                                      (when (streamp body) (close body))))))
                     (cond (bearer (send bearer nil))
                           (allow-failure (values body status))
                           (t (when (and (streamp body) (open-stream-p body)) (close body))
                              (notecards.core::invalid "remote" "HTTP ~D: ~A" status
                                (or
                                 ;; mallet:suppress no-ignore-errors -- jzon signals type-error, arithmetic, and decoding errors alongside json-error; any unparseable error body falls back to generic failure
                                 (ignore-errors (notecards.ops::json-field (com.inuoe.jzon:parse body) "error"))
                                 "request failed")))))))))
      (send (when authenticate (load-bearer-token)) (not authenticate)))))

(defun read-mcp-line (input)
  ;; Count UTF-8 bytes while reading; drain an oversized line without retaining it.
  (let ((size 0) (limit (ash 1 20)) (seen nil))
    (let ((line (with-output-to-string (out)
                  (loop for c = (read-char input nil) while c do
                    (setf seen t)
                    (when (char= c #\Newline) (return))
                    (when (<= size limit)
                      (incf size (let ((n (char-code c)))
                                   (cond ((< n #x80) 1) ((< n #x800) 2) ((< n #x10000) 3) (t 4))))
                      (when (<= size limit) (write-char c out)))))))
      (values (when seen line) (> size limit)))))

(defun mcp-transport-error (request message)
  (flet ((reply (item)
           (multiple-value-bind (id present) (notecards.ops::json-field item "id")
             (when present (notecards.mcp::rpc-error (notecards.ops::json-null id) -32000 message)))))
    (if (notecards.cartulary::json-array-p request)
        (let ((replies (remove nil (map 'vector #'reply request))))
          (when (plusp (length replies)) replies))
        (reply request))))

(defun mcp-negotiated-version (request response)
  (labels ((batch (item) (if (notecards.cartulary::json-array-p item) item (vector item)))
           (field (obj name) (notecards.ops::json-field obj name)))
    (loop for item across (batch request) when (equal (field item "method") "initialize") do
      (loop for reply across (batch response) for version = (field (field reply "result") "protocolVersion")
            when (and (equal (field reply "id") (field item "id")) (stringp version)
                      (cl-ppcre:scan "\\A[0-9]{4}-[0-9]{2}-[0-9]{2}\\z" version)) do
              (return-from mcp-negotiated-version version)))))

(defun remote-mcp-stdio (client input output)
  (let ((version nil))
    (loop
      (multiple-value-bind (line too-long) (read-mcp-line input)
        (unless line (return))
        (let* ((request (unless too-long (handler-case (com.inuoe.jzon:parse line) (error () :parse-error))))
               (reply
                 (cond (too-long (notecards.mcp::rpc-error 'null -32700 "MCP input line exceeds 1 MiB"))
                       ((eq request :parse-error) (notecards.mcp::rpc-error 'null -32700 "Parse error"))
                       (t
                        (handler-case
                            (multiple-value-bind (body status)
                                (remote-request client :post "/mcp" :query (list (cons "notefile" (remote-client-notefile client)))
                                                :data line :raw t :allow-failure t :authenticate nil :protocol-version version)
                              (unless (= status 202)
                                (let ((response
                                        ;; mallet:suppress no-ignore-errors -- jzon signals type-error and arithmetic errors alongside json-error; any unparseable response falls back to transport error
                                        (ignore-errors (com.inuoe.jzon:parse body))))
                                  (cond ((or (notecards.ops::json-field response "jsonrpc")
                                             (notecards.cartulary::json-array-p response))
                                         (setf version (or (mcp-negotiated-version request response) version))
                                         response)
                                        (t (mcp-transport-error request (format nil "HTTP ~D: ~A" status
                                                           (notecards.ops::json-field response "error" "request failed"))))))))
                          (error (e) (mcp-transport-error request (format nil "NoteCards unreachable: ~A" e))))))))
          (when reply
            (write-line (com.inuoe.jzon:stringify reply) output)
            (finish-output output))))))
  0)

(defun dr-mirror-directory (id)
  (let ((custom (uiop:getenvp "NOTECARDS_DR_MIRROR_DIR")))
    (cond (custom (uiop:ensure-directory-pathname custom))
          ((valid-notefile-id-p id)
           (merge-pathnames (format nil ".local/share/notecards/dr-mirror/~A/" id) (user-homedir-pathname)))
          (t (notecards.core::invalid "mirror" "Specify --notefile (or NOTECARDS_NOTEFILE) or NOTECARDS_DR_MIRROR_DIR")))))

(defun mirror-metadata (dir)
  (let* ((path (merge-pathnames ".dr-mirror.json" dir))
         (mode (notecards.serve::lstat-mode path)))
    (unless (and mode (sb-posix:s-isreg mode)) (notecards.core::invalid "mirror" "Directory is not a NoteCards DR mirror"))
    (let ((m (com.inuoe.jzon:parse (notecards.core::read-utf8 path))))
      (unless (and (every (lambda (key) (stringp (notecards.ops::json-field m key)))
                          '("mirror_of" "notefile" "synced_at" "git_head"))
                   (equal (manifest-id (load-notefile-manifest dir)) (notecards.ops::json-field m "notefile")))
        (notecards.core::invalid "mirror" "Invalid DR mirror metadata"))
      m)))

(defun freeze-markdown (root)
  (dolist (rel (uiop:split-string (notecards.serve::git-command root "ls-files" "-z") :separator (string (code-char 0))))
    (when (or (uiop:string-suffix-p rel ".md") (uiop:string-suffix-p rel ".yaml"))
      (let* ((path (notecards.core::safe-writer-path root rel)) (mode (notecards.serve::lstat-mode path)))
        (when (and mode (sb-posix:s-isreg mode)) (sb-posix:chmod path #o444))))))

;; Linux renameat2 keeps a usable copy at DEST throughout a refresh. The
;; staging directory is deliberately on the same filesystem as DEST.
(sb-alien:define-alien-routine ("renameat2" %renameat2) sb-alien:int
  (old-dirfd sb-alien:int) (old sb-alien:c-string)
  (new-dirfd sb-alien:int) (new sb-alien:c-string) (flags sb-alien:unsigned-int))

(defun publish-mirror (stage dest existing-p)
  (unless (zerop (%renameat2 -100 (notecards.serve::directory-entry-name stage)
                             -100 (notecards.serve::directory-entry-name dest)
                             (if existing-p 2 1))) ; RENAME_EXCHANGE / RENAME_NOREPLACE
    (notecards.core::invalid "mirror" "Cannot atomically publish mirror to ~A (errno ~D)" dest (sb-alien:get-errno))))

(defun mirror-notefile (client destination)
  (let* ((id (remote-client-notefile client))
         (dest (uiop:ensure-directory-pathname
                (uiop:ensure-absolute-pathname (or destination (dr-mirror-directory id)) (uiop:getcwd))))
         (parent (uiop:pathname-parent-directory-pathname dest)))
    (unless id (notecards.core::invalid "mirror" "mirror requires --notefile or NOTECARDS_NOTEFILE"))
    (when (equal parent dest) (notecards.core::invalid "mirror" "Invalid mirror destination"))
    (ensure-directories-exist parent)
    (let* ((stage (merge-pathnames (format nil ".nc-mirror-~A/" (make-uuid-v7)) parent))
           (repo (merge-pathnames "repo/" stage)) (bundle (merge-pathnames "snapshot.bundle" stage)))
      (sb-posix:mkdir (notecards.serve::directory-entry-name stage) #o700)
      (unwind-protect
           (progn
             (multiple-value-bind (body status headers)
                 (remote-request client :get (remote-path client "export") :query '(("format" . "bundle")) :stream t)
               (unwind-protect
                    (progn
                      (unless (and (= status 200) (streamp body)
                                   (string-equal "application/octet-stream" (gethash "content-type" headers)))
                        (notecards.core::invalid "mirror" "Expected an application/octet-stream bundle with HTTP 200 (got HTTP ~D, Content-Type ~A)"
                                                 status (gethash "content-type" headers)))
                      (with-open-file (out bundle :direction :output :element-type '(unsigned-byte 8) :if-exists :error)
                        (let ((buffer (make-array 65536 :element-type '(unsigned-byte 8))))
                          (loop for n = (read-sequence buffer body) while (plusp n) do (write-sequence buffer out :end n)))))
                 (when (streamp body) (close body))))
             (notecards.serve::git-command stage "init" "--bare" "--initial-branch=verify")
             (notecards.serve::git-command stage "bundle" "verify" (namestring bundle))
             (notecards.serve::git-command stage "-c" "core.hooksPath=/dev/null" "clone" "--no-local" "--" (namestring bundle) (namestring repo))
             (flet ((git-ref-p (ref)
                      (handler-case (notecards.serve::git-command repo "show-ref" "--verify" ref)
                        (uiop:subprocess-error () nil))))
               (cond ((git-ref-p "refs/heads/main")
                      (notecards.serve::git-command repo "checkout" "main"))
                     ((git-ref-p "refs/remotes/origin/main")
                      (notecards.serve::git-command repo "checkout" "-b" "main" "refs/remotes/origin/main"))))
             (notecards.serve::git-command repo "remote" "remove" "origin")
             (notecards.serve::checked-manifest repo id)
             ;; A bad snapshot must not displace a known-good emergency copy.
             (let ((notecards.core::*state-directory* stage)) (notecards.core::require-index repo))
             (let ((metadata (notecards.ops::json-object
                              "mirror_of" (remote-client-url client) "notefile" id
                              "synced_at" (local-time:format-timestring nil (local-time:now) :timezone local-time:+utc-zone+)
                              "git_head" (notecards.serve::git-head repo))))
               (write-file-atomic (merge-pathnames ".dr-mirror.json" repo) (com.inuoe.jzon:stringify metadata))
               (sb-posix:chmod (merge-pathnames ".dr-mirror.json" repo) #o444)
               (freeze-markdown repo)
               ;; Serialize publication of concurrent syncs, then recheck that
               ;; the destination still belongs to the same service and ID.
               (let ((lock (sb-posix:open parent sb-posix:o-rdonly)))
                 (unwind-protect
                      (progn
                        (notecards.core::lock-exclusive lock parent)
                        (let ((existing (notecards.serve::lstat-mode (notecards.serve::directory-entry-name dest))))
                          (when existing
                            (unless (sb-posix:s-isdir existing) (notecards.core::invalid "mirror" "Unsafe mirror destination"))
                            (let ((old (mirror-metadata dest)))
                              (unless (and (equal id (notecards.ops::json-field old "notefile"))
                                           (equal (remote-client-url client) (notecards.ops::json-field old "mirror_of")))
                                (notecards.core::invalid "mirror" "Destination belongs to a different NoteFile or server"))))
                          (publish-mirror repo dest existing)
                          (notecards.core::require-index dest)))
                   (sb-posix:close lock)))
               metadata))
        (uiop:delete-directory-tree stage :validate t :if-does-not-exist :ignore)))))
