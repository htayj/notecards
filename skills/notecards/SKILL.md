---
name: notecards
description: >-
  Retrieve and write Git-native Xerox PARC NoteCards-style operational prose
  (quirks, procedures, decisions, incidents, and concepts) and verify its bound
  literals against Cartulary. Use for NoteCards context, write-back, or review.
---

# NoteCards operational guide

Use `notecards` on `PATH` or configure its five-tool MCP server with `notecards mcp --stdio`. The browser is at `$NOTECARDS_URL/ui`; Cartulary's ontology is at `$CARTULARY_URL`. Choose a NoteFile with `NOTECARDS_NOTEFILE` or `--notefile`. These examples use `example-ops`, tied to the fictional `acme-infra` cluster. For a local checkout, pass `--local --root DIR` and point `CARTULARY_URL` at the matching ontology.

## Retrieve before writing

```bash
notecards --version
export NOTECARDS_NOTEFILE=example-ops
notecards context 'acme-infra#db-primary' --task ops
notecards search 'stale lock' --include-foreign
notecards show db-primary-stale-lock --verify
notecards browse contents --format ascii
```

Start with context for a known entity or search for a symptom. Read full cards only when necessary; expand the default 1200-token context budget only when overflow is relevant. Do not read human-facing cards for routine agent work unless requested. `--offline` uses the stored prose; unknown binding state is not a verification pass. Stop and escalate disputed or drifted bindings.

## Write one lesson per card

```bash
notecards create --title 'Check the lock holder before recovery' \
  --status draft --box to-be-filed --body-stdin <<'EOF'
Check for a live holder before escalating a stale lock. See [[nc:db-primary-recovery]].
EOF
```

Use `quirk`, `procedure`, `decision`, `incident`, or `concept` when activating a reviewed draft; include the required genre facets. File and cross-link related cards, without creating FileBox cycles. For updates, links, and filing changes use `--expected-sha256` from `show`. If it conflicts, reread and reapply; never bypass `read_only: true`.

Record mutable literals in both the prose and a binding (`qid`, `predicate`, `value`, `kind: operational|precondition`). Cartulary owns topology and attributes; a normal card write never alters it. Use `notecards lint --online` and review fix previews before applying against their diff digests. `notecards promote REF --cluster acme-infra` and `supersede` are proposal-only unless the operator authorizes `--apply`; retain `receipts.yaml` to track exact supports. Use `extract` to preview a card from foreign Markdown without rewriting the source.
