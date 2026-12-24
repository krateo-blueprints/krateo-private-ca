---
type: Usage
title: krateo-private-ca — usage
description: Install cert-manager without auto-approval, approver-policy and trust-manager, then this chart; request a certificate from the issuer and trust the published bundle.
resource: oci://ghcr.io/krateo-blueprints/charts/krateo-private-ca
tags: [usage]
timestamp: 2026-11-14T00:00:00Z
---

# Usage

## Install order

```console
$ helm install cert-manager jetstack/cert-manager --version v1.21.3 -n cert-manager --create-namespace \
    --set crds.enabled=true --set disableAutoApproval=true
$ helm install approver-policy jetstack/cert-manager-approver-policy --version v0.29.0 -n cert-manager
$ helm install trust-manager jetstack/trust-manager --version v0.26.0 -n cert-manager \
    --set app.trust.namespace=cert-manager --set app.webhook.tls.approverPolicy.enabled=true
$ helm install private-ca oci://ghcr.io/krateo-blueprints/charts/krateo-private-ca --version 0.1.0 \
    -n cert-manager -f values.yaml
```

One Helm release cannot carry a CRD and resources of its kind, so the dependencies are separate
releases. trust-manager's own webhook certificate needs approval too, which its
`app.webhook.tls.approverPolicy.enabled` provides.

## A cluster whose cert-manager already approves automatically

The issuance policies constrain nothing while cert-manager's built-in approver runs: it approves every
`CertificateRequest`, for every issuer, before approver-policy is consulted. Check the controller's
arguments, not the Helm values, because the flag is what governs:

```console
$ kubectl -n cert-manager get deploy cert-manager \
    -o jsonpath='{.spec.template.spec.containers[0].args}'
```

`disableAutoApproval=true` renders `--controllers=-certificaterequests-approver` (cert-manager chart
v1.21.3). No `--controllers` argument, or one that does not disable `certificaterequests-approver`,
means auto-approval is **on** and this chart must not be installed yet.

Turning auto-approval off on such a cluster is a staged change, not a toggle: from that moment only a
`CertificateRequestPolicy` can approve, so the certificates it already renews (an ACME-issued portal
certificate, for example) stall unless a policy covers their issuer first. The order is: install
approver-policy, add a policy for **every** issuer already in use, confirm one renewal is approved by
policy, then set `disableAutoApproval=true`, then install trust-manager and this chart. Rehearse it on
a disposable copy with the same issuers first.

## Consuming

A consumer creates a `Certificate` with `issuerRef: {kind: ClusterIssuer, name: krateo-private-ca}`
and only the DNS names its issuance entry allows. Clients mount the ConfigMap `<bundle.name>` key
`ca.crt` as their CA file.

## Measured (GKE, cert-manager v1.21.3, approver-policy v0.29.0, trust-manager v0.26.0)

| request | result |
|---|---|
| allowed name, allowed namespace | Approved by the issuance policy, issued |
| `evil.example.com`, allowed namespace | Denied (`spec.allowed.dnsNames.values`) |
| allowed name, other namespace | never approved (no policy selects it), never signed |
| leaf against the published bundle | `openssl verify` OK; the leaf carries an Authority Key Identifier |
| `maxDuration` set, Certificate without `spec.duration` | Denied (`spec.constraints.maxDuration: Invalid value: "nil"`) |

## If a certificate is not issued

Look at the `CertificateRequest` first (`kubectl describe certificaterequest -n <namespace>`), not at the
`Certificate`: the approval decision is on the request.

| what you see | meaning (measured with approver-policy v0.29.0, cert-manager's own approver limited to other issuers) |
|---|---|
| request `Denied` | the name is not in any issuance entry, or the request asks for more than the entry allows; the condition message names the field |
| request stays pending, no error | no policy covers its namespace; the request is ignored, not denied, and it is issued by itself seconds after an issuance entry covering it is added (measured: 6 s). Nothing else to do |

After a `Denied` request, cert-manager waits before it creates the next one: up to 1 hour the first
time, and longer with every further refusal (measured: 2 hours after the second attempt). This also
holds when the policy was corrected in the meantime, so a fix is not seen at once.

To end the wait for a denied request, correct the entry, delete the denied `CertificateRequest` and then run
`cmctl renew <certificate> -n <namespace>` once: the certificate was issued at once (measured once). Without deleting the
request, the first `cmctl renew` still met the old denied one and had to be run a second time (measured once).
