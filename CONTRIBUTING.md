# Contributing to NoteCards

Build with Nix and run the full FiveAM suite before submitting a patch:

```bash
nix build
nix develop -c ./scripts/test.sh all
```

Add a focused regression test for changes to the CLI, API, locking, Git behavior, or on-disk format. Keep fixtures fictional and use documentation addresses and names only, as in [`fixtures/example-notefile`](fixtures/example-notefile). Never include a private NoteFile, Git bundle, token, or production identifier, even in commit metadata. Contributions are under AGPL-3.0-or-later.

Before pushing a public branch, audit both history and artifacts:

```bash
./scripts/audit-public-release.sh
```

Optionally install the fast `pre-push` gate with `git config core.hooksPath .githooks`. The hook checks the working tree and history, not build artifacts; run the full audit before a release. The history audit requires a complete clone, not a shallow one. It checks committer and author identities against the public release allowlist; the release maintainer must review any changes to that list. CI or release operators can run `--skip-git-history` when inspecting an unpublished tree before a clean-room export; this is not a substitute for auditing the resulting public repository.

Changes must preserve the boundaries documented in [SECURITY.md](SECURITY.md): exact `--allowed-host` checking, a random `NOTECARDS_WRITE_TOKEN` of at least 32 characters for writable non-loopback listeners, proxy TLS guidance, strict hash-pinned browser CSP, symlink refusal, and token-gated `export?format=bundle` for protected listeners. Report vulnerabilities privately rather than including deployment details in an issue.
