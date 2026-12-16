---
uid: 01a28096-000c-7870-9153-2d864788c03f
slug: db-primary-stale-lock
title: "Database stale lock after restart"
kind: card
genre: quirk
status: active
audience: agent
filed_in: [storage-ops, compute-nodes]
severity: warning
symptom: "Database lock remains after a restart"
links:
  - rel: quirk-of
    target: acme-infra#db-primary
bindings:
  - qid: acme-infra#db-primary
    predicate: address
    value: "192.0.2.10"
    kind: operational
  - qid: acme-infra#db-primary
    predicate: contact
    value: "ops@db-primary.example.net"
    kind: operational
---

A stale lock can survive a database restart on `192.0.2.10`. First inspect the process table; a live holder means the lock is not stale. Use `ops@db-primary.example.net` to request a review before taking action. See [[nc:db-primary-recovery]].
