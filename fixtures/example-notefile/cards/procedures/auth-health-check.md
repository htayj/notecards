---
uid: 01a28096-000d-7a46-a6d2-88ac4c569423
slug: auth-health-check
title: "Check the identity endpoint"
kind: card
genre: procedure
status: active
audience: agent
filed_in: [compute-nodes, network-edge]
verification: "The identity health endpoint reports ready"
links:
  - rel: procedure-for
    target: acme-infra#auth
---

Query `auth.example.org` and verify the expected service status without sending credentials. The example compute host at `192.0.2.20` is a separate check, not a fallback identity provider.
