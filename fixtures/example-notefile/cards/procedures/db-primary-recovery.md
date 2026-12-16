---
uid: 01a28096-000d-75fe-8984-42bda9811722
slug: db-primary-recovery
title: "Verify database recovery"
kind: card
genre: procedure
status: active
audience: shared
filed_in: [storage-ops]
verification: "The marker row is present in a read-only session"
links:
  - rel: procedure-for
    target: acme-infra#db-primary
bindings:
  - qid: acme-infra#db-primary
    predicate: endpoint
    value: "db-primary.example.net"
    kind: precondition
---

Before checking recovery, confirm that `db-primary.example.net` is still the primary. Open a read-only session; if the database returns the expected marker row, hand the result to the incident lead. See [[nc:db-primary-stale-lock]] if the service is unavailable.
