{{- define "docker-cleanup-monitor.name" -}}
docker-cleanup-monitor
{{- end -}}

{{- define "docker-cleanup-monitor.namespace" -}}
{{- .Values.namespace.name -}}
{{- end -}}

{{- define "docker-cleanup-monitor.labels" -}}
app: {{ include "docker-cleanup-monitor.name" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "docker-cleanup-monitor.secretName" -}}
{{- if .Values.secret.existingSecretName -}}
{{ .Values.secret.existingSecretName }}
{{- else -}}
{{ include "docker-cleanup-monitor.name" . }}-smtp
{{- end -}}
{{- end -}}
