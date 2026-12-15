{{/* Labels every object carries. `component` is api | matching-engine | migrate. */}}
{{- define "sameway.labels" -}}
app.kubernetes.io/name: {{ .component }}
app.kubernetes.io/part-of: sameway
{{- end }}

{{/* Selector labels: must never change after the first install. */}}
{{- define "sameway.selector" -}}
app.kubernetes.io/name: {{ .component }}
{{- end }}

{{/* Container security: nothing it does needs privileges or a writable root. */}}
{{- define "sameway.containerSecurity" -}}
allowPrivilegeEscalation: false
capabilities:
  drop: [ALL]
{{- end }}
