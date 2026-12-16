---
uid: 01a28096-000d-7c9d-be31-a41c681ed383
slug: db-primary-restart-review
title: "Database restart review"
kind: card
genre: incident
status: active
audience: shared
filed_in: [storage-ops]
occurred_at: "2025-01-05T11:10:00Z"
links:
  - rel: incident-on
    target: acme-infra#db-primary
---

During a scheduled restart, a stale lock delayed service readiness. The operator checked the holder before escalating; no data changes were needed. Follow up by rehearsing [[nc:db-primary-recovery]] on a disposable replica.
