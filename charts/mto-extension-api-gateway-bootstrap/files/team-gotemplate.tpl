{{- /* The team's side: one TemplateInstance of this Template, in one of the
       tenant's namespaces, asks for the tenant's API gateway. It renders into
       the instance's own namespace, and nowhere else.

       Trust: the instance sets `version` (ADR-0015) and, optionally, its team
       settings (ADR-0012), which only the tenant's child applies; every other
       parameter is disableOverride, set by the platform's parent. The tenant
       comes from .parameters.tenantOf, keyed by the instance's namespace,
       never from the instance's labels or anything else the team writes.
       Every outcome renders the status ConfigMap
       mto-api-gateway-status.<request>, so the team sees why it has, or
       hasn't, a gateway. The gateway is always mto-api-gateway (ADR-0002), and
       every object carries the extension's label (ADR-0001). */ -}}
{{- $p := .parameters }}
{{- $ns := toString .instance.namespace }}
{{- $name := toString .instance.name }}
{{- $label := $p.tenantLabelKey }}
{{- $base := $p.baseDomain }}
{{- $tenant := toString (index $p.tenantOf $ns | default "") }}
{{- $version := toString $p.version }}
{{- /* Version 1.1.0 and later (ADR-0015): every object a version renders
       carries the label api-gateway.stakater.com/version. Version 1.0.0
       renders exactly as before. */ -}}
{{- $v11 := and (has $version (default list $p.versionsShipped)) (semverCompare ">=1.1.0" $version) }}
{{- /* Version 1.2.0 and later: the entry point through the cluster router
       (ADR-0009, story G.18): the listener "entry" and one reencrypt Route
       per granted shared-host prefix and per internal host. From 1.3.0
       (story G.35) the parent adds each kept API's automatic internal host
       to internalHostsOf; nothing here changes. */ -}}
{{- $v12 := and $v11 (semverCompare ">=1.2.0" $version) }}
{{- $me := printf "%s/%s" $ns $name }}
{{- $owner := toString (index $p.owner $tenant | default "") }}
{{- $why := "" }}
{{- if not $tenant }}
{{- $why = printf "namespace %s does not belong to a tenant that may request an API gateway" $ns }}
{{- else if or (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $name)) (gt (len $name) 63) }}
{{- $why = "the TemplateInstance name must be a DNS label (lowercase letters, digits and hyphens)" }}
{{- else if not (has $version (default list $p.versionsShipped)) }}
{{- /* The value is not quoted back: it may have been read with valueFrom. A
       shipped version the platform no longer allows still renders (with a
       notice), so a narrowed list never removes a gateway. */ -}}
{{- $why = printf "the version is not one this release ships (%s)" (join ", " (default list $p.versionsShipped)) }}
{{- else if ne $owner $me }}
{{- $why = printf "tenant %s already has its API gateway, from TemplateInstance %s; a tenant has one" $tenant (default "(none yet: the platform has not seen this request; it retries)" $owner) }}
{{- end }}
{{- $listeners := list }}
{{- $hosts := list }}
{{- $shared := dict }}
{{- $internal := list }}
{{- if and (not $why) $v12 }}
{{- $shared = index (default dict $p.sharedPathsOf) $tenant | default dict }}
{{- $internal = index (default dict $p.internalHostsOf) $tenant | default list }}
{{- end }}
{{- $entry := or $shared $internal }}
{{- if not $why }}
{{- $listeners = append $listeners (dict "name" "tenant" "host" (printf "*.%s.%s" $tenant $base) "secret" "mto-api-gateway-tls") }}
{{- $hosts = append $hosts (printf "*.%s.%s" $tenant $base) }}
{{- $i := 0 }}
{{- /* <n> is the host's place in the platform's list; a refused host is
       empty and keeps its place. */ -}}
{{- range $h := (index $p.extraHostnames $tenant | default list) }}
{{- $i = add1 $i }}
{{- if $h }}
{{- $listeners = append $listeners (dict "name" (printf "extra-%d" $i) "host" (toString $h) "secret" (printf "mto-api-gateway-tls-extra-%d" $i)) }}
{{- $hosts = append $hosts (toString $h) }}
{{- end }}
{{- end }}
{{- /* The router's reencrypt connection carries no server name (R4), so
       this listener has no host name. Its certificate comes from OpenShift's
       service CA, for the gateway's Service, which the router trusts (R3). */ -}}
{{- if $entry }}
{{- $listeners = append $listeners (dict "name" "entry" "host" "" "secret" "mto-api-gateway-entry-tls") }}
{{- end }}
{{- end }}
{{- /* The router's paths to this gateway: host and path (or host alone),
       sorted, so the Routes keep their names across renders. */ -}}
{{- $entryRoutes := list }}
{{- range $h := keys $shared | sortAlpha }}
{{- range $q := index $shared $h }}
{{- $entryRoutes = append $entryRoutes (dict "host" $h "path" (toString $q)) }}
{{- end }}
{{- end }}
{{- range $h := $internal }}
{{- $entryRoutes = append $entryRoutes (dict "host" (toString $h) "path" "") }}
{{- end }}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ printf "mto-api-gateway-status.%s" $name | quote }}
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
  tenant: {{ $tenant | quote }}
  gateway: mto-api-gateway
  version: {{ toString $p.version | quote }}
  hostnames: {{ join "," $hosts | quote }}
  {{- if $shared }}
  {{- $lines := list }}
  {{- range $h := keys $shared | sortAlpha }}{{ range $q := index $shared $h }}{{ $lines = append $lines (printf "%s%s" $h $q) }}{{ end }}{{ end }}
  sharedHosts: {{ join "," $lines | quote }}
  {{- end }}
  {{- if $internal }}
  internalHosts: {{ join "," $internal | quote }}
  {{- end }}
  {{- if not (has $version $p.versionsAllowed) }}
  notice: {{ printf "version %s is no longer allowed by the platform: move to one of %s" $version (join ", " $p.versionsAllowed) | quote }}
  {{- end }}
  {{- if $v11 }}
  versionsAllowed: {{ join "," $p.versionsAllowed | quote }}
  {{- end }}
  {{- end }}
{{- if not $why }}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: mto-api-gateway
  namespace: {{ $ns | quote }}
  labels:
    {{ $label }}: {{ $tenant | quote }}
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
    {{- with index (default dict $p.meshRevisions) $tenant | default (index (default dict $p.meshRevisions) "*") }}
    {{- /* The mesh revision that runs this gateway (M22, ADR-0015). */}}
    istio.io/rev: {{ . | quote }}
    {{- end }}
  annotations:
    # On the Gateway itself: Istio ignores it in infrastructure (M13). No
    # tenant gets a load balancer; callers come through the entry point.
    networking.istio.io/service-type: ClusterIP
spec:
  # The ambient mesh's own class, never OpenShift's "openshift-default": that
  # one runs a separate control plane and CA, so the backend lock could not
  # trust its gateway (ADR-0010).
  gatewayClassName: istio
  infrastructure:
    # Istio copies these onto the Deployment, Service and ServiceAccount it
    # creates; the token floor and default deny select the gateway label.
    labels:
      {{ $label }}: {{ $tenant | quote }}
      api-gateway.stakater.com/gateway: "true"
      api-gateway.stakater.com/managed: "true"
    {{- if $entry }}
    # OpenShift's service CA makes the entry listener's certificate for the
    # Service that Istio creates with these annotations.
    annotations:
      service.beta.openshift.io/serving-cert-secret-name: mto-api-gateway-entry-tls
    {{- end }}
    parametersRef:
      group: ""
      kind: ConfigMap
      name: mto-api-gateway-infra
  listeners:
    {{- range $l := $listeners }}
    - name: {{ $l.name }}
      {{- if $l.host }}
      hostname: {{ $l.host | quote }}
      {{- end }}
      port: {{ $p.port }}
      protocol: HTTPS
      tls:
        mode: Terminate
        certificateRefs:
          - kind: Secret
            name: {{ $l.secret | quote }}
      allowedRoutes:
        kinds:
          - group: gateway.networking.k8s.io
            kind: HTTPRoute
        namespaces:
          from: All
          selector:
            matchLabels:
              {{ $label }}: {{ $tenant | quote }}
    {{- end }}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: mto-api-gateway-infra
  namespace: {{ $ns | quote }}
  labels:
    {{ $label }}: {{ $tenant | quote }}
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
data:
  {{ if eq $tenant "team-z" }}x{{ end }}horizontalPodAutoscaler: |
    spec:
      minReplicas: {{ $p.minReplicas }}
      maxReplicas: {{ $p.maxReplicas }}
      metrics:
        - type: Resource
          resource:
            name: cpu
            target:
              type: Utilization
              averageUtilization: {{ $p.targetCPUUtilizationPercentage }}
  podDisruptionBudget: |
    spec:
      minAvailable: {{ $p.pdbMinAvailable }}
{{- range $r := $entryRoutes }}
---
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: {{ printf "mto-api-entry-%s" (sha256sum (printf "%s%s" $r.host $r.path) | trunc 10) | quote }}
  namespace: {{ $ns | quote }}
  labels:
    {{ $label }}: {{ $tenant | quote }}
    api-gateway.stakater.com/managed: "true"
    api-gateway.stakater.com/version: {{ $version | quote }}
  annotations:
    api-gateway.stakater.com/host: {{ $r.host | quote }}
    {{- if $r.path }}
    api-gateway.stakater.com/path: {{ $r.path | quote }}
    {{- end }}
spec:
  host: {{ $r.host | quote }}
  {{- if $r.path }}
  path: {{ $r.path | quote }}
  {{- end }}
  to:
    kind: Service
    name: mto-api-gateway-istio
    weight: 100
  port:
    targetPort: {{ $p.targetPort }}
  tls:
    # The router ends the caller's TLS, picks the path, and opens a new TLS
    # connection to the gateway, which it checks with the service CA (R1, R3).
    termination: reencrypt
    insecureEdgeTerminationPolicy: None
  wildcardPolicy: None
{{- end }}
{{- if $p.certManagerIssuerName }}
{{- range $l := $listeners }}
{{- if $l.host }}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: {{ $l.secret | quote }}
  namespace: {{ $ns | quote }}
  labels:
    {{ $label }}: {{ $tenant | quote }}
    api-gateway.stakater.com/managed: "true"{{ if $v11 }}
    api-gateway.stakater.com/version: {{ $version | quote }}{{ end }}
spec:
  secretName: {{ $l.secret | quote }}
  dnsNames:
    - {{ $l.host | quote }}
  issuerRef:
    group: cert-manager.io
    kind: {{ $p.certManagerIssuerKind }}
    name: {{ $p.certManagerIssuerName | quote }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
