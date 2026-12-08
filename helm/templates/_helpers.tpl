{{/*
Consistent labels following the Kubernetes recommendations (app.kubernetes.io/*).

Invoke with a dict:
  {{ include "kommonitor.labels" (dict "root" $ "name" "kommonitor" "component" "web-client") }}

  name       application: kommonitor, keycloak or prefect
  component  part of the application, e.g. web-client, server, worker

Selectors (Deployment.spec.selector, Service.spec.selector, ServiceMonitor)
use "kommonitor.selectorLabels" only. These three labels are unique per
workload; hook job pods get their own component and therefore never end up in
the endpoints of a Service.

A Deployment's spec.selector is immutable: changing these labels requires
recreating the affected Deployments (kubectl delete deployment ..., then helm
upgrade).
*/}}

{{/*
Public base URL without a trailing slash, so that "https://x.org/" does not
become "https://x.org//keycloak" or an invalid Ingress host "x.org/".
*/}}
{{- define "kommonitor.url" -}}
{{ required "externalUrl must be set" .Values.externalUrl | trimSuffix "/" }}
{{- end }}

{{/* Hostname from externalUrl (without scheme and slash). */}}
{{- define "kommonitor.host" -}}
{{ include "kommonitor.url" . | trimPrefix "http://" | trimPrefix "https://" }}
{{- end }}
{{- define "kommonitor.selectorLabels" -}}
app.kubernetes.io/name: {{ required "kommonitor.selectorLabels: name is required" .name }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ required "kommonitor.selectorLabels: component is required" .component }}
{{- end }}

{{- define "kommonitor.labels" -}}
{{ include "kommonitor.selectorLabels" . }}
app.kubernetes.io/part-of: kommonitor
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .root.Chart.Name .root.Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}
