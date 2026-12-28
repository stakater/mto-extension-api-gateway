{{/*
Checks the schema can't express, and the sync block every Template carries.
*/}}
{{- define "mto-extension-api-gateway-bootstrap.validate" -}}
{{- if not .Values.gateway.baseDomain -}}
{{- fail "gateway.baseDomain is required: each tenant's listener serves *.<tenant>.<baseDomain>" -}}
{{- end -}}
{{- if lt (int .Values.gateway.autoscaling.maxReplicas) (int .Values.gateway.autoscaling.minReplicas) -}}
{{- fail (printf "gateway.autoscaling.maxReplicas (%v) is below minReplicas (%v)" .Values.gateway.autoscaling.maxReplicas .Values.gateway.autoscaling.minReplicas) -}}
{{- end -}}
{{- if ge (int .Values.gateway.podDisruptionBudget.minAvailable) (int .Values.gateway.autoscaling.minReplicas) -}}
{{- fail "gateway.podDisruptionBudget.minAvailable must be below gateway.autoscaling.minReplicas, or a node drain can never evict a gateway pod" -}}
{{- end -}}
{{- $wp := .Values.backendLock.waypoint -}}
{{- if lt (int $wp.autoscaling.maxReplicas) (int $wp.autoscaling.minReplicas) -}}
{{- fail (printf "backendLock.waypoint.autoscaling.maxReplicas (%v) is below minReplicas (%v)" $wp.autoscaling.maxReplicas $wp.autoscaling.minReplicas) -}}
{{- end -}}
{{- if ge (int $wp.podDisruptionBudget.minAvailable) (int $wp.autoscaling.minReplicas) -}}
{{- fail "backendLock.waypoint.podDisruptionBudget.minAvailable must be below backendLock.waypoint.autoscaling.minReplicas, or a node drain can never evict a waypoint pod" -}}
{{- end -}}
{{- if and (eq .Values.tenants.mode "list") (not .Values.tenants.list) -}}
{{- fail "tenants.mode is list but tenants.list is empty: no tenant would get a gateway" -}}
{{- end -}}
{{- include "mto-extension-api-gateway-bootstrap.validateAuth" . -}}
{{- include "mto-extension-api-gateway-bootstrap.validateRateLimit" . -}}
{{- if and .Values.monitoring.podMonitor.enabled (not (.Capabilities.APIVersions.Has "monitoring.coreos.com/v1/PodMonitor")) -}}
{{- fail "monitoring.podMonitor.enabled is true, but the cluster has no PodMonitor API (monitoring.coreos.com/v1, from the Prometheus Operator; OpenShift has it). With helm template, add --api-versions monitoring.coreos.com/v1/PodMonitor. Or set monitoring.podMonitor.enabled=false" -}}
{{- end -}}
{{- $idom := .Values.gateway.internalDomain -}}
{{- if and .Values.gateway.automaticInternalHosts (not $idom) -}}
{{- fail "gateway.automaticInternalHosts is true, but gateway.internalDomain is empty: each API's automatic internal host is <api name>-<namespace>.<internalDomain>. Set gateway.internalDomain to the cluster router's domain, or set gateway.automaticInternalHosts=false" -}}
{{- end -}}
{{- if and .Values.gateway.automaticInternalHosts $idom (or (eq $idom .Values.gateway.baseDomain) (hasSuffix (printf ".%s" .Values.gateway.baseDomain) $idom)) -}}
{{- fail (printf "gateway.automaticInternalHosts is true, but gateway.internalDomain (%s) is inside gateway.baseDomain (%s), which is reserved for <tenant>.%s names, so an API's automatic internal host could be a tenant's name. Set gateway.internalDomain to the cluster router's domain, outside the base domain" $idom .Values.gateway.baseDomain .Values.gateway.baseDomain) -}}
{{- end -}}
{{- $dlog := .Values.telemetry.defaultAccessLog -}}
{{- if and $dlog (not (has $dlog .Values.telemetry.accessLogProviders)) -}}
{{- fail (printf "telemetry.defaultAccessLog %s is not in telemetry.accessLogProviders [%s]: the default access log must be a provider a team may choose. Add it to the list, or set telemetry.defaultAccessLog to \"\"" $dlog (join ", " .Values.telemetry.accessLogProviders)) -}}
{{- end -}}
{{- if and (or .Values.gateway.sharedHosts .Values.gateway.internalHosts .Values.gateway.automaticInternalHosts .Values.entryPoint.passthroughRoutes) (not (.Capabilities.APIVersions.Has "route.openshift.io/v1/Route")) -}}
{{- fail "gateway.sharedHosts, gateway.internalHosts, gateway.automaticInternalHosts and entryPoint.passthroughRoutes make OpenShift Routes, but the cluster has no Route API (route.openshift.io/v1). With helm template, add --api-versions route.openshift.io/v1/Route" -}}
{{- end -}}
{{- end -}}

{{/*
The namespaces the tenant admission policies check (story G.8, story G.32):
every tenant namespace with tenants.mode all; with tenants.mode list, only
the namespaces of the listed tenants. A tenant the chart does not serve has
no tenant gateway to protect, so it keeps its own gateways, routes, filters,
policies and workloads.
*/}}
{{- define "mto-extension-api-gateway-bootstrap.tenantNamespaces" -}}
{{- if eq .Values.tenants.mode "list" -}}
- { key: {{ .Values.tenantLabelKey | quote }}, operator: In, values: {{ .Values.tenants.list | uniq | sortAlpha | toJson }} }
{{- else -}}
- { key: {{ .Values.tenantLabelKey | quote }}, operator: Exists }
{{- end -}}
{{- end -}}

{{/*
The rate limit (story G.5). The tiers and the switches are checked even when
the rate limit is off, so turning it on later never meets a new error there.
*/}}
{{- define "mto-extension-api-gateway-bootstrap.validateRateLimit" -}}
{{- $rl := .Values.rateLimit -}}
{{- $seen := list -}}
{{- range $t := $rl.tiers -}}
{{- if has $t.name $seen -}}
{{- fail (printf "rateLimit.tiers names %s twice: each tier once" $t.name) -}}
{{- end -}}
{{- $seen = append $seen $t.name -}}
{{- end -}}
{{- range $t := $rl.lockedTenants -}}
{{- if has $t $rl.unlimitedTenants -}}
{{- fail (printf "rateLimit.lockedTenants and rateLimit.unlimitedTenants both name %s: a tenant is limited or not" $t) -}}
{{- end -}}
{{- end -}}
{{- range $a := $rl.unlimitedApis -}}
{{- if has (index (splitList "." $a) 0) $rl.unlimitedTenants -}}
{{- fail (printf "rateLimit.unlimitedApis names %s, but its tenant is in rateLimit.unlimitedTenants: remove one" $a) -}}
{{- end -}}
{{- end -}}
{{- if $rl.enabled -}}
{{- $r := $rl.redis -}}
{{- if and (eq $r.type "single") (not $r.address) -}}
{{- fail "rateLimit.enabled is true but rateLimit.redis.address is empty: the rate limit service needs a Redis (host:port)" -}}
{{- end -}}
{{- if and (eq $r.type "sentinel") (or (not $r.sentinel.masterSet) (not $r.sentinel.addresses)) -}}
{{- fail "rateLimit.redis.type is sentinel: set rateLimit.redis.sentinel.masterSet and at least one address" -}}
{{- end -}}
{{- $s := $rl.service -}}
{{- $min := int $s.replicas -}}
{{- if $s.autoscaling.enabled -}}
{{- $min = int $s.autoscaling.minReplicas -}}
{{- if lt (int $s.autoscaling.maxReplicas) $min -}}
{{- fail (printf "rateLimit.service.autoscaling.maxReplicas (%v) is below minReplicas (%v)" $s.autoscaling.maxReplicas $s.autoscaling.minReplicas) -}}
{{- end -}}
{{- end -}}
{{- if and (gt $min 1) (ge (int $s.podDisruptionBudget.minAvailable) $min) -}}
{{- fail (printf "rateLimit.service.podDisruptionBudget.minAvailable (%v) must be below the replicas (%v), or a node drain can never evict a rate limit pod" $s.podDisruptionBudget.minAvailable $min) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* The rate limit service's tier configuration (design §3.1), as YAML. A
     tenant or API without a limit gets its own entry with no limit (the child
     sends no call for it, but this entry frees it as soon as the service
     reloads, before the child renders again); every other API gets the tiers. The last tier has no value, so it also takes a
     caller with no tier, or with a tier the platform does not name. */}}
{{- define "mto-extension-api-gateway-bootstrap.rateLimitConfig" -}}
{{- $rl := .Values.rateLimit -}}
{{- $tiers := list -}}
{{- $n := len $rl.tiers -}}
{{- range $i, $t := $rl.tiers -}}
{{- $limit := dict "unit" ($t.unit | default "second") "requests_per_unit" (int $t.requestsPerUnit) -}}
{{- $e := dict "key" "tier" "descriptors" (list (dict "key" "azp" "rate_limit" $limit)) -}}
{{- if lt (add1 $i) $n }}{{ $_ := set $e "value" $t.name }}{{ end -}}
{{- $tiers = append $tiers $e -}}
{{- end -}}
{{- $free := list (dict "key" "tier" "descriptors" (list (dict "key" "azp" "rate_limit" (dict "unlimited" true)))) -}}
{{- $top := list -}}
{{- range $t := $rl.unlimitedTenants | sortAlpha -}}
{{- $top = append $top (dict "key" "tenant" "value" $t "descriptors" (list (dict "key" "api" "descriptors" $free))) -}}
{{- end -}}
{{- $byTenant := dict -}}
{{- range $a := $rl.unlimitedApis -}}
{{- $parts := splitList "." $a -}}
{{- $_ := set $byTenant (index $parts 0) (append (get $byTenant (index $parts 0) | default list) (index $parts 1)) -}}
{{- end -}}
{{- range $t := keys $byTenant | sortAlpha -}}
{{- $apis := list -}}
{{- range $a := get $byTenant $t | sortAlpha -}}
{{- $apis = append $apis (dict "key" "api" "value" $a "descriptors" $free) -}}
{{- end -}}
{{- $apis = append $apis (dict "key" "api" "descriptors" $tiers) -}}
{{- $top = append $top (dict "key" "tenant" "value" $t "descriptors" $apis) -}}
{{- end -}}
{{- $top = append $top (dict "key" "tenant" "descriptors" (list (dict "key" "api" "descriptors" $tiers))) -}}
{{- toYaml (dict "domain" "mto-api-gateway" "descriptors" $top) -}}
{{- end -}}

{{/*
The issuers (ADR-0004). Static values, so a mistake fails the install with the
reason, before anything reaches a tenant.
*/}}
{{- define "mto-extension-api-gateway-bootstrap.validateAuth" -}}
{{- $issuers := .Values.auth.issuers | default dict -}}
{{- if not $issuers -}}
{{- fail "auth.issuers is empty: register at least one token issuer; without one every gateway refuses every call" -}}
{{- end -}}
{{- $urls := dict -}}
{{- range $name, $i := $issuers -}}
{{- if hasKey $urls $i.url -}}
{{- fail (printf "auth.issuers %s and %s have the same url %s: register each issuer once" (get $urls $i.url) $name $i.url) -}}
{{- end -}}
{{- $_ := set $urls $i.url $name -}}
{{- range $other, $j := $issuers -}}
{{- if and (ne $other $name) (hasPrefix (printf "%s/" $i.url) $j.url) -}}
{{- fail (printf "auth.issuers %s (%s) is a path prefix of %s (%s): a rule for %s/* would also take %s's tokens; register issuers whose urls are not prefixes of each other" $name $i.url $other $j.url $i.url $other) -}}
{{- end -}}
{{- end -}}
{{- if and $i.jwksUri $i.jwks -}}
{{- fail (printf "auth.issuers.%s sets both jwksUri and jwks: set one" $name) -}}
{{- end -}}
{{- end -}}
{{- if eq .Values.auth.headers.caller .Values.auth.headers.roles -}}
{{- fail (printf "auth.headers.caller and auth.headers.roles are both %s: they must differ" .Values.auth.headers.caller) -}}
{{- end -}}
{{- if has .Values.correlationId.header (list .Values.auth.headers.caller .Values.auth.headers.roles) -}}
{{- fail (printf "correlationId.header %s is also a header the gateway sets from the token (auth.headers): they must differ" .Values.correlationId.header) -}}
{{- end -}}
{{- if has .Values.correlationId.header .Values.headers.removed -}}
{{- fail (printf "headers.removed names %s, the correlation header: a caller's correlation ID must reach the backend" .Values.correlationId.header) -}}
{{- end -}}
{{- range $name := .Values.auth.defaultIssuers -}}
{{- if not (hasKey $issuers $name) -}}
{{- fail (printf "auth.defaultIssuers names %s, which is not in auth.issuers" $name) -}}
{{- end -}}
{{- if (get $issuers $name).tenant -}}
{{- fail (printf "auth.defaultIssuers names %s, which is run for tenant %s: only that tenant may use it" $name (get $issuers $name).tenant) -}}
{{- end -}}
{{- end -}}
{{- range $tenant, $names := .Values.auth.tenantIssuers -}}
{{- range $name := $names -}}
{{- if not (hasKey $issuers $name) -}}
{{- fail (printf "auth.tenantIssuers.%s names %s, which is not in auth.issuers" $tenant $name) -}}
{{- end -}}
{{- $owner := (get $issuers $name).tenant | default "" -}}
{{- if and $owner (ne $owner $tenant) -}}
{{- fail (printf "auth.tenantIssuers.%s names %s, which is run for tenant %s: only that tenant may use it" $tenant $name $owner) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- /* An old role name opens the APIs of one tenant only, and never reads as
       another old name plus a tier (ADR-0006). */ -}}
{{- $oldOwner := dict -}}
{{- range $api, $old := .Values.migration.legacyRoles | default dict -}}
{{- $tenant := index (splitList "." $api) 0 -}}
{{- $prev := get $oldOwner $old | default "" -}}
{{- if and $prev (ne $prev $tenant) -}}
{{- fail (printf "migration.legacyRoles maps the old role name %s to APIs of tenants %s and %s: a caller of one tenant could call the other's API; map each old name to one tenant" $old $prev $tenant) -}}
{{- end -}}
{{- $_ := set $oldOwner $old $tenant -}}
{{- end -}}
{{- range $a, $_ := $oldOwner -}}
{{- range $b, $_ := $oldOwner -}}
{{- if and (ne $a $b) (hasPrefix (printf "%s-" $a) $b) -}}
{{- fail (printf "migration.legacyRoles: the old role name %s starts with %s-, so a role %s-<tier> could also open %s's API; give old names that do not start with each other" $b $a $a $b) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- /* An old gateway's principal is in the mesh's trust domain, as the
       tenant gateway's is: one of another trust domain never matches, so the
       lock would refuse that gateway during the move (ADR-0007). */ -}}
{{- $td := printf "%s/ns/" .Values.istio.trustDomain -}}
{{- range $svc, $principals := .Values.migration.oldGateways | default dict -}}
{{- range $pr := $principals -}}
{{- if not (hasPrefix $td $pr) -}}
{{- fail (printf "migration.oldGateways.%s names %s, which is not in the trust domain %s (istio.trustDomain): the backend lock would refuse that gateway; give <trust domain>/ns/<namespace>/sa/<service account>" $svc $pr $.Values.istio.trustDomain) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $shipped := include "mto-extension-api-gateway-bootstrap.shippedVersions" . | fromJsonArray -}}
{{- range $v := .Values.versions.allowed -}}
{{- if not (has $v $shipped) -}}
{{- fail (printf "versions.allowed names %s, which this release does not ship (it ships %s)" $v (join ", " $shipped)) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* The versions of the templates this release ships (ADR-0015), oldest
     first. A version's templates never change once shipped: the render tests
     keep 1.0.0's output (hack/render-fixtures/golden-1.0.0.yaml). */}}
{{- define "mto-extension-api-gateway-bootstrap.shippedVersions" -}}
["1.0.0","1.1.0","1.2.0","1.3.0","1.4.0","1.5.0"]
{{- end -}}

{{/* The versions teams may name: versions.allowed, or every shipped one. */}}
{{- define "mto-extension-api-gateway-bootstrap.allowedVersions" -}}
{{- if .Values.versions.allowed -}}
{{- toJson .Values.versions.allowed -}}
{{- else -}}
{{- include "mto-extension-api-gateway-bootstrap.shippedVersions" . -}}
{{- end -}}
{{- end -}}

{{/* Each tenant's mesh revision: tenant -> revision, with "*" for the default. */}}
{{- define "mto-extension-api-gateway-bootstrap.meshRevisions" -}}
{{- $out := dict "*" (toString .Values.gateway.meshRevision.default) -}}
{{- range $t, $r := .Values.gateway.meshRevision.tenants -}}
{{- $_ := set $out $t (toString $r) -}}
{{- end -}}
{{- toJson $out -}}
{{- end -}}

{{/* The issuers as the parent's parameter: name -> url, audiences, keys, tenant. */}}
{{- define "mto-extension-api-gateway-bootstrap.issuers" -}}
{{- $out := dict -}}
{{- range $name, $i := .Values.auth.issuers -}}
{{- $_ := set $out $name (dict "url" $i.url "audiences" $i.audiences "jwksUri" ($i.jwksUri | default "") "jwks" ($i.jwks | default "") "tenant" ($i.tenant | default "")) -}}
{{- end -}}
{{- toJson $out -}}
{{- end -}}

{{/* The child Template's name for a version: api-gateway-policy-v1-0-0. */}}
{{- define "mto-extension-api-gateway-bootstrap.policyTemplate" -}}
{{- printf "api-gateway-policy-v%s" (replace "." "-" .) -}}
{{- end -}}

{{- define "mto-extension-api-gateway-bootstrap.templateSync" -}}
{{- $mode := .Values.templateSync.mode | toString -}}
{{- if not (has $mode (list "revert" "strict")) -}}
{{- fail (printf "templateSync.mode must be revert or strict, got %q: off freezes every tenant after its first apply" $mode) -}}
{{- end -}}
sync:
  mode: {{ $mode }}
{{- end -}}
