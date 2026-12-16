(in-package #:notecards.ops)

(defun receipt-json (row &key summary)
  (apply #'json-object
         (loop for (key val) on row by #'cddr
               unless (and summary (eq key :detail-json)) append
           (list (substitute #\_ #\- (wire-name key))
                 (if (eq key :detail-json) (if val (com.inuoe.jzon:parse val) 'null) (json-null val))))))

(defun canonical-json (value)
  (typecase value
    (hash-table
     (format nil "{~{~A~^,~}}"
             (loop for key in (sort (alexandria:hash-table-keys value) #'string<)
                   collect (format nil "~A:~A" (com.inuoe.jzon:stringify key)
                                   (canonical-json (gethash key value))))))
    (string (com.inuoe.jzon:stringify value))
    (vector (format nil "[~{~A~^,~}]" (map 'list #'canonical-json value)))
    (t (com.inuoe.jzon:stringify value))))

(defun receipt-detail (row)
  (if (getf row :detail-json) (com.inuoe.jzon:parse (getf row :detail-json)) (json-object)))

(defun require-promotion-cluster (manifest cluster)
  (unless (member cluster (manifest-allowed-clusters manifest) :test #'equal)
    (notecards.core::invalid "promote" "Cluster ~A is not allowed by this NoteFile" cluster)))

(defun general-cluster-version (root cluster client)
  (require-promotion-cluster (load-notefile-manifest root) cluster)
  (let* ((result (cartulary-list-clusters client))
         (data (getf result :data))
         (rows (if (notecards.cartulary::json-array-p data) data (json-field data "clusters")))
         (row (find cluster rows :test #'equal :key (lambda (r) (or (json-field r "id") (json-field r "cluster")))))
         (version (json-field row "version")))
    (unless (and (equal "general" (json-field row "layer_kind")) (typep version '(integer 0)))
      (notecards.core::invalid "promote" "Cannot verify general cluster ~A and its version~@[: ~A~]"
                               cluster (getf result :error)))
    version))

(defun declared-promotion-facts (card)
  (let ((declared (notecards.core::field (card-extra-frontmatter card) "promotion_facts")))
    (when declared (notecards.core::json-tree declared))))

(defun valid-promotion-facts-p (facts)
  (and (notecards.cartulary::json-array-p facts) (<= 1 (length facts) 200)
       (every (lambda (fact)
                (and (notecards.core::nonblank-p (json-field fact "subject"))
                     (notecards.core::nonblank-p (json-field fact "predicate"))
                     (hash-table-p (json-field fact "object")))) facts)))

(defun promotion-supports (data)
  (let ((ids (json-field data "fact_ids")) (supports (json-field data "supports")))
    (when (and (notecards.cartulary::json-array-p ids) (plusp (length ids))
               (notecards.cartulary::json-array-p supports) (plusp (length supports))
               (every (lambda (s)
                        (and (find (json-field s "fact_id") ids :test #'equal)
                             (uuid-like-p (json-field s "fact_id"))
                             (uuid-like-p (json-field s "justification_id"))
                             (member (json-field s "disposition") '("created" "reused") :test #'equal))) supports)
               (every (lambda (id) (find id supports :test #'equal :key (lambda (s) (json-field s "fact_id")))) ids)
               (= (length supports)
                  (length (remove-duplicates supports :test #'equal :key (lambda (s) (json-field s "justification_id"))))))
      supports)))

(defun send-promotion (root db row client &key expected-version)
  (let* ((op-id (getf row :op-id)) (cluster (getf row :cluster-id)) (actor (getf row :actor))
         (detail (receipt-detail row)) (source (json-field detail "source_ref")) (facts (json-field detail "facts"))
         (ids (list op-id)))
    (unless (and (notecards.core::nonblank-p source) (notecards.core::nonblank-p actor)
                 (valid-promotion-facts-p facts))
      (notecards.core::invalid "promote" "Receipt ~A lacks replayable provenance or facts" op-id))
    (let* ((result (cartulary-tell client :cluster cluster :source-ref source :facts facts
                                   :expected-version expected-version :agent-id actor))
           (data (getf result :data))
           (version (or (json-field data "version") (json-field data "cluster_version")))
           (supports (and (typep version '(integer 0)) (promotion-supports data))))
      (cond ((not (getf result :ok))
             (let* ((http (getf result :http-status))
                    ;; Failure of a replay cannot rule out a previous successful write.
                    (rejected (and expected-version
                                   (or (null http) (and (typep http '(integer 400 499)) (/= http 408))))))
               (setf (gethash "error" detail) (getf result :error))
               (notecards.core::with-receipt-checkpoint (db root)
                 (db-update-promotion-receipt db op-id :status (if rejected "failed" "pending")
                                              :disposition (if rejected "rejected" "pending-reconciliation")
                                              :detail-json (canonical-json detail)))
               (if (eql http 409) (notecards.core::conflict (getf result :error))
                   (notecards.core::invalid "promote" "Tell failed (receipt ~A): ~A" op-id (getf result :error)))))
            ((not supports)
             (setf (gethash "response" detail) data)
             (notecards.core::with-receipt-checkpoint (db root)
               (db-update-promotion-receipt db op-id :cluster-version (and (typep version '(integer 0)) version)
                                            :disposition "pending-reconciliation" :detail-json (canonical-json detail))))
            (t
             (remhash "error" detail)
             (remhash "response" detail)
             (setf (gethash "operation_id" detail) op-id)
             (let ((text (canonical-json detail)))
               (notecards.core::with-receipt-checkpoint (db root)
                 (loop for support across supports for i from 0
                       for fact = (json-field support "fact_id") for just = (json-field support "justification_id")
                       for disposition = (json-field support "disposition") do
                         (if (zerop i)
                             (db-update-promotion-receipt db op-id :status "committed" :cluster-version version
                                                          :fact-id fact :justification-id just :disposition disposition
                                                          :detail-json text)
                             (let ((id (make-uuid-v7)))
                               (db-put-promotion-receipt db :op-id id :card-uid (getf row :card-uid)
                                                         :card-slug (getf row :card-slug) :git-rev (getf row :git-rev)
                                                         :cluster-id cluster :actor actor :status "committed"
                                                         :cluster-version version :fact-id fact :justification-id just
                                                         :disposition disposition :detail-json text)
                               (push id ids))))))))
      (remove-if-not (lambda (receipt) (member (getf receipt :op-id) ids :test #'equal))
                     (db-list-promotion-receipts db :card-uid (getf row :card-uid))))))

(defun promote-locked (root db card cluster client agent facts expected-version)
  (unless (and (equal "card" (card-kind card)) (member (card-status card) '("active" "promoted") :test #'equal))
    (notecards.core::invalid "promote" "Only active or promoted atomic cards can be promoted"))
  (let* ((revision (or (default-branch-card-revision root card)
                       (notecards.core::invalid "promote" "Exact card blob must be committed on the default branch")))
         (manifest (load-notefile-manifest root))
         (version nil)
         (facts (or facts (declared-promotion-facts card)
                    (coerce (verified-promotion-facts card cluster client
                                                     (setf version (general-cluster-version root cluster client))) 'vector))))
    (require-promotion-cluster manifest cluster)
    (unless agent (notecards.core::invalid "promote" "Agent is required"))
    (notecards.cartulary::checked-agent-id agent)
    (unless (valid-promotion-facts-p facts)
      (notecards.core::invalid "promote" "Provide 1–200 explicit assertions or verified operational bindings"))
    (let* ((digest (sha256-hex (canonical-json facts)))
           (matches (remove-if-not
                     (lambda (row) (and (equal cluster (getf row :cluster-id))
                                        (equal revision (getf row :git-rev))
                                        (equal digest (json-field (receipt-detail row) "facts_sha256"))))
                     (db-list-promotion-receipts db :card-uid (card-uid card))))
           (pending (find "pending" matches :test #'equal :key (lambda (r) (getf r :status))))
           (committed (remove-if-not (lambda (r) (equal "committed" (getf r :status))) matches)))
      (when pending (return-from promote-locked (send-promotion root db pending client)))
      (when committed (return-from promote-locked committed))
      (let* ((version (or version (general-cluster-version root cluster client)))
             (cas (or expected-version version))
             (source (format nil "nc:~A/~A@~A" (manifest-uid manifest) (card-uid card) revision))
             (detail (json-object "source_ref" source "facts_sha256" digest "facts" facts))
             (op-id (notecards.core::with-receipt-checkpoint (db root)
                      (db-put-promotion-receipt db :op-id (make-uuid-v7) :card-uid (card-uid card) :card-slug (card-slug card)
                                                :git-rev revision :cluster-id cluster :actor agent :cluster-version cas
                                                :detail-json (canonical-json detail)))))
        (send-promotion root db (first (db-list-promotion-receipts db :op-id op-id)) client :expected-version cas)))))

(defun promotion-result (rows)
  (json-object "action" "promote" "proposal_only" nil
               "pending_reconciliation" (some (lambda (r) (equal "pending" (getf r :status))) rows)
               "receipts" (map 'vector #'receipt-json rows)))

(defun promote-card! (root ref cluster &key facts expected-version (agent "notecards") (client (make-cartulary-client)))
  (with-workspace-lock (root)
    (require-healthy-index root)
    (with-cache-db (db root)
      (notecards.core::require-healthy-receipts db)
      (promotion-result (promote-locked root db (get-local-card db ref) cluster client agent facts expected-version)))))

(defun reconcile-promotion! (root op-id &key (client (make-cartulary-client)))
  (unless (notecards.core::nonblank-p op-id)
    (notecards.core::invalid "promote" "A pending promotion operation ID is required"))
  (with-workspace-lock (root)
    (require-healthy-index root)
    (with-cache-db (db root)
      (notecards.core::require-healthy-receipts db)
      (let ((row (first (db-list-promotion-receipts db :op-id op-id :status "pending"))))
        (unless row
          (notecards.core::invalid "promote" "No pending promotion receipt ~A in this NoteFile" op-id))
        (require-promotion-cluster (load-notefile-manifest root) (getf row :cluster-id))
        (promotion-result (send-promotion root db row client))))))

(defun supersession-cas (root card expected)
  (let ((path (notecards.core::safe-writer-path (notecards.core::root-dir root) (card-rel-path card))))
    (notecards.core::check-digest path (or expected (card-sha256 card)))
    (when (and expected (not (equal expected (card-sha256 card))))
      (notecards.core::conflict (card-sha256 card)))
    (when (or (card-read-only-p card) (equal "human" (card-audience card)))
      (error 'notecards-read-only-error :code "read-only" :detail (card-slug card)))))

(defun prepare-withdrawals (root db old new client agent)
  (let* ((rows (db-list-promotion-receipts db :card-uid (card-uid old)))
         (committed (remove-if-not (lambda (r) (equal "committed" (getf r :status))) rows))
         (clusters (remove-duplicates (mapcar (lambda (r) (getf r :cluster-id)) committed) :test #'equal))
         (declared (declared-promotion-facts new)))
    (when (find "pending" rows :test #'equal :key (lambda (r) (getf r :status)))
      (notecards.core::invalid "supersede" "Old card has unresolved promotion receipts"))
    (dolist (row committed)
      (let ((by (json-field (receipt-detail row) "superseding_by")))
        (when (or (not (notecards.core::nonblank-p (getf row :justification-id)))
                  (and by (not (equal by (card-uid new)))))
          (notecards.core::invalid "supersede" "Receipt ~A cannot be withdrawn by this card" (getf row :op-id)))))
    ;; All replacement writes must succeed before ANY old justification is disabled.
    (dolist (cluster clusters)
      (let ((unprepared (remove-if-not
                         (lambda (r) (and (equal cluster (getf r :cluster-id))
                                          (not (json-field (receipt-detail r) "superseding_by")))) committed)))
        (when unprepared
          (let* ((cluster-facts (when declared
                                  (unless (valid-promotion-facts-p declared)
                                    (notecards.core::invalid "supersede" "Invalid replacement promotion_facts"))
                                  (remove-if-not (lambda (fact)
                                                   (let ((sub (json-field fact "subject")))
                                                     (or (not (valid-qid-p sub)) (equal cluster (qid-cluster sub))))) declared)))
                 (operational (some (lambda (b) (and (equal "operational" (binding-kind b))
                                                     (equal cluster (qid-cluster (binding-qid b))))) (card-bindings new)))
                 (replacement
                   (when (or (and cluster-facts (plusp (length cluster-facts))) (and (not declared) operational))
                     (promote-locked root db new cluster client agent
                                     (and cluster-facts (plusp (length cluster-facts)) cluster-facts) nil))))
            (when (and replacement
                       (not (every (lambda (r) (and (equal "committed" (getf r :status))
                                                    (not (find (getf r :justification-id) committed :test #'equal
                                                               :key (lambda (old-row) (getf old-row :justification-id)))))) replacement)))
              (notecards.core::invalid "supersede" "Replacement support is unverified or would itself be withdrawn"))
            (dolist (row unprepared)
              (let ((detail (receipt-detail row)))
                (setf (gethash "superseding_by" detail) (card-uid new)
                      (gethash "replacement_receipts" detail) (map 'vector (lambda (r) (getf r :op-id)) replacement))
                (notecards.core::with-receipt-checkpoint (db root)
                  (db-update-promotion-receipt db (getf row :op-id) :detail-json (canonical-json detail)))))))))
    (values committed
            (when (and (null rows) (equal "promoted" (card-status old)))
              (format nil "Old card ~A is promoted but has no promotion receipts in this NoteFile; no supports were withdrawn."
                      (card-slug old))))))

(defun supersede-card! (root old-ref new-ref &key expected-old-sha256 expected-new-sha256 unjustify-promoted
                                             (agent "notecards") (client (make-cartulary-client)))
  (when unjustify-promoted
    (unless agent (notecards.core::invalid "supersede" "Agent is required"))
    (notecards.cartulary::checked-agent-id agent))
  (let ((root (notecards.core::root-dir root)))
    (with-workspace-lock (root)
      (require-healthy-index root)
      (with-cache-db (db root)
        (notecards.core::require-healthy-receipts db)
        (let* ((old (get-local-card db old-ref)) (new (get-local-card db new-ref))
               (target (format-nc-ref (card-uid old)))
               (link (find-if (lambda (l) (and (equal "supersedes" (link-rel l))
                                              (eq :card (link-target-kind l))
                                              (equal (card-uid old) (db-resolve-ref db (link-target l))))) (card-links new))))
          (when (equal (card-uid old) (card-uid new)) (notecards.core::invalid "supersede" "Cannot supersede self"))
          (supersession-cas root old expected-old-sha256)
          (supersession-cas root new expected-new-sha256)
          (multiple-value-bind (withdrawals warning)
              (when unjustify-promoted (prepare-withdrawals root db old new client agent))
            (unless link
              (let ((updated (notecards.core::copy-card-record new)))
                (setf (card-links updated) (append (card-links new) (list (make-card-link :rel "supersedes" :target target))))
                (setf new (notecards.core::publish-card root db updated new))))
            (unless (equal "superseded" (card-status old))
              (let ((updated (notecards.core::copy-card-record old)))
                (setf (card-status updated) "superseded")
                (setf old (notecards.core::publish-card root db updated old))))
            (dolist (row withdrawals)
              (handler-case
                  (let* ((id (getf row :justification-id))
                         (result (cartulary-unjustify client :cluster (getf row :cluster-id) :justification-id id :idempotent t
                                                      :agent-id agent :reason (format nil "Superseded by ~A" (card-uid new))))
                         (data (getf result :data)))
                    (unless (and (getf result :ok) (equal id (json-field data "justification_id"))
                                 (equal (getf row :fact-id) (json-field data "fact_id")))
                      (error "~A" (or (getf result :error) "unverified response")))
                    (notecards.core::with-receipt-checkpoint (db root)
                      (db-update-promotion-receipt db (getf row :op-id) :status "superseded")))
                (error (e)
                  (notecards.core::invalid "supersede"
                                           "Cards updated; retry unjustify for receipt ~A with --expected-old-sha256 ~A --expected-new-sha256 ~A: ~A"
                                           (getf row :op-id) (card-sha256 old) (card-sha256 new) e))))
            (json-object "action" "supersede" "proposal_only" nil "old" (card-json old) "new" (card-json new)
                         "warnings" (if warning (vector warning) #()) "receipts" (map 'vector #'receipt-json (db-list-promotion-receipts db :card-uid (card-uid old))))))))))
