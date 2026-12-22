{{/*
Expand the name of the chart.
*/}}
{{- define "nebari-lgtm-pack.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "nebari-lgtm-pack.fullname" -}}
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
Create chart name and version as used by the chart label.
*/}}
{{- define "nebari-lgtm-pack.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "nebari-lgtm-pack.labels" -}}
helm.sh/chart: {{ include "nebari-lgtm-pack.chart" . }}
{{ include "nebari-lgtm-pack.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "nebari-lgtm-pack.selectorLabels" -}}
app.kubernetes.io/name: {{ include "nebari-lgtm-pack.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
OIDC client secret name (created by nebari-operator).
Pattern: <fullname>-oidc-client
This helper hardcodes the chart name instead of using .Chart.Name so it
produces the correct name even when evaluated via tpl in subchart context
(where .Chart.Name would be the subchart's name, not the parent's).
*/}}
{{- define "nebari-lgtm-pack.oidc-secret-name" -}}
{{- $chartName := "nebari-lgtm-pack" -}}
{{- if contains $chartName .Release.Name -}}
{{- printf "%s-oidc-client" .Release.Name -}}
{{- else -}}
{{- printf "%s-%s-oidc-client" .Release.Name $chartName -}}
{{- end -}}
{{- end }}

{{/*
Keycloak OIDC base URL for constructing auth/token/userinfo endpoints.
Modern KeycloakX (v17+) uses "/" as the base path by default.
Set nebariapp.keycloakBasePath to "/auth" for legacy Keycloak installations.
*/}}
{{- define "nebari-lgtm-pack.keycloak-oidc-url" -}}
https://{{ .Values.nebariapp.keycloakHostname }}{{ .Values.nebariapp.keycloakBasePath }}/realms/{{ .Values.nebariapp.keycloakRealm | default "nebari" }}/protocol/openid-connect
{{- end }}

{{/*
Monolithic Mimir base configuration. mimir.extraConfig is deep-merged over
this in templates/mimir/configmap.yaml. Filesystem storage is valid here
because a single process owns the single /data volume — unlike distributed
mode, where a filesystem "bucket" is invisible to every other component
(issue #22).
*/}}
{{- define "nebari-lgtm-pack.mimir-monolithic-config" -}}
multitenancy_enabled: false

server:
  http_listen_port: 8080
  grpc_listen_port: 9095

# Classic architecture (no Kafka-backed ingest), matching the distributed
# mode's settings.
ingest_storage:
  enabled: false

# Single-process rings: every component talks to itself.
ingester:
  ring:
    instance_addr: 127.0.0.1
    kvstore:
      store: memberlist
    replication_factor: 1

distributor:
  ring:
    instance_addr: 127.0.0.1
    kvstore:
      store: memberlist

store_gateway:
  sharding_ring:
    replication_factor: 1

blocks_storage:
  backend: filesystem
  filesystem:
    dir: /data/blocks
  bucket_store:
    sync_dir: /data/tsdb-sync
  tsdb:
    dir: /data/tsdb

compactor:
  data_dir: /data/compactor
  sharding_ring:
    kvstore:
      store: memberlist

ruler_storage:
  backend: filesystem
  filesystem:
    dir: /data/rules

# The ruler is part of -target=all. Its working directory defaults to
# ./data-ruler/, which is unwritable for the non-root user on a read-only
# root filesystem — Mimir 3.0.1 hard-fails at startup without this.
ruler:
  rule_path: /data/ruler

# Default filepath (./metrics-activity.log) is not writable by the non-root
# container user; keep it on the data volume.
activity_tracker:
  filepath: /data/metrics-activity.log

limits:
  # Bound disk usage — unset means keep blocks forever (issue #22).
  compactor_blocks_retention_period: {{ .Values.mimir.retention }}
{{- end }}

{{/*
Mimir service host and port — switch between the chart's monolithic Service
and the mimir-distributed gateway based on which mode is enabled. Consumers
build URLs as http://<host>:<port>/... (Grafana datasource, OTel exporter).
*/}}
{{- define "nebari-lgtm-pack.mimir-host" -}}
{{- if index .Values "mimir-distributed" "enabled" -}}
{{- .Release.Name }}-mimir-gateway
{{- else -}}
{{- .Release.Name }}-mimir
{{- end -}}
{{- end }}

{{- define "nebari-lgtm-pack.mimir-port" -}}
{{- if index .Values "mimir-distributed" "enabled" -}}80{{- else -}}8080{{- end -}}
{{- end }}

{{/*
Truthy when any Mimir (monolithic or distributed) is part of this install;
empty string otherwise, so it can be used directly in `if` conditions.
*/}}
{{- define "nebari-lgtm-pack.mimir-enabled" -}}
{{- if or .Values.mimir.enabled (index .Values "mimir-distributed" "enabled") -}}true{{- end -}}
{{- end }}

{{/*
Truthy unless promtail.enabled is the bool false; empty string otherwise.
Helm's dependency condition treats a missing or non-bool value as enabled,
so the templates that read the switch must agree with it. A plain
`ne .Values.promtail.enabled false` fails to render on a string value.
*/}}
{{- define "nebari-lgtm-pack.promtail-enabled" -}}
{{- if not (and (kindIs "bool" .Values.promtail.enabled) (not .Values.promtail.enabled)) -}}true{{- end -}}
{{- end }}

{{/*
`helm upgrade --reuse-values` replaces this chart's defaults with the old
release's, which would silently bring back access to every Secret.
*/}}
{{- define "nebari-lgtm-pack.require-rbac-values" -}}
{{- if not (and .Values.rbac .Values.rbac.defaultsLoaded) }}
{{- fail "this chart's default rbac values are missing. If you are upgrading with --reuse-values, use --reset-then-reuse-values or pass your values file instead." }}
{{- end }}
{{- end }}

{{/*
Truthy when the audit Loki is on; empty string otherwise. A values file without
an audit key (as `helm upgrade --reuse-values` from 0.3.1 gives) is off.
*/}}
{{- define "nebari-lgtm-pack.audit.enabled" -}}
{{- if (.Values.audit | default dict).enabled -}}true{{- end -}}
{{- end }}

{{/*
The audit Loki's HTTP address inside the cluster. Read the name from the
subchart itself, so it follows lokiAudit.nameOverride and fullnameOverride.
Call only with the audit Loki on.
*/}}
{{- define "nebari-lgtm-pack.audit.lokiURL" -}}
{{- $loki := .Subcharts.lokiAudit -}}
http://{{ include "loki.fullname" $loki }}.{{ include "loki.namespace" $loki }}.svc.{{ $loki.Values.global.clusterDomain }}:{{ $loki.Values.loki.server.http_listen_port }}
{{- end }}

{{/*
Refuse an audit Loki that could lose events or share names with the shared
Loki. Call only with the audit Loki on.
*/}}
{{- define "nebari-lgtm-pack.audit.validate" -}}
{{- if not (hasKey .Subcharts "lokiAudit") }}
{{- fail (printf "audit.enabled must be the boolean true, got %s %q: Helm turns the audit Loki on only for a boolean, so nothing of it would render" (kindOf .Values.audit.enabled) (toString .Values.audit.enabled)) }}
{{- end }}
{{- $audit := .Subcharts.lokiAudit -}}
{{- if not $audit.Values.singleBinary.persistence.enabled }}
{{- fail "lokiAudit.singleBinary.persistence.enabled must be true: the audit Loki keeps events it has accepted on its volume until they reach storage, and nothing sends them again" }}
{{- end }}
{{- if $audit.Values.singleBinary.persistence.enableStatefulSetAutoDeletePVC }}
{{- fail "lokiAudit.singleBinary.persistence.enableStatefulSetAutoDeletePVC must be false: with it, turning audit off, uninstalling or scaling to 0 deletes the audit Loki's volume and every event on it" }}
{{- end }}
{{- /* The Loki chart renders the same single binary for both names: SingleBinary is the old name of Monolithic. */}}
{{- if not (has $audit.Values.deploymentMode (list "Monolithic" "SingleBinary")) }}
{{- fail (printf "lokiAudit.deploymentMode must be Monolithic (or its old name SingleBinary), got %q: the audit Loki's NetworkPolicy admits traffic only to single-binary pods" $audit.Values.deploymentMode) }}
{{- end }}
{{- if or $audit.Values.chunksCache.enabled $audit.Values.resultsCache.enabled }}
{{- fail "lokiAudit.chunksCache.enabled and lokiAudit.resultsCache.enabled must be false: the audit Loki's NetworkPolicy admits traffic only to single-binary pods, and its caches would be other pods" }}
{{- end }}
{{- $shared := .Subcharts.loki -}}
{{- $auditName := include "loki.fullname" $audit -}}
{{- if or (eq $auditName (include "loki.fullname" $shared)) (eq (include "loki.name" $audit) (include "loki.name" $shared)) }}
{{- fail (printf "the audit Loki and the shared Loki would both be named %q: choose a release name that does not contain %q, or set lokiAudit.fullnameOverride" $auditName (include "loki.name" $audit)) }}
{{- end }}
{{- end }}
