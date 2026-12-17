{{/*
Labels on every object this chart renders (not on the CVAT chart's, which
carry their own). Fixed rather than per-version, so a pack upgrade does not
restart Postgres for a label change.
*/}}
{{- define "nebari-cvat-pack.labels" -}}
app.kubernetes.io/name: cvat
app.kubernetes.io/part-of: cvat
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
The NebariApp's name. The nebari-operator derives the rest from it: the
Keycloak client <namespace>-<name>, its Secret <name>-oidc-client, the route
<name>-route and the gateway listener tls-<name>-<namespace>.
*/}}
{{- define "nebari-cvat-pack.appName" -}}
cvat
{{- end }}

{{/* The Keycloak client the operator creates for the NebariApp. Used only
     where a literal is unavoidable (the SecurityPolicy's azp rule); CVAT
     reads the client id from the operator's Secret. */}}
{{- define "nebari-cvat-pack.clientID" -}}
{{ printf "%s-%s" .Release.Namespace (include "nebari-cvat-pack.appName" .) }}
{{- end }}

{{- define "nebari-cvat-pack.oidcSecret" -}}
{{ printf "%s-oidc-client" (include "nebari-cvat-pack.appName" .) }}
{{- end }}

{{/*
Keycloak realm URLs, from global.login.keycloak. These helpers read only
.Values.global, so they give the same answer in this chart and inside the
CVAT chart, whose backend env (cvat.cvat.backend.extensionEnv in
values.yaml) includes them through tpl.
  public:   what the browser and the token's iss use
  internal: what the gateway's control plane and CVAT use to fetch tokens
            and keys (the in-cluster Service; the public URL if unset)
*/}}
{{- define "nebari-cvat-pack.realmPublic" -}}
{{- $kc := .Values.global.login.keycloak -}}
{{- printf "%s/realms/%s" (required "global.login.keycloak.url is required: Keycloak's public URL, e.g. https://keycloak.example.com" $kc.url | trimSuffix "/") $kc.realm -}}
{{- end }}

{{- define "nebari-cvat-pack.realmInternal" -}}
{{- $kc := .Values.global.login.keycloak -}}
{{- printf "%s/realms/%s" ($kc.internalURL | default $kc.url | trimSuffix "/") $kc.realm -}}
{{- end }}

{{/* The token issuer (iss) CVAT and the gateway's JWT rule check. Keycloak
     with a fixed hostname puts its public URL there, whichever endpoint
     minted the token. */}}
{{- define "nebari-cvat-pack.tokenIssuer" -}}
{{ include "nebari-cvat-pack.realmPublic" . }}
{{- end }}

{{- define "nebari-cvat-pack.jwksURI" -}}
{{ include "nebari-cvat-pack.realmInternal" . }}/protocol/openid-connect/certs
{{- end }}

{{/* The gateway peer for the NetworkPolicies: the Envoy proxy pods of the
     shared gateway. */}}
{{- define "nebari-cvat-pack.gatewayPeer" -}}
- namespaceSelector:
    matchLabels:
      kubernetes.io/metadata.name: {{ .Values.gateway.namespace }}
  podSelector:
    matchLabels:
      gateway.envoyproxy.io/owning-gateway-name: {{ .Values.gateway.name }}
{{- end }}

{{/* The CVAT chart's Services are named after the release. */}}
{{- define "nebari-cvat-pack.backendService" -}}
{{ printf "%s-backend-service" .Release.Name }}
{{- end }}

{{- define "nebari-cvat-pack.frontendService" -}}
{{ printf "%s-frontend-service" .Release.Name }}
{{- end }}

{{/* The ServiceAccount the CVAT chart's backend pods run as: one name, read
     from the CVAT chart's own value, so the two cannot drift. */}}
{{- define "nebari-cvat-pack.serviceAccountName" -}}
{{ .Values.cvat.cvat.backend.serviceAccount.name }}
{{- end }}

{{/* The account the frontend, OPA, Kvrocks and Postgres run as (a CVAT
     chart value, read by this pack's patch and by postgres.yaml). */}}
{{- define "nebari-cvat-pack.servicesAccountName" -}}
{{ .Values.cvat.cvat.serviceAccountName }}
{{- end }}
