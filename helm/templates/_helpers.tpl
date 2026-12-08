{{/*
Einheitliche Labels nach den Kubernetes-Empfehlungen (app.kubernetes.io/*).

Aufruf mit einem dict:
  {{ include "kommonitor.labels" (dict "root" $ "name" "kommonitor" "component" "web-client") }}

  name       Anwendung: kommonitor, keycloak oder prefect
  component  Teil der Anwendung, z. B. web-client, server, worker

Selektoren (Deployment.spec.selector, Service.spec.selector, ServiceMonitor)
verwenden ausschliesslich "kommonitor.selectorLabels". Diese drei Labels sind
pro Workload eindeutig; Hook-Job-Pods bekommen eine eigene component und
landen dadurch nie in den Endpoints eines Service.

spec.selector eines Deployments ist unveraenderlich: wer diese Labels aendert,
muss die betroffenen Deployments neu anlegen (kubectl delete deployment ...,
danach helm upgrade).
*/}}

{{/*
Oeffentliche Basis-URL ohne abschliessenden Schraegstrich, damit
"https://x.org/" nicht zu "https://x.org//keycloak" bzw. zum ungueltigen
Ingress-Host "x.org/" fuehrt.
*/}}
{{- define "kommonitor.url" -}}
{{ required "externalUrl muss gesetzt sein" .Values.externalUrl | trimSuffix "/" }}
{{- end }}

{{/* Hostname aus externalUrl (ohne Schema und Schraegstrich). */}}
{{- define "kommonitor.host" -}}
{{ include "kommonitor.url" . | trimPrefix "http://" | trimPrefix "https://" }}
{{- end }}
{{- define "kommonitor.selectorLabels" -}}
app.kubernetes.io/name: {{ required "kommonitor.selectorLabels: name fehlt" .name }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ required "kommonitor.selectorLabels: component fehlt" .component }}
{{- end }}

{{- define "kommonitor.labels" -}}
{{ include "kommonitor.selectorLabels" . }}
app.kubernetes.io/part-of: kommonitor
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .root.Chart.Name .root.Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}
