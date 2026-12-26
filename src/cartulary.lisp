(in-package #:notecards.cartulary)

(defparameter *cartulary-url* "http://127.0.0.1:7070")
(defparameter *cartulary-timeout-seconds* 5)

(defstruct (cartulary-client (:conc-name client-))
  (base-url (or (uiop:getenvp "CARTULARY_URL") *cartulary-url*)) (timeout *cartulary-timeout-seconds*)
  ;; (method url decoded-json-arguments timeout) -> body, optional HTTP status.
  transport-fn)

(defun jobject (&rest pairs)
  (let ((object (make-hash-table :test 'equal)))
    (loop for (key value) on pairs by #'cddr do (setf (gethash key object) value))
    object))

(defun jfield (object key &optional default)
  (if (hash-table-p object) (gethash key object default) default))

(defun json-array-p (value) (and (vectorp value) (not (stringp value))))
(defun failure (detail &optional code)
  (list :ok nil :error detail :status :unknown :http-status code))

(defvar *request-agent* nil)

(defun http-transport (method url args timeout)
  (dex:request url :method method :connect-timeout timeout :read-timeout timeout
              :force-string t :max-redirects 0 :use-connection-pool nil :keep-alive nil
              :headers (append (when args '(("Content-Type" . "application/json; charset=utf-8")))
                               (when *request-agent* (list (cons "X-Cartulary-Agent" *request-agent*))))
              :content (when args (com.inuoe.jzon:stringify args))))

(defun request-json (client method path &optional args)
  (handler-case
      (let* ((client (or client (make-cartulary-client)))
             (url (concatenate 'string (string-right-trim "/" (client-base-url client)) path)))
        (multiple-value-bind (body status)
            (funcall (or (client-transport-fn client) #'http-transport) method url args
                     (client-timeout client))
          (cond ((and status (not (<= 200 status 299)))
                 (failure (format nil "HTTP ~D~@[ ~A~]" status
                                  (if (hash-table-p body) (com.inuoe.jzon:stringify body) body)) status))
                (t (handler-case
                       (let ((data (if (stringp body) (com.inuoe.jzon:parse body) body)))
                         (cond ((jfield data "error")
                                (let ((err (jfield data "error")))
                                  (failure (if (stringp err) err (com.inuoe.jzon:stringify err)) status)))
                               ((or (hash-table-p data) (json-array-p data))
                                (list :ok t :status :ok :data data))
                               (t (failure "Unexpected Cartulary JSON response" status))))
                     (error (e) (failure (princ-to-string e) status)))))))
    (dexador.error:http-request-failed (e)
      (failure (format nil "~A ~A" e (dexador.error:response-body e)) (dexador.error:response-status e)))
    (error (e) (failure (princ-to-string e)))))

(defun tool-request (client tool args)
  (request-json client :post (format nil "/api/tools/~A?mode=general" tool) args))

(defun cartulary-list-clusters (client)
  (let ((response (request-json client :get "/api/clusters")))
    ;; Cartulary 1.2 deployments expose only the equivalent read-only tool.
    (if (member (getf response :http-status) '(404 405))
        (tool-request client "list_clusters" (jobject)) response)))

(defun cartulary-resolve-entity (client cluster-or-qid &optional name include-tombstoned)
  (let ((args (if (hash-table-p cluster-or-qid) cluster-or-qid
                  (jobject "cluster" (if name cluster-or-qid (qid-cluster cluster-or-qid))
                           "name" (or name (qid-slug cluster-or-qid))))))
    (when include-tombstoned (setf (gethash "include_tombstoned" args) t))
    (tool-request client "resolve_entity" args)))

(defun cartulary-ask (client cluster-or-args &optional pattern)
  (tool-request client "ask" (if (hash-table-p cluster-or-args) cluster-or-args
                                 (jobject "cluster" cluster-or-args "pattern" pattern))))

(defun cartulary-query (client cluster-or-args &optional where)
  (tool-request client "query" (if (hash-table-p cluster-or-args) cluster-or-args
                                   (jobject "cluster" cluster-or-args "where" where))))

(defun cartulary-get-gaps (client cluster-or-args &optional target)
  (tool-request client "get_gaps" (cond ((hash-table-p cluster-or-args) cluster-or-args)
                                        (target (jobject "cluster" cluster-or-args "target" target))
                                        (t (jobject "cluster" cluster-or-args)))))

(defun cartulary-frontier (client cluster)
  (let ((result (tool-request client "get_frontier" (jobject "cluster" cluster))))
    (if (and (getf result :ok) (not (json-array-p (jfield (getf result :data) "stubs"))))
        (failure "Invalid frontier response") result)))

(defun feed-timestamp (value)
  (when (stringp value)
    ;; mallet:suppress no-ignore-errors -- local-time signals unexported invalid-time-specification alongside invalid-timestring
    (ignore-errors (local-time:parse-timestring value :allow-missing-elements nil))))

(defun cartulary-review-feed (client cluster &key since after-id (max-pages 1000) (limit 200))
  (let ((seen (make-hash-table :test 'equal)) (events nil) (cursor (feed-timestamp since)))
    (when after-id (setf (gethash after-id seen) t))
    (when (and since (not cursor)) (return-from cartulary-review-feed (failure "Invalid review feed cursor")))
    (loop repeat max-pages do
      (let* ((args (jobject "cluster" cluster "limit" limit))
             (result (progn (when since (setf (gethash "since" args) since))
                            (when after-id (setf (gethash "after_id" args) after-id))
                            (tool-request client "get_review_feed" args)))
             (data (getf result :data)) (page (jfield data "events"))
             (next (feed-timestamp (jfield data "next_since"))))
        (unless (getf result :ok) (return-from cartulary-review-feed result))
        (unless (and (json-array-p page) (<= (length page) limit)
                     (if (zerop (length page)) (member (jfield data "next_since") '(nil null :null)) next))
          (return-from cartulary-review-feed (failure "Invalid review feed page")))
        (let ((earliest nil) (last-ts nil) (last-id nil)
              (next-id (jfield data "next_after_id")))
          (loop for event across page for id = (jfield event "id") for ts = (feed-timestamp (jfield event "created_at")) do
            (unless (and (stringp id) (plusp (length id)) ts (or (not last-ts) (local-time:timestamp<= last-ts ts)))
              (return-from cartulary-review-feed (failure "Invalid review feed event")))
            (unless earliest (setf earliest ts))
            (setf last-ts ts last-id id)
            (unless (gethash id seen) (setf (gethash id seen) t) (push event events)))
          (when (and last-ts (not (local-time:timestamp= last-ts next)))
            (return-from cartulary-review-feed (failure "Invalid review feed page cursor")))
          (when (< (length page) limit)
            (return-from cartulary-review-feed (list :ok t :status :ok :events (nreverse events)
                                                    :next-since (if next (jfield data "next_since") since)
                                                    :next-after-id (if (stringp next-id) next-id after-id))))
          (cond ((and (stringp next-id) (equal next-id last-id))
                 (when (and cursor (or (local-time:timestamp< next cursor)
                                       (and (local-time:timestamp= next cursor) (equal after-id next-id))))
                   (return-from cartulary-review-feed (failure "Review feed cursor did not advance")))
                 (setf cursor next since (jfield data "next_since") after-id next-id))
                (t
                 (when (local-time:timestamp= earliest last-ts)
                   (return-from cartulary-review-feed (failure "review-feed timestamp tie overflow")))
                 (let ((overlap (local-time:timestamp- last-ts 1000000 :nsec local-time:+utc-zone+)))
                   (when (and cursor (not (local-time:timestamp< cursor overlap)))
                     (return-from cartulary-review-feed (failure "Review feed cursor did not advance")))
                   (setf cursor overlap after-id nil
                         since (local-time:format-timestring nil overlap :timezone local-time:+utc-zone+
                                :format '((:year 4) #\- (:month 2) #\- (:day 2) #\T
                                          (:hour 2) #\: (:min 2) #\: (:sec 2) #\. (:msec 3) #\Z)))))))))
    (failure "Review feed page limit reached")))

(defun cartulary-rename-events (client cluster &optional feed)
  (loop for event in (getf (or feed (cartulary-review-feed client cluster)) :events)
        for payload = (jfield event "payload")
        for old = (jfield payload "old_qid") for new = (jfield payload "new_qid")
        when (and (equal "rename_entity" (jfield payload "action"))
                  (valid-qid-p old) (valid-qid-p new)
                  (equal cluster (qid-cluster old)) (equal cluster (qid-cluster new)))
          collect (list :old-qid old :new-qid new :timestamp (jfield event "created_at"))))

(defun cluster-version (result cluster)
  (let* ((data (getf result :data)) (rows (if (json-array-p data) data (jfield data "clusters"))))
    (when (json-array-p rows)
      (jfield (find cluster rows :key (lambda (row) (or (jfield row "id") (jfield row "cluster")))
                                 :test #'equal) "version"))))

(defun facts-from (result)
  (let ((facts (jfield (getf result :data) "facts")))
    (when (and (getf result :ok) (json-array-p facts) (every #'hash-table-p facts)) facts)))

(defun cartulary-entity-facts (client qid)
  (unless (valid-qid-p qid) (return-from cartulary-entity-facts (failure "Invalid QID")))
  (let* ((cluster (qid-cluster qid))
         (out (cartulary-ask client cluster (jobject "subject" qid)))
         (outgoing (facts-from out)))
    (unless outgoing (return-from cartulary-entity-facts (failure (or (getf out :error) "Invalid fact response"))))
    (let* ((in (cartulary-ask client cluster (jobject "object" (jobject "entity" qid))))
           (incoming (facts-from in)))
      (unless incoming (return-from cartulary-entity-facts (failure (or (getf in :error) "Invalid fact response"))))
      (let ((version (cluster-version (cartulary-list-clusters client) cluster)))
        (list :ok t :status :ok :cluster-version version :outgoing (coerce outgoing 'list)
              :incoming (coerce incoming 'list))))))

(defun cartulary-get-entity-context (client qid)
  (unless (valid-qid-p qid) (return-from cartulary-get-entity-context (failure "Invalid QID")))
  (let* ((result (tool-request client "get_entity_context"
                               (jobject "cluster" (qid-cluster qid) "refs" (vector qid) "hops" 1
                                        "include_inferred" t "include_findings" t "resolve_aliases" t
                                        "max_facts_per_entity" 100)))
         (data (getf result :data)))
    (cond ((getf result :ok)
           (let* ((rows (jfield data "entities"))
                  (entry (and (json-array-p rows) (find qid rows :test #'equal :key (lambda (r) (jfield r "ref")))))
                  (facts (jfield entry "facts")) (resolved (or (jfield entry "qid") qid)))
             (if (and entry (json-array-p facts) (every #'hash-table-p facts))
                 (list* :cluster-version (jfield data "cluster_version")
                        :outgoing (remove-if-not (lambda (f) (equal resolved (jfield f "subject"))) (coerce facts 'list))
                        :incoming (remove-if-not (lambda (f) (equal resolved (jfield (jfield f "object") "entity"))) (coerce facts 'list))
                        :entity (jfield entry "entity") :truncated (jfield entry "truncated") result)
                 (failure "Invalid entity context response"))))
          ((or (eql 404 (getf result :http-status))
               (cl-ppcre:scan "(?i)unknown[-_ ]tool|tool[-_ ]not[-_ ]found" (or (getf result :error) "")))
           (let ((facts (cartulary-entity-facts client qid)) (entity (cartulary-resolve-entity client qid)))
             (list* :entity (getf entity :data) :fallback t facts)))
          (t result))))

(defun checked-agent-id (agent-id)
  (unless (or (not agent-id)
              (and (notecards.core::nonblank-p agent-id)
                   (every (lambda (c) (<= 32 (char-code c) 126)) agent-id)))
    (notecards.core::invalid "agent" "Agent must be a nonempty printable HTTP header value"))
  agent-id)

(defun cartulary-tell (client &key cluster source-ref facts entities expected-version on-conflict agent-id)
  (let ((*request-agent* (checked-agent-id agent-id))
        (args (jobject "cluster" cluster "source_ref" source-ref "facts" facts)))
    (loop for (key value) in `(("entities" ,entities) ("expected_version" ,expected-version)
                              ("on_conflict" ,on-conflict))
          when value do (setf (gethash key args) value))
    (tool-request client "tell" args)))

(defun cartulary-unjustify (client &key cluster justification-id reason idempotent agent-id)
  (let ((*request-agent* (checked-agent-id agent-id))
        (args (jobject "cluster" cluster "justification_id" justification-id "reason" reason)))
    (when idempotent (setf (gethash "idempotent" args) t))
    (let ((result (tool-request client "unjustify" args)))
      ;; Retry only a schema rejection that explicitly identifies the new field.
      (if (and idempotent (member (getf result :http-status) '(400 422))
               (search "idempotent" (or (getf result :error) "") :test #'char-equal))
          (progn (remhash "idempotent" args) (tool-request client "unjustify" args))
          result))))

(defun cartulary-explain (client cluster fact-id)
  (tool-request client "explain" (jobject "cluster" cluster "fact_id" fact-id)))

(defun literal-equal-p (bound live)
  (or (equal bound live)
      (and (stringp bound) (or (numberp live) (member live '(nil t)))
           (string= bound (com.inuoe.jzon:stringify live)))))

(defun cartulary-verify-binding (client binding &key (cluster-version nil version-supplied-p))
  (let* ((qid (binding-qid binding)) (predicate (binding-predicate binding))
         (cluster (and (valid-qid-p qid) (qid-cluster qid)))
         (result (if cluster (cartulary-ask client cluster (jobject "subject" qid "predicate" predicate))
                     (failure "Invalid QID")))
         (facts (facts-from result)) (values nil) (disputed nil) (uncertain nil) (retracted nil))
    (when facts
      (loop for fact across facts for status = (jfield fact "status")
            for object = (jfield fact "object") do
        (if (not (and (equal qid (jfield fact "subject")) (equal predicate (jfield fact "predicate"))))
            (setf uncertain t)
            (progn
              (cond ((equal status "disputed") (setf disputed t))
                    ((not (member status '("active" "human-verified" "retracted" "blocked") :test #'equal))
                     (setf uncertain t)))
              (when (equal status "retracted")
                (multiple-value-bind (value present) (jfield object "literal")
                  (when (and present (literal-equal-p (binding-value binding) value)) (setf retracted t))))
              (when (member status '("active" "human-verified" "disputed") :test #'equal)
                (multiple-value-bind (value present) (jfield object "literal")
                  (cond (present (pushnew value values :test #'equal))
                        ((not (or (jfield object "entity") (eq t (jfield object "absent"))))
                         (setf uncertain t)))))))))
    (let ((outcome (cond ((not facts) :unknown) (disputed :disputed) (uncertain :unknown)
                         ((not values) :absent)
                         ((some (lambda (live) (literal-equal-p (binding-value binding) live)) values) :pass)
                         ((equal "precondition" (binding-kind binding)) :fail) (t :drift))))
      (list :outcome outcome :retracted (and retracted (not disputed) (not uncertain) (not (eq outcome :pass)))
            :live-values (nreverse values)
            :cluster-version (and facts (if version-supplied-p cluster-version
                                           (cluster-version (cartulary-list-clusters client) cluster)))
            :detail (or (getf result :error) (case outcome (:unknown "Unverifiable fact response")
                                                 (:absent "No live literal for this slot")
                                                 (:disputed "Cartulary marks this slot disputed")))))))
