{{- /* The api Template (ADR-0005): one TemplateInstance per API, in the
       backend's namespace; its name is the API's name. It renders, in its own
       namespace and nowhere else:
         - the HTTPRoute api.<api> to the tenant's gateway, when every check
           passes and the parent gave it no refusal (a duplicate name, or a
           path that overlaps another API's on the same host);
         - for a backend outside the cluster (externalHost, ADR-0014), the
           ExternalName Service mto-api-<api>-external that the route sends to,
           and the route sets the Host header to the external host; the
           tenant's child renders the ServiceEntry and DestinationRule;
         - the ConfigMap api.<api>: ok with the URL and the rule, or refused
           with the reason.
       The API rule itself is rendered by the tenant's child (ADR-0013), from
       the same checks (files/api-check.tpl). */ -}}
{{- $p := .parameters }}
{{- $ns := toString .instance.namespace }}
{{- $name := toString .instance.name }}
{{- $label := $p.tenantLabelKey }}
{{- $tenant := toString (index $p.tenantOf $ns | default "") }}
{{- /* The tenant's version: the one its gateway request names (from the parent). */ -}}
{{- $version := toString (index (default dict $p.tenantVersion) $tenant | default "") }}
{{- /* Version 1.1.0 and later (ADR-0015): every object a version renders
       carries the label api-gateway.stakater.com/version. Version 1.0.0
       renders exactly as before. */ -}}
{{- $v11 := and (regexMatch "^[0-9]+\\.[0-9]+\\.[0-9]+$" $version) (semverCompare ">=1.1.0" $version) }}
{{- /* Version 1.2.0 and later: internalHost, and the shared hosts (ADR-0009). */ -}}
{{- $v12 := and $v11 (semverCompare ">=1.2.0" $version) }}
{{- /* Version 1.3.0 and later: the automatic internal host (G.35), which the
       parent gives each API, or the reason it refused it, which names
       nothing of another tenant. The status gives url (the first host the
       API answers on), internalUrl (the second one) and automaticUrl. */ -}}
{{- $v13 := and $v12 (semverCompare ">=1.3.0" $version) }}
{{- $autoOf := index (default dict $p.autoHostsOf) (printf "%s/%s" $ns $name) | default dict }}
{{- $auto := toString (index $autoOf "host" | default "") }}
{{- $autoWhy := toString (index $autoOf "why" | default "") }}
{{- $gwNs := "" }}
{{- $hosts := list }}
{{- $allowed := list }}
{{- $default := list }}
{{- $shared := dict }}
{{- $internal := list }}
{{- if $tenant }}
{{- $gwNs = toString (index $p.gatewayOf $tenant | default "") }}
{{- $hosts = index $p.hostsOf $tenant | default list }}
{{- $allowed = index $p.allowedIssuersOf $tenant | default list }}
{{- $default = index $p.defaultIssuersOf $tenant | default list }}
{{- $shared = index (default dict $p.sharedPathsOf) $tenant | default dict }}
{{- $internal = index (default dict $p.internalHostsOf) $tenant | default list }}
{{- end }}
{{- $in := dict "host" $p.host "path" $p.path "rewrite" $p.rewrite "service" $p.service "port" $p.port
      "operations" $p.operations "issuers" $p.issuers "rateLimit" $p.rateLimit "backendLock" $p.backendLock
      "internalHost" $p.internalHost "externalHost" $p.externalHost "tls" $p.tls "tlsSni" $p.tlsSni "tlsSecret" $p.tlsSecret }}
{{- /* The parent's refusal comes first: for a parameter read with valueFrom,
       the checks below would quote the value it read. */ -}}
{{- $why := toString (index $p.refusedApis (printf "%s/%s" $ns $name) | default "") }}
{{- $r := dict }}
{{- template "apiCheck" (dict "p" $in "name" $name "tenant" $tenant "gatewayNs" $gwNs "hosts" $hosts "base" $p.baseDomain "allowed" $allowed "default" $default "clusterDomain" $p.clusterDomain "rateLimitPolicy" $p.rateLimitPolicy "backendLockPolicy" $p.backendLockPolicy "version" $version "shared" $shared "internal" $internal "auto" $auto "autoWhy" $autoWhy "out" $r) }}
{{- if not $why }}{{ $why = $r.why }}{{ end }}
{{- $rule := printf "%s.%s.%s" $p.rulePrefix $tenant $name }}
{{- $backend := $r.service }}
{{- if $r.external }}{{ $backend = printf "mto-api-%s-external" $name }}{{ end }}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ printf "api.%s" $name | quote }}
  namespace: {{ $ns | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
data:
  {{- if $why }}
  status: refused
  reason: {{ $why | quote }}
  {{- else }}
  status: ok
  url: {{ printf "https://%s%s" $r.host $r.path | quote }}
  {{- if and $v12 (gt (len $r.hosts) 1) }}
  internalUrl: {{ printf "https://%s%s" (index $r.hosts 1) $r.path | quote }}
  {{- end }}
  {{- if and $v13 $auto }}
  automaticUrl: {{ printf "https://%s%s" $auto $r.path | quote }}
  {{- end }}
  {{- if and $v13 $autoWhy }}
  internalHostNote: {{ $autoWhy | quote }}
  {{- end }}
  {{- if $r.ops }}
  operations: {{ join ", " $r.ops | quote }}
  {{- end }}
  {{- if $r.external }}
  backend: {{ printf "external %s:%s, tls %s" $r.external $r.port $r.tls | quote }}
  {{- else }}
  backend: {{ printf "%s:%s" $r.service $r.port | quote }}
  {{- end }}
  rule: {{ $rule | quote }}
  issuers: {{ join ", " $r.issuers | quote }}
  gateway: {{ printf "%s/mto-api-gateway" $gwNs | quote }}
  {{- if eq $r.rateLimit "on" }}
  rateLimit: {{ printf "on%s" (ternary (printf ": %s" $r.rateLimitNote) "" (ne $r.rateLimitNote "")) | quote }}
  {{- else }}
  rateLimit: {{ printf "off: %s" $r.rateLimitNote | quote }}
  {{- end }}
  {{- if $r.external }}
  note: "the backend is outside the cluster: it gets the headers set from the token, never the token, and no backend lock applies"
  {{- else }}
  backendLock: {{ printf "%s%s" $r.backendLock (ternary (printf ": %s" $r.backendLockNote) "" (ne $r.backendLockNote "")) | quote }}
  {{- end }}
  {{- end }}
{{- if and (not $why) $r.external }}
---
apiVersion: v1
kind: Service
metadata:
  name: {{ $backend | quote }}
  namespace: {{ $ns | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
  annotations:
    api-gateway.stakater.com/api: {{ $name | quote }}
spec:
  type: ExternalName
  externalName: {{ $r.external | quote }}
  ports:
    - name: http
      port: {{ $r.port }}
      protocol: TCP
{{- end }}
{{- if not $why }}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: {{ printf "api.%s" $name | quote }}
  namespace: {{ $ns | quote }}
  labels:
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{ $label }}: {{ $tenant | quote }}
  annotations:
    api-gateway.stakater.com/api: {{ $name | quote }}
spec:
  parentRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: mto-api-gateway
      namespace: {{ $gwNs | quote }}
  hostnames:
    {{- range $h := $r.hosts }}
    - {{ $h | quote }}
    {{- end }}
  rules:
    {{- if $r.ops }}
    - matches:
        {{- range $op := $r.ops }}
        {{- $parts := splitList " " $op }}
        - method: {{ index $parts 0 }}
          path:
            type: Exact
            value: {{ index $parts 1 | quote }}
        {{- end }}
      {{- if $r.external }}
      filters:
        - type: URLRewrite
          urlRewrite:
            hostname: {{ $r.external | quote }}
      {{- end }}
      backendRefs:
        - name: {{ $backend | quote }}
          port: {{ $r.port }}
    {{- else }}
    - matches:
        - path:
            type: PathPrefix
            value: {{ $r.path | quote }}
      {{- if or $r.rewrite $r.external }}
      filters:
        - type: URLRewrite
          urlRewrite:
            {{- if $r.external }}
            hostname: {{ $r.external | quote }}
            {{- end }}
            {{- if $r.rewrite }}
            path:
              type: ReplacePrefixMatch
              replacePrefixMatch: {{ $r.rewrite | quote }}
            {{- end }}
      {{- end }}
      backendRefs:
        - name: {{ $backend | quote }}
          port: {{ $r.port }}
    {{- end }}
{{- end }}
