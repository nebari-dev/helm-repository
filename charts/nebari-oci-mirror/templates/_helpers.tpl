{{- define "nebari-oci-mirror.name" -}}
{{- .Chart.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "nebari-oci-mirror.fullname" -}}
{{- if contains .Chart.Name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "nebari-oci-mirror.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "nebari-oci-mirror.selectorLabels" -}}
app.kubernetes.io/name: {{ include "nebari-oci-mirror.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "nebari-oci-mirror.labels" -}}
helm.sh/chart: {{ include "nebari-oci-mirror.chart" . }}
{{ include "nebari-oci-mirror.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "nebari-oci-mirror.serviceAccountName" -}}
{{- include "nebari-oci-mirror.fullname" . -}}
{{- end -}}

{{/* Image reference: repository[:tag]@digest when a digest is set, else repository:tag. */}}
{{- define "nebari-oci-mirror.image" -}}
{{- $i := .Values.image -}}
{{- if and $i.digest $i.tag -}}
{{- printf "%s:%s@%s" $i.repository $i.tag $i.digest -}}
{{- else if $i.digest -}}
{{- printf "%s@%s" $i.repository $i.digest -}}
{{- else -}}
{{- printf "%s:%s" $i.repository (required "image.tag or image.digest is required" $i.tag) -}}
{{- end -}}
{{- end -}}

{{/* In-cluster host clients use. The NIC root CA only signs names under svc and svc.cluster.local. */}}
{{- define "nebari-oci-mirror.serviceHost" -}}
{{- printf "%s.%s.svc" (include "nebari-oci-mirror.fullname" .) .Release.Namespace -}}
{{- end -}}

{{/* Restricted Pod Security container context. Argument: the UID (int). */}}
{{- define "nebari-oci-mirror.containerSecurityContext" -}}
runAsNonRoot: true
runAsUser: {{ . }}
runAsGroup: {{ . }}
readOnlyRootFilesystem: true
allowPrivilegeEscalation: false
capabilities:
  drop: [ALL]
seccompProfile:
  type: RuntimeDefault
{{- end -}}

{{/* Storage driver section of the Distribution config. */}}
{{- define "nebari-oci-mirror.storageDriver" -}}
{{- if eq .Values.storage.type "filesystem" -}}
filesystem:
  rootdirectory: /var/lib/registry
{{- else -}}
{{- $s3 := .Values.storage.s3 -}}
s3:
  bucket: {{ $s3.bucket | quote }}
  forcepathstyle: {{ $s3.forcePathStyle }}
  region: {{ $s3.region | quote }}
  {{- with $s3.regionEndpoint }}
  regionendpoint: {{ . | quote }}
  {{- end }}
  rootdirectory: {{ include "nebari-oci-mirror.rootDirectory" . | quote }}
{{- end -}}
{{- end -}}

{{/* Prefix inside the bucket. Each release defaults to its own, so releases sharing a bucket never share a storage location. */}}
{{- define "nebari-oci-mirror.rootDirectory" -}}
{{- default (printf "/%s/%s" .Release.Namespace .Release.Name) .Values.storage.s3.rootDirectory -}}
{{- end -}}

{{/* Value rules a bare helm lint must tolerate. They are checked here, not in values.schema.json, so lint passes with no values while an install without them fails. Included at the top of deployment.yaml. */}}
{{- define "nebari-oci-mirror.validate" -}}
{{- if eq .Values.storage.type "s3" -}}
{{- $_ := required "storage.s3.bucket is required when storage.type is s3" .Values.storage.s3.bucket -}}
{{- /* Always required: without an endpoint Distribution checks it is a known AWS region (s3-aws/s3.go:218-224); with one, aws-sdk-go v1 signs with it and fails every request with MissingRegion when it is empty (aws/session/session.go:906-911, aws/corehandlers/handlers.go:224-226). S3-compatible stores accept any value, such as us-east-1. */ -}}
{{- $_ := required "storage.s3.region is required (S3-compatible stores accept any value, such as us-east-1)" .Values.storage.s3.region -}}
{{- if eq .Values.storage.s3.auth "staticKeys" -}}
{{- $_ := required "storage.s3.existingSecret is required when storage.s3.auth is staticKeys" .Values.storage.s3.existingSecret -}}
{{- end -}}
{{- end -}}
{{- if and .Values.networkPolicy.enabled (not .Values.callers) -}}
{{- fail "callers is required while networkPolicy.enabled is true: list at least one namespace allowed to reach the mirror" -}}
{{- end -}}
{{- end -}}

{{/* The Distribution config (config.yml). Proxy mode sets no http.secret: it is only used for uploads, which a pull-through cache refuses. */}}
{{- define "nebari-oci-mirror.config" -}}
version: 0.1
log:
  level: info
  formatter: json
http:
  addr: :5000
  # Install a SIGTERM handler: drain, then shut down, which saves the TTL
  # schedule (scheduler-state.json). Below the pod's 30 s grace period.
  draintimeout: 10s
  tls:
    certificate: /etc/distribution/tls/tls.crt
    key: /etc/distribution/tls/tls.key
  headers:
    X-Content-Type-Options: [nosniff]
proxy:
  remoteurl: {{ .Values.upstream.url | quote }}
  # Expiry deletes a blob's link and its data (registry/proxy/proxyregistry.go:83-91,
  # registry/storage/vacuum.go:32-50) ttl after it was fetched from upstream.
  # The schedule is kept in <storage root>/scheduler-state.json.
  ttl: {{ .Values.cache.ttl | quote }}
# No storage.cache section: without a blob descriptor cache every lookup reads
# storage, so data that is gone (expired, or deleted by hand) is a miss and is
# re-fetched from upstream.
storage:
  # Needed by TTL expiry; proxy mode still refuses deletes through the API.
  delete:
    enabled: true
  redirect:
    disable: true
{{ include "nebari-oci-mirror.storageDriver" . | indent 2 }}
{{- end -}}
