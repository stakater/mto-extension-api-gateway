{{- /* settingsCheck: the team settings of a tenant's gateway request
       (ADR-0012, story G.25). The parent runs it on the owner request's four
       optional parameters, and gives the tenant's child only the valid ones.
       A refused setting is listed with the reason; the gateway keeps the
       default for it.

       In:  .p          parameter name -> value, for the four settings the
                        request sets (raw text, as the team wrote it)
            .valueFrom  the names the request reads with valueFrom
            .refused    headers.refusedTargets (an entry ending in "*" is a
                        prefix)
            .reserved   the headers the gateway sets itself (auth.headers)
            .correlation  correlationId.header
            .providers  telemetry.accessLogProviders
            .tracing    telemetry.tracing.enabled
       Out: .out        claimHeaders (list of {claim, header}), correlationId
                        (true or false), accessLog (a provider, or ""),
                        traceHeaders (list), refused (name -> reason) */ -}}
{{- define "settingsCheck" -}}
{{- $o := .out -}}
{{- $refused := dict -}}
{{- $headerRe := "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" -}}
{{- $claimRe := "^[A-Za-z0-9_.-]+$" -}}
{{- $blocked := .refused -}}
{{- $reserved := .reserved -}}
{{- $claims := list -}}
{{- $traces := list -}}
{{- $corr := false -}}
{{- $log := "" -}}
{{- range $name := list "claimHeaders" "correlationId" "accessLog" "traceHeaders" -}}
{{- if has $name $.valueFrom -}}
{{- $_ := set $refused $name "it is read with valueFrom: a request sets every parameter with value" -}}
{{- end -}}
{{- end -}}
{{- /* claimHeaders: claim=header, at most 5. */ -}}
{{- $raw := toString (index .p "claimHeaders" | default "") -}}
{{- if and $raw (not (hasKey $refused "claimHeaders")) -}}
{{- $why := "" -}}
{{- $seen := list -}}
{{- $items := list -}}
{{- if gt (len $raw) 1024 -}}
{{- $why = "it is longer than 1024 characters: at most 5 claim=header pairs" -}}
{{- else -}}
{{- range $pair := splitList "," $raw -}}
{{- $pair = trim $pair -}}
{{- if not $why -}}
{{- $kv := splitList "=" $pair -}}
{{- $claim := trim (index $kv 0) -}}
{{- $header := "" -}}
{{- if eq (len $kv) 2 }}{{ $header = trim (index $kv 1) }}{{ end -}}
{{- $hw := "" -}}
{{- range $b := $blocked -}}
{{- if or (eq $b $header) (and (hasSuffix "*" $b) (hasPrefix (trimSuffix "*" $b) $header)) }}{{ $hw = "the platform reserves it" }}{{ end -}}
{{- end -}}
{{- if has $header $reserved }}{{ $hw = "the gateway sets it from the token itself" }}{{ end -}}
{{- if eq $header (toString $.correlation) }}{{ $hw = "the platform uses it for the correlation ID" }}{{ end -}}
{{- if ne (len $kv) 2 -}}
{{- $why = printf "%q is not claim=header" (trunc 80 $pair) -}}
{{- else if or (gt (len $claim) 63) (not (regexMatch $claimRe $claim)) -}}
{{- $why = printf "claim %q is not a claim name: letters, digits, _, . and -, at most 63" (trunc 80 $claim) -}}
{{- else if or (gt (len $header) 63) (not (regexMatch $headerRe $header)) -}}
{{- $why = printf "header %q is not a header name: lowercase letters, digits and -, at most 63" (trunc 80 $header) -}}
{{- else if $hw -}}
{{- $why = printf "header %s can't be set from a claim: %s" $header $hw -}}
{{- else if has $header $seen -}}
{{- $why = printf "header %s is named twice" $header -}}
{{- else -}}
{{- $seen = append $seen $header -}}
{{- $items = append $items (dict "claim" $claim "header" $header) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if and (not $why) (gt (len $items) 5) }}{{ $why = "at most 5 claim=header pairs" }}{{ end -}}
{{- end -}}
{{- if $why }}{{ $_ := set $refused "claimHeaders" $why }}{{ else }}{{ $claims = $items }}{{ end -}}
{{- end -}}
{{- /* correlationId: on or off. */ -}}
{{- $raw = toString (index .p "correlationId" | default "") -}}
{{- if and $raw (not (hasKey $refused "correlationId")) -}}
{{- if eq $raw "on" }}{{ $corr = true }}{{ else if ne $raw "off" }}{{ $_ := set $refused "correlationId" (printf "%q is not on or off" (trunc 80 $raw)) }}{{ end -}}
{{- end -}}
{{- /* accessLog: a provider of the platform's list, or off. */ -}}
{{- $raw = toString (index .p "accessLog" | default "") -}}
{{- if and $raw (ne $raw "off") (not (hasKey $refused "accessLog")) -}}
{{- if has $raw .providers -}}
{{- $log = $raw -}}
{{- else if not .providers -}}
{{- $_ := set $refused "accessLog" "the platform offers no access log provider" -}}
{{- else -}}
{{- $_ := set $refused "accessLog" (printf "%q is not one of the platform's access log providers (%s), or off" (trunc 80 $raw) (join ", " .providers)) -}}
{{- end -}}
{{- end -}}
{{- /* traceHeaders: header names, at most 5, only with the platform's tracing. */ -}}
{{- $raw = toString (index .p "traceHeaders" | default "") -}}
{{- if and $raw (not (hasKey $refused "traceHeaders")) -}}
{{- $why := "" -}}
{{- $items := list -}}
{{- if not .tracing -}}
{{- $why = "the platform has no tracing: traces are off on this cluster" -}}
{{- else if gt (len $raw) 1024 -}}
{{- $why = "it is longer than 1024 characters: at most 5 header names" -}}
{{- else -}}
{{- range $h := splitList "," $raw -}}
{{- $h = trim $h -}}
{{- if not $why -}}
{{- $hw := "" -}}
{{- range $b := $blocked -}}
{{- if or (eq $b $h) (and (hasSuffix "*" $b) (hasPrefix (trimSuffix "*" $b) $h)) }}{{ $hw = "the platform reserves it" }}{{ end -}}
{{- end -}}
{{- if or (gt (len $h) 63) (not (regexMatch $headerRe $h)) -}}
{{- $why = printf "%q is not a header name: lowercase letters, digits and -, at most 63" (trunc 80 $h) -}}
{{- else if $hw -}}
{{- $why = printf "header %s can't be recorded on traces: %s" $h $hw -}}
{{- else if not (has $h $items) -}}
{{- $items = append $items $h -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if and (not $why) (gt (len $items) 5) }}{{ $why = "at most 5 header names" }}{{ end -}}
{{- end -}}
{{- if $why }}{{ $_ := set $refused "traceHeaders" $why }}{{ else }}{{ $traces = $items }}{{ end -}}
{{- end -}}
{{- $_ := set $o "claimHeaders" $claims -}}
{{- $_ := set $o "correlationId" $corr -}}
{{- $_ := set $o "accessLog" $log -}}
{{- $_ := set $o "traceHeaders" $traces -}}
{{- $_ := set $o "refused" $refused -}}
{{- end -}}
