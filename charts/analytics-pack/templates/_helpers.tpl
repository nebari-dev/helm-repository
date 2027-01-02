{{/*
Expand the name of the chart.
*/}}
{{- define "analytics-pack.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name (truncated to 63 chars for DNS).
If the release name contains the chart name it is used as the full name.
*/}}
{{- define "analytics-pack.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Chart name and version as used by the chart label.
*/}}
{{- define "analytics-pack.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "analytics-pack.labels" -}}
helm.sh/chart: {{ include "analytics-pack.chart" . }}
{{ include "analytics-pack.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: analytics-pack
{{- end }}

{{/*
Selector labels for the analytics engine workload
*/}}
{{- define "analytics-pack.selectorLabels" -}}
app.kubernetes.io/name: {{ include "analytics-pack.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Selector labels for the builtin PostgreSQL StatefulSet
*/}}
{{- define "analytics-pack.postgresSelectorLabels" -}}
app.kubernetes.io/name: {{ include "analytics-pack.name" . }}-postgres
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Name of the Secret this chart generates (app-secret, postgres-password, database-url).
*/}}
{{- define "analytics-pack.secretName" -}}
{{- printf "%s-secrets" (include "analytics-pack.fullname" .) }}
{{- end }}

{{/*
Secret name holding APP_SECRET under key "app-secret".
*/}}
{{- define "analytics-pack.appSecretName" -}}
{{- .Values.umami.existingSecret | default (include "analytics-pack.secretName" .) }}
{{- end }}

{{/*
Secret name holding DATABASE_URL under key "database-url".
*/}}
{{- define "analytics-pack.databaseUrlSecretName" -}}
{{- if eq .Values.postgres.mode "external" -}}
{{- required "postgres.external.existingSecret is required when postgres.mode is external" .Values.postgres.external.existingSecret -}}
{{- else -}}
{{- include "analytics-pack.secretName" . -}}
{{- end -}}
{{- end }}

{{/*
Builtin PostgreSQL service hostname.
*/}}
{{- define "analytics-pack.postgresHost" -}}
{{- printf "%s-postgres" (include "analytics-pack.fullname" .) }}
{{- end }}

{{/*
Whether the chart must generate any secret material (APP_SECRET and/or the
builtin Postgres password + DATABASE_URL).
*/}}
{{- define "analytics-pack.generateSecrets" -}}
{{- if or (not .Values.umami.existingSecret) (eq .Values.postgres.mode "builtin") -}}true{{- end -}}
{{- end }}

{{/*
Public path of the tracker script: umami.trackerScriptName normalised to a
leading slash, or Umami's default /script.js.
*/}}
{{- define "analytics-pack.trackerPath" -}}
{{- $name := .Values.umami.trackerScriptName | default "script.js" -}}
{{- printf "/%s" (trimPrefix "/" $name) -}}
{{- end }}

{{/*
Public path of the collect endpoint: umami.collectApiEndpoint or /api/send.
*/}}
{{- define "analytics-pack.collectPath" -}}
{{- $p := .Values.umami.collectApiEndpoint | default "/api/send" -}}
{{- printf "/%s" (trimPrefix "/" $p) -}}
{{- end }}

{{/*
NebariApp routing.publicRoutes, as JSON (consumed through the nebari-app
library chart's templated values). Always exposes Umami's default tracker and
collect paths plus any custom aliases, /mcp when the MCP endpoint is enabled,
/share/ when public share URLs are enabled, and nebariapp.extraPublicRoutes.
*/}}
{{- define "analytics-pack.publicRoutes" -}}
{{- $routes := list -}}
{{- $exact := list "/script.js" "/api/send" "/api/batch" (include "analytics-pack.trackerPath" .) (include "analytics-pack.collectPath" .) -}}
{{- if .Values.umami.mcpEnabled -}}{{- $exact = append $exact "/mcp" -}}{{- end -}}
{{- range $p := $exact | uniq -}}
{{- $routes = append $routes (dict "pathPrefix" $p "pathType" "Exact") -}}
{{- end -}}
{{- if .Values.umami.publicShareUrls -}}
{{- $routes = append $routes (dict "pathPrefix" "/share/" "pathType" "PathPrefix") -}}
{{- end -}}
{{- range $r := .Values.nebariapp.extraPublicRoutes -}}
{{- $routes = append $routes $r -}}
{{- end -}}
{{- $routes | toJson -}}
{{- end }}

{{/*
Deterministic website id for a domain: a UUID (version 5 / variant 8 bits)
derived from sha256(domain), so consumers can compute the id before the
bootstrap Job has run. An explicit `id` on the website entry wins.
Usage: include "analytics-pack.websiteId" (dict "domain" "nebari.local")
*/}}
{{- define "analytics-pack.websiteId" -}}
{{- $h := sha256sum .domain -}}
{{- printf "%s-%s-5%s-8%s-%s" (substr 0 8 $h) (substr 8 12 $h) (substr 13 16 $h) (substr 17 20 $h) (substr 20 32 $h) -}}
{{- end }}

{{/*
Slug used as the ConfigMap key for a website: lower-case, [a-z0-9-] only.
*/}}
{{- define "analytics-pack.websiteSlug" -}}
{{- regexReplaceAll "[^a-z0-9]+" (lower .) "-" | trimAll "-" -}}
{{- end }}

{{/*
Normalised website list: name, domain, id (explicit or derived) as JSON.
*/}}
{{- define "analytics-pack.websites" -}}
{{- $out := list -}}
{{- range $w := .Values.umami.websites -}}
{{- $domain := required "umami.websites[].domain is required" $w.domain -}}
{{- $id := $w.id | default (include "analytics-pack.websiteId" (dict "domain" $domain)) -}}
{{- $out = append $out (dict "name" ($w.name | default $domain) "domain" $domain "id" $id) -}}
{{- end -}}
{{- $out | toJson -}}
{{- end }}

{{/*
Public base URL of the pack (https://<hostname>) when the NebariApp is enabled.
*/}}
{{- define "analytics-pack.publicUrl" -}}
{{- if .Values.nebariapp.enabled -}}
{{- printf "https://%s" (tpl .Values.nebariapp.hostname .) -}}
{{- end -}}
{{- end }}
