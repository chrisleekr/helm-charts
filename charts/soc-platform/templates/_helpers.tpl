{{/* Prefix of every name. Kubernetes adds a hash of up to 10 characters to a StatefulSet's name in a label of at most 63, so
     the longest, <prefix>-clickhouse, must stay within 52. */}}
{{- define "soc-platform.fullname" -}}
{{- .Release.Name | trunc 41 | trimSuffix "-" }}
{{- end }}

{{/* Labels of one component: (dict "ctx" . "component" "api"). */}}
{{- define "soc-platform.selectorLabels" -}}
app.kubernetes.io/name: {{ .ctx.Chart.Name }}
app.kubernetes.io/instance: {{ .ctx.Release.Name | quote }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{- define "soc-platform.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .ctx.Chart.Name .ctx.Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "soc-platform.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .ctx.Release.Service }}
{{- end }}

{{- define "soc-platform.image" -}}
{{- if not (and .Values.image.repository .Values.image.tag) -}}
{{- fail "image.repository and image.tag are required: SOC platform has no public image yet." -}}
{{- end -}}
{{- printf "%s:%s" .Values.image.repository .Values.image.tag -}}
{{- end }}

{{/* Placement and pull settings every pod shares. */}}
{{- define "soc-platform.podSettings" -}}
automountServiceAccountToken: false
enableServiceLinks: false
{{- with .Values.imagePullSecrets }}
imagePullSecrets:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}

{{/* Pod security for one user id. fsGroup makes a fresh volume writable without a root step. */}}
{{- define "soc-platform.podSecurity" -}}
runAsNonRoot: true
runAsUser: {{ . }}
runAsGroup: {{ . }}
fsGroup: {{ . }}
fsGroupChangePolicy: OnRootMismatch
seccompProfile:
  type: RuntimeDefault
{{- end }}

{{- define "soc-platform.containerSecurity" -}}
allowPrivilegeEscalation: false
capabilities:
  drop: [ALL]
{{- end }}

{{/* Env entry from the passwords Secret: (dict "ctx" . "name" "DB_PASSWORD" "key" "api-db"). */}}
{{- define "soc-platform.password" -}}
- name: {{ .name }}
  valueFrom:
    secretKeyRef:
      name: {{ include "soc-platform.fullname" .ctx }}-passwords
      key: {{ .key }}
{{- end }}

{{/* Copies files out of the SOC image into the config volume, so the config always matches the image. */}}
{{- define "soc-platform.copyConfig" -}}
- name: config
  image: {{ include "soc-platform.image" .ctx | quote }}
  imagePullPolicy: {{ .ctx.Values.image.pullPolicy }}
  command: [sh, -ec]
  args:
    - {{ .script | quote }}
  securityContext:
    readOnlyRootFilesystem: true
    {{- include "soc-platform.containerSecurity" . | nindent 4 }}
  volumeMounts:
    - name: config
      mountPath: /config
{{- end }}

{{/* Claim spec from a persistence block, such as .Values.postgres.persistence. */}}
{{- define "soc-platform.claimSpec" -}}
accessModes: [ReadWriteOnce]
{{- with .storageClass }}
storageClassName: {{ . | quote }}
{{- end }}
resources:
  requests:
    storage: {{ .size }}
{{- end }}
