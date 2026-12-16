---
uid: 01a28096-000d-7a5b-a5f1-7822e7fe4de4
slug: single-primary-recovery
title: "Recover one database primary at a time"
kind: card
genre: decision
status: active
audience: shared
filed_in: [storage-ops, compute-nodes]
decided_at: "2025-01-03T09:00:00Z"
links:
  - rel: rationale-for
    target: acme-infra#db-primary
---

We chose a single-writer recovery procedure so two operators cannot promote different copies simultaneously. This trades some recovery speed for an unambiguous source of truth. Revisit the decision if automatic fencing becomes available.
