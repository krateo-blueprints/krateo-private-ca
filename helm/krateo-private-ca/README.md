# Private certificate authority

TLS for internal connections as an option: a certificate authority of your own inside the cluster. It signs only the DNS names you list, only for
the namespaces you list, and publishes its public certificate where services need it to check a connection.

## What must exist first
Install these three in the namespace `cert-manager`, in this order:

| | Needed setting |
|---|---|
| cert-manager | `disableAutoApproval: true`. Without it cert-manager approves every request itself, and the limits below don't apply |
| cert-manager's approver-policy | none |
| trust-manager | `app.trust.namespace: cert-manager` and `app.webhook.tls.approverPolicy.enabled: true` |

Then create this blueprint, also in the namespace `cert-manager`. A second copy with the same `ca.name` is refused.

## What you choose
- `issuance`: which names may be signed, and for which namespaces. Empty at first: it signs nothing until you add an entry.
- `bundle.namespaces`: where the public certificate is published, as the ConfigMap `krateo-private-ca` with the key `ca.crt`.
- `bundle.secret`: the same public certificate also as a Secret, for software that can't read a ConfigMap. Off at first; it needs an extra setting
  in trust-manager.

```yaml
issuance:
  - name: web
    namespaces: [app]
    dnsNames: [web.app.svc]
bundle:
  namespaces: [app]
```

A service then asks for its certificate with a cert-manager `Certificate` that names the ClusterIssuer `krateo-private-ca`, the usage `server auth`
and only names from the list. A request for another name is denied. A request
from a namespace that isn't listed isn't signed either: it waits until you list it.

## Who may read what
Give services and people only the published ConfigMap or Secret with the public certificate. **Never give them the Secret `krateo-private-ca` in the
namespace `cert-manager`:** it holds the private key, and whoever has that can sign certificates for any name.

## Delete it
Move the services that use its certificates to another authority first. After the deletion nothing renews their certificates, and the published
public certificate disappears from the namespaces.

**This stays in the cluster:** the Secret `krateo-private-ca` in the namespace `cert-manager`, with the private key. Once no service needs a
certificate of this authority any more, remove it:

```sh
kubectl -n cert-manager delete secret krateo-private-ca
```

To remove the blueprint itself from your platform, read [Remove a blueprint](https://krateo-platformops.github.io/krateo-docs/next/self-service/blueprints/publish-a-blueprint#remove-a-blueprint) first.

More settings and examples: <https://github.com/krateo-blueprints/krateo-private-ca/tree/main/docs>
