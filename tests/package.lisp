;;;; tests/package.lisp

(defpackage #:notecards.tests
  (:use #:cl #:fiveam #:notecards.core #:notecards.cartulary #:notecards.ops #:notecards.mcp #:notecards.cli)
  (:shadow #:run-all-tests)
  (:export
   #:notecards-suite
   #:core-suite
   #:cli-mcp-suite
   #:phase23-suite
   #:multi-remote-suite
   #:run-all-tests))

(in-package #:notecards.tests)

(def-suite notecards-suite
  :description "Root FiveAM suite for notecards.")

(def-suite core-suite
  :description "Core IDs, YAML, model, SQLite host-local cache, index, and atomic writer tests."
  :in notecards-suite)

(def-suite cli-mcp-suite
  :description "Cartulary client, NC001-NC010 lint, budgeted context, browse, CLI, and MCP tests."
  :in notecards-suite)

(def-suite phase23-suite
  :description "Durable promotion, table refresh, and live HTTP/UI/MCP integration."
  :in notecards-suite)

(def-suite multi-remote-suite
  :description "Multi-NoteFile API, remote clients, receipts, and disaster recovery."
  :in notecards-suite)

(defun run-all-tests (&optional (suite 'notecards-suite))
  (let ((results (run suite)))
    (explain! results)
    (results-status results)))
