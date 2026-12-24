---
type: Configuration
title: krateo-private-ca — configuration
description: The values surface: the CA, cert-manager's service account, the issuance entries, the optional maximum duration, the bundle, and the trust namespace.
resource: oci://ghcr.io/krateo-blueprints/charts/krateo-private-ca
tags: [configuration]
timestamp: 2026-11-11T00:00:00Z
---

# Configuration

| value | default | meaning |
|---|---|---|
| `ca.name` | `krateo-private-ca` | the ClusterIssuer, the CA Certificate and its Secret |
| `ca.commonName` / `duration` / `renewBefore` | `Krateo Private CA` / `87600h` / `720h` | |
| `ca.privateKey.{algorithm,size}` | `ECDSA` / `256` | |
| `certManager.serviceAccount.{name,namespace}` | `cert-manager` / `cert-manager` | the requester the policies are granted to |
| `issuance[]` | `[]` | `{name, namespaces[], dnsNames[]}`: one policy each; empty signs nothing |
| `maxDuration` | `""` | optional bound; when set, consumers' Certificates must set `spec.duration` |
| `bundle.{enabled,name,key,namespaces[]}` | `true`, `krateo-private-ca`, `ca.crt`, `[]` | the published ConfigMap |
| `bundle.secret.{enabled,name,key,namespaces[]}` | `false`, `""`, `ca.crt`, `[]` | optional: the same certificate also as a Secret, from a second Bundle; see below |
| `trustNamespace` | `cert-manager` | trust-manager's trust namespace; must equal the release namespace |

## The certificate also as a Secret (`bundle.secret`)

Off by default. When `bundle.secret.enabled` is true the chart renders a second `Bundle`, named
`bundle.secret.name`, with only a Secret target: trust-manager writes a Secret of that name, key
`bundle.secret.key`, into every namespace in `bundle.secret.namespaces`. The ConfigMap Bundle is not
changed. The source is `tls.crt` of the CA's Secret, never `tls.key`.

trust-manager names every target after its Bundle, and the CA's own Secret (`ca.name`, in the release
namespace) holds the private key. The render therefore refuses, naming the key: no `name`; a `name`
equal to `ca.name`, `bundle.name` or `<ca.name>-bootstrap`; no `namespaces`; the release namespace in
`namespaces`.

If a Secret of this name already exists in a listed namespace, trust-manager takes it over: it adds its key, becomes its owner, and when the Bundle goes the whole Secret is deleted, including keys that were there before (measured, trust-manager v0.20.0). Choose a name nothing else uses.

Outside this chart, trust-manager's own release must allow exactly this Secret name, or the Bundle
reports `Synced=False` (reason `SyncSecretTargetFailed`, the message says trust-manager is forbidden to patch that Secret) and no Secret appears (measured, trust-manager v0.20.0):

```yaml
secretTargets:
  enabled: true
  authorizedSecrets:
    - <the value of bundle.secret.name>
```

`secretTargets.enabled` is off in trust-manager by default. Configuring `authorizedSecrets` grants
trust-manager read access to every Secret in its scope (cluster-wide, or the namespaces of
`app.targetNamespaces` plus the trust namespace); only create, patch and delete are limited to the
listed names. List this one name, not `authorizedSecretsAll`.

To limit that read access, run trust-manager with `app.targetNamespaces`: it then gets Roles in those namespaces (plus its own) instead of a ClusterRole. Every namespace in `bundle.secret.namespaces` must be in that list, and must exist before trust-manager starts.

Switching the option off removes the second Bundle; the Secrets it wrote are owned by it, so Kubernetes deletes them. Remove the name from `authorizedSecrets` afterwards.
