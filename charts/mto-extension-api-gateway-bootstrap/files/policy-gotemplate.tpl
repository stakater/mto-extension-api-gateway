{{- /* The tenant's child (ADR-0013): one TemplateInstance per tenant with a
       gateway, made by the parent in the platform namespace. Every parameter
       comes from the parent, which already checked each API with
       files/api-check.tpl. It renders, in the gateway's namespace:
         - RequestAuthentication mto-api-gateway-jwt: one rule per issuer the
           tenant or one of its APIs uses; the token only from Authorization;
           the caller and roles headers (unless the team's callerHeaders is
           off, from 1.4.0), and the team's claim headers (ADR-0012), set
           from the token;
         - EnvoyFilter mto-api-gateway-strip-headers: the caller's copies of
           those headers, and of headers.removed, removed before the token
           check, so a claim missing from a token never leaves a forged copy;
         - with the team's correlationId on, EnvoyFilter
           mto-api-gateway-correlation-id: the platform's correlation header
           from the request id, when the caller sent none;
         - with an access log (the team's accessLog, or from 1.4.0 the
           platform's default) or the team's traceHeaders, Telemetry
           mto-api-gateway-telemetry: the access log provider, and, when the
           platform has tracing, its sampling rate and trace tags for the
           correlation header, every claim header and the trace headers;
         - with the platform's rate limit on (story G.5), EnvoyFilter
           mto-api-gateway-ratelimit: the rate limit filter before the router,
           and one entry per API with a limit, matched on its host and path,
           with the descriptors tenant, api, tier (the caller's highest tier
           role for the API, by exact text; the lowest tier when none) and
           the caller claim (design §3.3); and, in the rate limit service's
           namespace, the ALLOW mto-api-gateway-ratelimit-<tenant> for this
           gateway's identity only;
         - per API, the ALLOW api.<api>: the API's host and path (or exact
           operations), the closed rule api.<tenant>.<api> (ADR-0006), the
           caller claim required, the API's issuers only;
         - per API with a backend outside the cluster (ADR-0014), the
           ServiceEntry and DestinationRule api.<api>.external;
         - from 1.5.0, with gateway.backendIdleTimeout (story G.41), one
           DestinationRule mto-api-backend-<hash> per backend Service of the
           APIs, for the gateway only, that closes an idle connection to the
           backend after that time; api.<api>.external gets the same;
         - with passthroughRoutes, one OpenShift passthrough Route per API host;
         - with monitoring.podMonitor, the PodMonitor mto-api-gateway: the
           gateway pods' metrics (story G.6);
         - the ConfigMap mto-api-gateway-apis: the APIs and the team settings,
           and the refused ones with the reason; the routes on the gateway
           that are not APIs; APIs whose backend Service is missing or lacks
           the port, whose route the gateway did not accept, or whose
           namespace is outside the mesh (stories G.3, G.6).
       Before any of this, an API is held back, with the reason in refused,
       when a route that is not an API is on its host and path (it would get
       the API's calls, ADR-0005), or when its backend is an ExternalName
       Service the extension did not make (ADR-0014). */ -}}
{{- $p := .parameters }}
{{- $gwNs := $p.gatewayNamespace }}
{{- $tenant := $p.tenant }}
{{- /* This child Template's own version, set by the chart (templates/35-policy-template.yaml). */ -}}
{{- $version := toString $p.templateVersion }}
{{- /* Version 1.1.0 and later (ADR-0015): every object a version renders
       carries the label api-gateway.stakater.com/version. Version 1.0.0
       renders exactly as before. */ -}}
{{- $v11 := and (regexMatch "^[0-9]+\\.[0-9]+\\.[0-9]+$" $version) (semverCompare ">=1.1.0" $version) }}
{{- /* Version 1.2.0 and later (ADR-0009, story G.18): an API may answer on
       more than one host (its host and its internal host), and only hosts a
       listener with a host name serves get a passthrough Route. Before 1.2.0
       an API has its one host. */ -}}
{{- $v12 := and $v11 (semverCompare ">=1.2.0" $version) }}
{{- /* Version 1.4.0 and later (story G.34): a team may turn the caller and
       roles headers off. Before 1.4.0 the gateway always sets them, whatever
       the settings say. */ -}}
{{- $v14 := and $v12 (semverCompare ">=1.4.0" $version) }}
{{- /* Version 1.5.0 and later (story G.41): the gateway closes an idle
       connection to a backend after the platform's backends.idleTimeout,
       before the backend closes it. Before 1.5.0 the gateway keeps it for
       Istio's default of 1 hour, and a call that comes as the backend closes
       it gets 503. Empty: as 1.4.0. */ -}}
{{- $v15 := and $v14 (semverCompare ">=1.5.0" $version) }}
{{- $idle := "" }}
{{- if $v15 }}{{ $idle = toString (dig "idleTimeout" "" $p.backends) }}{{ end }}
{{- $label := $p.tenantLabelKey }}
{{- $allowedClaim := $p.claims.allowedApis }}
{{- $callerClaim := $p.claims.caller }}
{{- /* The parent's lists arrive as JSON text. */ -}}
{{- $issuers := mustFromJson $p.issuers }}
{{- $issuerNames := mustFromJson $p.issuerNames }}
{{- $apis := mustFromJson $p.apis }}
{{- range $a := $apis }}
{{- if and $v12 (hasKey $a "hosts") }}
{{- $_ := set $a "hostList" $a.hosts }}
{{- $_ := set $a "passthroughList" (default list $a.listenerHosts) }}
{{- else }}
{{- $_ := set $a "hostList" (list $a.host) }}
{{- $_ := set $a "passthroughList" (list $a.host) }}
{{- end }}
{{- end }}
{{- $refused := mustFromJson $p.refused }}
{{- $settings := mustFromJson $p.settings }}
{{- $refusedSettings := mustFromJson $p.refusedSettings }}
{{- /* Story G.3: the tenant's routes and Services, read by the tenant label.
       Only objects in the tenant's own namespaces count, also if Template
       Operator ever ignored the selector. The routes are taken in the order
       of "<namespace>/<name>", whatever order the list has, so the status
       never changes with it. */ -}}
{{- $namespaces := mustFromJson $p.namespaces }}
{{- $outsideMesh := mustFromJson $p.outsideMesh }}
{{- $routeById := dict }}
{{- range $r := (default list $p.routes) }}
{{- if and $r (has (toString (dig "metadata" "namespace" "" $r)) $namespaces) }}
{{- $_ := set $routeById (printf "%s/%s" (toString $r.metadata.namespace) (toString $r.metadata.name)) $r }}
{{- end }}
{{- end }}
{{- $routes := list }}
{{- range $k := keys $routeById | sortAlpha }}{{ $routes = append $routes (get $routeById $k) }}{{ end }}
{{- $services := dict }}
{{- range $svc := (default list $p.services) }}
{{- if and $svc (has (toString (dig "metadata" "namespace" "" $svc)) $namespaces) }}
{{- $_ := set $services (printf "%s/%s" (toString $svc.metadata.namespace) (toString $svc.metadata.name)) $svc }}
{{- end }}
{{- end }}
{{- $apiRoutes := dict }}
{{- range $a := $apis }}{{ $_ := set $apiRoutes (printf "%s/api.%s" $a.namespace $a.name) $a }}{{ end }}
{{- $withheld := dict }}
{{- $notApiLines := list }}
{{- $unattachedLines := list }}
{{- range $r := $routes }}
{{- $rns := toString $r.metadata.namespace }}
{{- $rid := printf "%s/%s" $rns (toString $r.metadata.name) }}
{{- $attached := false }}
{{- range $ref := (dig "spec" "parentRefs" list $r) }}
{{- if and (eq (toString (dig "name" "" $ref)) "mto-api-gateway") (eq (toString (dig "namespace" $rns $ref)) $gwNs) (eq (toString (dig "kind" "Gateway" $ref)) "Gateway") (eq (toString (dig "group" "gateway.networking.k8s.io" $ref)) "gateway.networking.k8s.io") }}{{ $attached = true }}{{ end }}
{{- end }}
{{- /* An API's own route has its name and the extension's label, which only
       Template Operator sets. A route with the name but not the label was
       made by someone else (before admission reserved the name): it is a
       route that no api instance made, below. */ -}}
{{- $apiOf := "" }}
{{- if eq (toString (dig "metadata" "labels" "api-gateway.stakater.com/managed" "" $r)) "true" }}{{ $apiOf = get $apiRoutes $rid }}{{ end }}
{{- if and $attached $apiOf }}
{{- /* An API's route: did the gateway accept it, and do its references
       resolve? From the route's status, written by Istio. */ -}}
{{- range $ps := (dig "status" "parents" list $r) }}
{{- if and (eq (toString (dig "parentRef" "name" "" $ps)) "mto-api-gateway") (eq (toString (dig "parentRef" "namespace" $rns $ps)) $gwNs) }}
{{- range $cond := (dig "conditions" list $ps) }}
{{- $ct := toString (dig "type" "" $cond) }}
{{- if and (has $ct (list "Accepted" "ResolvedRefs")) (eq (toString (dig "status" "" $cond)) "False") }}
{{- $unattachedLines = append $unattachedLines (regexReplaceAll "[[:cntrl:]]+" (printf "%s/%s: %s is False (%s): %s" $rns $apiOf.name $ct (trunc 80 (toString (dig "reason" "" $cond))) (trunc 200 (toString (dig "message" "" $cond)))) " ") }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- else if and $attached (not (hasKey (dig "metadata" "labels" dict $r) "api-gateway.stakater.com/managed")) }}
{{- /* A route on the gateway that no api instance made: no API rule allows
       it. Its matches, as P:<prefix>, E:<exact> or R: (a regular expression,
       taken to match every path).
       A route with the extension's label was made by an api instance (only
       Template Operator may set the label, 20-admission.yaml). When its API is
       not in this list, the parent has not yet checked the new instance, or
       has just refused it and Template Operator removes the route next. It is
       left out: holding back an API for it would stop that API while a team
       only adds a request (a copy of the API in another namespace, say). */ -}}
{{- $hosts := dig "spec" "hostnames" list $r }}
{{- $ms := list }}
{{- $rules := dig "spec" "rules" list $r }}
{{- if not $rules }}{{ $ms = append $ms "P:/" }}{{ end }}
{{- range $rule := $rules }}
{{- $matches := dig "matches" list $rule }}
{{- if not $matches }}{{ $ms = append $ms "P:/" }}{{ end }}
{{- range $m := $matches }}
{{- $pt := toString (dig "path" "type" "PathPrefix" $m) }}
{{- $pv := toString (dig "path" "value" "/" $m) }}
{{- if eq $pt "Exact" }}{{ $ms = append $ms (printf "E:%s" $pv) }}{{ else if eq $pt "PathPrefix" }}{{ $ms = append $ms (printf "P:%s" $pv) }}{{ else }}{{ $ms = append $ms "R:" }}{{ end }}
{{- end }}
{{- end }}
{{- $shown := list }}
{{- range $x := $ms }}
{{- $xv := trimPrefix (printf "%s:" (substr 0 1 $x)) $x }}
{{- $shown = append $shown (ternary "a regular expression" (printf "%s (%s)" $xv (ternary "exact" "prefix" (hasPrefix "E:" $x))) (hasPrefix "R:" $x)) }}
{{- end }}
{{- $hostText := "the listener's host names" }}
{{- if $hosts }}{{ $hostText = join ", " $hosts }}{{ end }}
{{- $notApiLines = append $notApiLines (regexReplaceAll "[[:cntrl:]]+" (printf "%s: hosts %s, paths %s: no api instance made it, so no API rule allows it and it serves nothing" $rid (trunc 200 $hostText) (trunc 200 (join ", " ($shown | uniq)))) " ") }}
{{- /* On an API's host (by name, by a wildcard, or with no host names, so
       every host of the listener) and an overlapping path, it may get the
       API's calls, which the API's rule lets through: the API is held back. */ -}}
{{- range $a := $apis }}
{{- $hostHit := not $hosts }}
{{- $hitHost := default $a.host (first $a.hostList) }}
{{- range $h := $hosts }}
{{- $hn := toString $h }}
{{- range $ah := $a.hostList }}
{{- if and (not $hostHit) (or (eq $hn $ah) (and (hasPrefix "*." $hn) (hasSuffix (trimPrefix "*" $hn) $ah))) }}{{ $hostHit = true }}{{ $hitHost = $ah }}{{ end }}
{{- end }}
{{- end }}
{{- $am := list }}
{{- if $a.ops }}{{ range $op := $a.ops }}{{ $am = append $am (printf "E:%s" (index (splitList " " $op) 1)) }}{{ end }}{{ else }}{{ $am = append $am (printf "P:%s" $a.path) }}{{ end }}
{{- $pathHit := false }}
{{- range $x := $ms }}
{{- range $y := $am }}
{{- $xt := substr 0 1 $x }}{{ $xv := trimPrefix (printf "%s:" $xt) $x }}
{{- $yt := substr 0 1 $y }}{{ $yv := trimPrefix (printf "%s:" $yt) $y }}
{{- $xc := or (eq $yv (trimSuffix "/" $xv)) (hasPrefix (printf "%s/" (trimSuffix "/" $xv)) $yv) }}
{{- $yc := or (eq $xv (trimSuffix "/" $yv)) (hasPrefix (printf "%s/" (trimSuffix "/" $yv)) $xv) }}
{{- if or (eq $xt "R") (and (eq $xt "P") (eq $yt "P") (or $xc $yc)) (and (eq $xt "P") (eq $yt "E") $xc) (and (eq $xt "E") (eq $yt "P") $yc) (and (eq $xt "E") (eq $yt "E") (eq $xv $yv)) }}{{ $pathHit = true }}{{ end }}
{{- end }}
{{- end }}
{{- $aid := printf "%s/%s" $a.namespace $a.name }}
{{- if and $hostHit $pathHit (not (hasKey $withheld $aid)) }}
{{- $_ := set $withheld $aid (printf "the route %s, which no api instance made, is on this API's host %s and path, so it may get the API's calls: the API is not served until that route goes or moves (ADR-0005)" $rid $hitHost) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- /* An API whose backend is an ExternalName Service the extension did not
       make is held back: the gateway would call whatever host it names,
       without the platform's TLS settings (ADR-0014). A missing Service or
       port is listed: the API's calls fail until it is fixed. */ -}}
{{- $invalidLines := list }}
{{- range $a := $apis }}
{{- $aid := printf "%s/%s" $a.namespace $a.name }}
{{- if not $a.external }}
{{- $svc := get $services (printf "%s/%s" $a.namespace $a.service) }}
{{- if not $svc }}
{{- $invalidLines = append $invalidLines (printf "%s: the Service %s does not exist in namespace %s: the API's calls fail until it does" $aid $a.service $a.namespace) }}
{{- else if eq (toString (dig "spec" "type" "" $svc)) "ExternalName" }}
{{- if not (hasKey $withheld $aid) }}
{{- $_ := set $withheld $aid (printf "the backend, Service %s, is an ExternalName Service, which the extension did not make: the API is not served; publish a backend outside the cluster with externalHost (ADR-0014)" $a.service) }}
{{- end }}
{{- else }}
{{- $ports := list }}
{{- range $sp := (dig "spec" "ports" list $svc) }}{{ $ports = append $ports (toString (dig "port" "" $sp)) }}{{ end }}
{{- if not (has (toString $a.port) $ports) }}
{{- $invalidLines = append $invalidLines (printf "%s: the Service %s has no port %s (it has %s): the API's calls fail until it does" $aid $a.service (toString $a.port) (join ", " $ports | default "none")) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- /* Story G.4, the backend lock (ADR-0007). A backend Service of an API
       with the lock on answers only the tenant gateway (and, during a move,
       the old gateways the platform lists for it, story G.9), except on the
       open paths: a DENY on the Service, which the waypoint of its namespace
       enforces. So the namespace must be in the ambient mesh, and its labels
       must name that waypoint: mto-api-gateway-waypoint, which this child
       renders there, or the namespace's backendLock.existingWaypoints entry.
       The Service must carry no waypoint label of its own (its value could be
       none), must not be headless (calls to its pods' addresses skip the
       waypoint), and for a STRICT tenant it needs a selector. Otherwise the lock
       can't work, and the API is held back.
       The lock follows every request with the lock on, also one the parent
       refused (lockOnly): a backend never opens to callers inside the cluster
       because its API stopped serving. A waypoint is rendered in each
       namespace with a locked Service, and kept while the namespace's label
       names it (idle), so the label never points at a missing waypoint. */ -}}
{{- $bl := $p.backendLock }}
{{- $existing := $bl.existingWaypoints | default dict }}
{{- $meshLabels := mustFromJson $p.meshLabels }}
{{- $strict := has $tenant ($bl.strictMtlsTenants | default list) }}
{{- $ourWp := "mto-api-gateway-waypoint" }}
{{- $lockedSvcs := dict }}
{{- range $a := concat $apis (mustFromJson $p.lockOnly) }}
{{- if and (not $a.external) (ne (toString $a.backendLock) "off") }}
{{- $sk := printf "%s/%s" $a.namespace $a.service }}
{{- $names := get $lockedSvcs $sk | default list }}
{{- if not (has $a.name $names) }}{{ $_ := set $lockedSvcs $sk (append $names $a.name) }}{{ end }}
{{- end }}
{{- end }}
{{- $wpNs := dict }}
{{- range $sk, $v := $lockedSvcs }}
{{- $ns := index (splitList "/" $sk) 0 }}
{{- if not (hasKey $existing $ns) }}{{ $_ := set $wpNs $ns true }}{{ end }}
{{- end }}
{{- $idleLines := list }}
{{- range $ns := keys $meshLabels | sortAlpha }}
{{- $ml := get $meshLabels $ns }}
{{- if and (eq (toString (dig "useWaypoint" "" $ml)) $ourWp) (has (toString (dig "useWaypointNamespace" "" $ml)) (list "" $ns)) (not (hasKey $existing $ns)) (not (hasKey $wpNs $ns)) }}
{{- $_ := set $wpNs $ns true }}
{{- $idleLines = append $idleLines (printf "%s: its label istio.io/use-waypoint names %s, but no API with the backend lock is left there: the waypoint stays until the platform moves the label (ADR-0007)" $ns $ourWp) }}
{{- end }}
{{- end }}
{{- /* The lock holds only when Istio has bound the Service to its waypoint.
       Until then, and while the waypoint has no ready pod, Istio sends the
       calls straight to the Service, past the lock (ADR-0007, measured). It
       is reported, not held back: holding the API would not stop those
       calls. A Service without the condition is not listed. */ -}}
{{- $lockNotReadyLines := list }}
{{- range $sk := keys $lockedSvcs | sortAlpha }}
{{- range $cond := dig "status" "conditions" list (get $services $sk | default dict) }}
{{- if and (eq (toString (dig "type" "" $cond)) "istio.io/WaypointBound") (ne (toString (dig "status" "" $cond)) "True") }}
{{- $lockNotReadyLines = append $lockNotReadyLines (regexReplaceAll "[[:cntrl:]]+" (printf "%s (%s): Istio has not bound the Service to its waypoint (%s), so calls to it skip the backend lock until it does" $sk (get $lockedSvcs $sk | sortAlpha | join ", ") (trunc 100 (toString (dig "reason" "" $cond)))) " ") }}
{{- end }}
{{- end }}
{{- end }}
{{- $lockOutsideLines := list }}
{{- $lockBypassLines := list }}
{{- $unlockedLines := list }}
{{- range $a := $apis }}
{{- $aid := printf "%s/%s" $a.namespace $a.name }}
{{- if not $a.external }}
{{- $sk := printf "%s/%s" $a.namespace $a.service }}
{{- if eq (toString $a.backendLock) "off" }}
{{- if hasKey $lockedSvcs $sk }}
{{- $unlockedLines = append $unlockedLines (printf "%s: the team turned the backend lock off (backendLock: off), but the Service %s stays locked for %s" $aid $a.service (join ", " (get $lockedSvcs $sk))) }}
{{- else }}
{{- $unlockedLines = append $unlockedLines (printf "%s: the team turned the backend lock off (backendLock: off): any caller in the cluster can call the Service %s directly, so the backend must check the caller itself" $aid $a.service) }}
{{- end }}
{{- else }}
{{- if $a.backendLockNote }}{{ $unlockedLines = append $unlockedLines (printf "%s: %s" $aid $a.backendLockNote) }}{{ end }}
{{- if not (hasKey $withheld $aid) }}
{{- $want := printf "%s/%s" $a.namespace $ourWp }}
{{- $ew := toString (get $existing $a.namespace) }}
{{- if $ew }}{{ $want = ternary $ew (printf "%s/%s" $a.namespace $ew) (contains "/" $ew) }}{{ end }}
{{- $ml := get $meshLabels $a.namespace | default dict }}
{{- $uw := toString (dig "useWaypoint" "" $ml) }}
{{- $have := printf "%s/%s" (toString (dig "useWaypointNamespace" "" $ml) | default $a.namespace) $uw }}
{{- $cause := "" }}
{{- if has $a.namespace $outsideMesh }}
{{- $cause = printf "namespace %s is outside the mesh (istio.discoverySelectors)" $a.namespace }}
{{- else if ne (toString (dig "dataplaneMode" "" $ml)) "ambient" }}
{{- $cause = printf "namespace %s is not in the ambient mesh (its label istio.io/dataplane-mode is not ambient)" $a.namespace }}
{{- else if not $uw }}
{{- $cause = printf "namespace %s has no label istio.io/use-waypoint, so no waypoint sees the calls to its Services" $a.namespace }}
{{- else if ne $have $want }}
{{- $cause = printf "the labels of namespace %s name the waypoint %s, not %s" $a.namespace $have $want }}
{{- end }}
{{- $svc := get $services $sk }}
{{- if $cause }}
{{- $lockOutsideLines = append $lockOutsideLines (printf "%s: %s: the backend lock can't work, so the API is not served" $aid $cause) }}
{{- $_ := set $withheld $aid (printf "the backend lock can't work: %s; the platform sets the namespace's labels through the Tenant, or the team turns the lock off (backendLock: off) (ADR-0007)" $cause) }}
{{- else if $svc }}
{{- $sl := dig "metadata" "labels" dict $svc }}
{{- $bypass := list }}
{{- range $k := list "istio.io/use-waypoint" "istio.io/use-waypoint-namespace" "gateway.istio.io/managed" }}{{ if hasKey $sl $k }}{{ $bypass = append $bypass (printf "%s=%s" $k (toString (get $sl $k))) }}{{ end }}{{ end }}
{{- if $bypass }}
{{- $lockBypassLines = append $lockBypassLines (regexReplaceAll "[[:cntrl:]]+" (printf "%s: the Service %s carries %s, so its calls may skip the waypoint" $aid $a.service (trunc 300 (join ", " $bypass))) " ") }}
{{- $_ := set $withheld $aid (printf "the Service %s carries a waypoint label of its own, so its calls may skip the backend lock: the API is not served until the label goes (ADR-0007)" $a.service) }}
{{- else if eq (toString (dig "spec" "clusterIP" "" $svc)) "None" }}
{{- $lockBypassLines = append $lockBypassLines (printf "%s: the Service %s is headless (clusterIP: None), so its calls go to the pods' addresses and skip the waypoint" $aid $a.service) }}
{{- $_ := set $withheld $aid (printf "the Service %s is headless (clusterIP: None): calls to it go straight to its pods and skip the backend lock, so the API is not served; give the API a Service with a cluster IP, or turn the lock off (backendLock: off) (ADR-0007)" $a.service) }}
{{- else if and $strict (not (dig "spec" "selector" dict $svc)) }}
{{- $invalidLines = append $invalidLines (printf "%s: the Service %s has no selector, so STRICT mTLS (backendLock.strictMtlsTenants) can't select its pods" $aid $a.service) }}
{{- $_ := set $withheld $aid (printf "the Service %s has no selector, so STRICT mTLS can't select its pods: the API is not served (ADR-0007)" $a.service) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- $outsideLines := list }}
{{- if has $gwNs $outsideMesh }}
{{- $outsideLines = append $outsideLines (printf "the gateway's namespace %s is outside the mesh (istio.discoverySelectors): Istio ignores the gateway, so no API serves" $gwNs) }}
{{- end }}
{{- $served := list }}
{{- range $a := $apis }}
{{- $aid := printf "%s/%s" $a.namespace $a.name }}
{{- if hasKey $withheld $aid }}
{{- $_ := set $refused $aid (get $withheld $aid) }}
{{- else }}
{{- $served = append $served $a }}
{{- if has $a.namespace $outsideMesh }}
{{- $outsideLines = append $outsideLines (printf "%s: namespace %s is outside the mesh (istio.discoverySelectors): Istio ignores its route and Service, so the API serves nothing" $aid $a.namespace) }}
{{- end }}
{{- end }}
{{- end }}
{{- $outsideLines = concat $outsideLines $lockOutsideLines }}
{{- $apis = $served }}
{{- $claimHeaders := dig "claimHeaders" list $settings }}
{{- $traceHeaders := dig "traceHeaders" list $settings }}
{{- $correlation := eq (toString (dig "correlationId" false $settings)) "true" }}
{{- $accessLog := toString (dig "accessLog" "" $settings) }}
{{- $accessLogDefault := eq (toString (dig "accessLogDefault" false $settings)) "true" }}
{{- $callerHeaders := or (not $v14) (ne (toString (dig "callerHeaders" true $settings)) "false") }}
{{- $tracing := eq (toString $p.tracing.enabled) "true" }}
{{- /* The headers set from the token: the caller and roles headers, unless
       the team turned them off (story G.34), then the team's claim headers. */ -}}
{{- $tokenHeaders := list }}
{{- if $callerHeaders }}{{ $tokenHeaders = list (dict "header" $p.headers.caller "claim" $callerClaim) (dict "header" $p.headers.roles "claim" $allowedClaim) }}{{ end }}
{{- $tokenHeaders = concat $tokenHeaders $claimHeaders }}
{{- /* Every header the strip filter removes from callers: the gateway's own,
       every header the team's claimHeaders names (also a refused value's),
       and headers.removed. */ -}}
{{- $strip := list $p.headers.caller $p.headers.roles }}
{{- range $h := dig "stripHeaders" list $settings }}{{ if not (has $h $strip) }}{{ $strip = append $strip $h }}{{ end }}{{ end }}
{{- range $h := $p.removedHeaders }}{{ if not (has $h $strip) }}{{ $strip = append $strip $h }}{{ end }}{{ end }}
{{- /* Envoy may treat _ as - in a header name, so each name is removed in
       both forms. */ -}}
{{- $removes := list }}
{{- range $h := $strip }}{{ range $v := list $h (replace "-" "_" $h) }}{{ if not (has $v $removes) }}{{ $removes = append $removes $v }}{{ end }}{{ end }}{{ end }}
---
apiVersion: security.istio.io/v1
kind: RequestAuthentication
metadata:
  name: mto-api-gateway-jwt
  namespace: {{ $gwNs | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: mto-api-gateway
  jwtRules:
    {{- range $i := $issuers }}
    - issuer: {{ $i.url | quote }}
      audiences:
        {{- range $a := $i.audiences }}
        - {{ $a | quote }}
        {{- end }}
      {{- if $i.jwksUri }}
      jwksUri: {{ $i.jwksUri | quote }}
      {{- else if $i.jwks }}
      jwks: {{ $i.jwks | quote }}
      {{- end }}
      fromHeaders:
        - name: Authorization
          prefix: "Bearer "
      {{- if $tokenHeaders }}
      outputClaimToHeaders:
        {{- range $c := $tokenHeaders }}
        - header: {{ $c.header | quote }}
          claim: {{ $c.claim | quote }}
        {{- end }}
      {{- end }}
    {{- end }}
---
apiVersion: networking.istio.io/v1alpha3
kind: EnvoyFilter
metadata:
  name: mto-api-gateway-strip-headers
  namespace: {{ $gwNs | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
spec:
  workloadSelector:
    labels:
      gateway.networking.k8s.io/gateway-name: mto-api-gateway
  configPatches:
    - applyTo: HTTP_FILTER
      match:
        context: GATEWAY
        listener:
          filterChain:
            filter:
              name: envoy.filters.network.http_connection_manager
              subFilter:
                name: envoy.filters.http.jwt_authn
      patch:
        operation: INSERT_BEFORE
        value:
          name: api-gateway.strip_claim_headers
          typed_config:
            "@type": type.googleapis.com/envoy.extensions.filters.http.header_mutation.v3.HeaderMutation
            mutations:
              request_mutations:
                {{- range $h := $removes }}
                - remove: {{ $h | quote }}
                {{- end }}
{{- if $correlation }}
---
apiVersion: networking.istio.io/v1alpha3
kind: EnvoyFilter
metadata:
  name: mto-api-gateway-correlation-id
  namespace: {{ $gwNs | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
spec:
  workloadSelector:
    labels:
      gateway.networking.k8s.io/gateway-name: mto-api-gateway
  configPatches:
    - applyTo: ROUTE_CONFIGURATION
      match:
        context: GATEWAY
      patch:
        operation: MERGE
        value:
          request_headers_to_add:
            - header:
                key: {{ $p.correlationHeader | quote }}
                value: "%REQ(X-REQUEST-ID)%"
              append_action: ADD_IF_ABSENT
{{- end }}
{{- if or $accessLog (and $tracing $traceHeaders) }}
{{- $tags := list }}
{{- if $correlation }}{{ $tags = append $tags $p.correlationHeader }}{{ end }}
{{- range $c := $claimHeaders }}{{ if not (has $c.header $tags) }}{{ $tags = append $tags $c.header }}{{ end }}{{ end }}
{{- range $h := $traceHeaders }}{{ if not (has $h $tags) }}{{ $tags = append $tags $h }}{{ end }}{{ end }}
---
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata:
  name: mto-api-gateway-telemetry
  namespace: {{ $gwNs | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
spec:
  selector:
    matchLabels:
      gateway.networking.k8s.io/gateway-name: mto-api-gateway
  {{- if $accessLog }}
  accessLogging:
    - providers:
        - name: {{ $accessLog | quote }}
  {{- end }}
  {{- if $tracing }}
  tracing:
    - randomSamplingPercentage: {{ $p.tracing.samplingPercentage }}
      {{- if $tags }}
      customTags:
        {{- range $t := $tags }}
        {{ $t | quote }}:
          header:
            name: {{ $t | quote }}
        {{- end }}
      {{- end }}
  {{- end }}
{{- end }}
{{- if eq (toString $p.rateLimit.enabled) "true" }}
{{- /* The caller's roles for the API's tier, as CEL: the claim as a list,
       whatever its shape (a list, one string, or missing), so the expression
       never fails. */ -}}
{{- $md := "metadata.filter_metadata['envoy.filters.http.jwt_authn']" }}
{{- $pl := printf "%s['payload']" $md }}
{{- $roles := printf "(('envoy.filters.http.jwt_authn' in metadata.filter_metadata && 'payload' in %s && '%s' in %s) ? (type(%s['%s']) == list ? %s['%s'] : [%s['%s']]) : [])" $md $allowedClaim $pl $pl $allowedClaim $pl $allowedClaim $pl $allowedClaim }}
{{- $limited := list }}
{{- range $a := $apis }}{{ if eq (toString $a.rateLimit) "on" }}{{ $limited = append $limited $a }}{{ end }}{{ end }}
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: {{ printf "mto-api-gateway-ratelimit-%s" $tenant | quote }}
  namespace: {{ $p.rateLimit.namespace | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: ratelimit
      app.kubernetes.io/instance: {{ $p.rateLimit.instance | quote }}
  action: ALLOW
  rules:
    - from:
        - source:
            principals:
              - {{ printf "%s/ns/%s/sa/mto-api-gateway-istio" $bl.trustDomain $gwNs | quote }}
      to:
        - operation:
            ports: ["8081"]
---
apiVersion: networking.istio.io/v1alpha3
kind: EnvoyFilter
metadata:
  name: mto-api-gateway-ratelimit
  namespace: {{ $gwNs | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
spec:
  workloadSelector:
    labels:
      gateway.networking.k8s.io/gateway-name: mto-api-gateway
  configPatches:
    - applyTo: HTTP_FILTER
      match:
        context: GATEWAY
        listener:
          filterChain:
            filter:
              name: envoy.filters.network.http_connection_manager
              subFilter:
                name: envoy.filters.http.router
      patch:
        operation: INSERT_BEFORE
        value:
          name: envoy.filters.http.ratelimit
          typed_config:
            "@type": type.googleapis.com/envoy.extensions.filters.http.ratelimit.v3.RateLimit
            domain: mto-api-gateway
            failure_mode_deny: {{ ne (toString $p.rateLimit.failureModeAllow) "true" }}
            timeout: {{ $p.rateLimit.timeout | quote }}
            rate_limit_service:
              grpc_service:
                envoy_grpc:
                  cluster_name: {{ $p.rateLimit.cluster | quote }}
              transport_api_version: V3
    {{- if $limited }}
    - applyTo: VIRTUAL_HOST
      match:
        context: GATEWAY
        routeConfiguration:
          # No generated name: every virtual host of the gateway; each entry
          # gives a descriptor only on its own API's host and path.
          vhost:
            name: ""
            route:
              action: ANY
      patch:
        operation: MERGE
        value:
          rate_limits:
            {{- range $a := $limited }}
            {{- $tiers := $p.tiers }}
            {{- $expr := printf "'%s'" (last $tiers) }}
            {{- range $i := untilStep (int (sub (len $tiers) 2)) -1 -1 }}
            {{- $t := index $tiers $i }}
            {{- $conds := list (printf "'%s.%s.%s.%s' in %s" $p.rulePrefix $tenant $a.name $t $roles) }}
            {{- if $a.legacy }}{{ $conds = append $conds (printf "'%s-%s' in %s" $a.legacy $t $roles) }}{{ end }}
            {{- $expr = printf "((%s) ? '%s' : %s)" (join " || " $conds) $t $expr }}
            {{- end }}
            {{- $pathRe := printf "^%s([/?].*)?$" (regexQuoteMeta $a.path) }}
            {{- if eq $a.path "/" }}{{ $pathRe = "^/.*$" }}{{ end }}
            - actions:
                - generic_key:
                    descriptor_key: tenant
                    descriptor_value: {{ $tenant | quote }}
                # Host names match in any case, and with a final dot, as the
                # gateway routes them.
                - header_value_match:
                    descriptor_key: api
                    descriptor_value: {{ $a.name | quote }}
                    headers:
                      - name: ":authority"
                        string_match:
                          safe_regex:
                            {{- $hostRes := list }}{{ range $ah := $a.hostList }}{{ $hostRes = append $hostRes (regexQuoteMeta $ah) }}{{ end }}
                            regex: {{ printf "^(?i:%s)\\.?(:[0-9]+)?$" (join "|" $hostRes) | quote }}
                      - name: ":path"
                        string_match:
                          safe_regex:
                            regex: {{ $pathRe | quote }}
                - extension:
                    name: envoy.rate_limit_descriptors.expr
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.rate_limit_descriptors.expr.v3.Descriptor
                      descriptor_key: tier
                      text: {{ $expr | quote }}
                # No caller claim, no descriptor: the API rule requires it.
                - metadata:
                    descriptor_key: azp
                    metadata_key:
                      key: envoy.filters.http.jwt_authn
                      path:
                        - key: payload
                        - key: {{ $callerClaim | quote }}
            {{- end }}
    {{- end }}
{{- end }}
{{- range $a := $apis }}
{{- $values := list (printf "%s.%s.%s" $p.rulePrefix $tenant $a.name) (printf "%s.%s.%s.*" $p.rulePrefix $tenant $a.name) }}
{{- if $a.legacy }}
{{- range $t := $p.tiers }}
{{- $values = append $values (printf "%s-%s" $a.legacy $t) }}
{{- end }}
{{- end }}
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: {{ printf "api.%s" $a.name | quote }}
  namespace: {{ $gwNs | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
  annotations:
    api-gateway.stakater.com/api: {{ printf "%s/%s" $a.namespace $a.name | quote }}
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: mto-api-gateway
  action: ALLOW
  rules:
    - from:
        - source:
            requestPrincipals:
              {{- range $u := $a.issuerUrls }}
              - {{ printf "%s/*" $u | quote }}
              {{- end }}
      to:
        {{- if $a.ops }}
        {{- range $op := $a.ops }}
        {{- $parts := splitList " " $op }}
        - operation:
            hosts: [{{ $hq := list }}{{ range $ah := $a.hostList }}{{ $hq = concat $hq (list ($ah | quote) (printf "%s:*" $ah | quote)) }}{{ end }}{{ join ", " $hq }}]
            methods: [{{ index $parts 0 | quote }}]
            paths: [{{ index $parts 1 | quote }}]
        {{- end }}
        {{- else }}
        - operation:
            hosts: [{{ $hq := list }}{{ range $ah := $a.hostList }}{{ $hq = concat $hq (list ($ah | quote) (printf "%s:*" $ah | quote)) }}{{ end }}{{ join ", " $hq }}]
            {{- if eq $a.path "/" }}
            paths: ["/*"]
            {{- else }}
            paths: [{{ $a.path | quote }}, {{ printf "%s/*" $a.path | quote }}]
            {{- end }}
        {{- end }}
      when:
        - key: {{ printf "request.auth.claims[%s]" $allowedClaim | quote }}
          values:
            {{- range $v := $values }}
            - {{ $v | quote }}
            {{- end }}
        - key: {{ printf "request.auth.claims[%s]" $callerClaim | quote }}
          values: ["*"]
{{- end }}
{{- /* An API whose backend is outside the cluster (ADR-0014): the host in the
       gateway's service registry, and how the gateway speaks TLS to it. Both
       only for this namespace (exportTo "."), so they reach no other proxy. */ -}}
{{- range $a := $apis }}
{{- if $a.external }}
---
apiVersion: networking.istio.io/v1
kind: ServiceEntry
metadata:
  name: {{ printf "api.%s.external" $a.name | quote }}
  namespace: {{ $gwNs | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
  annotations:
    api-gateway.stakater.com/api: {{ printf "%s/%s" $a.namespace $a.name | quote }}
spec:
  hosts:
    - {{ $a.external | quote }}
  location: MESH_EXTERNAL
  resolution: DNS
  exportTo: ["."]
  ports:
    - name: tcp
      number: {{ $a.port }}
      protocol: TCP
---
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: {{ printf "api.%s.external" $a.name | quote }}
  namespace: {{ $gwNs | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
  annotations:
    api-gateway.stakater.com/api: {{ printf "%s/%s" $a.namespace $a.name | quote }}
spec:
  host: {{ $a.external | quote }}
  exportTo: ["."]
  trafficPolicy:
    tls:
      mode: {{ $a.tls }}
      {{- if ne $a.tls "DISABLE" }}
      sni: {{ $a.tlsSni | quote }}
      {{- if $a.tlsSecret }}
      credentialName: {{ $a.tlsSecret | quote }}
      {{- end }}
      {{- end }}
    {{- if $idle }}
    connectionPool:
      http:
        idleTimeout: {{ $idle | quote }}
    {{- end }}
{{- end }}
{{- end }}
{{- /* From 1.5.0: one rule per backend Service in the cluster, which the APIs
       on it share, named after the Service. Only for the gateway's pods: only
       this namespace (exportTo "."), and there only the pods the
       workloadSelector names, so a waypoint or a backend in this namespace
       keeps the team's own rule. For the gateway's calls, it replaces a rule
       the team has for the Service (Istio takes the rule in the caller's
       namespace first, and one that selects the caller before one that does
       not); the team guide says so. */ -}}
{{- if $idle }}
{{- $backends := dict }}
{{- range $a := $apis }}
{{- if and $a.service (not $a.external) }}
{{- $_ := set $backends (printf "%s/%s" $a.namespace $a.service) (dict "namespace" $a.namespace "service" $a.service) }}
{{- end }}
{{- end }}
{{- range $sk := keys $backends | sortAlpha }}
{{- $b := get $backends $sk }}
---
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: {{ printf "mto-api-backend-%s" (sha256sum $sk | trunc 10) | quote }}
  namespace: {{ $gwNs | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"
    api-gateway.stakater.com/version: {{ $version | quote }}
    {{ $label }}: {{ $tenant | quote }}
  annotations:
    api-gateway.stakater.com/service: {{ $sk | quote }}
spec:
  host: {{ printf "%s.%s.svc.%s" $b.service $b.namespace $p.backends.clusterDomain | quote }}
  exportTo: ["."]
  workloadSelector:
    matchLabels:
      gateway.networking.k8s.io/gateway-name: mto-api-gateway
  trafficPolicy:
    connectionPool:
      http:
        idleTimeout: {{ $idle | quote }}
{{- end }}
{{- end }}
{{- if eq (toString $p.passthroughRoutes) "true" }}
{{- $seen := dict }}
{{- range $a := $apis }}
{{- range $rh := $a.passthroughList }}
{{- if not (hasKey $seen $rh) }}
{{- $_ := set $seen $rh true }}
---
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: {{ printf "mto-api-route-%s" (sha256sum $rh | trunc 10) | quote }}
  namespace: {{ $gwNs | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
  annotations:
    api-gateway.stakater.com/host: {{ $rh | quote }}
spec:
  host: {{ $rh | quote }}
  to:
    kind: Service
    name: mto-api-gateway-istio
    weight: 100
  port:
    targetPort: {{ $p.targetPort }}
  tls:
    termination: passthrough
    insecureEdgeTerminationPolicy: None
  wildcardPolicy: None
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- /* The status lines go out as quoted text, never as raw lines: a refusal
       reason holds the team's own value (a path, a host), which may hold a
       newline, and a raw line would let it write YAML of its own. */ -}}
{{- $apiLines := list }}
{{- range $a := $apis }}
{{- $ops := "" }}{{ if $a.ops }}{{ $ops = printf " (%s)" (join ", " $a.ops) }}{{ end }}
{{- $legacy := "" }}{{ if $a.legacy }}{{ $legacy = printf " and %s-<tier>" $a.legacy }}{{ end }}
{{- $ext := "" }}{{ if $a.external }}{{ $ext = printf ", backend outside the cluster %s:%s (tls %s)" $a.external $a.port $a.tls }}{{ end }}
{{- $rl := ", rate limit on" }}
{{- if ne (toString $a.rateLimit) "on" }}{{ $rl = printf ", rate limit off: %s" $a.rateLimitNote }}{{ else if $a.rateLimitNote }}{{ $rl = printf ", rate limit on: %s" $a.rateLimitNote }}{{ end }}
{{- $lk := "" }}
{{- if not $a.external }}{{ $lk = ternary ", backend lock off" ", backend lock on" (eq (toString $a.backendLock) "off") }}{{ end }}
{{- $urls := list }}{{ range $ah := $a.hostList }}{{ $urls = append $urls (printf "https://%s%s" $ah $a.path) }}{{ end }}
{{- $apiLines = append $apiLines (printf "%s/%s: %s%s, rule %s.%s.%s%s%s%s%s" $a.namespace $a.name (join " and " $urls) $ops $p.rulePrefix $tenant $a.name $legacy $ext $rl $lk) }}
{{- end }}
{{- $refusedLines := list }}
{{- range $id, $why := $refused }}
{{- $refusedLines = append $refusedLines (printf "%s: %s" $id $why) }}
{{- end }}
{{- $settingLines := list }}
{{- if $claimHeaders }}
{{- $pairs := list }}{{ range $c := $claimHeaders }}{{ $pairs = append $pairs (printf "%s=%s" $c.claim $c.header) }}{{ end }}
{{- $settingLines = append $settingLines (printf "claimHeaders: %s" (join ", " $pairs)) }}
{{- end }}
{{- if $correlation }}{{ $settingLines = append $settingLines (printf "correlationId: on, header %s" $p.correlationHeader) }}{{ end }}
{{- if $accessLog }}{{ $settingLines = append $settingLines (printf "accessLog: %s%s" $accessLog (ternary " (platform default)" "" $accessLogDefault)) }}{{ end }}
{{- if $traceHeaders }}{{ $settingLines = append $settingLines (printf "traceHeaders: %s" (join ", " $traceHeaders)) }}{{ end }}
{{- if not $callerHeaders }}{{ $settingLines = append $settingLines "callerHeaders: off" }}{{ end }}
{{- $refusedSettingLines := list }}
{{- range $name, $why := $refusedSettings }}
{{- $refusedSettingLines = append $refusedSettingLines (printf "%s: %s" $name $why) }}
{{- end }}
{{- if eq (toString $p.podMonitor.enabled) "true" }}
---
apiVersion: monitoring.coreos.com/v1
kind: PodMonitor
metadata:
  name: mto-api-gateway
  namespace: {{ $gwNs | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
spec:
  selector:
    matchLabels:
      gateway.networking.k8s.io/gateway-name: mto-api-gateway
  podMetricsEndpoints:
    - port: metrics
      path: /stats/prometheus
      interval: {{ $p.podMonitor.interval | quote }}
{{- end }}
{{- /* The backend lock (story G.4, ADR-0007): the waypoints, then per locked
       Service its DENY and, for a STRICT tenant, its PeerAuthentication. */ -}}
{{- range $ns := keys $wpNs | sortAlpha }}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: mto-api-gateway-waypoint-infra
  namespace: {{ $ns | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
data:
  horizontalPodAutoscaler: |
    spec:
      minReplicas: {{ $bl.waypoint.autoscaling.minReplicas }}
      maxReplicas: {{ $bl.waypoint.autoscaling.maxReplicas }}
      metrics:
        - type: Resource
          resource:
            name: cpu
            target:
              type: Utilization
              averageUtilization: {{ $bl.waypoint.autoscaling.targetCPUUtilizationPercentage }}
  podDisruptionBudget: |
    spec:
      minAvailable: {{ $bl.waypoint.podDisruptionBudget.minAvailable }}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: {{ $ourWp }}
  namespace: {{ $ns | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
    istio.io/waypoint-for: service
spec:
  gatewayClassName: istio-waypoint
  infrastructure:
    # Istio copies these, not the Gateway's own labels, onto the Deployment,
    # pods, Service, ServiceAccount, HPA and disruption budget it makes.
    # Without them it copies Template Operator's instance labels too, and
    # Template Operator's webhook then refuses every change to those objects
    # by anyone else: the waypoint could never scale, roll out, drain or go
    # (seen on kind).
    labels:
      {{ $label }}: {{ $tenant | quote }}
      api-gateway.stakater.com/managed: "true"
    parametersRef:
      group: ""
      kind: ConfigMap
      name: mto-api-gateway-waypoint-infra
  listeners:
    - name: mesh
      port: 15008
      protocol: HBONE
{{- if eq (toString $p.podMonitor.enabled) "true" }}
---
apiVersion: monitoring.coreos.com/v1
kind: PodMonitor
metadata:
  name: {{ $ourWp }}
  namespace: {{ $ns | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
spec:
  selector:
    matchLabels:
      gateway.networking.k8s.io/gateway-name: {{ $ourWp }}
  podMetricsEndpoints:
    - port: metrics
      path: /stats/prometheus
      interval: {{ $p.podMonitor.interval | quote }}
{{- end }}
{{- end }}
{{- $gwPrincipal := printf "%s/ns/%s/sa/mto-api-gateway-istio" $bl.trustDomain $gwNs }}
{{- /* Story G.9: during a move, the platform's old gateways of a Service
       (migration.oldGateways, keyed <namespace>/<service>) pass its lock
       too. */ -}}
{{- $oldGateways := $bl.oldGateways | default dict }}
{{- range $sk := keys $lockedSvcs | sortAlpha }}
{{- $ns := index (splitList "/" $sk) 0 }}
{{- $sn := index (splitList "/" $sk) 1 }}
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: {{ printf "mto-api-gateway-lock-%s" $sn | quote }}
  namespace: {{ $ns | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
  annotations:
    api-gateway.stakater.com/apis: {{ get $lockedSvcs $sk | sortAlpha | join ", " | quote }}
spec:
  targetRefs:
    - group: ""
      kind: Service
      name: {{ $sn | quote }}
  # DENY, so no other policy can widen it: every caller but the tenant
  # gateway, on every path but the open ones.
  action: DENY
  rules:
    - from:
        - source:
            notPrincipals: [{{ $gwPrincipal | quote }}{{ range $op := get $oldGateways $sk | default list }}, {{ $op | quote }}{{ end }}]
      {{- if $bl.publicPaths }}
      to:
        - operation:
            notPaths: {{ $bl.publicPaths | toJson }}
      {{- end }}
{{- if $strict }}
{{- $selector := dig "spec" "selector" dict (get $services $sk | default dict) }}
{{- if $selector }}
---
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: {{ printf "mto-api-gateway-lock-%s" $sn | quote }}
  namespace: {{ $ns | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
  annotations:
    api-gateway.stakater.com/apis: {{ get $lockedSvcs $sk | sortAlpha | join ", " | quote }}
spec:
  selector:
    matchLabels: {{ $selector | toJson }}
  mtls:
    mode: STRICT
{{- end }}
{{- end }}
{{- end }}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: mto-api-gateway-apis
  namespace: {{ $gwNs | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
data:
  tenant: {{ $tenant | quote }}
  issuers: {{ $issuerNames | join ", " | quote }}
  apis: {{ $apiLines | join "\n" | quote }}
  refused: {{ $refusedLines | join "\n" | quote }}
  settings: {{ $settingLines | join "\n" | quote }}
  refusedSettings: {{ $refusedSettingLines | join "\n" | quote }}
  notApis: {{ $notApiLines | join "\n" | quote }}
  invalid: {{ $invalidLines | join "\n" | quote }}
  unattached: {{ $unattachedLines | join "\n" | quote }}
  outsideMesh: {{ $outsideLines | join "\n" | quote }}
  lockBypass: {{ $lockBypassLines | join "\n" | quote }}
  lockNotReady: {{ $lockNotReadyLines | join "\n" | quote }}
  idleWaypoints: {{ $idleLines | join "\n" | quote }}
  unlocked: {{ $unlockedLines | join "\n" | quote }}
