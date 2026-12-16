# NoteCards agent contract

NoteCards is the Git-native prose layer over a NoteFile (`.notefile.yaml`). Use `$NOTECARDS_URL` for remote access and `$CARTULARY_URL` for the ontology. Cartulary owns typed facts; foreign Markdown docs are read-only search sources.

## Retrieval

1. For a symptom, start with `notecards search "<symptom>" --include-foreign`. For a known entity, start with `notecards context <cluster#slug> --task ops|plan|explain`. Select the NoteFile with `--notefile ID` or `$NOTECARDS_NOTEFILE`; use `--local --root DIR` for an explicit checkout.
2. Keep the default context budget (1200 tokens) unless the overflow list justifies raising it; fetch full cards only on demand with `notecards show REF [--verify]`.
3. Treat disputed or drifted bindings as a stop-and-escalate signal. Offline, use `--offline` and consult the bound literals without assuming they are current. Skip human-facing docs during routine agent work unless requested.

## Write-back

- Capture one operational lesson per card with `notecards create --title "…" --status draft --box to-be-filed --body-stdin`. File reviewed cards under the relevant boxes and give active cards their required genre facets.
- For card edits, supply `--expected-sha256` from your last read. On conflict, reread and retry; honor `read_only: true`. Review lint or table-fix previews and their digests before applying changes.
- Record mutable literals both in prose and `bindings: [{qid, predicate, value, kind: operational|precondition}]`. Run `notecards lint --online` to check for drift. Do not rewrite foreign Markdown docs when extracting a card.
- Use proposal-only `promote`/`supersede` unless the operator authorizes `--apply`. Promotion records exact support receipts; supersession may disable only those supports. Regular card writes do not mutate Cartulary.
- Direct local writes do not commit. A server may opt in to Git autocommit; it never pushes. Run `notecards lint --changed` in the applicable local checkout before committing.
