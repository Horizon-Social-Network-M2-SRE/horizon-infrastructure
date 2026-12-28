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
