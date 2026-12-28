{{- define "horizon.labels" -}}
app.kubernetes.io/part-of: horizon
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}

{{/* Selector labels of one component: include "horizon.selector" (list . "api") */}}
{{- define "horizon.selector" -}}
app.kubernetes.io/name: {{ index . 1 }}
app.kubernetes.io/instance: {{ (index . 0).Release.Name }}
{{- end }}

{{- define "horizon.secretName" -}}
{{- .Values.secrets.existingSecret | default (printf "%s-secrets" .Release.Name) }}
{{- end }}

{{/* What the api and the worker share, as in x-backend-env of docker-compose.yml. */}}
{{- define "horizon.backendEnv" -}}
- name: MONGODB_URI
  value: mongodb://{{ .Release.Name }}-mongodb:27017
- name: MONGODB_DB
  value: horizon
- name: REDIS_URL
  value: redis://{{ .Release.Name }}-redis:6379/0
- name: FANOUT_MODE
  value: {{ .Values.api.fanoutMode | quote }}
- name: JWT_SECRET
  valueFrom:
    secretKeyRef:
      name: {{ include "horizon.secretName" . }}
      key: JWT_SECRET
{{- end }}

{{/* Same hardening as the Compose services: non-root (the images run as 10001), read-only root. */}}
{{- define "horizon.appSecurity" -}}
securityContext:
  runAsNonRoot: true
  runAsUser: 10001
  runAsGroup: 10001
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: [ALL]
{{- end }}

{{/* Istio sidecar on (web, api, worker) or off (data stores): include "horizon.meshLabel" (list . true) */}}
{{- define "horizon.meshLabel" -}}
{{- if (index . 0).Values.mesh.enabled }}
sidecar.istio.io/inject: {{ index . 1 | quote }}
{{- end }}
{{- end }}

{{/* In the mesh, Prometheus reads the app metrics merged with Envoy's on the sidecar (:15020),
outside mTLS; these annotations tell the sidecar where the app serves them. */}}
{{- define "horizon.meshMetrics" -}}
{{- if (index . 0).Values.mesh.enabled }}
prometheus.io/scrape: "true"
prometheus.io/port: {{ index . 1 | quote }}
prometheus.io/path: /metrics
{{- end }}
{{- end }}

{{/* Traefik in the mesh (ADR 0002): it sends to the Service IP, not the pods, and with the Service's
address as Host (the browser's stays in X-Forwarded-Host), so its sidecar recognises the Service
and opens mTLS. With the browser's Host the sidecar would pass the request through in plain text
and the STRICT mTLS of the api and web would reset it (503). */}}
{{- define "horizon.meshService" -}}
{{- if .Values.mesh.enabled }}
annotations:
  traefik.ingress.kubernetes.io/service.nativelb: "true"
  traefik.ingress.kubernetes.io/service.passhostheader: "false"
{{- end }}
{{- end }}
