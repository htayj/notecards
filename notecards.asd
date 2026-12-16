;;;; notecards.asd — Xerox PARC NoteCards-inspired Git-native memory layer for Cartulary

(asdf:defsystem "notecards"
  :description "Git-native Xerox NoteCards-inspired prose & hypertext memory layer bridged to Cartulary"
  :version "0.3.0"
  :license "AGPL-3.0-or-later"
  :depends-on ("alexandria"
               "bordeaux-threads"
               "cl-base64"
               "cl-ppcre"
               "com.inuoe.jzon"
               "dexador"
               "hunchentoot"
               "ironclad"
               "local-time"
               "sqlite"
               "uiop")
  :serial t
  :components
  ((:module "src"
    :serial t
    :components
    ((:file "package")
     (:file "ids")
     (:file "yaml")
     (:file "model")
     (:file "store")
     (:file "index")
     (:file "writer")
     (:file "cartulary")
     (:file "lint")
     (:file "context")
     (:file "browse")
     (:file "promote")
     (:file "tables")
     (:file "mcp")
     (:static-file "ui/index.html")
     (:static-file "ui/app.css")
     (:static-file "ui/app.js")
     (:file "ui-bundle")
     (:file "registry")
     (:file "serve")
     (:file "client")
     (:file "cli")
     (:file "main")))))

(asdf:defsystem "notecards/tests"
  :description "FiveAM test suite for notecards"
  :depends-on ("notecards" "fiveam" "bordeaux-threads")
  :serial t
  :components
  ((:module "tests"
    :serial t
    :components
    ((:file "package")
     (:file "core-tests")
     (:file "cli-mcp-tests")
     (:file "phase23-tests")
     (:file "multi-remote-tests")))))
