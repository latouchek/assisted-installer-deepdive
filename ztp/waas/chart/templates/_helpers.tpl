{{- define "ws.namespace" -}}{{ .Values.namespace | default (printf "ws-%s" .Values.user) }}{{- end -}}
{{- define "ws.base" -}}/notebook/{{ include "ws.namespace" . }}/{{ .Values.workbench.name }}{{- end -}}
{{- define "ws.image" -}}image-registry.openshift-image-registry.svc:5000/redhat-ods-applications/{{ .Values.workbench.imageStream }}:{{ .Values.workbench.imageTag }}{{- end -}}
