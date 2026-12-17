{{- define "edge.name" -}}{{ .Chart.Name }}{{- end -}}
{{- define "edge.fullname" -}}{{ printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" }}{{- end -}}
{{- define "edge.labels" -}}
app.kubernetes.io/name: {{ include "edge.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end -}}
{{- define "edge.selector" -}}
app.kubernetes.io/name: {{ include "edge.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}
{{- define "edge.redisURL" -}}
{{- if .Values.externalRedisURL -}}{{ .Values.externalRedisURL }}{{- else if .Values.valkey.enabled -}}redis://{{ include "edge.fullname" . }}-valkey:6379{{- end -}}
{{- end -}}
