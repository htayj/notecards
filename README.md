# NoteCards

NoteCards is a self-hosted Git-native hypertext notebook for operational knowledge. It keeps short procedures, quirks, decisions, incident reviews, and concepts in plain Markdown. FileBoxes can have several parents, cards can link to one another, and incident rooms collect the cards and entities needed for a task. The browser UI, CLI, and MCP clients share the same corpus.

The design draws on Xerox PARC's NoteCards and on Frank Shipman and Catherine Marshall's *Formality Considered Harmful*: don't make people formalize a half-understood observation before they can capture it. Start with readable prose, file and link it as it stabilizes, and promote only reviewed assertions into the ontology.

```text
1. Cartulary        Typed entities, current facts, and truth maintenance
          ↑         QIDs and verified literal bindings
2. NoteCards       Git-tracked Markdown, FileBoxes, and incident rooms
          ↕         Search together; link to supporting background
3. Foreign docs    Long-form Markdown, indexed without changing the source
```

[Cartulary](https://github.com/htayj/cartulary) owns factual claims such as the current address of `acme-infra#db-primary`. A card can keep `192.0.2.10` readable during an outage and bind it to the entity's `address`; `lint --online` checks for drift. Unknown is not a pass. Ordinary card writes don't mutate Cartulary. SQLite FTS5 and the link index are rebuildable host-local state outside the NoteFile. Keep the Markdown, Git history, and `receipts.yaml` for recovery.

## Quickstarts

### Nix: try the sample corpus

```bash
nix build
./result/bin/notecards serve --root fixtures/example-notefile --read-only
```

Open <http://127.0.0.1:7071/ui>. The fictional sample works without Cartulary for reads; use `--offline` for explicit offline context. To host several NoteFiles, pass `serve --data-dir DIR`; each child directory is one NoteFile and has a `.notefile.yaml` whose `id` matches the directory name. An empty data directory can be populated in the UI or with `notefiles create`. To seed the sample manually, copy it to `DIR/example-ops` before starting the server.

### OCI: load a locally built image

```bash
nix build .#image -o result-image
docker load -i result-image
docker run --rm -p 127.0.0.1:7071:7071 \
  -v "$PWD/fixtures/example-notefile:/example-ops:ro" notecards:latest \
  serve --root /example-ops --bind 0.0.0.0 --allowed-host 127.0.0.1:7071 --read-only
```

The container runs as UID/GID `10001`. Mount writable data owned by that user for production; keep state outside the NoteFile with `NOTECARDS_STATE_DIR`. The image listens on the container network in this command, but the published port is loopback-only.

### Docker Compose: NoteCards and Cartulary together

From a checkout of [Cartulary](https://github.com/htayj/cartulary), run `nix build .#image -o result-image && docker load -i result-image`. Load the NoteCards image as above, then from the NoteCards checkout:

```bash
export NOTECARDS_WRITE_TOKEN="$(openssl rand -hex 32)"
docker compose -f deploy/docker-compose.yml up -d
./result/bin/notecards notefiles create example-ops --default-cluster acme-infra
```

Keep that token securely between launches. This creates an empty NoteFile; define `acme-infra` and its entities in Cartulary separately if using live bindings. The services expose only loopback ports, `7070` and `7071`. The Compose setup wires each service's internal URL and browser-facing links and uses named data volumes. Don't use `down -v` unless you intend to erase them.

### Kubernetes: standalone NoteCards

Copy [`deploy/kubernetes/example.yaml`](deploy/kubernetes/example.yaml). Replace both image references with the same image you loaded into your cluster or published in your registry, preferably pinned by digest. Replace the Secret's placeholder with a randomly generated token of at least 32 characters without committing it. Apply your copy and start a local tunnel:

```bash
kubectl apply -f notecards-site.yaml
kubectl -n notecards port-forward svc/notecards 7071:7071
```

The example runs one replica with `Recreate` and a persistent volume for the NoteFiles and separate cache directory. The ownership init container requires a writable volume that supports `chown`; on restricted clusters provision ownership ahead of time and remove that init container. For a Cartulary integration, set `CARTULARY_URL` to the internal service origin and pass `--cartulary-public-url` for browser navigation. To expose the UI beyond port-forwarding, put it behind an access-controlled TLS proxy, add the exact proxy `Host` with `--allowed-host`, and review [SECURITY.md](SECURITY.md). Do not run two writers against one volume.

## Remote-first CLI and MCP

Install `./result/bin/notecards` on `PATH`. The CLI defaults to HTTP at `http://127.0.0.1:7071`. Set `NOTECARDS_URL` or `--url`, and select a NoteFile via `NOTECARDS_NOTEFILE` or `--notefile` (`-n`). If omitted, most operations use the server's default. Set `NOTECARDS_AGENT` or `--agent` to label server-side writes. For authenticated commands, set `NOTECARDS_TOKEN_FILE` to a user-owned regular file with mode `0600` (default `~/.config/notecards/token`); the CLI falls back to `NOTECARDS_WRITE_TOKEN` when no file token is found.

```bash
export NOTECARDS_URL=http://127.0.0.1:7071 NOTECARDS_NOTEFILE=example-ops
notecards notefiles list
notecards search 'stale lock' --include-foreign
notecards context 'acme-infra#db-primary' --task ops --offline
notecards show db-primary-stale-lock --verify
notecards lint --online
printf '%s\n' 'Review the latest recovery exercise.' |
  notecards create --title 'Recovery exercise' --status draft --body-stdin
```

Use the sample corpus, or add your own cards, for the search and show examples. `--json` returns machine-readable output. Use `--local --root DIR` for a direct checkout; direct writes do not commit. With `serve --git-autocommit`, successful operations commit their changed paths, including promotion receipts when applicable, but never push. Card edits require the last observed `--expected-sha256`; on conflict, reread and retry. `lint --fix-bindings` and `refresh-tables` preview changes; apply only a reviewed `--diff-sha256`. `promote` and `supersede` are proposal-only unless the operator explicitly approves apply and the server enables `--allow-cartulary-apply`.

Connect an MCP client to `POST /mcp` (Streamable HTTP with JSON responses), or register `notecards mcp --stdio -n example-ops` for a newline-delimited stdio bridge. The bridge forwards to the HTTP server by default. `--local --root DIR` selects direct stdio mode. In multi-NoteFile mode, specify the `notefile` tool argument or `notefile` query parameter on `/mcp` to select a workspace.

| MCP tool | Role |
| --- | --- |
| `notecards_context` | Budgeted operations, planning, or explanation bundle by QID |
| `notecards_get` | Fetch cards and boxes by reference, optionally verifying bindings |
| `notecards_search` | Full-text and facet search, optionally including foreign Markdown |
| `notecards_write` | Create, edit, link, file, and unfile subject to write policy and CAS |
| `notecards_lint` | Read-only structural and optional live checks |
| `notecards_notefiles` | Manage the multi-NoteFile registry when available |

## HTTP API

`/healthz` returns liveness and mode; `/readyz` checks the registry and indexes. `/ui` serves the embedded browser. REST request bodies and ordinary API responses are JSON. Writes send `Authorization: Bearer …` when the listener requires authentication. Write conflicts return `409`; reread the resource, review your changes, and retry with its current digest. A stale read index can include `index_healthy: false` and warnings.

| Method and path | Purpose |
| --- | --- |
| `GET /api/v1/notefiles` | List visible NoteFiles and the default |
| `POST /api/v1/notefiles` | Create a NoteFile (`id`, `default_cluster`, optional `allowed_clusters`, `description`) |
| `GET /api/v1/for-entity?qid=…` | Aggregate cards across NoteFiles; optional `notefile` filter |
| `GET /api/v1/card?uri=…` | Resolve an `nc://<notefile>/<id>` URI across the registry |
| `GET /api/v1/auth/verify` | Verify write authorization |

Paths below are relative to `/api/v1/notefiles/<id>`; where applicable the legacy `/api/v1/<endpoint>` paths target the default NoteFile:

| Method and path | Purpose |
| --- | --- |
| `GET` (the NoteFile path itself, without a trailing slash) | NoteFile metadata |
| `GET /context?qid=…` | Context; options include `task`, `max_tokens`, and `offline` |
| `GET /search?q=…` | Text search; filters `genre`, `about`, `box`, `audience`, `limit`, `include_foreign` |
| `GET /card?ref=…`, `GET /fileboxes`, `GET /browse`, `GET /orphans` | Inspect cards and the filing/link graph |
| `GET /lint`, `POST /lint`, `POST /refresh-tables` | Diagnostics and preview/apply operations using `diff_sha256` |
| `POST /cards`, `PUT /cards/<ref>`, `POST /link`, `POST /file` | Card and filing changes; edits use `expected_sha256` |
| `GET /rooms`, `GET\|PUT\|DELETE /rooms/<slug>` | Shared workspaces; set `create: true` for new rooms, use `expected_etag` for edits |
| `POST /promote`, `POST /supersede` | Reviewed promotion and supersession proposals; apply is opt-in |
| `GET /export?format=bundle` | Download the committed NoteFile history as a Git bundle, subject to export policy |

```bash
curl -fsSG "$NOTECARDS_URL/api/v1/notefiles/example-ops/context" \
  --data-urlencode 'qid=acme-infra#db-primary' --data-urlencode 'offline=true'
```

## Read-only disaster recovery mirror

A mirror copies a Git-backed NoteFile's **committed** state, including `receipts.yaml` and history. Enable Git autocommit or explicitly commit local changes. Require a token for bundle export (see [SECURITY.md](SECURITY.md)); mirrors and backup storage should be private. Sync while the server is reachable:

```bash
notecards mirror -n example-ops --dest ./recovery/example-ops
```

The client verifies the bundle and validates the indexed checkout before replacing a known-good snapshot. During an outage, use `--dr-mirror` for explicit offline reads; it prints the sync time and commit, disables online verification, and refuses writes:

```bash
notecards context 'acme-infra#db-primary' --dr-mirror --root ./recovery/example-ops
notecards show db-primary-stale-lock --dr-mirror --root ./recovery/example-ops
```

The mirror is not a writable failover server. If restoring service, validate the snapshot and restore to a separate writable NoteFile. Back up Cartulary independently; the mirror does not contain its facts.

## Development and license

NoteCards uses Common Lisp (SBCL), SQLite FTS5, and a dependency-free embedded web UI. Run `nix develop -c ./scripts/test.sh all` for the FiveAM suite. See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md). Licensed under [AGPL-3.0-or-later](LICENSE).
