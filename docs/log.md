---
type: Log
title: krateo-private-ca — log
description: Curated history of krateo-private-ca.
resource: oci://ghcr.io/krateo-blueprints/charts/krateo-private-ca
tags: [log]
timestamp: 2026-11-11T00:00:00Z
---

# Log

## 2026-11-11 — 0.1.0

First release. Designed as an umbrella with approver-policy and trust-manager as subcharts, it could
not install (one release cannot carry a CRD and resources of its kind), so it ships only its own
resources and the dependencies are installed first. Validated on GKE: see [usage](usage.md).

## 2026-12-24 — 0.2.0

Optional `bundle.secret`: the CA certificate also as a Secret, from a second Bundle of its own with its
own name (off by default; the ConfigMap Bundle and the default render are unchanged). The render
refuses a missing name, a name equal to `ca.name`, `bundle.name` or the bootstrap Issuer name, no
namespaces, and the release namespace in the list. trust-manager needs `secretTargets.enabled` and the
name in `authorizedSecrets`: see [configuration](configuration.md).

## 2026-12-29 — 0.2.2

Text fields are checked and quoted: names, namespaces, keys and durations have a pattern and a maximum
length in `values.schema.json`, and the templates quote them, lists item by item. The rendered objects
are unchanged. `issuance[].namespaces` keeps the wildcard `*` that approver-policy accepts (`team-*`).
