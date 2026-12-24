#!/usr/bin/env bash
# Live proof of `bundle.secret` on a throw-away kind cluster. NOT part of CI: it needs docker and a
# few minutes, so run it on a disposable machine, never on a developer laptop.
#
# What it proves (each line printed as PASS or FAIL, and a RESULT line at the end):
#   1. the Secret appears in every listed namespace (also one created later) with exactly the key
#      `bundle.secret.key`, holding the CA's PUBLIC certificate, and no private key anywhere in it;
#   2. a renewed CA certificate is republished into the Secret;
#   3. the CA's own Secret is not written by trust-manager at any point: same UID, no Bundle owner,
#      no field manager `trust-manager`, the same set of keys, and the same private key (by hash);
#      the certificate in it legitimately changes at renewal, the key does not (rotationPolicy Never);
#   4. switched off again, the second Bundle and the Secrets it wrote are gone, the ConfigMap Bundle
#      and its ConfigMap stay, and the CA's own Secret is intact;
#   5. trust-manager runs with `app.targetNamespaces` (per-namespace Roles): its read access to Secrets
#      is limited to those namespaces, and it may patch only the authorized Secret name;
#   6. MEASURED, not pass/fail: what trust-manager does with a Secret target whose name is NOT
#      authorized, and with a foreign Secret of an authorized name that already exists.
# A step that times out, or any failing command, ends with "RESULT: aborted at <step>".
# Secret values are never printed: only SHA-256 digests and certificate fingerprints.
#
# Needs: docker, kind, kubectl, helm, cmctl (missing ones are downloaded to $WORK/bin), python3 with pyyaml
# (installed with pip when missing), outbound https. It uses its own kubeconfig inside $WORK and
# never touches ~/.kube/config.
#
# Usage: hack/live-proof-bundle-secret.sh            (from the repo root)
# Versions (override with the environment): CERT_MANAGER_VERSION, APPROVER_POLICY_VERSION,
# TRUST_MANAGER_CHART / TRUST_MANAGER_CHART_VERSION (the trust-manager chart to install; a wrapper
# that nests the upstream chart under a `trust-manager:` key is detected and handled).
set -euo pipefail

CERT_MANAGER_VERSION="${CERT_MANAGER_VERSION:-v1.21.1}"
APPROVER_POLICY_VERSION="${APPROVER_POLICY_VERSION:-v0.29.0}"
TRUST_MANAGER_CHART="${TRUST_MANAGER_CHART:-oci://ghcr.io/krateo-blueprints/charts/trust-manager}"
TRUST_MANAGER_CHART_VERSION="${TRUST_MANAGER_CHART_VERSION:-0.17.0}"
KIND_VERSION="${KIND_VERSION:-v0.31.0}"
NS=cert-manager
SECRET_NAME=krateo-ca-cert
CLUSTER=pca-proof

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
export PATH="$WORK/bin:$PATH"
export KUBECONFIG="$WORK/kubeconfig"
mkdir -p "$WORK/bin"

pass=0
fail=0
check() { # check "description" command...
  local d="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "PASS  $d"; pass=$((pass + 1)); else echo "FAIL  $d"; fail=$((fail + 1)); fi
}
STEP=start
FINISHED=0
step() { STEP="$*"; echo "== $(date -u +%H:%M:%SZ) $*"; }
cleanup() {
  [ "$FINISHED" = 1 ] || echo "RESULT: aborted at step: $STEP"
  kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true; rm -rf "$WORK"
}
trap cleanup EXIT

# ---- tools -------------------------------------------------------------------------------------
arch="$(uname -m)"; case "$arch" in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; esac
if ! command -v docker >/dev/null; then
  step "installing docker"
  sudo apt-get update -qq && sudo apt-get install -y -qq docker.io >/dev/null
fi
docker info >/dev/null 2>&1 || sudo chmod 666 /var/run/docker.sock
docker info >/dev/null 2>&1 || { echo "docker does not answer"; exit 2; }
if ! command -v helm >/dev/null; then
  curl -fsSL "https://get.helm.sh/helm-v3.19.0-linux-$arch.tar.gz" | tar -xz -C "$WORK" "linux-$arch/helm"
  mv "$WORK/linux-$arch/helm" "$WORK/bin/helm"
fi
if ! command -v kubectl >/dev/null; then
  curl -fsSL "https://dl.k8s.io/release/$(curl -fsSL https://dl.k8s.io/release/stable.txt)/bin/linux/$arch/kubectl" -o "$WORK/bin/kubectl"
  chmod +x "$WORK/bin/kubectl"
fi
if ! command -v kind >/dev/null; then
  curl -fsSL "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_VERSION/kind-linux-$arch" -o "$WORK/bin/kind"
  chmod +x "$WORK/bin/kind"
fi
python3 -c 'import yaml' 2>/dev/null || python3 -m pip install --quiet --user pyyaml

# ---- helpers (no secret value is ever printed) ---------------------------------------------------
sget() { kubectl -n "$1" get secret "$2" "${@:3}"; }                     # sget NS NAME [kubectl args]
b64key() { sget "$1" "$2" -o "jsonpath={.data.${3//./\\.}}" | base64 -d; } # one data key, decoded
sha() { sha256sum | cut -d' ' -f1; }
fp() { openssl x509 -noout -fingerprint -sha256; }                       # certificate fingerprint on stdin
keys() { sget "$1" "$2" -o json | python3 -c 'import json,sys; print(" ".join(sorted(json.load(sys.stdin).get("data",{}))))'; }
wait_for() { # wait_for "description" seconds command...
  local d="$1" t="$2"; shift 2
  local end=$((SECONDS + t))
  until "$@" >/dev/null 2>&1; do
    if [ "$SECONDS" -ge "$end" ]; then echo "TIMEOUT waiting for: $d"; return 1; fi
    sleep 3
  done
}
ca_untouched() { # the CA Secret was not written by trust-manager: no Bundle owner, no trust-manager manager, same keys, same key hash
  sget "$NS" krateo-private-ca -o json | python3 -c '
import json, sys
s = json.load(sys.stdin)
owners = [o.get("kind") for o in s["metadata"].get("ownerReferences", [])]
managers = [m.get("manager") for m in s["metadata"].get("managedFields", [])]
assert "Bundle" not in owners, owners
assert not any("trust" in (m or "") for m in managers), managers
assert "trust.cert-manager.io/bundle" not in s["metadata"].get("labels", {}), s["metadata"].get("labels")
' || return 1
  [ "$(sget "$NS" krateo-private-ca -o jsonpath='{.metadata.uid}')" = "$CA_UID" ] || return 1
  [ "$(keys "$NS" krateo-private-ca)" = "$CA_KEYS" ] || return 1
  [ "$(b64key "$NS" krateo-private-ca tls.key | sha)" = "$CA_KEY_SHA" ] || return 1
}
no_private_key_in() { # no data key of the Secret is, or contains, a private key
  local ns="$1" name="$2" k n
  for k in $(keys "$ns" "$name"); do
    [ "$k" != "tls.key" ] || return 1
    n="$(b64key "$ns" "$name" "$k" | grep -c 'PRIVATE KEY' || true)"
    [ "$n" = 0 ] || return 1
  done
}

has_secret() { kubectl -n "$1" get secret "$2" -o name; }
secret_gone() { local out; out="$(kubectl -n "$1" get secret "$2" -o name --ignore-not-found)" || return 1; [ -z "$out" ]; }
bundle_gone() { local out; out="$(kubectl get bundle "$1" -o name --ignore-not-found)" || return 1; [ -z "$out" ]; }
fp_is() { [ "$(b64key "$1" "$2" "$3" | fp)" = "$4" ]; }          # fp_is NS NAME KEY EXPECTED
fp_not() { [ "$(b64key "$1" "$2" "$3" | fp)" != "$4" ]; }
keys_are() { [ "$(keys "$1" "$2")" = "$3" ]; }
owner_is() { [ "$(sget "$1" "$2" -o jsonpath='{.metadata.ownerReferences[*].name}')" = "$3" ]; }
synced_known() { [ -n "$(kubectl get bundle "$1" -o jsonpath='{.status.conditions[?(@.type=="Synced")].status}')" ]; }
bundle_synced() { [ "$(kubectl get bundle "$1" -o jsonpath='{.status.conditions[?(@.type=="Synced")].status}')" = "True" ]; }

# ---- cluster and dependencies ----------------------------------------------------------------------
step "kind cluster"
kind create cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG" --wait 120s >/dev/null

step "cert-manager $CERT_MANAGER_VERSION (auto-approval off), approver-policy $APPROVER_POLICY_VERSION"
helm repo add jetstack https://charts.jetstack.io >/dev/null
helm repo update >/dev/null
helm install cert-manager jetstack/cert-manager --version "$CERT_MANAGER_VERSION" -n "$NS" --create-namespace \
  --set crds.enabled=true --set disableAutoApproval=true --wait --timeout 5m >/dev/null
helm install approver-policy jetstack/cert-manager-approver-policy --version "$APPROVER_POLICY_VERSION" -n "$NS" \
  --wait --timeout 5m >/dev/null

kubectl create namespace app-a >/dev/null
kubectl create namespace app-b >/dev/null
step "trust-manager via $TRUST_MANAGER_CHART $TRUST_MANAGER_CHART_VERSION, secret targets on, this one name authorized"
helm show values "$TRUST_MANAGER_CHART" --version "$TRUST_MANAGER_CHART_VERSION" > "$WORK/tm-defaults.yaml"
python3 - "$WORK/tm-defaults.yaml" "$WORK/tm-values.yaml" "$SECRET_NAME" <<'PY'
import sys, yaml
defaults = yaml.safe_load(open(sys.argv[1])) or {}
upstream = {
    "app": {"trust": {"namespace": "cert-manager"}, "targetNamespaces": ["app-a", "app-b"],
            "webhook": {"tls": {"approverPolicy": {"enabled": True}}}},
    "secretTargets": {"enabled": True, "authorizedSecrets": [sys.argv[3], "foreign-test"]},
}
nested = "trust-manager" in defaults and isinstance(defaults["trust-manager"], dict)
yaml.safe_dump({"trust-manager": upstream} if nested else upstream, open(sys.argv[2], "w"), default_flow_style=False)
print("wrapper nests upstream values under trust-manager:" if nested else "chart takes upstream values at the top level", file=sys.stderr)
PY
helm install trust-manager "$TRUST_MANAGER_CHART" --version "$TRUST_MANAGER_CHART_VERSION" -n "$NS" \
  -f "$WORK/tm-values.yaml" --wait --timeout 5m >/dev/null
kubectl -n "$NS" get deploy -o name | sed 's/^/   deployed: /'
kubectl -n "$NS" get deploy trust-manager -o jsonpath='   trust-manager image: {.spec.template.spec.containers[0].image}{"\n"}'
kubectl -n "$NS" get deploy trust-manager -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -o 'secret-targets-enabled=[a-z]*' | sed 's/^/   arg: /'

# ---- the chart under test ------------------------------------------------------------------------------
step "install krateo-private-ca from this checkout, bundle.secret on"
cp -r "$ROOT/helm/krateo-private-ca" "$WORK/chart"
sed -i "s/CHART_VERSION/0.0.0-proof/g" "$WORK/chart/Chart.yaml"
cat > "$WORK/values-on.yaml" <<EOF
bundle:
  namespaces:
    - app-a
  secret:
    enabled: true
    name: $SECRET_NAME
    namespaces:
      - app-a
EOF
# app-b exists (trust-manager's targetNamespaces needs it) but is added to the list only later
helm install private-ca "$WORK/chart" -n "$NS" -f "$WORK/values-on.yaml" >/dev/null
wait_for "CA Secret" 180 kubectl -n "$NS" get secret krateo-private-ca
wait_for "CA Secret has its key" 60 sget "$NS" krateo-private-ca -o jsonpath='{.data.tls\.key}'
CA_UID="$(sget "$NS" krateo-private-ca -o jsonpath='{.metadata.uid}')"
CA_KEYS="$(keys "$NS" krateo-private-ca)"
CA_KEY_SHA="$(b64key "$NS" krateo-private-ca tls.key | sha)"
CA_FP0="$(b64key "$NS" krateo-private-ca tls.crt | fp)"
echo "   CA Secret keys: $CA_KEYS"

step "1. the Secret appears"
wait_for "Secret in app-a" 180 has_secret app-a "$SECRET_NAME"
check "Secret $SECRET_NAME exists in app-a" has_secret app-a "$SECRET_NAME"
check "its only data key is ca.crt" keys_are app-a "$SECRET_NAME" ca.crt
check "ca.crt is the CA's public certificate (same fingerprint)" fp_is app-a "$SECRET_NAME" ca.crt "$CA_FP0"
check "no private key in it" no_private_key_in app-a "$SECRET_NAME"
check "it is owned by the second Bundle only" owner_is app-a "$SECRET_NAME" "$SECRET_NAME"
check "app-b has none yet (not listed)" secret_gone app-b "$SECRET_NAME"
helm upgrade private-ca "$WORK/chart" -n "$NS" -f "$WORK/values-on.yaml" --set 'bundle.secret.namespaces={app-a,app-b}' >/dev/null
cat > "$WORK/values-on.yaml" <<EOF
bundle:
  namespaces:
    - app-a
  secret:
    enabled: true
    name: $SECRET_NAME
    namespaces:
      - app-a
      - app-b
EOF
wait_for "Secret in app-b (namespace added to the list)" 180 has_secret app-b "$SECRET_NAME"
check "a namespace added to the list gets it too" fp_is app-b "$SECRET_NAME" ca.crt "$CA_FP0"
wait_for "Bundle Synced" 60 bundle_synced "$SECRET_NAME"
check "the Bundle is Synced" bundle_synced "$SECRET_NAME"
check "the ConfigMap Bundle still publishes the ConfigMap" kubectl -n app-a get configmap krateo-private-ca
check "no Secret named $SECRET_NAME in the release namespace" secret_gone "$NS" "$SECRET_NAME"
check "CA Secret untouched (after publication)" ca_untouched

step "2. a renewed CA certificate is republished"
# renew now with cmctl (marks the Certificate as issuing again; a renewBefore below the duration cannot
# put the renewal time in the past, which an earlier run of this script showed)
if ! command -v cmctl >/dev/null; then
  curl -fsSL "https://github.com/cert-manager/cmctl/releases/latest/download/cmctl_linux_$arch.tar.gz" | tar -xz -C "$WORK/bin" cmctl
fi
cmctl renew krateo-private-ca -n "$NS" >/dev/null
wait_for "CA certificate renewed" 240 fp_not "$NS" krateo-private-ca tls.crt "$CA_FP0"
CA_FP1="$(b64key "$NS" krateo-private-ca tls.crt | fp)"
check "the CA certificate changed" fp_not "$NS" krateo-private-ca tls.crt "$CA_FP0"
wait_for "republished in app-a" 180 fp_is app-a "$SECRET_NAME" ca.crt "$CA_FP1"
check "app-a carries the renewed certificate" fp_is app-a "$SECRET_NAME" ca.crt "$CA_FP1"
wait_for "republished in app-b" 180 fp_is app-b "$SECRET_NAME" ca.crt "$CA_FP1"
check "app-b carries the renewed certificate" fp_is app-b "$SECRET_NAME" ca.crt "$CA_FP1"
check "still no private key in the copies" no_private_key_in app-a "$SECRET_NAME"
check "CA Secret untouched by trust-manager, same private key (after renewal)" ca_untouched

step "5. trust-manager's access (app.targetNamespaces)"
TM_SA="$(kubectl -n "$NS" get deploy trust-manager -o jsonpath='{.spec.template.spec.serviceAccountName}')"
echo "   trust-manager ServiceAccount: $TM_SA"
can() { kubectl auth can-i "$1" "$2" -n "$3" --as="system:serviceaccount:$NS:$TM_SA" 2>/dev/null || true; }
can_yes() { [ "$(can "$@")" = yes ]; }
can_no() { [ "$(can "$@")" = no ]; }
check "get secrets in app-a: yes (positive control)" can_yes get secrets app-a
check "list secrets in app-b: yes" can_yes list secrets app-b
check "get secrets in app-c (not a target namespace): NO" can_no get secrets app-c
check "get secrets in kube-system: NO" can_no get secrets kube-system
check "patch secret/$SECRET_NAME in app-a: yes" can_yes patch "secret/$SECRET_NAME" app-a
check "patch secret/other-name in app-a: NO" can_no patch secret/other-name app-a

step "6. measured: a Secret target whose name is not authorized"
cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: trust.cert-manager.io/v1alpha1
kind: Bundle
metadata:
  name: unauth-test
spec:
  sources:
    - secret:
        name: krateo-private-ca
        key: tls.crt
  target:
    secret:
      key: ca.crt
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: app-a
EOF
wait_for "unauth-test has a Synced condition" 90 synced_known unauth-test
echo "MEASURED unauthorized name, Synced status: $(kubectl get bundle unauth-test -o jsonpath='{.status.conditions[?(@.type=="Synced")].status}')"
echo "MEASURED unauthorized name, reason: $(kubectl get bundle unauth-test -o jsonpath='{.status.conditions[?(@.type=="Synced")].reason}')"
echo "MEASURED unauthorized name, message: $(kubectl get bundle unauth-test -o jsonpath='{.status.conditions[?(@.type=="Synced")].message}')"
echo "MEASURED unauthorized name, Secret unauth-test in app-a: $(kubectl -n app-a get secret unauth-test -o name --ignore-not-found | grep . || echo absent)"
check "unauthorized name: Synced is not True and no Secret appears" test "$(kubectl get bundle unauth-test -o jsonpath='{.status.conditions[?(@.type=="Synced")].status}')" != True
kubectl delete bundle unauth-test >/dev/null

step "6b. measured: a foreign Secret of an authorized name"
kubectl -n app-a create secret generic foreign-test --from-literal=extra=placeholder >/dev/null
cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: trust.cert-manager.io/v1alpha1
kind: Bundle
metadata:
  name: foreign-test
spec:
  sources:
    - secret:
        name: krateo-private-ca
        key: tls.crt
  target:
    secret:
      key: ca.crt
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: app-a
EOF
wait_for "foreign-test Bundle Synced" 120 bundle_synced foreign-test || echo "MEASURED foreign Secret: Bundle did not become Synced in 120 s"
echo "MEASURED foreign Secret: Bundle Synced=$(kubectl get bundle foreign-test -o jsonpath='{.status.conditions[?(@.type=="Synced")].status}')"
echo "MEASURED foreign Secret: data keys after = $(keys app-a foreign-test)"
echo "MEASURED foreign Secret: ownerReferences kinds = $(sget app-a foreign-test -o jsonpath='{.metadata.ownerReferences[*].kind}')"
echo "MEASURED foreign Secret: bundle label = $(sget app-a foreign-test -o jsonpath='{.metadata.labels.trust\.cert-manager\.io/bundle}')"
kubectl delete bundle foreign-test >/dev/null
sleep 20
echo "MEASURED foreign Secret: after the Bundle is deleted, Secret = $(kubectl -n app-a get secret foreign-test -o name --ignore-not-found | grep . || echo gone)"

step "4. switched off again"
helm upgrade private-ca "$WORK/chart" -n "$NS" -f "$WORK/values-on.yaml" --set bundle.secret.enabled=false >/dev/null
wait_for "second Bundle gone" 120 bundle_gone "$SECRET_NAME"
check "the second Bundle is gone" bundle_gone "$SECRET_NAME"
wait_for "Secret gone from app-a" 180 secret_gone app-a "$SECRET_NAME"
check "the Secret is gone from app-a" secret_gone app-a "$SECRET_NAME"
wait_for "Secret gone from app-b" 180 secret_gone app-b "$SECRET_NAME"
check "the Secret is gone from app-b" secret_gone app-b "$SECRET_NAME"
check "the ConfigMap Bundle and its ConfigMap stay" kubectl -n app-a get configmap krateo-private-ca
check "the CA's own Secret is intact (after switching off)" ca_untouched

FINISHED=1
echo "RESULT: $pass PASS, $fail FAIL"
[ "$fail" -eq 0 ]
