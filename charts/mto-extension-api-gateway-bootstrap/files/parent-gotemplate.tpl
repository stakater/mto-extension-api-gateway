{{- /* The parent: the platform's side of the self-service requests.

       A team asks for its tenant's API gateway with a TemplateInstance of the
       "api-gateway" Template in one of its namespaces; it sets only the
       required version (ADR-0015). It publishes each API with a
       TemplateInstance of the "api" Template (ADR-0005). This parent publishes
       both Templates, with every platform value as a disableOverride default:
         - tenantOf: namespace -> tenant, from the tenant label, for the
           tenants that may request a gateway. The team Templates read the
           tenant from here, never from anything the team writes;
         - owner: tenant -> "<namespace>/<name>" of the one request that gets
           the tenant's gateway: the oldest valid one;
         - extraHostnames: tenant -> the extra host names granted to it, at
           their place in the platform's list (a refused one is empty);
         - for the api Template: each tenant's gateway namespace, host names
           and issuers, and the APIs it refuses (a duplicate name, or a path
           that overlaps another API's on one host).
       It also makes one child TemplateInstance per tenant with a gateway
       (ADR-0013), which renders the tenant's token check and API rules from
       the APIs this parent checked (files/api-check.tpl, the same checks as
       the api Template); the child's instance also reads the tenant's
       routes and Services, by the tenant label (story G.3). The
       skipped-tenants ConfigMap lists the tenants,
       host names, requests and issuer lists it skipped, and why. */ -}}
{{- $ns := .parameters.gatewayNamespace }}
{{- $label := .parameters.tenantLabelKey }}
{{- $base := .parameters.baseDomain }}
{{- $clusterDomain := .parameters.clusterDomain }}
{{- $rateLimitPolicy := .parameters.rateLimitPolicy }}
{{- $backendLockPolicy := .parameters.backendLockPolicy }}
{{- $teamTemplate := .parameters.teamTemplateName }}
{{- $apiTemplate := .parameters.apiTemplateName }}
{{- $issuers := .parameters.issuers }}
{{- $dnsLabel := "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" }}
{{- /* The parameters a team sets on an api request: the api Template offers
       these, and admission and the parent refuse any other. */ -}}
{{- $teamApiParams := list "host" "path" "rewrite" "service" "port" "operations" "issuers" "internalHost" "externalHost" "tls" "tlsSni" "tlsSecret" "rateLimit" "backendLock" }}
{{- $hostRe := "^(\\*\\.)?([a-z0-9]([-a-z0-9]*[a-z0-9])?\\.)+[a-z0-9]([-a-z0-9]*[a-z0-9])?$" }}
{{- /* Tenants that may request a gateway. Skipped, and listed with the reason:
       a name that is not a DNS label (it becomes a label value and a host name
       label), or one over 63 characters (a label value's limit). With
       tenantsMode "list", a tenant not listed may not request one: that is the
       platform's choice, not an error, so it is not listed. */ -}}
{{- $allowed := dict }}
{{- $skipped := dict }}
{{- range $t := (default list .parameters.tenants) }}
{{- $name := toString $t.metadata.name }}
{{- if not (regexMatch $dnsLabel $name) }}
{{- $_ := set $skipped $name "the name is not a DNS label (lowercase letters, digits and hyphens, no dots): this tenant can't request an API gateway" }}
{{- else if gt (len $name) 63 }}
{{- $_ := set $skipped $name (printf "the name is %d characters, over the 63 a label value allows: this tenant can't request an API gateway" (len $name)) }}
{{- else if and (eq $.parameters.tenantsMode "list") (not (has $name (default list $.parameters.tenantList))) }}
{{- else }}
{{- $_ := set $allowed $name true }}
{{- end }}
{{- end }}
{{- /* namespace -> tenant, for the allowed tenants only. */ -}}
{{- $tenantOf := dict }}
{{- range $n := (default list .parameters.tenantNamespaces) }}
{{- $t := toString (dig "metadata" "labels" $label "" $n) }}
{{- if hasKey $allowed $t }}
{{- $_ := set $tenantOf (toString $n.metadata.name) $t }}
{{- end }}
{{- end }}
{{- /* Per tenant: its namespaces, and those outside the mesh, which match
       none of the mesh's discovery selectors: Istio ignores their routes and
       Services (story G.3). No selectors: every namespace is in the mesh.
       And each namespace's mesh labels, which the backend lock needs
       (story G.4, ADR-0007). */ -}}
{{- $nsOf := dict }}
{{- $outsideOf := dict }}
{{- $meshLabelsOf := dict }}
{{- range $n := (default list .parameters.tenantNamespaces) }}
{{- $nn := toString $n.metadata.name }}
{{- $t := toString (get $tenantOf $nn) }}
{{- if $t }}
{{- $_ := set $nsOf $t (append (get $nsOf $t | default list) $nn) }}
{{- $labels := dig "metadata" "labels" (dict) $n }}
{{- $ml := dict "dataplaneMode" (toString (get $labels "istio.io/dataplane-mode")) "useWaypoint" (toString (get $labels "istio.io/use-waypoint")) "useWaypointNamespace" (toString (get $labels "istio.io/use-waypoint-namespace")) }}
{{- $_ := set $meshLabelsOf $t (set (get $meshLabelsOf $t | default dict) $nn $ml) }}
{{- if $.parameters.discoverySelectors }}
{{- $in := false }}
{{- range $sel := $.parameters.discoverySelectors }}
{{- $all := true }}
{{- range $k, $v := $sel.matchLabels }}
{{- if or (not (hasKey $labels $k)) (ne (toString (get $labels $k)) (toString $v)) }}{{ $all = false }}{{ end }}
{{- end }}
{{- if $all }}{{ $in = true }}{{ end }}
{{- end }}
{{- if not $in }}{{ $_ := set $outsideOf $t (append (get $outsideOf $t | default list) $nn) }}{{ end }}
{{- end }}
{{- end }}
{{- end }}
{{- /* Requests: TemplateInstances of the api-gateway Template, wherever they
       are. A request is valid when its namespace belongs to an allowed tenant,
       its name is a DNS label (it names the status ConfigMap), and its
       version is one the platform allows. Its team settings (ADR-0012) are
       checked later, for the owner only, and never make it invalid: a
       refused setting is listed and the gateway keeps the default. Any other
       parameter is not looked at: Template Operator refuses the request
       itself and keeps what it applied before, so a typo on the owner never
       takes the tenant's policy away (admission refuses it first). One request per tenant gets the
       gateway: the oldest valid one; ties go to the first
       "<namespace>/<name>". Every other request is refused, with the
       reason. */ -}}
{{- $requests := list }}
{{- range $ti := (default list .parameters.templateInstances) }}
{{- $refName := toString (dig "spec" "templateRef" "name" "" $ti) }}
{{- $refNs := toString (dig "spec" "templateRef" "namespace" "" $ti) }}
{{- if and (eq $refName $teamTemplate) (eq $refNs $ns) (not (hasKey $ti.metadata "deletionTimestamp")) }}
{{- $version := "" }}
{{- $settings := dict }}
{{- $settingsVf := list }}
{{- range $prm := (dig "spec" "parameters" list $ti) }}
{{- $pn := toString (index $prm "name") }}
{{- if eq $pn "version" }}{{ $version = toString (index $prm "value" | default "") }}
{{- else if has $pn (list "claimHeaders" "correlationId" "accessLog" "traceHeaders" "callerHeaders") }}
{{- $_ := set $settings $pn (toString (index $prm "value" | default "")) }}
{{- if hasKey $prm "valueFrom" }}{{ $settingsVf = append $settingsVf $pn }}{{ end }}
{{- end }}
{{- end }}
{{- $requests = append $requests (dict "ns" (toString $ti.metadata.namespace) "name" (toString $ti.metadata.name) "ts" (toString (dig "metadata" "creationTimestamp" "" $ti)) "version" $version "settings" $settings "settingsVf" $settingsVf) }}
{{- end }}
{{- end }}
{{- $owner := dict }}
{{- $ownerTs := dict }}
{{- $ownerVersion := dict }}
{{- $ownerRequest := dict }}
{{- $refusedRequests := dict }}
{{- range $r := $requests }}
{{- $id := printf "%s/%s" $r.ns $r.name }}
{{- $t := get $tenantOf $r.ns }}
{{- if not $t }}
{{- $_ := set $refusedRequests $id (printf "namespace %s does not belong to a tenant that may request an API gateway" $r.ns) }}
{{- else if or (not (regexMatch $dnsLabel $r.name)) (gt (len $r.name) 63) }}
{{- $_ := set $refusedRequests $id "the TemplateInstance name must be a DNS label (lowercase letters, digits and hyphens)" }}
{{- else if not (has $r.version $.parameters.versionsShipped) }}
{{- /* A version this release ships stays valid when the platform no longer
       allows it: admission refuses it on a new or changed request, and the
       preflight refuses the install, so an owner never loses its gateway to
       a narrowed list (it is listed in mto-api-gateway-versions). */ -}}
{{- $_ := set $refusedRequests $id (printf "version %q is not one this release ships (%s)" (trunc 80 $r.version) (join ", " $.parameters.versionsShipped)) }}
{{- else if or (not (hasKey $owner $t)) (lt $r.ts (get $ownerTs $t)) (and (eq $r.ts (get $ownerTs $t)) (lt $id (get $owner $t))) }}
{{- $_ := set $owner $t $id }}
{{- $_ := set $ownerTs $t $r.ts }}
{{- $_ := set $ownerVersion $t $r.version }}
{{- $_ := set $ownerRequest $t $r }}
{{- end }}
{{- end }}
{{- range $r := $requests }}
{{- $id := printf "%s/%s" $r.ns $r.name }}
{{- $t := get $tenantOf $r.ns }}
{{- if and $t (hasKey $owner $t) (ne (get $owner $t) $id) (not (hasKey $refusedRequests $id)) }}
{{- $_ := set $refusedRequests $id (printf "tenant %s already has its API gateway, from TemplateInstance %s; a tenant has one" $t (get $owner $t)) }}
{{- end }}
{{- end }}
{{- /* Extra host names (ADR-0009). Every granted (tenant, host) pair is checked
       against the base domain and against every other tenant's pairs; a host
       that overlaps another tenant's is refused for both. Overlap, not
       equality: *.wild.example.org and x.wild.example.org overlap. */ -}}
{{- $pairs := list }}
{{- range $t, $hosts := (default dict .parameters.extraHostnames) }}
{{- range $h := $hosts }}
{{- $pairs = append $pairs (dict "t" (toString $t) "h" (toString $h)) }}
{{- end }}
{{- end }}
{{- $refusedHosts := dict }}
{{- range $p := $pairs }}
{{- $h := $p.h }}
{{- $hw := hasPrefix "*." $h }}
{{- $hs := trimPrefix "*." $h }}
{{- $why := "" }}
{{- if not (regexMatch $hostRe $h) }}
{{- $why = "not a valid host name (lowercase letters, digits, hyphens and dots, optionally starting with *.)" }}
{{- else if or (eq $hs $base) (hasSuffix (printf ".%s" $base) $hs) (and $hw (hasSuffix (printf ".%s" $hs) $base)) }}
{{- $why = printf "overlaps the base domain %s, which is reserved for <tenant>.%s names" $base $base }}
{{- else }}
{{- range $q := $pairs }}
{{- if and (not $why) (ne $q.t $p.t) }}
{{- $qw := hasPrefix "*." $q.h }}
{{- $qs := trimPrefix "*." $q.h }}
{{- $x := false }}
{{- if and (not $hw) (not $qw) }}{{ $x = eq $h $q.h }}
{{- else if and $hw (not $qw) }}{{ $x = hasSuffix (printf ".%s" $hs) $q.h }}
{{- else if and (not $hw) $qw }}{{ $x = hasSuffix (printf ".%s" $qs) $h }}
{{- else }}{{ $x = or (eq $hs $qs) (hasSuffix (printf ".%s" $qs) $hs) (hasSuffix (printf ".%s" $hs) $qs) }}
{{- end }}
{{- if $x }}{{ $why = printf "overlaps %s, also granted to tenant %s" $q.h $q.t }}{{ end }}
{{- end }}
{{- end }}
{{- end }}
{{- if $why }}
{{- $_ := set $refusedHosts (printf "%s|%s" $p.t $h) $why }}
{{- end }}
{{- end }}
{{- /* Shared hosts and internal hosts (ADR-0009, story G.18): the entry
       point through the cluster router. A shared host is split by path
       between tenants; an internal host is one label under the router's own
       domain, granted to one tenant. Every grant is checked here; a refused
       one is listed under "<tenant>.paths" or "<tenant>.internalHosts" in the
       skipped-tenants ConfigMap, and an extra host name that overlaps one of
       them is refused too. Only version 1.2.0 and later renders them. */ -}}
{{- $plainHostRe := "^([a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\\.)+[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$" }}
{{- $prefixRe := "^(/|(/[A-Za-z0-9._~-]+)+)$" }}
{{- $idom := toString (.parameters.internalDomain | default "") }}
{{- /* Each granted internal host, with the tenants it is granted to; each
       shared host, with the number of entries that name it. */ -}}
{{- $ihTenants := dict }}
{{- range $t, $hs := (default dict .parameters.internalHosts) }}
{{- range $h := $hs }}
{{- $_ := set $ihTenants (toString $h) (append (get $ihTenants (toString $h) | default list) (toString $t)) }}
{{- end }}
{{- end }}
{{- $shCount := dict }}
{{- range $s := (default list .parameters.sharedHosts) }}
{{- $h := toString (index $s "host") }}
{{- $_ := set $shCount $h (add1 (get $shCount $h | default 0)) }}
{{- end }}
{{- /* Shared hosts: a host-wide refusal refuses every prefix of the entry. */ -}}
{{- $refusedPaths := dict }}
{{- $shared := list }}
{{- range $s := (default list .parameters.sharedHosts) }}
{{- $h := toString (index $s "host") }}
{{- $hwhy := "" }}
{{- if or (gt (len $h) 253) (not (regexMatch $plainHostRe $h)) }}
{{- $hwhy = "the shared host is not a host name (lowercase letters, digits, hyphens and dots, labels of at most 63 characters, no wildcard, at most 253 characters)" }}
{{- else if or (eq $h $base) (hasSuffix (printf ".%s" $base) $h) }}
{{- $hwhy = printf "the shared host is inside the base domain %s, which is reserved for <tenant>.%s names" $base $base }}
{{- else if gt (int (get $shCount $h)) 1 }}
{{- $hwhy = "the shared host is listed more than once in gateway.sharedHosts: give each host one entry, with every tenant's paths" }}
{{- else if hasKey $ihTenants $h }}
{{- $hwhy = printf "the shared host is also an internal host, granted to %s" (join ", " (get $ihTenants $h)) }}
{{- else }}
{{- range $q := $pairs }}
{{- if not $hwhy }}
{{- $o := dict }}
{{- template "hostOverlap" (dict "a" $h "b" $q.h "out" $o) }}
{{- if $o.x }}{{ $hwhy = printf "the shared host overlaps the extra host name %s of tenant %s" $q.h $q.t }}{{ end }}
{{- end }}
{{- end }}
{{- end }}
{{- range $t, $ps := (default dict (index $s "paths")) }}
{{- range $pp := $ps }}
{{- $pv := toString $pp }}
{{- $k := printf "%s %s" $h $pv }}
{{- if $hwhy }}
{{- $_ := set $refusedPaths (printf "%s|%s" (toString $t) $k) (dict "t" (toString $t) "line" (printf "%s: %s" $k $hwhy)) }}
{{- else if or (gt (len $pv) 256) (not (regexMatch $prefixRe $pv)) (regexMatch "/\\.\\.?(/|$)" $pv) }}
{{- $_ := set $refusedPaths (printf "%s|%s" (toString $t) $k) (dict "t" (toString $t) "line" (printf "%s %q: not a path prefix: at most 256 characters, it starts with /, has segments of letters, digits, -, ., _ and ~, no . or .. segment and no trailing /" $h (trunc 80 $pv))) }}
{{- else }}
{{- $shared = append $shared (dict "t" (toString $t) "h" $h "p" $pv) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- /* Two prefixes of different tenants on one host, where one equals or is
       a segment prefix of the other, are refused for both: the router sends a
       path to the longest prefix, so either tenant could take the other's
       calls. */ -}}
{{- range $a := $shared }}
{{- range $b := $shared }}
{{- if and (ne $a.t $b.t) (eq $a.h $b.h) (or (eq $a.p $b.p) (eq $a.p "/") (eq $b.p "/") (hasPrefix (printf "%s/" $a.p) $b.p) (hasPrefix (printf "%s/" $b.p) $a.p)) }}
{{- $k := printf "%s|%s %s" $a.t $a.h $a.p }}
{{- if not (hasKey $refusedPaths $k) }}
{{- $_ := set $refusedPaths $k (dict "t" $a.t "line" (printf "%s %s: overlaps the prefix %s of tenant %s on this host: neither is granted until one changes" $a.h $a.p $b.p $b.t)) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- /* Internal hosts: one DNS label under internalDomain, one tenant each. */ -}}
{{- $refusedInternal := dict }}
{{- $internalOf := dict }}
{{- range $t, $hs := (default dict .parameters.internalHosts) }}
{{- range $hh := $hs }}
{{- $h := toString $hh }}
{{- $why := "" }}
{{- if not $idom }}
{{- $why = "gateway.internalDomain is not set: the platform names the cluster router's domain first" }}
{{- else if or (gt (len $h) 253) (not (regexMatch (printf "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\\.%s$" (regexQuoteMeta $idom)) $h)) }}
{{- $why = printf "not one DNS label under the internal domain %s" $idom }}
{{- else if or (eq $h $base) (hasSuffix (printf ".%s" $base) $h) }}
{{- $why = printf "inside the base domain %s, which is reserved for <tenant>.%s names" $base $base }}
{{- else if gt (len (get $ihTenants $h)) 1 }}
{{- $why = printf "granted to more than one tenant (%s)" (join ", " (get $ihTenants $h)) }}
{{- else if hasKey $shCount $h }}
{{- $why = "also a shared host in gateway.sharedHosts" }}
{{- else }}
{{- range $q := $pairs }}
{{- if not $why }}
{{- $o := dict }}
{{- template "hostOverlap" (dict "a" $h "b" $q.h "out" $o) }}
{{- if $o.x }}{{ $why = printf "overlaps the extra host name %s of tenant %s" $q.h $q.t }}{{ end }}
{{- end }}
{{- end }}
{{- end }}
{{- if $why }}
{{- $_ := set $refusedInternal (printf "%s|%s" (toString $t) $h) (dict "t" (toString $t) "line" (printf "%s: %s" (trunc 253 $h) $why)) }}
{{- else if hasKey $allowed (toString $t) }}
{{- $_ := set $internalOf (toString $t) (append (get $internalOf (toString $t) | default list) $h) }}
{{- end }}
{{- end }}
{{- end }}
{{- /* An extra host name that overlaps a shared or an internal host is
       refused too: the router and the gateway would not agree on who serves
       it. */ -}}
{{- range $p := $pairs }}
{{- $k := printf "%s|%s" $p.t $p.h }}
{{- if not (hasKey $refusedHosts $k) }}
{{- $why := "" }}
{{- range $sh := keys $shCount | sortAlpha }}
{{- if not $why }}
{{- $o := dict }}
{{- template "hostOverlap" (dict "a" $p.h "b" $sh "out" $o) }}
{{- if $o.x }}{{ $why = printf "overlaps the shared host %s" $sh }}{{ end }}
{{- end }}
{{- end }}
{{- range $ih := keys $ihTenants | sortAlpha }}
{{- if not $why }}
{{- $o := dict }}
{{- template "hostOverlap" (dict "a" $p.h "b" $ih "out" $o) }}
{{- if $o.x }}{{ $why = printf "overlaps the internal host %s, granted to %s" $ih (join ", " (get $ihTenants $ih)) }}{{ end }}
{{- end }}
{{- end }}
{{- if $why }}{{ $_ := set $refusedHosts $k $why }}{{ end }}
{{- end }}
{{- end }}
{{- /* Per allowed tenant: its granted prefixes per shared host, in order. */ -}}
{{- $sharedOf := dict }}
{{- range $x := $shared }}
{{- if and (hasKey $allowed $x.t) (not (hasKey $refusedPaths (printf "%s|%s %s" $x.t $x.h $x.p))) }}
{{- $m := get $sharedOf $x.t | default dict }}
{{- $_ := set $m $x.h (append (get $m $x.h | default list) $x.p) }}
{{- $_ := set $sharedOf $x.t $m }}
{{- end }}
{{- end }}
{{- /* The granted host names per allowed tenant, in the order given. */ -}}
{{- $extras := dict }}
{{- range $t, $hosts := (default dict .parameters.extraHostnames) }}
{{- if hasKey $allowed (toString $t) }}
{{- $ok := list }}
{{- range $h := $hosts }}
{{- if not (hasKey $refusedHosts (printf "%s|%s" (toString $t) (toString $h))) }}
{{- $ok = append $ok (toString $h) }}
{{- end }}
{{- end }}
{{- if $ok }}{{ $_ := set $extras (toString $t) $ok }}{{ end }}
{{- end }}
{{- end }}
{{- /* For the team's listeners: each granted name at its place in the
       platform's list, a refused one left empty. A refusal never moves another
       host to the listener and Secret of a different place (extra-<n>). */ -}}
{{- $extraSlots := dict }}
{{- range $t, $hosts := (default dict .parameters.extraHostnames) }}
{{- if hasKey $extras (toString $t) }}
{{- $slots := list }}
{{- range $h := $hosts }}{{ $slots = append $slots (ternary (toString $h) "" (has (toString $h) (get $extras (toString $t)))) }}{{ end }}
{{- $_ := set $extraSlots (toString $t) $slots }}
{{- end }}
{{- end }}
{{- /* Per tenant with a gateway: its gateway namespace, its host names, its
       issuers (ADR-0004): the defaults (its own list, or the platform's), and
       the names its APIs may choose (the platform's defaults, its own list,
       and the issuers run for it). A tenant with no default issuer gets no
       policy and is listed. */ -}}
{{- $gatewayOf := dict }}
{{- $hostsOf := dict }}
{{- $defaultIssuersOf := dict }}
{{- $allowedIssuersOf := dict }}
{{- range $t, $id := $owner }}
{{- $_ := set $gatewayOf $t (first (splitList "/" $id)) }}
{{- $_ := set $hostsOf $t (concat (list (printf "*.%s.%s" $t $base)) (get $extras $t | default list)) }}
{{- $def := index $.parameters.tenantIssuers $t | default $.parameters.defaultIssuers }}
{{- $allowed := list }}
{{- range $n := concat $.parameters.defaultIssuers (index $.parameters.tenantIssuers $t | default list) }}
{{- if not (has $n $allowed) }}{{ $allowed = append $allowed $n }}{{ end }}
{{- end }}
{{- range $n := keys $issuers | sortAlpha }}
{{- if and (eq (toString (index (get $issuers $n) "tenant")) $t) (not (has $n $allowed)) }}{{ $allowed = append $allowed $n }}{{ end }}
{{- end }}
{{- $_ := set $defaultIssuersOf $t $def }}
{{- $_ := set $allowedIssuersOf $t $allowed }}
{{- if not $def }}
{{- $_ := set $skipped (printf "%s.issuers" $t) "no token issuer: neither auth.tenantIssuers nor auth.defaultIssuers names one, so the tenant's gateway refuses every call" }}
{{- end }}
{{- end }}
{{- /* Automatic internal hosts (story G.35, ADR-0009): with
       automaticInternalHosts, each api request of a tenant on 1.3.0 or later
       gets <name>-<namespace>.<internalDomain>, with no grant. The requests
       are taken oldest first, as API names are below (ties go to the first
       "<namespace>/<name>"). Each request whose label is one DNS label of at
       most 63 characters holds its host when no older request does, refused
       or not: so a host never moves while the request that holds it lives.
       Refused, for that API only: a label over 63 characters or not a DNS
       label, a granted internal host, a shared host, a host that overlaps
       an extra host name, and a host an older request holds.
       autoOf: "<namespace>/<name>" -> {"host": h}, or {"why": the reason
       for the API's own status, which names nothing of another tenant}. The
       line with the names goes under "<tenant>.internalHosts".
       autoHosts: host -> the "<namespace>/<name>" that holds it, the data of
       the ConfigMap mto-api-gateway-auto-hosts.
       liveApi: the tenants with a live api request. */ -}}
{{- $autoOn := and (eq (toString .parameters.automaticInternalHosts) "true") $idom }}
{{- $autoOf := dict }}
{{- $autoHosts := dict }}
{{- $liveApi := dict }}
{{- if $autoOn }}
{{- $autoKeys := list }}
{{- $autoData := dict }}
{{- range $ti := (default list .parameters.templateInstances) }}
{{- $tns := toString $ti.metadata.namespace }}
{{- $t := toString (get $tenantOf $tns) }}
{{- if and (eq (toString (dig "spec" "templateRef" "name" "" $ti)) $apiTemplate) (eq (toString (dig "spec" "templateRef" "namespace" "" $ti)) $ns) (not (hasKey $ti.metadata "deletionTimestamp")) $t (hasKey $owner $t) }}
{{- $_ := set $liveApi $t true }}
{{- if semverCompare ">=1.3.0" (get $ownerVersion $t) }}
{{- $c := dict "id" (printf "%s/%s" $tns (toString $ti.metadata.name)) "t" $t "label" (printf "%s-%s" (toString $ti.metadata.name) $tns) }}
{{- $_ := set $c "h" (printf "%s.%s" $c.label $idom) }}
{{- $_ := set $autoData $c.id $c }}
{{- $autoKeys = append $autoKeys (printf "%s|%s" (toString (dig "metadata" "creationTimestamp" "" $ti)) $c.id) }}
{{- end }}
{{- end }}
{{- end }}
{{- range $k := $autoKeys | sortAlpha }}
{{- $c := get $autoData (index (splitList "|" $k) 1) }}
{{- $why := "" }}
{{- /* The three platform uses share one reason for the API. */ -}}
{{- $note := printf "%s: the platform has given this host to another use" $c.h }}
{{- if or (gt (len $c.label) 63) (not (regexMatch $dnsLabel $c.label)) }}
{{- $why = printf "the automatic internal host of API %s is not one DNS label of at most 63 characters under %s (%s has %d characters)" $c.id $idom $c.label (len $c.label) }}
{{- $note = printf "%s: %s is not one DNS label of at most 63 characters (it has %d)" $c.h $c.label (len $c.label) }}
{{- else }}
{{- if hasKey $ihTenants $c.h }}
{{- $why = printf "the automatic internal host of API %s is also granted to %s in gateway.internalHosts" $c.id (join ", " (get $ihTenants $c.h)) }}
{{- else if hasKey $shCount $c.h }}
{{- $why = printf "the automatic internal host of API %s is also a shared host in gateway.sharedHosts" $c.id }}
{{- else }}
{{- range $q := $pairs }}
{{- if not $why }}
{{- $o := dict }}
{{- template "hostOverlap" (dict "a" $c.h "b" $q.h "out" $o) }}
{{- if $o.x }}{{ $why = printf "the automatic internal host of API %s overlaps the extra host name %s of tenant %s" $c.id $q.h $q.t }}{{ end }}
{{- end }}
{{- end }}
{{- end }}
{{- if and (not $why) (hasKey $autoHosts $c.h) }}
{{- $why = printf "the automatic internal host of API %s is also that of API %s, an older request, which keeps it" $c.id (get $autoHosts $c.h) }}
{{- $note = printf "%s: another, older API already has this automatic internal host" $c.h }}
{{- end }}
{{- if not (hasKey $autoHosts $c.h) }}{{ $_ := set $autoHosts $c.h $c.id }}{{ end }}
{{- end }}
{{- if $why }}
{{- $_ := set $autoOf $c.id (dict "why" $note) }}
{{- $_ := set $refusedInternal (printf "%s|%s|%s" $c.t $c.h $c.id) (dict "t" $c.t "line" (printf "%s: %s" $c.h $why)) }}
{{- else }}
{{- $_ := set $autoOf $c.id (dict "host" $c.h) }}
{{- end }}
{{- end }}
{{- end }}
{{- /* APIs: TemplateInstances of the api Template in a tenant's namespaces.
       Each is checked as the api Template checks it. Within a tenant, an API
       name is used once: the oldest instance keeps it (ties go to the first
       "<namespace>/<name>"). Valid APIs on one host whose paths overlap (one
       equals, or is a segment prefix of, the other) are all refused: the
       extension fails closed. */ -}}
{{- $apiKeys := dict }}
{{- $apiData := dict }}
{{- range $ti := (default list .parameters.templateInstances) }}
{{- $refName := toString (dig "spec" "templateRef" "name" "" $ti) }}
{{- $refNs := toString (dig "spec" "templateRef" "namespace" "" $ti) }}
{{- $tns := toString $ti.metadata.namespace }}
{{- $t := toString (get $tenantOf $tns) }}
{{- if and (eq $refName $apiTemplate) (eq $refNs $ns) (not (hasKey $ti.metadata "deletionTimestamp")) $t (hasKey $owner $t) }}
{{- /* Template Operator refuses an instance that sets a parameter the api
       Template does not offer, or sets one to empty text: such an API renders
       nothing, so it gets no rule either. A parameter read with valueFrom is
       refused here too, and also in the api render (refusedApis), so its
       value never shows in a reason: admission refuses it first, but a
       request can predate the admission policy (T9). */ -}}
{{- $prm := dict }}
{{- $bad := "" }}
{{- $viaValueFrom := false }}
{{- range $x := (dig "spec" "parameters" list $ti) }}
{{- $pn := toString (index $x "name") }}
{{- $pv := toString (index $x "value" | default "") }}
{{- if and (not $bad) (hasKey $x "valueFrom") }}
{{- $bad = printf "parameter %q is read with valueFrom: a request sets every parameter with value" (trunc 80 $pn) }}
{{- $viaValueFrom = true }}
{{- else if and (not $bad) (not (has $pn $teamApiParams)) }}
{{- $bad = printf "parameter %q is not one an api request sets (%s)" (trunc 80 $pn) (join ", " $teamApiParams) }}
{{- else if and (not $bad) (not $pv) }}
{{- $bad = printf "parameter %s has no value: leave it out instead of setting it empty" $pn }}
{{- end }}
{{- $_ := set $prm $pn $pv }}
{{- end }}
{{- $name := toString $ti.metadata.name }}
{{- $id := printf "%s/%s" $tns $name }}
{{- $r := dict }}
{{- template "apiCheck" (dict "p" $prm "name" $name "tenant" $t "gatewayNs" (get $gatewayOf $t) "hosts" (get $hostsOf $t) "base" $base "allowed" (get $allowedIssuersOf $t) "default" (get $defaultIssuersOf $t) "clusterDomain" $clusterDomain "rateLimitPolicy" $rateLimitPolicy "backendLockPolicy" $backendLockPolicy "version" (get $ownerVersion $t) "shared" (get $sharedOf $t | default dict) "internal" (get $internalOf $t | default list) "auto" (dig $id "host" "" $autoOf) "autoWhy" (dig $id "why" "" $autoOf) "out" $r) }}
{{- if $bad }}{{ $_ := set $r "why" $bad }}{{ end }}
{{- $_ := set $r "viaValueFrom" $viaValueFrom }}
{{- $_ := set $r "id" $id }}
{{- $_ := set $r "name" $name }}
{{- $_ := set $r "namespace" $tns }}
{{- $_ := set $apiData $id $r }}
{{- $_ := set $apiKeys $t (append (get $apiKeys $t | default list) (printf "%s|%s" (toString (dig "metadata" "creationTimestamp" "" $ti)) $id)) }}
{{- end }}
{{- end }}
{{- $refusedApis := dict }}
{{- $apisOf := dict }}
{{- $refusedOf := dict }}
{{- $lockOnlyOf := dict }}
{{- range $t, $keys := $apiKeys }}
{{- $byName := dict }}
{{- $valid := list }}
{{- $refused := dict }}
{{- range $k := $keys | sortAlpha }}
{{- $r := get $apiData (index (splitList "|" $k) 1) }}
{{- if $r.why }}
{{- $_ := set $refused $r.id $r.why }}
{{- if $r.viaValueFrom }}{{ $_ := set $refusedApis $r.id $r.why }}{{ end }}
{{- else if hasKey $byName $r.name }}
{{- $why := printf "the API name %s is already used in tenant %s, by %s; an API name is used once per tenant" $r.name $t (get $byName $r.name) }}
{{- $_ := set $refused $r.id $why }}
{{- $_ := set $refusedApis $r.id $why }}
{{- else }}
{{- $_ := set $byName $r.name $r.id }}
{{- $valid = append $valid $r }}
{{- end }}
{{- end }}
{{- $kept := list }}
{{- range $a := $valid }}
{{- $why := "" }}
{{- range $b := $valid }}
{{- /* Each host the API answers on: its host, and its internal host
       (1.2.0); before 1.2.0 that is its host alone. */ -}}
{{- range $h := $a.hosts }}
{{- if and (not $why) (ne $a.id $b.id) (has $h $b.hosts) }}
{{- if or (eq $a.path $b.path) (eq $a.path "/") (eq $b.path "/") (hasPrefix (printf "%s/" $a.path) $b.path) (hasPrefix (printf "%s/" $b.path) $a.path) }}
{{- $why = printf "path %s on host %s overlaps the path %s of API %s: neither is served until one moves" $a.path $h $b.path $b.id }}
{{- end }}
{{- end }}
{{- end }}
{{- /* One TLS setting per external host in a gateway: Istio keeps only one
       DestinationRule per host (ADR-0014). */ -}}
{{- if and (not $why) $a.external (ne $a.id $b.id) (eq $a.external $b.external) (ne (printf "%s|%s|%s" $a.tls $a.tlsSni $a.tlsSecret) (printf "%s|%s|%s" $b.tls $b.tlsSni $b.tlsSecret)) }}
{{- $why = printf "externalHost %s is also the backend of API %s, with other TLS settings (tls, tlsSni, tlsSecret): neither is served until they agree" $a.external $b.id }}
{{- end }}
{{- end }}
{{- if $why }}
{{- $_ := set $refused $a.id $why }}
{{- $_ := set $refusedApis $a.id $why }}
{{- else }}
{{- $urls := list }}
{{- range $n := $a.issuers }}{{ $urls = append $urls (index (get $issuers $n) "url") }}{{ end }}
{{- $legacy := toString (index $.parameters.legacyRoles (printf "%s.%s" $t $a.name) | default "") }}
{{- $kept = append $kept (dict "name" $a.name "namespace" $a.namespace "host" $a.host "hosts" $a.hosts "listenerHosts" $a.listenerHosts "path" $a.path "ops" $a.ops "issuers" $a.issuers "issuerUrls" $urls "legacy" $legacy
      "external" $a.external "service" $a.service "port" $a.port "tls" $a.tls "tlsSni" $a.tlsSni "tlsSecret" $a.tlsSecret
      "rateLimit" $a.rateLimit "rateLimitNote" $a.rateLimitNote "backendLock" $a.backendLock "backendLockNote" $a.backendLockNote) }}
{{- end }}
{{- end }}
{{- $_ := set $apisOf $t $kept }}
{{- $_ := set $refusedOf $t $refused }}
{{- /* The backend lock follows every request with the lock on, also one
       refused here (story G.4, ADR-0007): a backend never opens to callers
       inside the cluster because its API stopped serving. Only a Service
       name that is a DNS label, and never one read with valueFrom. A request
       with both service and externalHost keeps the lock of its Service. */ -}}
{{- $lockOnly := list }}
{{- range $k := $keys | sortAlpha }}
{{- $r := get $apiData (index (splitList "|" $k) 1) }}
{{- $sn := toString $r.service }}
{{- if and (hasKey $refused $r.id) (not $r.viaValueFrom) (eq (toString $r.backendLock) "on") (le (len $sn) 63) (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $sn) }}
{{- $lockOnly = append $lockOnly (dict "name" $r.name "namespace" $r.namespace "service" $sn "external" "" "backendLock" "on" "backendLockNote" "") }}
{{- end }}
{{- end }}
{{- $_ := set $lockOnlyOf $t $lockOnly }}
{{- end }}
{{- /* The team Template's internal hosts (G.35): the granted ones, then the
       accepted automatic hosts of the tenant's kept APIs, sorted: one entry
       Route each. The api Template keeps the granted ones only. */ -}}
{{- $gwInternalOf := dict }}
{{- range $t, $hs := $internalOf }}{{ $_ := set $gwInternalOf $t $hs }}{{ end }}
{{- range $t, $as := $apisOf }}
{{- $mine := list }}
{{- range $a := $as }}
{{- $id := printf "%s/%s" $a.namespace $a.name }}
{{- $h := dig $id "host" "" $autoOf }}
{{- if $h }}
{{- $mine = append $mine $h }}
{{- end }}
{{- end }}
{{- if $mine }}{{ $_ := set $gwInternalOf $t (concat (get $internalOf $t | default list) ($mine | sortAlpha)) }}{{ end }}
{{- end }}
{{- /* Skipped-tenants ConfigMap keys: a tenant's own name; "<tenant>.hostnames"
       (a tenant name has no dot, so it can't collide); and
       "request.<namespace>.<name>" for a refused request. */ -}}
{{- range $key, $why := $refusedHosts }}
{{- $parts := splitList "|" $key }}
{{- $k := printf "%s.hostnames" (index $parts 0) }}
{{- $line := printf "%s: %s" (index $parts 1) $why }}
{{- $prev := get $skipped $k }}
{{- $_ := set $skipped $k (ternary $line (printf "%s\n%s" $prev $line) (eq $prev "")) }}
{{- end }}
{{- /* "<tenant>.paths" and "<tenant>.internalHosts": the refused grants of
       the entry point; "<tenant>.entry": granted ones that the tenant's
       version does not render (ADR-0015: they come with 1.2.0). */ -}}
{{- range $pair := list (list "paths" $refusedPaths) (list "internalHosts" $refusedInternal) }}
{{- range $key, $r := index $pair 1 }}
{{- $k := printf "%s.%s" $r.t (index $pair 0) }}
{{- $prev := get $skipped $k }}
{{- $_ := set $skipped $k (ternary $r.line (printf "%s\n%s" $prev $r.line) (eq $prev "")) }}
{{- end }}
{{- end }}
{{- range $t, $v := $ownerVersion }}
{{- if and (or (get $sharedOf $t) (get $internalOf $t)) (semverCompare "<1.2.0" $v) }}
{{- $_ := set $skipped (printf "%s.entry" $t) (printf "the shared-host prefixes and internal hosts granted to this tenant need version 1.2.0 or later of its gateway; it uses %s, so the router does not reach it on them" $v) }}
{{- end }}
{{- /* "<tenant>.automaticInternalHosts": a tenant with an API that the
       switch does not reach. */ -}}
{{- if and $autoOn (hasKey $liveApi $t) (semverCompare "<1.3.0" $v) }}
{{- $_ := set $skipped (printf "%s.automaticInternalHosts" $t) (printf "automatic internal hosts need version 1.3.0 or later of the tenant's gateway; it uses %s, so its APIs get none" $v) }}
{{- end }}
{{- end }}
{{- /* A ConfigMap key is at most 253 characters; a longer request key is
       hashed, and its line names the request. */ -}}
{{- range $id, $why := $refusedRequests }}
{{- $k := printf "request.%s" (replace "/" "." $id) }}
{{- if gt (len $k) 253 }}
{{- $k = printf "request.%s" (sha256sum $id | trunc 12) }}
{{- $why = printf "%s: %s" $id $why }}
{{- end }}
{{- $_ := set $skipped $k $why }}
{{- end }}
{{- /* Each tenant's version (ADR-0015): the one its owner request names. A
       version the platform no longer allows is marked. */}}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: mto-api-gateway-versions
  namespace: {{ $ns }}
data:
  {{- range $t := keys $ownerVersion | sortAlpha }}
  {{- $v := get $ownerVersion $t }}
  {{ $t | quote }}: {{ if has $v $.parameters.versionsAllowed }}{{ $v | quote }}{{ else }}{{ printf "%s (no longer allowed: move to one of %s)" $v (join ", " $.parameters.versionsAllowed) | quote }}{{ end }}
  {{- end }}
{{- /* The automatic internal host of every api request that holds one
       (G.35), accepted or refused, kept or not: the parameter of the
       admission policy mto-api-gateway-auto-hosts, which refuses anyone else
       a Route or an Ingress for one. There, empty too, while the switch is
       on: the policy then knows that no host is taken. */}}
{{- if $autoOn }}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: mto-api-gateway-auto-hosts
  namespace: {{ $ns }}
{{- if $autoHosts }}
data:
  {{- range $h, $id := $autoHosts }}
  {{ $h | quote }}: {{ $id | quote }}
  {{- end }}
{{- else }}
data: {}
{{- end }}
{{- end }}
{{- if $skipped }}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: mto-extension-api-gateway-skipped-tenants
  namespace: {{ $ns }}
data:
  {{- range $k, $reason := $skipped }}
  {{ $k | quote }}: {{ $reason | quote }}
  {{- end }}
{{- end }}
{{- /* The team-facing Template. Only tenant namespaces may instantiate it.
       Sync mode strict: the admission webhook refuses a team's edit or delete
       of anything it renders, so a team can't weaken its own gateway. */}}
---
apiVersion: templates.v2.stakater.com/v2alpha1
kind: Template
metadata:
  name: {{ $teamTemplate }}
  namespace: {{ $ns }}
spec:
  targetNamespaces:
    selector:
      matchExpressions:
        - key: {{ $label }}
          operator: Exists
  sync:
    mode: strict
  parameters:
    # The one parameter a team must set (ADR-0015); admission and the render
    # both refuse a version the platform does not allow.
    - name: version
      required: true
    # The team's settings (ADR-0012), optional. The tenant's child applies
    # them, after the parent checked them (files/settings-check.tpl); this
    # Template's render does not read them.
    - name: claimHeaders
      value: ""
    - name: correlationId
      value: "off"
    # Empty: from 1.4.0 the platform's default access log
    # (telemetry.defaultAccessLog), else none; "off": none (G.37).
    - name: accessLog
      value: ""
    - name: traceHeaders
      value: ""
    # "off", from 1.4.0: the gateway sets no caller and roles headers (G.34).
    - name: callerHeaders
      value: "on"
    - name: versionsAllowed
      type: array
      value: {{ toJson .parameters.versionsAllowed }}
      disableOverride: true
    - name: versionsShipped
      type: array
      value: {{ toJson .parameters.versionsShipped }}
      disableOverride: true
    - name: meshRevisions
      type: object
      value: {{ toJson .parameters.meshRevisions }}
      disableOverride: true
    - name: tenantOf
      type: object
      value: {{ toJson $tenantOf }}
      disableOverride: true
    - name: owner
      type: object
      value: {{ toJson $owner }}
      disableOverride: true
    - name: extraHostnames
      type: object
      value: {{ toJson $extraSlots }}
      disableOverride: true
    # The entry point (ADR-0009, version 1.2.0): per tenant, its granted
    # prefixes per shared host, and its internal hosts: the granted ones, and
    # from 1.3.0 the automatic ones of its APIs (G.35).
    - name: sharedPathsOf
      type: object
      value: {{ toJson $sharedOf }}
      disableOverride: true
    - name: internalHostsOf
      type: object
      value: {{ toJson $gwInternalOf }}
      disableOverride: true
    - name: tenantLabelKey
      value: {{ $label | quote }}
      disableOverride: true
    - name: baseDomain
      value: {{ $base | quote }}
      disableOverride: true
    - name: port
      value: {{ .parameters.port | quote }}
      disableOverride: true
    - name: targetPort
      value: {{ .parameters.targetPort | quote }}
      disableOverride: true
    - name: minReplicas
      value: {{ .parameters.minReplicas | quote }}
      disableOverride: true
    - name: maxReplicas
      value: {{ .parameters.maxReplicas | quote }}
      disableOverride: true
    - name: targetCPUUtilizationPercentage
      value: {{ .parameters.targetCPUUtilizationPercentage | quote }}
      disableOverride: true
    - name: pdbMinAvailable
      value: {{ .parameters.pdbMinAvailable | quote }}
      disableOverride: true
    - name: certManagerIssuerKind
      value: {{ .parameters.certManagerIssuerKind | quote }}
      disableOverride: true
    - name: certManagerIssuerName
      value: {{ .parameters.certManagerIssuerName | quote }}
      disableOverride: true
  gotemplate: |
{{ .parameters.teamGotemplate | indent 4 }}
{{- /* The api Template (ADR-0005). Only tenant namespaces may instantiate it;
       sync strict. A team sets the API's parameters, which files/api-check.tpl
       checks; every platform value is disableOverride. */}}
---
apiVersion: templates.v2.stakater.com/v2alpha1
kind: Template
metadata:
  name: {{ $apiTemplate }}
  namespace: {{ $ns }}
spec:
  targetNamespaces:
    selector:
      matchExpressions:
        - key: {{ $label }}
          operator: Exists
  sync:
    mode: strict
  parameters:
    {{- range $k := $teamApiParams }}
    - name: {{ $k }}
      {{- if has $k (list "rateLimit" "backendLock") }}
      value: "on"
      {{- else }}
      value: ""
      {{- end }}
    {{- end }}
    - name: tenantOf
      type: object
      value: {{ toJson $tenantOf }}
      disableOverride: true
    - name: gatewayOf
      type: object
      value: {{ toJson $gatewayOf }}
      disableOverride: true
    - name: tenantVersion
      type: object
      value: {{ toJson $ownerVersion }}
      disableOverride: true
    - name: hostsOf
      type: object
      value: {{ toJson $hostsOf }}
      disableOverride: true
    - name: sharedPathsOf
      type: object
      value: {{ toJson $sharedOf }}
      disableOverride: true
    - name: internalHostsOf
      type: object
      value: {{ toJson $internalOf }}
      disableOverride: true
    # Per api request "<namespace>/<name>": its automatic internal host, or
    # why it has none (G.35).
    - name: autoHostsOf
      type: object
      value: {{ toJson $autoOf }}
      disableOverride: true
    - name: allowedIssuersOf
      type: object
      value: {{ toJson $allowedIssuersOf }}
      disableOverride: true
    - name: defaultIssuersOf
      type: object
      value: {{ toJson $defaultIssuersOf }}
      disableOverride: true
    - name: refusedApis
      type: object
      value: {{ toJson $refusedApis }}
      disableOverride: true
    - name: tenantLabelKey
      value: {{ $label | quote }}
      disableOverride: true
    - name: baseDomain
      value: {{ $base | quote }}
      disableOverride: true
    - name: clusterDomain
      value: {{ $clusterDomain | quote }}
      disableOverride: true
    - name: rateLimitPolicy
      type: object
      value: {{ toJson $rateLimitPolicy }}
      disableOverride: true
    - name: backendLockPolicy
      type: object
      value: {{ toJson $backendLockPolicy }}
      disableOverride: true
    - name: rulePrefix
      value: {{ .parameters.rulePrefix | quote }}
      disableOverride: true
  gotemplate: |
{{ .parameters.apiGotemplate | indent 4 }}
{{- /* One child per tenant with a gateway and an issuer (ADR-0013): the
       tenant's token check and API rules, from the Template of the tenant's
       version (ADR-0015). An instance's parameter value is text, so the lists
       go as JSON text (observed with Template Operator main, 2026-12-04). */}}
{{- range $t, $id := $owner }}
{{- if get $defaultIssuersOf $t }}
{{- $used := list }}
{{- range $n := get $defaultIssuersOf $t }}{{ if not (has $n $used) }}{{ $used = append $used $n }}{{ end }}{{ end }}
{{- range $a := get $apisOf $t | default list }}
{{- range $n := $a.issuers }}{{ if not (has $n $used) }}{{ $used = append $used $n }}{{ end }}{{ end }}
{{- end }}
{{- $rules := list }}
{{- range $n := $used }}
{{- $i := get $issuers $n }}
{{- $rules = append $rules (dict "url" (index $i "url") "audiences" (index $i "audiences") "jwksUri" (toString (index $i "jwksUri" | default "")) "jwks" (toString (index $i "jwks" | default ""))) }}
{{- end }}
---
apiVersion: templates.v2.stakater.com/v2alpha1
kind: TemplateInstance
metadata:
  name: {{ printf "api-gateway-policy-%s" $t | quote }}
  namespace: {{ $ns }}
  labels:
    api-gateway.stakater.com/managed: "true"
    {{ $label }}: {{ $t | quote }}
spec:
  templateRef:
    name: {{ printf "%s%s" $.parameters.policyTemplatePrefix (replace "." "-" (get $ownerVersion $t)) | quote }}
    namespace: {{ $ns }}
  parameters:
    - name: tenant
      value: {{ $t | quote }}
    - name: gatewayNamespace
      value: {{ get $gatewayOf $t | quote }}
    - name: issuers
      value: {{ toJson $rules | quote }}
    - name: issuerNames
      value: {{ toJson $used | quote }}
    - name: apis
      value: {{ toJson (get $apisOf $t | default list) | quote }}
    - name: refused
      value: {{ toJson (get $refusedOf $t | default dict) | quote }}
    {{- $r := get $ownerRequest $t }}
    {{- $s := dict }}
    {{- template "settingsCheck" (dict "p" $r.settings "valueFrom" $r.settingsVf "refused" $.parameters.teamSettings.refused "reserved" $.parameters.teamSettings.reserved "correlation" $.parameters.teamSettings.correlation "providers" $.parameters.teamSettings.providers "tracing" $.parameters.teamSettings.tracing "version" (get $ownerVersion $t) "defaultLog" $.parameters.teamSettings.defaultLog "out" $s) }}
    - name: settings
      value: {{ toJson (omit $s "refused") | quote }}
    - name: refusedSettings
      value: {{ toJson $s.refused | quote }}
    - name: namespaces
      value: {{ get $nsOf $t | default list | sortAlpha | toJson | quote }}
    - name: outsideMesh
      value: {{ get $outsideOf $t | default list | sortAlpha | toJson | quote }}
    - name: meshLabels
      value: {{ get $meshLabelsOf $t | default dict | toJson | quote }}
    - name: lockOnly
      value: {{ get $lockOnlyOf $t | default list | toJson | quote }}
    {{- /* Read by Template Operator, never written by a team: the tenant's
           routes and Services, in the namespaces with its tenant label. */}}
    - name: routes
      valueFrom:
        objectFieldRef:
          apiVersion: gateway.networking.k8s.io/v1
          kind: HTTPRoute
          namespaceSelector:
            matchLabels:
              {{ $label }}: {{ $t | quote }}
          jsonPath: .items
    - name: services
      valueFrom:
        objectFieldRef:
          apiVersion: v1
          kind: Service
          namespaceSelector:
            matchLabels:
              {{ $label }}: {{ $t | quote }}
          jsonPath: .items
{{- end }}
{{- end }}
{{- /* hostOverlap: whether two host names overlap; either may start with
       "*.", which matches any name that ends in the rest (Gateway API). In:
       .a, .b; out: .out.x. */ -}}
{{- define "hostOverlap" -}}
{{- $h := toString .a }}{{ $q := toString .b -}}
{{- $hw := hasPrefix "*." $h }}{{ $hs := trimPrefix "*." $h -}}
{{- $qw := hasPrefix "*." $q }}{{ $qs := trimPrefix "*." $q -}}
{{- $x := false -}}
{{- if and (not $hw) (not $qw) }}{{ $x = eq $h $q -}}
{{- else if and $hw (not $qw) }}{{ $x = hasSuffix (printf ".%s" $hs) $q -}}
{{- else if and (not $hw) $qw }}{{ $x = hasSuffix (printf ".%s" $qs) $h -}}
{{- else }}{{ $x = or (eq $hs $qs) (hasSuffix (printf ".%s" $qs) $hs) (hasSuffix (printf ".%s" $hs) $qs) -}}
{{- end -}}
{{- $_ := set .out "x" $x -}}
{{- end -}}
