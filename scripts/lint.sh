#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

mallet=${NOTECARDS_MALLET:-mallet}
command -v "$mallet" >/dev/null 2>&1 || {
  echo "No mallet on PATH; run inside nix develop" >&2
  exit 1
}

work=$(mktemp -d "${TMPDIR:-/tmp}/notecards-lint.XXXXXX")
trap 'rm -rf "$work"' EXIT

printf '(defpackage #:probe (:use #:cl))\n(in-package #:probe)\n(defun run (form) (eval form))\n' > "$work/probe.lisp"
if "$mallet" --format line "$work/probe.lisp" > "$work/probe" 2>&1 || ! grep -qF '[no-eval]' "$work/probe"; then
  echo "FAIL: mallet did not report a known violation:" >&2
  cat "$work/probe" >&2
  exit 1
fi

status=0
"$mallet" --config .mallet.lisp --fail-on info --format line --verbose --no-color \
  notecards.asd src tests > "$work/found" 2> "$work/unread" || status=$?
cat "$work/found" "$work/unread"
((status == 0)) || { echo "LINT FAIL" >&2; exit 1; }
if grep -qE '\.(lisp|asd)' "$work/unread"; then
  echo "LINT FAIL: mallet could not read the files above" >&2
  exit 1
fi
echo "LINT PASS"
