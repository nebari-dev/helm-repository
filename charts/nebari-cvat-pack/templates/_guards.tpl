{{/*
Render guards: settings that would deploy something other than what the
values say fail the render with a message naming what to set, instead of
reaching the cluster. Included once, from nebariapp.yaml.
*/}}
{{- define "nebari-cvat-pack.guards" -}}
{{- $login := .Values.global.login -}}
{{- $backend := .Values.cvat.cvat.backend -}}

{{- /* Who gets in must be a decision, not a default. */ -}}
{{- if and (not $login.groups) (ne $login.acknowledgeAllUsers true) -}}
{{- fail "global.login.groups is empty, which admits every user of the Keycloak realm. List the groups to admit (full paths, e.g. /team-a), or set global.login.acknowledgeAllUsers: true." -}}
{{- end -}}
{{- /* CVAT receives the group lists joined with commas, while the gateway
       keeps each name whole: a name with a comma would split into two in
       CVAT. */ -}}
{{- range concat ($login.groups | default list) ($login.adminGroups | default list) -}}
{{- if contains "," . -}}
{{- fail (printf "global.login group %q contains a comma, which CVAT would read as two groups. Rename the group or leave it out." .) -}}
{{- end -}}
{{- end -}}

{{- /* The login module's wiring lives in lists, and Helm replaces a list
       you set rather than merging it: an override that drops these entries
       would start CVAT without the module. */ -}}
{{- $moduleVolume := false -}}
{{- range $backend.additionalVolumes -}}
{{- if and .configMap (eq .configMap.name "nebari-cvat-gateway-auth") -}}{{- $moduleVolume = true -}}{{- end -}}
{{- end -}}
{{- $moduleMount := false -}}
{{- range $backend.additionalVolumeMounts -}}
{{- if eq .mountPath "/opt/nebari/nebari_cvat" -}}{{- $moduleMount = true -}}{{- end -}}
{{- end -}}
{{- $clientIDEnv := false -}}
{{- range $backend.additionalEnv -}}
{{- if eq .name "NEBARI_OIDC_CLIENT_ID" -}}{{- $clientIDEnv = true -}}{{- end -}}
{{- end -}}
{{- if not (and $moduleVolume $moduleMount $clientIDEnv) -}}
{{- fail "cvat.cvat.backend.additionalVolumes, additionalVolumeMounts and additionalEnv must keep the login module's entries (the nebari-cvat-gateway-auth ConfigMap volume, its mount at /opt/nebari/nebari_cvat, and NEBARI_OIDC_CLIENT_ID). Helm replaces a list you set: copy the chart's defaults into your list and add your own entries after them (README.md, \"Connected file share\")." -}}
{{- end -}}
{{- if ne (index $backend.extensionEnv "DJANGO_SETTINGS_MODULE" | default "") "nebari_cvat.settings" -}}
{{- fail "cvat.cvat.backend.extensionEnv.DJANGO_SETTINGS_MODULE must stay nebari_cvat.settings: it is what loads the gateway login." -}}
{{- end -}}

{{- if and .Values.serviceAccount.create (has (include "nebari-cvat-pack.serviceAccountName" .) (list "" "default")) -}}
{{- fail "serviceAccount.create needs a name of its own in cvat.cvat.backend.serviceAccount.name (not default)." -}}
{{- end -}}
{{- $services := include "nebari-cvat-pack.servicesAccountName" . -}}
{{- if and .Values.serviceAccount.create (or (eq $services "default") (eq $services (include "nebari-cvat-pack.serviceAccountName" .))) -}}
{{- fail "cvat.cvat.serviceAccountName (the account of the frontend, OPA, Kvrocks and Postgres) needs a name of its own: not default, and not the backend's, which may carry a cloud identity." -}}
{{- end -}}

{{- /* Routing and sign-in are this chart's. The CVAT chart's Ingress or
       Traefik would publish CVAT beside the gateway's login. */ -}}
{{- if or .Values.cvat.ingress.enabled .Values.cvat.traefik.enabled -}}
{{- fail "cvat.ingress.enabled and cvat.traefik.enabled must stay false: the NebariApp and the HTTPRoute in this chart publish CVAT behind the Keycloak login." -}}
{{- end -}}

{{- if .Values.postgres.enabled -}}
{{- if or .Values.cvat.postgresql.enabled (ne (.Values.cvat.postgresql.external.host | toString) "cvat-postgres") -}}
{{- fail "postgres.enabled runs this chart's Postgres (Service cvat-postgres): keep cvat.postgresql.enabled false and cvat.postgresql.external.host cvat-postgres, or set postgres.enabled: false to use another database." -}}
{{- end -}}
{{- end -}}
{{- end }}
