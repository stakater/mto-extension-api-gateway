{{- /* Runs files/settings-check.tpl on every case of settings-cases.yaml and
       renders one ConfigMap per case: data.result is PASS, or FAIL with what
       the check made of the case. The chart render tests run it
       (hack/chart-render-tests.sh, check "settings"). */ -}}
{{- $platform := mustFromJson .parameters.platform }}
{{- range $i, $c := mustFromJson .parameters.cases }}
{{- $o := dict }}
{{- template "settingsCheck" (dict "p" $c.p "valueFrom" (dig "valueFrom" list $c) "refused" $platform.refused "reserved" $platform.reserved "correlation" $platform.correlation "providers" (dig "providers" $platform.providers $c) "tracing" (dig "tracing" $platform.tracing $c) "version" (dig "version" $platform.version $c) "defaultLog" (dig "defaultLog" $platform.defaultLog $c) "out" $o) }}
{{- $bad := list }}
{{- $want := dig "want" dict $c }}
{{- /* stripHeaders: by default the headers of the valid claimHeaders. */}}
{{- $named := list }}
{{- range $c := dig "claimHeaders" list $want }}{{ $named = append $named $c.header }}{{ end }}
{{- range $k := list "claimHeaders" "correlationId" "accessLog" "accessLogDefault" "traceHeaders" "callerHeaders" "stripHeaders" }}
{{- $default := dict "claimHeaders" list "correlationId" false "accessLog" "" "accessLogDefault" false "traceHeaders" list "callerHeaders" true "stripHeaders" $named }}
{{- $w := index $default $k }}
{{- if hasKey $want $k }}{{ $w = index $want $k }}{{ end }}
{{- if ne (toJson (index $o $k)) (toJson $w) }}{{ $bad = append $bad (printf "%s is %s, want %s" $k (toJson (index $o $k)) (toJson $w)) }}{{ end }}
{{- end }}
{{- $refused := dig "refused" dict $c }}
{{- if ne (keys $o.refused | sortAlpha | join ",") (keys $refused | sortAlpha | join ",") }}
{{- $bad = append $bad (printf "refused %s, want refused %s" (toJson $o.refused) (toJson $refused)) }}
{{- else }}
{{- range $k, $text := $refused }}
{{- if not (contains $text (index $o.refused $k)) }}{{ $bad = append $bad (printf "%s refused with %q, want a reason with %q" $k (index $o.refused $k) $text) }}{{ end }}
{{- end }}
{{- end }}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ printf "case-%d" $i | quote }}
data:
  name: {{ $c.name | quote }}
  result: {{ if $bad }}{{ printf "FAIL %s" (join "; " $bad) | quote }}{{ else }}"PASS"{{ end }}
{{- end }}
