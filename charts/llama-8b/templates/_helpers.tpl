{{- define "llama.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "llama.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name (include "llama.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "llama.labels" -}}
app.kubernetes.io/name: {{ include "llama.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "llama.selectorLabels" -}}
app.kubernetes.io/name: {{ include "llama.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "llama.hfSecretName" -}}
{{- if .Values.hfToken.value -}}
{{ include "llama.fullname" . }}-hf-token
{{- else -}}
{{ .Values.hfToken.existingSecret }}
{{- end -}}
{{- end -}}

{{/*
Multi-GPU sizing. Everything is derived from nodeGpus (GPUs on the node,
set by apps/llama.yaml from the in-cluster Secret label irp.io/gpu-count
that bootstrap/install.sh writes) and gpu (GPUs per replica).

  slots       = nodeGpus / gpu          how many replicas could ever fit
  maxReplicas = 1             if slots <= 1
              = slots - 1     otherwise  (one slot kept free for the
                                          rolling-update surge pod, which
                                          also absorbs a lost GPU)
  strategy    = Recreate      if slots <= 1  (a surge pod could never schedule)
              = RollingUpdate otherwise      (maxSurge 1, maxUnavailable 0)

Set autoscaling.maxReplicas (integer) / strategy (non-empty object) to override.
*/}}
{{- define "llama.slots" -}}
{{- if lt (int .Values.nodeGpus) (int .Values.gpu) -}}
{{- fail (printf "gpu per replica (%v) exceeds nodeGpus (%v)" .Values.gpu .Values.nodeGpus) -}}
{{- end -}}
{{- div (int .Values.nodeGpus) (int .Values.gpu) -}}
{{- end -}}

{{- define "llama.maxReplicas" -}}
{{- $slots := int (include "llama.slots" .) -}}
{{- if eq (toString .Values.autoscaling.maxReplicas) "auto" -}}
{{- if gt $slots 1 }}{{ sub $slots 1 }}{{ else }}1{{ end -}}
{{- else -}}
{{- if gt (int .Values.autoscaling.maxReplicas) $slots -}}
{{- fail (printf "autoscaling.maxReplicas (%v) x gpu (%v) exceeds nodeGpus (%v)" .Values.autoscaling.maxReplicas .Values.gpu .Values.nodeGpus) -}}
{{- end -}}
{{- int .Values.autoscaling.maxReplicas -}}
{{- end -}}
{{- end -}}

{{- define "llama.strategy" -}}
{{- if not .Values.strategy -}}
{{- if gt (int (include "llama.slots" .)) 1 -}}
type: RollingUpdate
rollingUpdate:
  maxSurge: 1
  maxUnavailable: 0
{{- else -}}
type: Recreate
{{- end -}}
{{- else -}}
{{- toYaml .Values.strategy -}}
{{- end -}}
{{- end -}}
