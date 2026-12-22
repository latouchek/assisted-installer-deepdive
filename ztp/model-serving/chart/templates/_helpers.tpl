{{- define "model.check" -}}
{{- if not (and .Values.name .Values.modelId .Values.revision) }}{{ fail "values: name, modelId and revision are required" }}{{ end }}
{{- if not (regexMatch "^[0-9a-f]{40}$" .Values.revision) }}{{ fail "values: revision must be a commit (40 hex characters), not a branch" }}{{ end }}
{{- end -}}
{{- define "model.namespace" -}}model-{{ .Values.name }}{{- end -}}
{{- define "model.tag" -}}{{ .Values.name }}-{{ substr 0 12 .Values.revision }}{{- end -}}
{{- define "model.path" -}}models/{{ .Values.name }}/{{ substr 0 12 .Values.revision }}{{- end -}}
{{- define "model.labels" -}}
app.kubernetes.io/part-of: model-serving-gitops
model-serving.lab/model: {{ .Values.name }}
{{- end -}}
