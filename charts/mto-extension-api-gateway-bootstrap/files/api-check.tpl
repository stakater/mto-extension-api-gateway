{{- /* apiCheck: the checks of one api request (ADR-0005), shared by the api
       Template (which renders the route) and the parent (which gives the
       tenant's child the APIs it may allow). One copy, so the route and the
       API rule always agree.

       In:  .p        the request's parameters, name -> string
            .name     the request's name (the API's name)
            .tenant   the tenant of the request's namespace, or ""
            .gatewayNs the namespace of the tenant's gateway, or ""
            .hosts    the tenant's listener host names
            .base     the base domain
            .allowed  the issuer names this tenant's APIs may use
            .default  the tenant's default issuer names
            .clusterDomain  the cluster's DNS domain
            .rateLimitPolicy  enabled, lockedTenants, unlimitedTenants,
                      unlimitedApis (rateLimit values, story G.5)
            .backendLockPolicy  lockedTenants (backendLock values, G.4)
            .version  the tenant's version (ADR-0015); 1.2.0 and later take
                      internalHost and the shared hosts (ADR-0009, G.18);
                      1.3.0 and later take .auto and .autoWhy (G.35)
            .shared   the tenant's granted prefixes per shared host
            .internal the tenant's granted internal hosts
            .auto     the API's automatic internal host, or ""
            .autoWhy  why the API has none, when the parent refused it, or
                      "": it names nothing of another tenant
       Out: .out      why (empty when valid), host (the first host the API
                      answers on), hosts (every one: its host, its granted
                      internal host, then its automatic one), listenerHosts
                      (the ones a listener with a host name serves), path,
                      rewrite, service,
                      port, ops (list of "METHOD /path"), issuers (names),
                      for a backend outside the cluster (ADR-0014):
                      external (the host), tls, tlsSni, tlsSecret; and
                      rateLimit ("on" or "off") with rateLimitNote: why it
                      is off, or why the team's "off" was refused; and
                      backendLock ("on" or "off") with backendLockNote, the
                      same way */ -}}
{{- define "apiCheck" -}}
{{- $p := .p -}}
{{- $name := toString .name -}}
{{- $o := .out -}}
{{- $label := "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" -}}
{{- $pathRe := "^(/|(/[A-Za-z0-9._~-]+)+)$" -}}
{{- $why := "" -}}
{{- $v12 := and (regexMatch "^[0-9]+\\.[0-9]+\\.[0-9]+$" (toString .version)) (semverCompare ">=1.2.0" (toString .version)) -}}
{{- $v13 := and $v12 (semverCompare ">=1.3.0" (toString .version)) -}}
{{- $auto := ternary (toString (.auto | default "")) "" $v13 -}}
{{- $autoWhy := ternary (toString (.autoWhy | default "")) "" $v13 -}}
{{- $internal := default list .internal -}}
{{- $ih := toString (index $p "internalHost" | default "") -}}
{{- $covered := false -}}
{{- $prefixes := list -}}
{{- $host := toString (index $p "host" | default "") -}}
{{- if not $host }}{{ $host = printf "%s.%s.%s" $name .tenant .base }}{{ end -}}
{{- $path := toString (index $p "path" | default "") -}}
{{- $rewrite := toString (index $p "rewrite" | default "") -}}
{{- $service := toString (index $p "service" | default "") -}}
{{- $port := toString (index $p "port" | default "") -}}
{{- $opsRaw := toString (index $p "operations" | default "") -}}
{{- $issuersRaw := toString (index $p "issuers" | default "") -}}
{{- $external := toString (index $p "externalHost" | default "") -}}
{{- $tls := toString (index $p "tls" | default "") -}}
{{- $tlsSni := toString (index $p "tlsSni" | default "") -}}
{{- $tlsSecret := toString (index $p "tlsSecret" | default "") -}}
{{- /* A host name outside the cluster: lowercase labels, at least two, the
       last one starts with a letter (so never an IP address). */ -}}
{{- $hostRe := "^([a-z0-9]([-a-z0-9]*[a-z0-9])?\\.)+[a-z]([-a-z0-9]*[a-z0-9])?$" -}}
{{- $ops := list -}}
{{- $issuers := list -}}
{{- /* A value in a reason is quoted and at most 80 characters: a reason goes
       into status ConfigMaps and the parent's objects, and must not carry a
       newline or a megabyte of the team's text. */ -}}
{{- $qHost := printf "%q" (trunc 80 $host) -}}
{{- if not .tenant -}}
{{- $why = "this namespace does not belong to a tenant that may request an API gateway" -}}
{{- else if not .gatewayNs -}}
{{- $why = printf "tenant %s has no API gateway yet: ask for it with a TemplateInstance of api-gateway" .tenant -}}
{{- else if or (not (regexMatch $label $name)) (gt (len $name) 46) -}}
{{- $why = "the TemplateInstance name is the API name: a DNS label (lowercase letters, digits, hyphens) of at most 46 characters" -}}
{{- end -}}
{{- /* Settings of later stories: refused with the reason, never ignored.
       internalHost comes with 1.2.0. */ -}}
{{- if not $v12 -}}
{{- range $k := list "internalHost" -}}
{{- if and (not $why) (toString (index $p $k | default "")) -}}
{{- $why = printf "the parameter %s is not supported by this release of the API gateway" $k -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- range $k := list "rateLimit" "backendLock" -}}
{{- if and (not $why) (not (has (toString (index $p $k | default "on")) (list "on" "off"))) -}}
{{- $why = printf "%s must be on or off" $k -}}
{{- end -}}
{{- end -}}
{{- /* The host: lowercase, no wildcard, and served by one of the tenant's
       listeners. A wildcard listener *.x serves exactly one more label.
       From 1.2.0 (ADR-0009): or a shared host granted to the tenant, with
       the path under one of its prefixes there (checked with the path); an
       internal host only through internalHost, and host "-" for an API that
       answers only there. From 1.3.0 (G.35): host "-" with an automatic
       internal host alone too. */ -}}
{{- if not $why -}}
{{- range $h := .hosts -}}
{{- if hasPrefix "*." $h -}}
{{- $suffix := trimPrefix "*" $h -}}
{{- if and (hasSuffix $suffix $host) (regexMatch $label (trimSuffix $suffix $host)) }}{{ $covered = true }}{{ end -}}
{{- else if eq $h $host }}{{ $covered = true }}{{ end -}}
{{- end -}}
{{- if $v12 }}{{ $prefixes = index (default dict .shared) $host | default list }}{{ end -}}
{{- if and $v12 $ih (not (has $ih $internal)) -}}
{{- $why = printf "internalHost %q is not one of tenant %s's internal hosts (%s)" (trunc 80 $ih) .tenant (join ", " $internal | default "none") -}}
{{- else if eq $host "-" -}}
{{- if not $v12 -}}
{{- $why = "host \"-\" needs internalHost, which this release does not support" -}}
{{- else if and (not $ih) (not $auto) -}}
{{- $why = "host \"-\" means the API answers only on its internal host: set internalHost" -}}
{{- if $autoWhy }}{{ $why = printf "%s; its automatic internal host is refused: %s" $why $autoWhy }}{{ end -}}
{{- end -}}
{{- else if or (gt (len $host) 253) (not (regexMatch "^([a-z0-9]([-a-z0-9]*[a-z0-9])?\\.)+[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $host)) -}}
{{- $why = printf "host %s is not a lowercase host name without a wildcard, of at most 253 characters" $qHost -}}
{{- else if $covered -}}
{{- else if $prefixes -}}
{{- else if and $v12 (has $host $internal) -}}
{{- $why = printf "host %s is an internal host of tenant %s: name it in internalHost, with host \"-\" when the API answers only there" $qHost .tenant -}}
{{- else if $v12 -}}
{{- $why = printf "host %s is not one of tenant %s's host names (%s)" $qHost .tenant (join ", " (concat .hosts (keys (default dict .shared) | sortAlpha))) -}}
{{- else -}}
{{- $why = printf "host %s is not one of tenant %s's host names (%s)" $qHost .tenant (join ", " .hosts) -}}
{{- end -}}
{{- end -}}
{{- /* The path, segment by segment: no empty, "." or ".." segment, no
       trailing "/" except "/" alone. */ -}}
{{- if not $why -}}
{{- range $pair := list (list "path" $path) (list "rewrite" $rewrite) -}}
{{- $k := index $pair 0 }}{{ $v := index $pair 1 -}}
{{- if and (not $why) (or $v (eq $k "path")) -}}
{{- if not $v -}}
{{- $why = "path is required: the public path prefix callers use, for example /orders/v2" -}}
{{- else if or (gt (len $v) 256) (not (regexMatch $pathRe $v)) (regexMatch "/\\.\\.?(/|$)" $v) -}}
{{- $why = printf "%s %q is not a path: at most 256 characters, it starts with /, has segments of letters, digits, -, ., _ and ~, no . or .. segment and no trailing /" $k (trunc 80 $v) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- /* On a shared host, the path is under one of the tenant's prefixes there:
       the router sends only those to this tenant's gateway (ADR-0009). */ -}}
{{- if and (not $why) $prefixes (not $covered) -}}
{{- $under := false -}}
{{- range $q := $prefixes -}}
{{- if or (eq $q "/") (eq $path $q) (hasPrefix (printf "%s/" $q) $path) }}{{ $under = true }}{{ end -}}
{{- end -}}
{{- if not $under -}}
{{- $why = printf "path %s on the shared host %s is not under one of tenant %s's prefixes there (%s)" $path $host .tenant (join ", " $prefixes) -}}
{{- end -}}
{{- end -}}
{{- /* The backend: a Service in the request's namespace, or a host outside
       the cluster (externalHost, ADR-0014); exactly one of the two. */ -}}
{{- if not $why -}}
{{- $cd := toString (.clusterDomain | default "cluster.local") -}}
{{- if and $external $service -}}
{{- $why = "set service or externalHost, not both: service is a Service in this namespace, externalHost a host outside the cluster" -}}
{{- else if $external -}}
{{- if or (gt (len $external) 253) (not (regexMatch $hostRe $external)) -}}
{{- $why = printf "externalHost %q is not a host name: lowercase, at least two labels, no wildcard, no IP address, at most 253 characters" (trunc 80 $external) -}}
{{- else if or (eq $external $cd) (hasSuffix (printf ".%s" $cd) $external) (hasSuffix ".svc" $external) (contains ".svc." $external) -}}
{{- $why = printf "externalHost %s is in the cluster's own domain: for a backend in the cluster, set service" $external -}}
{{- else if not (regexMatch "\\.([a-z]{2,63}|xn--[a-z0-9-]{1,59})$" $external) -}}
{{- /* A short name (payments.team-b-dev) resolves through the gateway's DNS
       search path to a Service in the cluster, which the gateway would then
       call from outside the mesh, past that Service's backend lock. */ -}}
{{- $why = printf "externalHost %s does not end in a top-level domain: a short name can reach a Service in the cluster through the DNS search path; give the host's full name" $external -}}
{{- else if regexMatch "(^|[.-])([0-9]{1,3}[.-]){3}[0-9]{1,3}([.-]|$)" $external -}}
{{- $why = printf "externalHost %s holds an IP address (as nip.io and sslip.io names do), which can point into the cluster: name the host itself" $external -}}
{{- end -}}
{{- else if not $service -}}
{{- $why = "service is required: a Service in this namespace, or externalHost for a backend outside the cluster" -}}
{{- else if or (not (regexMatch $label $service)) (gt (len $service) 63) -}}
{{- $why = printf "service %q is not a Service name in this namespace (a DNS label)" (trunc 80 $service) -}}
{{- end -}}
{{- if $why -}}
{{- else if or (not (regexMatch "^[0-9]{1,5}$" $port)) (lt (atoi $port) 1) (gt (atoi $port) 65535) -}}
{{- $why = printf "port %q is not a port number from 1 to 65535" (trunc 80 $port) -}}
{{- end -}}
{{- end -}}
{{- /* How the gateway speaks to a host outside the cluster: TLS checked
       with a CA (SIMPLE, the default), with a client certificate too
       (MUTUAL), or plain HTTP (DISABLE). */ -}}
{{- if and (not $why) (not $external) (or $tls $tlsSni $tlsSecret) -}}
{{- $why = "tls, tlsSni and tlsSecret are only for a backend outside the cluster (externalHost)" -}}
{{- else if and (not $why) $external -}}
{{- if not $tls }}{{ $tls = "SIMPLE" }}{{ end -}}
{{- if not (has $tls (list "SIMPLE" "MUTUAL" "DISABLE")) -}}
{{- $why = printf "tls %q is not SIMPLE, MUTUAL or DISABLE" (trunc 80 $tls) -}}
{{- else if and $tlsSni (or (gt (len $tlsSni) 253) (not (regexMatch $hostRe $tlsSni))) -}}
{{- $why = printf "tlsSni %q is not a host name: lowercase, at least two labels, no wildcard, at most 253 characters" (trunc 80 $tlsSni) -}}
{{- else if and $tlsSecret (or (gt (len $tlsSecret) 253) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$" $tlsSecret))) -}}
{{- $why = printf "tlsSecret %q is not a Secret name" (trunc 80 $tlsSecret) -}}
{{- else if and (eq $tls "MUTUAL") (not $tlsSecret) -}}
{{- $why = "tls MUTUAL needs tlsSecret: a Secret in the gateway's namespace with tls.crt, tls.key and ca.crt" -}}
{{- else if and (eq $tls "DISABLE") (or $tlsSni $tlsSecret) -}}
{{- $why = "tls DISABLE sends plain HTTP: leave out tlsSni and tlsSecret" -}}
{{- end -}}
{{- if and (not $tlsSni) (ne $tls "DISABLE") }}{{ $tlsSni = $external }}{{ end -}}
{{- end -}}
{{- /* Exact operations, instead of every path under path; not with rewrite. */ -}}
{{- if and (not $why) $opsRaw -}}
{{- if gt (len $opsRaw) 4096 -}}
{{- $why = "operations is longer than 4096 characters: at most 10 operations" -}}
{{- else if $rewrite -}}
{{- $why = "operations and rewrite can't be used together" -}}
{{- else -}}
{{- range $op := splitList "," $opsRaw -}}
{{- $op = trim $op -}}
{{- if not $why -}}
{{- $parts := splitList " " $op -}}
{{- $m := index $parts 0 -}}
{{- $opPath := "" -}}
{{- if eq (len $parts) 2 }}{{ $opPath = index $parts 1 }}{{ end -}}
{{- if or (ne (len $parts) 2) (not (has $m (list "GET" "POST" "PUT" "PATCH" "DELETE" "HEAD" "OPTIONS"))) -}}
{{- $why = printf "operation %q is not METHOD /path, with an upper-case HTTP method" (trunc 80 $op) -}}
{{- else if or (gt (len $opPath) 256) (not (regexMatch $pathRe $opPath)) (regexMatch "/\\.\\.?(/|$)" $opPath) -}}
{{- $why = printf "operation %q has an invalid path" (trunc 80 $op) -}}
{{- else if not (or (eq $path "/") (eq $opPath $path) (hasPrefix (printf "%s/" $path) $opPath)) -}}
{{- $why = printf "operation %q is not under path %s" (trunc 80 $op) $path -}}
{{- else -}}
{{- $ops = append $ops (printf "%s %s" $m $opPath) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if and (not $why) (gt (len $ops) 10) -}}
{{- $why = "at most 10 operations" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- /* The issuers: the tenant's by default, or names it may use. */ -}}
{{- if not $why -}}
{{- if gt (len $issuersRaw) 1024 -}}
{{- $why = "issuers is longer than 1024 characters" -}}
{{- else if $issuersRaw -}}
{{- range $n := splitList "," $issuersRaw -}}
{{- $n = trim $n -}}
{{- if and (not $why) (not (has $n $.allowed)) -}}
{{- $why = printf "issuer %q is not one this tenant may use (%s)" (trunc 80 $n) (join ", " $.allowed) -}}
{{- else if not (has $n $issuers) -}}
{{- $issuers = append $issuers $n -}}
{{- end -}}
{{- end -}}
{{- else -}}
{{- $issuers = .default -}}
{{- end -}}
{{- if and (not $why) (not $issuers) -}}
{{- $why = printf "tenant %s has no token issuer: the platform must register one" .tenant -}}
{{- end -}}
{{- end -}}
{{- /* The rate limit (ADR-0004): on, unless the platform has none, exempts
       the tenant or the API, or the team turned it off where the platform
       allows that. */ -}}
{{- $rlp := .rateLimitPolicy -}}
{{- $rl := "on" -}}
{{- $rlNote := "" -}}
{{- $teamOff := eq (toString (index $p "rateLimit" | default "on")) "off" -}}
{{- $locked := has (toString .tenant) ($rlp.lockedTenants | default list) -}}
{{- if not $rlp.enabled -}}
{{- $rl = "off" -}}
{{- $rlNote = "the platform has not turned on the rate limit on this cluster" -}}
{{- else if has (toString .tenant) ($rlp.unlimitedTenants | default list) -}}
{{- $rl = "off" -}}
{{- $rlNote = printf "the platform exempts tenant %s from the rate limit" .tenant -}}
{{- else if has (printf "%s.%s" .tenant $name) ($rlp.unlimitedApis | default list) -}}
{{- $rl = "off" -}}
{{- $rlNote = "the platform exempts this API from the rate limit" -}}
{{- else if and $teamOff (not $locked) -}}
{{- $rl = "off" -}}
{{- $rlNote = "the team turned it off (rateLimit: off)" -}}
{{- end -}}
{{- if and $teamOff $locked (eq $rl "on") -}}
{{- $rlNote = printf "rateLimit off is refused: the platform keeps the rate limit on for tenant %s" .tenant -}}
{{- end -}}
{{- $_ := set $o "rateLimit" $rl -}}
{{- $_ := set $o "rateLimitNote" $rlNote -}}
{{- /* The backend lock (ADR-0007): on, unless the team turned it off where
       the platform allows that. A backend outside the cluster has none
       (ADR-0014). */ -}}
{{- $bl := "on" -}}
{{- $blNote := "" -}}
{{- $blOff := eq (toString (index $p "backendLock" | default "on")) "off" -}}
{{- $blLocked := has (toString .tenant) (.backendLockPolicy.lockedTenants | default list) -}}
{{- if and $external (not $service) -}}
{{- /* With both set, the request is refused, and its Service keeps the
       lock the team asked for (lockOnly in the parent). */ -}}
{{- $bl = "off" -}}
{{- $blNote = "the backend is outside the cluster (ADR-0014)" -}}
{{- else if and $blOff (not $blLocked) -}}
{{- $bl = "off" -}}
{{- $blNote = "the team turned it off (backendLock: off)" -}}
{{- else if $blOff -}}
{{- $blNote = printf "backendLock off is refused: the platform keeps the backend lock on for tenant %s" .tenant -}}
{{- end -}}
{{- $_ := set $o "backendLock" $bl -}}
{{- $_ := set $o "backendLockNote" $blNote -}}
{{- $_ := set $o "why" $why -}}
{{- $hosts := list -}}
{{- $listenerHosts := list -}}
{{- if ne $host "-" }}{{ $hosts = append $hosts $host }}{{ end -}}
{{- if $covered }}{{ $listenerHosts = append $listenerHosts $host }}{{ end -}}
{{- if and $v12 $ih }}{{ $hosts = append $hosts $ih }}{{ end -}}
{{- if $auto }}{{ $hosts = append $hosts $auto }}{{ end -}}
{{- if and $v12 (eq $host "-") }}{{ $host = $ih | default $auto }}{{ end -}}
{{- $_ := set $o "host" $host -}}
{{- $_ := set $o "hosts" $hosts -}}
{{- $_ := set $o "listenerHosts" $listenerHosts -}}
{{- $_ := set $o "path" $path -}}
{{- $_ := set $o "rewrite" $rewrite -}}
{{- $_ := set $o "service" $service -}}
{{- $_ := set $o "port" $port -}}
{{- $_ := set $o "ops" $ops -}}
{{- $_ := set $o "issuers" $issuers -}}
{{- $_ := set $o "external" $external -}}
{{- $_ := set $o "tls" (ternary $tls "" (ne $external "")) -}}
{{- $_ := set $o "tlsSni" (ternary $tlsSni "" (ne $external "")) -}}
{{- $_ := set $o "tlsSecret" (ternary $tlsSecret "" (ne $external "")) -}}
{{- end -}}
