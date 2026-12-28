{{- /* settingsCheck: the team settings of a tenant's gateway request
       (ADR-0012, stories G.25, G.34, G.37). The parent runs it on the owner
       request's five optional parameters, and gives the tenant's child only
       the valid ones. A refused setting is listed with the reason; the
       gateway keeps the default for it.

       In:  .p          parameter name -> value, for the settings the
                        request sets (raw text, as the team wrote it)
            .valueFrom  the names the request reads with valueFrom
            .version    the owner request's version (ADR-0015)
            .refused    headers.refusedTargets (an entry ending in "*" is a
                        prefix)
            .reserved   the headers the gateway sets itself (auth.headers)
            .correlation  correlationId.header
            .providers  telemetry.accessLogProviders
            .defaultLog telemetry.defaultAccessLog: a provider, or ""
            .tracing    telemetry.tracing.enabled
       Out: .out        claimHeaders (list of {claim, header}), correlationId
                        (true or false), accessLog (a provider, or ""),
                        accessLogDefault (true when accessLog is the
                        platform's default), traceHeaders (list),
                        callerHeaders (true or false), refused (name ->
                        reason), stripHeaders (list: every header
                        claimHeaders names, also when it is refused, as
                        Envoy reads it, but the platform's own) */ -}}
{{- define "settingsCheck" -}}
{{- $o := .out -}}
{{- $refused := dict -}}
{{- $headerRe := "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" -}}
{{- $claimRe := "^[A-Za-z0-9_.-]+$" -}}
{{- $blocked := .refused -}}
{{- $reserved := .reserved -}}
{{- $claims := list -}}
{{- $strip := list -}}
{{- $traces := list -}}
{{- $corr := false -}}
{{- $log := "" -}}
{{- $logDefault := false -}}
{{- $callers := true -}}
{{- /* Version 1.4.0 and later: callerHeaders off and the platform's default
       access log (stories G.34, G.37). */ -}}
{{- $v14 := semverCompare ">=1.4.0" (toString .version) -}}
{{- range $name := list "claimHeaders" "correlationId" "accessLog" "traceHeaders" "callerHeaders" -}}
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
{{- $kv := splitList "=" $pair -}}
{{- $claim := trim (index $kv 0) -}}
{{- $header := "" -}}
{{- if eq (len $kv) 2 }}{{ $header = trim (index $kv 1) }}{{ end -}}
{{- /* The header as Envoy reads it. A backend may trust it even when the
       value is refused (a typo in a later edit), so the gateway keeps
       removing it from callers, unless the platform owns it. */ -}}
{{- $named := replace "_" "-" (lower $header) -}}
{{- $hw := "" -}}
{{- range $b := $blocked -}}
{{- if or (eq $b $named) (and (hasSuffix "*" $b) (hasPrefix (trimSuffix "*" $b) $named)) }}{{ $hw = "the platform reserves it" }}{{ end -}}
{{- end -}}
{{- if has $named $reserved }}{{ $hw = "the gateway sets it from the token itself" }}{{ end -}}
{{- if eq $named (toString $.correlation) }}{{ $hw = "the platform uses it for the correlation ID" }}{{ end -}}
{{- if and (not $hw) (le (len $named) 63) (regexMatch $headerRe $named) (not (has $named $strip)) }}{{ $strip = append $strip $named }}{{ end -}}
{{- if not $why -}}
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
{{- /* accessLog: a provider of the platform's list, or off. From 1.4.0, no
       value or a refused one is the platform's default, if it has one. */ -}}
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
{{- $off := and (eq $raw "off") (not (hasKey $refused "accessLog")) -}}
{{- if and $v14 .defaultLog (not $log) (not $off) }}{{ $log = toString .defaultLog }}{{ $logDefault = true }}{{ end -}}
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
{{- /* callerHeaders: on or off; off from 1.4.0. Off, the gateway sets
       neither auth.headers name from the token; both stay reserved, and the
       header filter still removes the caller's copies. */ -}}
{{- $raw = toString (index .p "callerHeaders" | default "") -}}
{{- if and $raw (not (hasKey $refused "callerHeaders")) -}}
{{- if eq $raw "off" -}}
{{- if $v14 }}{{ $callers = false }}{{ else }}{{ $_ := set $refused "callerHeaders" (printf "off needs version 1.4.0 or later of the gateway; it uses %s, so the gateway still sets the caller and roles headers" .version) }}{{ end -}}
{{- else if ne $raw "on" -}}
{{- $_ := set $refused "callerHeaders" (printf "%q is not on or off" (trunc 80 $raw)) -}}
{{- end -}}
{{- end -}}
{{- $_ := set $o "claimHeaders" $claims -}}
{{- $_ := set $o "stripHeaders" $strip -}}
{{- $_ := set $o "correlationId" $corr -}}
{{- $_ := set $o "accessLog" $log -}}
{{- $_ := set $o "accessLogDefault" $logDefault -}}
{{- $_ := set $o "traceHeaders" $traces -}}
{{- $_ := set $o "callerHeaders" $callers -}}
{{- $_ := set $o "refused" $refused -}}
{{- end -}}
