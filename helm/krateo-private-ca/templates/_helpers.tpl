{{- define "krateo-private-ca.labels" -}}
app.kubernetes.io/name: krateo-private-ca
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version | replace "+" "_" }}
{{- end -}}

{{- /* The layout every object here depends on; refuse to render anything else. */ -}}
{{- define "krateo-private-ca.checkLayout" -}}
{{- if ne .Values.trustNamespace .Release.Namespace -}}
{{- fail (printf "trustNamespace must equal the release namespace (%s): trust-manager reads the CA Secret from its trust namespace, and the ClusterIssuer reads it from cert-manager's cluster resource namespace, so all three must be the same namespace" .Release.Namespace) -}}
{{- end -}}
{{- range .Values.issuance -}}
{{- if or (not .name) (not .namespaces) (not .dnsNames) -}}
{{- fail "every issuance entry needs a name, at least one namespace and at least one dnsName" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* The second Bundle writes a Secret named after itself into other namespaces. Refuse every
       combination that could write into the CA's own Secret (it holds the private key) or into
       the namespace that holds it. */ -}}
{{- define "krateo-private-ca.checkBundleSecret" -}}
{{- $s := .Values.bundle.secret -}}
{{- if not $s.name -}}
{{- fail "bundle.secret.name is required when bundle.secret.enabled is true: it is the name of the Secret written into each namespace" -}}
{{- end -}}
{{- if eq $s.name .Values.ca.name -}}
{{- fail (printf "bundle.secret.name must differ from ca.name (%s): that Secret holds the CA's private key" .Values.ca.name) -}}
{{- end -}}
{{- if eq $s.name .Values.bundle.name -}}
{{- fail (printf "bundle.secret.name must differ from bundle.name (%s): trust-manager names a target after its Bundle, so the two Bundles would write the same name" .Values.bundle.name) -}}
{{- end -}}
{{- if eq $s.name (printf "%s-bootstrap" .Values.ca.name) -}}
{{- fail (printf "bundle.secret.name must differ from the bootstrap Issuer name (%s-bootstrap)" .Values.ca.name) -}}
{{- end -}}
{{- if not $s.namespaces -}}
{{- fail "bundle.secret.namespaces needs at least one namespace when bundle.secret.enabled is true" -}}
{{- end -}}
{{- if or (has .Release.Namespace $s.namespaces) (has .Values.trustNamespace $s.namespaces) -}}
{{- fail (printf "bundle.secret.namespaces must not contain the release namespace (%s): the CA's own Secret lives there" .Release.Namespace) -}}
{{- end -}}
{{- end -}}
