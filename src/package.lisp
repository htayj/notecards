;;;; src/package.lisp — Shared package definitions & cross-module API contract

(defpackage #:notecards.core
  (:use #:cl)
  (:export
   ;; Conditions
   #:notecards-error
   #:notecards-validation-error
   #:notecards-conflict-error
   #:notecards-read-only-error
   #:notecards-cycle-error
   #:notecards-not-found-error
   #:error-code
   #:error-detail
   ;; Release version and vocabularies
   #:+version+
   #:+valid-kinds+
   #:+valid-genres+
   #:+valid-audiences+
   #:+valid-statuses+
   #:+valid-severities+
   #:+valid-link-rels+
   #:+valid-binding-kinds+
   #:+system-box-slugs+
   ;; IDs, URIs, Hashing
   #:make-uuid-v7
   #:uuid-like-p
   #:valid-slug-p
   #:valid-notefile-id-p
   #:valid-qid-p
   #:qid-cluster
   #:qid-slug
   #:parse-nc-ref
   #:format-nc-ref
   #:sha256-hex
   #:sha256-file-hex
   #:slugify-title
   #:prose-word-count
   ;; Strict YAML frontmatter codec
   #:parse-yaml-document
   #:serialize-yaml-document
   #:split-frontmatter
   #:join-frontmatter
   ;; Model structs/classes
   #:notefile-manifest
   #:make-notefile-manifest
   #:manifest-version
   #:manifest-uid
   #:manifest-id
   #:manifest-default-cluster
   #:manifest-allowed-clusters
   #:manifest-root-path
   #:manifest-description
   #:manifest-foreign-source-prefix
   #:card-link
   #:make-card-link
   #:link-rel
   #:link-target
   #:link-target-kind
   #:link-anchor-mode
   #:literal-binding
   #:make-literal-binding
   #:binding-qid
   #:binding-predicate
   #:binding-value
   #:binding-kind
   #:card-record
   #:make-card-record
   #:card-uid
   #:card-slug
   #:card-rel-path
   #:card-sha256
   #:card-kind
   #:card-genre
   #:card-title
   #:card-audience
   #:card-status
   #:card-read-only-p
   #:card-severity
   #:card-symptom
   #:card-preconditions
   #:card-verification
   #:card-decided-at
   #:card-alternatives-rejected
   #:card-occurred-at
   #:card-resolved-p
   #:card-filed-in
   #:card-parent-boxes
   #:card-links
   #:card-bindings
   #:card-author-agent
   #:card-aliases
   #:card-extra-frontmatter
   #:card-body-md
   #:card-word-count
   #:foreign-doc
   #:make-foreign-doc
   #:foreign-rel-path
   #:foreign-sha256
   #:foreign-title
   #:foreign-doc-type
   #:foreign-body-md
   ;; Model parsing, validation & serialization
   #:load-notefile-manifest
   #:find-notefile-root
   #:parse-card-file
   #:parse-card-string
   #:serialize-card-record
   #:validate-card-record
   #:card-about-qids
   #:extract-inline-links
   #:detect-filebox-cycles
   ;; Host-local SQLite cache & store
   #:cache-dir-for-root
   #:cache-db-path-for-root
   #:write-lock-path-for-root
   #:with-cache-db
   #:ensure-cache-schema
   #:db-put-promotion-receipt
   #:db-list-promotion-receipts
   #:db-update-promotion-receipt
   ;; Indexing & Querying
   #:index-notefile
   #:ensure-fresh-index
   #:db-get-card
   #:db-resolve-ref
   #:db-list-cards
   #:db-list-fileboxes
   #:db-box-children
   #:db-find-orphans
   #:db-search-fts
   #:db-cards-for-qid
   #:db-links-from
   #:db-links-to
   #:db-all-links
   #:db-all-bindings
   #:db-list-foreign-docs
   #:db-get-foreign-doc
   #:db-put-online-cache
   #:db-get-online-cache
   ;; Workspace-locked atomic writer
   #:with-workspace-lock
   #:write-file-atomic
   #:create-card!
   #:update-card!
   #:link-card!
   #:file-card!
   #:unfile-card!
   #:extract-section-diff))

(defpackage #:notecards.cartulary
  (:use #:cl #:notecards.core)
  (:export
   #:*cartulary-url*
   #:*cartulary-timeout-seconds*
   #:cartulary-client
   #:make-cartulary-client
   #:client-base-url
   #:client-timeout
   #:cartulary-list-clusters
   #:cartulary-resolve-entity
   #:cartulary-ask
   #:cartulary-query
   #:cartulary-get-gaps
   #:cartulary-review-feed
   #:cartulary-entity-facts
   #:cartulary-get-entity-context
   #:cartulary-tell
   #:cartulary-unjustify
   #:cartulary-explain
   #:cartulary-verify-binding
   #:cartulary-rename-events))

(defpackage #:notecards.ops
  (:use #:cl #:notecards.core #:notecards.cartulary)
  (:export
   ;; Linting (NC001-NC010)
   #:lint-finding
   #:make-lint-finding
   #:finding-code
   #:finding-severity
   #:finding-card-uid
   #:finding-card-slug
   #:finding-rel-path
   #:finding-message
   #:finding-evidence
   #:finding-suggested-fix
   #:lint-notefile
   #:format-lint-report
   #:compute-binding-fix-diffs
   #:apply-binding-fixes!
   ;; Budgeted context retrieval
   #:build-entity-context
   #:format-context-markdown
   #:context-bundle->json-hash
   ;; Pure-query graph browsing
   #:browse-graph
   #:format-browse-ascii
   #:format-browse-mermaid
   #:browse-graph->json-hash
   #:build-promote-proposal
   #:build-supersede-proposal
   #:promote-card!
   #:reconcile-promotion!
   #:supersede-card!
   #:refresh-tables))

(defpackage #:notecards.mcp
  (:use #:cl #:notecards.core #:notecards.cartulary #:notecards.ops)
  (:export
   #:+mcp-protocol-version+
   #:+mcp-tool-names+
   #:handle-mcp-message
   #:run-mcp-stdio))

(defpackage #:notecards.serve
  (:use #:cl #:notecards.core #:notecards.cartulary #:notecards.ops)
  (:export #:start-server #:stop-server #:server-port #:run-server))

(defpackage #:notecards.client
  (:use #:cl #:notecards.core)
  (:export #:make-remote-client #:remote-request #:remote-path #:remote-mcp-stdio
           #:mirror-notefile #:dr-mirror-directory #:mirror-metadata))

(defpackage #:notecards.cli
  (:use #:cl #:notecards.core #:notecards.cartulary #:notecards.ops #:notecards.mcp)
  (:export
   #:run-cli))

(defpackage #:notecards.main
  (:use #:cl)
  (:export
   #:entry-point))
