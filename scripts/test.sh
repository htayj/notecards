#!/usr/bin/env bash
set -euo pipefail

SUITE="${1:-all}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

case "$SUITE" in
  lint)    exec "${ROOT}/scripts/lint.sh" ;;
  all)     SYM="notecards.tests:notecards-suite" ;;
  core)    SYM="notecards.tests:core-suite" ;;
  cli-mcp) SYM="notecards.tests:cli-mcp-suite" ;;
  multi-remote) SYM="notecards.tests:multi-remote-suite" ;;
  *)
    echo "Usage: $0 [all|lint|core|cli-mcp|multi-remote]" >&2
    exit 2
    ;;
esac

if [[ "$SUITE" == "all" ]]; then
  "${ROOT}/scripts/lint.sh"
fi

exec sbcl --noinform --non-interactive \
  --eval '(require :asdf)' \
  --eval "(push #P\"${ROOT}/\" asdf:*central-registry*)" \
  --eval '(handler-bind ((warning (lambda (c) (muffle-warning c))))
            (asdf:load-asd (merge-pathnames "notecards.asd" (first asdf:*central-registry*)))
            ;; Load third-party code before enforcing warnings on this project.
            (dolist (system (append (asdf:system-depends-on (asdf:find-system "notecards"))
                                    (remove "notecards" (asdf:system-depends-on (asdf:find-system "notecards/tests"))
                                            :test (function string=))))
              (asdf:load-system system)))' \
  --eval '(handler-bind ((sb-kernel:redefinition-warning (function muffle-warning))
                         (warning (lambda (c)
                                    (format *error-output* "~&WARNING in notecards: ~A~%" c)
                                    (uiop:quit 1))))
            (asdf:load-system "notecards/tests"))' \
  --eval "(unless (notecards.tests:run-all-tests (quote ${SYM})) (uiop:quit 1))"
