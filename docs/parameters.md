# Parameters

Every setting of today's per-API gateway chart (the pattern in
[vision.md](vision.md)), and where it goes in this extension. A setting goes
to one of four places:

| Place | Who sets it | How |
|---|---|---|
| **Platform value** | the platform team | a value of the bootstrap chart, once per cluster; some are per tenant |
| **Team input** | the API team | the parameters of an `api` `TemplateInstance` (§3, ADR-0005). The gateway request (`TemplateInstance` of `api-gateway`) has **only five optional parameters**, none of them a security setting: the team chooses its namespace and name, and may set them; the child validates each value (§3, ADR-0012) |
| **Derived** | nobody | the chart computes it from the tenant, the request and the route |
| **Fixed** | nobody | always on, in the chart; no value turns it off (vision principle 2) |

Names of planned values are proposals. Each story fixes the names it builds.

## 1. Today's settings, one by one

### What the team sets today, per API

| Today | In this extension | Place | Story |
|---|---|---|---|
| `gateway.name` | none: the gateway is always `mto-api-gateway`, a reserved name (ADR-0002); the request's name only names its status ConfigMap | fixed | G.29 |
| `gateway.namespace` | the request's namespace | team input | G.1 ✅ |
| `hosts.external` | the `api` instance's `host`. It is accepted only under `*.<tenant>.<base domain>`, a host name the platform granted to the tenant, or, from version `1.2.0`, a shared host with the API's path under a granted prefix (ADR-0009) | team input, bounded by platform values | G.1 ✅, G.26, G.18 |
| `gateway.pathPrefix` (the published path) | the `api` instance's `path` | team input | G.26 |
| `backend.internal.service`, `backend.internal.port` | the `api` instance's `service`, `port` | team input | G.26 |
| `backend.internal.pathPrefix` (the backend's path) | the `api` instance's `rewrite`; the rendered route uses `ReplacePrefixMatch` | team input | G.26 |
| `backend.internal.namespace` | none. The backend is in the `api` instance's namespace, so no `ReferenceGrant` is needed | — | G.26 |
| `backend.external.host`, `.port`, `.pathPrefix` | the `api` instance's `externalHost`, `port`, `rewrite`; the `ExternalName` Service and the `Host` rewrite are rendered (ADR-0014) | team input | G.16 |
| `backend.external.tls.mode`, `.sni`, `.credentialName` | the `api` instance's `tls`, `tlsSni`, `tlsSecret` (a Secret in the gateway's namespace); the `ServiceEntry` and `DestinationRule` are rendered (ADR-0014) | team input | G.16 |
| `auth.jwt.allowedApis` (free text) | the rule `api.<tenant>.<api>`, closed; the team gives only the API name, as the name of its `api` instance (ADR-0005) | derived | G.24 |
| `hosts.internalDomain` (a second, internal host per API) | `gateway.internalDomain` and the internal hosts granted per tenant (`gateway.internalHosts`); the `api` instance's `internalHost` picks one, from version `1.2.0`; one reencrypt `Route` per host (ADR-0009). Or, with `gateway.automaticInternalHosts` and version `1.3.0`, each API gets `<api>-<namespace>.<internalDomain>` with no grant, today's form. `hosts.external: ""` (no public host) is `host: "-"` | platform value, chosen by the team | G.18, G.35 |

### Security switches today: removed, or per API within platform bounds

| Today | In this extension | Place | Story |
|---|---|---|---|
| `auth.enabled` | the token floor, the default deny and the allowed-API rules are always rendered (ADR-0004) | fixed | G.2 |
| `rateLimit.enabled` | the platform's `rateLimit.enabled` turns the rate limit on for the cluster, and its filter then goes on every tenant gateway (ADR-0003); off by default, until the platform gives a Redis; an API's limit is the `api` instance's `rateLimit` parameter (ADR-0004) | team, within platform bounds | G.5 |
| `security.allowGatewayAccessOnly`, `security.allowDirectBackendAccess` | the `api` instance's `backendLock: "on"` (default) or `"off"`; the platform can lock a tenant (ADR-0007) | team, within platform bounds | G.4 |
| `security.waypoint.create`, `security.waypoint.name`, `.autoscaling` | the child renders one waypoint `mto-api-gateway-waypoint` per namespace with a locked API, autoscaled with platform values; `create: false` with a name becomes the platform value `backendLock.existingWaypoints` (also a waypoint in another namespace) (ADR-0007) | platform value | G.4 |
| `security.publicPaths` | `backendLock.publicPaths`, a platform list of exact paths | platform value | G.4 |
| `security.backendPodLabels` (STRICT mTLS on the backend pods; no file sets it) | `backendLock.strictMtlsTenants`: STRICT on the pods each locked Service selects, per tenant (ADR-0007) | platform value | G.4 |

### Security values the team sets today: now the platform's

| Today | In this extension | Place | Story |
|---|---|---|---|
| `auth.jwt.realm` | `auth.issuers`, with `auth.defaultIssuers` and `auth.tenantIssuers`: one issuer, several, one per tenant, or one per API (ADR-0004) | platform value | G.2, G.13 |
| `auth.jwt.audiences` | `auth.issuers.<name>.audiences`, per issuer | platform value | G.2 |
| `auth.jwt.forwardClaims` (`azp` → `x-sub`, `allowed_apis` → `x-roles`; set per API) | `auth.headers` names the two headers; the gateway replaces any value the caller sent. An API whose chart did not forward them moves with its team's `callerHeaders: "off"` (version `1.4.0`; ADR-0012) | platform value for the names; team parameter for on or off | G.2, G.34 |

### What the chart or the platform sets today

| Today | In this extension | Place | Story |
|---|---|---|---|
| the gateway's autoscaler (3 to 5 pods at 80 % CPU) and disruption budget (1) | `gateway.autoscaling` (minimum, maximum, CPU target) and `gateway.podDisruptionBudget`, today's values as defaults | platform value | G.1 ✅, G.21 |
| gateway class `istio` | `gateway.className`, only `istio` | platform value | G.1 ✅ |
| TLS terminate, the certificate | `gateway.tls.certManager.issuerRef`, or a Secret the platform provides | platform value | G.1 ✅ |
| rate limit tiers, in the platform's rate limit chart | `rateLimit.tiers`; the caller's tier from its role for the API (ADR-0003) | platform value | G.5 |
| rate limit service and its store | a rate limit service that speaks Envoy's rate limit API, with Redis | platform | G.5 |
| the rate limit service's image, replicas, autoscaler, disruption budget, spread, resources, probes, local cache, Redis type | `rateLimit.service.*` and `rateLimit.redis.*`, today's values as defaults; a limit change rolls the pods (design §3.1) | platform value | G.5 |
| `EnvoyFilter` that strips caller headers | a platform-owned header filter, rendered with every tenant gateway (ADR-0003) | fixed | G.2 |
| `EnvoyFilter` for the rate limit (with Lua) | a platform-owned rate limit filter with no Lua; the tier from the caller's role for the API by a CEL expression (exact text), the caller from `azp` (ADR-0003, M20) | fixed | G.5 |
| `EnvoyFilter` for a correlation ID (some APIs) | the `correlationId` parameter, platform-owned filter 3; the header name is `correlationId.header` (ADR-0003, ADR-0012) | team parameter | G.25 |
| `Telemetry`: log format, tracing | the `accessLog` and `traceHeaders` parameters, from the platform's list (ADR-0012); platform-wide observability stays G.14 | team parameter, within the platform's list | G.25 |
| an access log to a common provider when the API's values set nothing | `telemetry.defaultAccessLog`: the default when a gateway request on `1.4.0` or later sets no `accessLog` (ADR-0012) | platform value | G.37 |
| trace sampling 100 % in each gateway's `Telemetry` (fixed in the chart) | `telemetry.tracing.samplingPercentage`, default 100 (ADR-0012) | platform value | G.25 |
| `observability.podMonitor.enabled`, `.interval` | `monitoring.podMonitor.enabled`, `.interval`: a `PodMonitor` per gateway and per waypoint | platform value | G.6 |
| a log format for one team | the `accessLog` parameter, from the platform's list (ADR-0012) | team parameter, within the platform's list | G.25 |
| `RequestAuthentication` (issuer, keys, audience) | the same kind, with the Istio token floor, from platform values | fixed, from platform values | G.2 |
| `ReferenceGrant` | not rendered | — | — |
| the chart version, one copy per team | the bootstrap chart's version; one upgrade for all | platform | — |

### Outside the chart today, and still outside

| Today | In this extension | Who | Story |
|---|---|---|---|
| mesh labels on the namespaces | stay in the `Tenant`; the extension reports a namespace outside the mesh | platform, in the Multi-Tenant Operator | G.6 |
| the waypoint label on the backend namespace | stays: `istio.io/use-waypoint`, set through the `Tenant`; the extension reports a namespace without it | platform, in the Multi-Tenant Operator | G.4 |
| the identity provider's client and roles per API | manual; one role per tier, `api.<tenant>.<api>.<tier>` | platform, in RHBK | G.11 |

## 2. The platform's values (bootstrap chart)

### Built in G.1 (on the code branch, PR #14)

| Value | Default | Meaning |
|---|---|---|
| `gateway.baseDomain` | `""`, required | each tenant's listener serves `*.<tenant>.<baseDomain>` |
| `gateway.className` | `istio` | the only accepted value |
| `gateway.port` | `443` | listener port |
| `gateway.extraHostnames` | `{}` | **per tenant**: extra host names, each on its own listener |
| `gateway.autoscaling.minReplicas`, `.maxReplicas`, `.targetCPUUtilizationPercentage` | `3`, `5`, `80` | the gateway's autoscaler, as today; the minimum is at least 2 (G.1 built `2`; G.21 sets today's `3`) |
| `gateway.podDisruptionBudget.minAvailable` | `1` | below the minimum replicas, so a node drain can evict a pod |
| `gateway.tls.certManager.issuerRef` | `ClusterIssuer`, no name | with a name, one `Certificate` per listener |
| `tenants.mode`, `tenants.list` | `all`, `[]` | which tenants may request a gateway; with `list`, the other tenants keep their own gateways, routes, filters, policies and workloads (G.32) |
| `tenantLabelKey` | `stakater.com/tenant` | the Multi-Tenant Operator's namespace label |
| `templateOperator.serviceAccountName`, `.namespace` | Template Operator's defaults | who gets the chart's RBAC |
| `templateSync.mode` | `revert` | the parent's sync mode; the team-facing Template is always `strict` |

### Planned

| Value | Proposed default | Meaning | Story |
|---|---|---|---|
| `gateway.sharedHosts` | `[]` | hosts that several tenants share, as a list of `{host, paths: {<tenant>: [<prefix>, …]}}`, so the prefixes are granted **per tenant**. For a tenant on version `1.2.0` or later, each prefix gets a reencrypt OpenShift `Route` `mto-api-entry-<hash>` to the tenant's gateway, which gets the `entry` listener (ADR-0009). Refused and listed under `<tenant>.paths` in the skipped-tenants ConfigMap: a host that is not a host name, inside `baseDomain`, listed twice, also an internal host, or overlapping an extra hostname (every prefix of the entry); a prefix that is not a path prefix; two tenants' prefixes on one host where one equals, or is a segment prefix of, the other (both). Built in drop 4 | G.18 |
| `auth.issuers.<name>.url` | none, at least one issuer required | a token issuer the platform trusts; the token floor accepts the principals of every issuer | G.2, G.13 |
| `auth.issuers.<name>.audiences` | none, required | the audiences a token of this issuer must carry | G.2, G.13 |
| `auth.issuers.<name>.jwksUri` | empty | the key set's URL (`RequestAuthentication` `jwksUri`), when the issuer's host is not reachable from the cluster; the issuer still pins `iss` | G.2, G.13 |
| `auth.issuers.<name>.tenant` | empty | the tenant that runs this issuer; it may then be used only by that tenant | G.13 |
| `auth.defaultIssuers` | none, required unless every tenant has a list | the issuers of every tenant without its own list: one or many | G.2, G.13 |
| `auth.tenantIssuers` | `{}` | **per tenant**: its default issuers, instead of `auth.defaultIssuers`; an API may also name issuers registered with `tenant: <its tenant>` (ADR-0004) | G.13 |
| `rateLimit.failureModeAllow` | `true` | calls pass when the rate limit service is down (fail open), as today; `false` refuses them; documented as a limit (ADR-0003) | G.5 |
| `rateLimit.redis.address`, `rateLimit.redis.sentinel.addresses`, `rateLimit.redis.passwordSecret`, `.passwordKey` | none, required with the rate limit; key `redis-password` | the platform's Redis (one server's address, or with `sentinel` the Sentinel addresses as a list) and the Secret, in `mto-api-gateways`, holding its password | G.5 |
| `rateLimit.redis.passwordRevision` | `"1"` | change it when the Redis password changes: it is the pods' annotation, so they restart with the new password, as today | G.5 |
| `rateLimit.unlimitedTenants` | `[]` | tenants the platform exempts from the rate limit; their filter stays (ADR-0004) | G.5 |
| `rateLimit.unlimitedApis` | `[]` | single APIs the platform exempts, as `<tenant>.<api>`; the tenant's other APIs keep their limits (ADR-0004) | G.5 |
| `rateLimit.lockedTenants` | `[]` | tenants whose teams may not turn an API's limit off; their `rateLimit: "off"` is refused (ADR-0004) | G.5 |
| `backendLock.publicPaths` | `/metrics`, `/health`, `/health/live`, `/health/ready`, `/healthz` | paths on a locked backend that anyone may call; exact paths, never a pattern (ADR-0007) | G.4 |
| `backendLock.waypoint.autoscaling.minReplicas`, `.maxReplicas`, `.targetCPUUtilizationPercentage`; `backendLock.waypoint.podDisruptionBudget.minAvailable` | `3`, `5`, `80`; `1` | each backend namespace's waypoint, as today | G.4 |
| `backendLock.existingWaypoints` | `{}` | **per namespace**, `<namespace>: <waypoint>` or `<namespace>: <namespace>/<waypoint>`: the namespace uses that waypoint, and the extension renders none there (today's `security.waypoint.create: false`) (ADR-0007). The tenant admission policies guard only a waypoint whose name and service account start with `mto-api-`: no exec, token or pod-as-its-identity check protects another waypoint. With `tenants.mode: list`, put such a waypoint in a namespace of a listed tenant. In the namespace of a tenant that is not listed, `tenant-kinds` and `tenant-policies` do not check it | G.4 |
| `backendLock.lockedTenants` | `[]` | tenants whose teams may not turn a backend lock off (ADR-0007) | G.4 |
| `backendLock.strictMtlsTenants` | `[]` | tenants whose locked backends also get STRICT mTLS: callers outside the mesh refused, scrapers outside the mesh too (ADR-0007) | G.4 |
| `gateway.internalDomain` | empty | the cluster router's domain for internal hosts; while it is empty, every internal host is refused. Built in drop 4 | G.18 |
| `gateway.internalHosts` | `{}` | **per tenant**: internal hosts, one DNS label under `gateway.internalDomain`. For a tenant on version `1.2.0` or later, each gets a reencrypt `Route` with no path to the tenant's gateway (ADR-0009). Refused and listed under `<tenant>.internalHosts`: a host that is not one DNS label under the domain, inside `baseDomain`, granted to two tenants (for both), also a shared host, or overlapping an extra hostname. Built in drop 4 | G.18 |
| `gateway.automaticInternalHosts` | `false` | OpenShift: each API of a tenant on version `1.3.0` or later gets the internal host `<api>-<namespace>.<gateway.internalDomain>`, with no grant, and a reencrypt `Route` to the tenant's gateway; with `host: "-"`, it may answer there only. The API answers on its hosts in this order: its `host` (none with `host: "-"`), its `internalHost`, its automatic host; its status gives `url` (the first), `internalUrl` (the second, when there is one) and `automaticUrl` (the automatic host). The install fails when it is on and `gateway.internalDomain` is empty, or is `gateway.baseDomain` or under it. Refused, for that API, and listed under `<tenant>.internalHosts` and, with no other tenant's names, in the API's status: a first label that is not a DNS label of at most 63 characters, a granted internal host, a shared host, a host that overlaps an extra hostname, or a host that an older API has (the oldest keeps it). A tenant below `1.3.0` with an API gets none, and a line under `<tenant>.automaticInternalHosts`. The admission policy `mto-api-gateway-auto-hosts` refuses anyone else a `Route` or an `Ingress` for the host of any API, refused ones too (ADR-0009) | G.35 |
| `entryPoint.passthroughRoutes`, `entryPoint.targetPort` | `false`, `443` | OpenShift: one passthrough `Route` per API host that a listener with a hostname serves (drop 1, the simple form); the gateway Service's port every `Route` sends to, the reencrypt `Route`s of shared and internal hosts too. With `gateway.sharedHosts`, `gateway.internalHosts`, `gateway.automaticInternalHosts` or `passthroughRoutes`, the install needs the `Route` API (`helm template` needs `--api-versions route.openshift.io/v1/Route`) | G.18 |
| `rateLimit.service.image` | a multi-arch image digest the release tested | the rate limit service, pinned by digest | G.5 |
| `rateLimit.service.autoscaling.minReplicas`, `.maxReplicas`, `.targetCPUUtilizationPercentage` | `3`, `8`, `70` | the service's autoscaler, as today; a small cluster may set the minimum to `1` | G.5 |
| `rateLimit.service.podDisruptionBudget.minAvailable` | `2` | rendered only when the minimum replicas is above 1; the schema refuses a value not below the minimum | G.5 |
| `rateLimit.service.logLevel`, `.redisPoolSize` | `info`, `32` | the service's log level and Redis connection pool, as today | G.5 |
| `rateLimit.service.resources` | requests 200m CPU, 256Mi; limits 1 CPU, 512Mi | as today | G.5 |
| `rateLimit.service.localCacheSizeBytes` | `16777216` | callers already over their limit are answered without Redis; `0` turns it off | G.5 |
| `rateLimit.service.redisHealthCheck` | `true` | the health probes fail without a live Redis connection, so a wrong password shows as a failing pod | G.5 |
| `rateLimit.redis.type` | `sentinel` | `single` or `sentinel`, as today | G.5 |
| `rateLimit.redis.sentinel.masterSet` | `mymaster` | the Sentinel master set, as today | G.5 |
| `telemetry.tracing.samplingPercentage` | `100` | the share of a gateway's requests traced when its `Telemetry` is rendered, as today (ADR-0012) | G.25 |
| `monitoring.podMonitor.enabled`, `.interval` | `true`, `30s` | a `PodMonitor` per tenant gateway and per waypoint, as today | G.6 |
| `preflight.enabled`, `preflight.image`, `preflight.runAsUser` | `true`, the cluster's CLI image `image-registry.openshift-image-registry.svc:5000/openshift/cli:latest`, empty | the live preflight `Job` (design §9), a Helm hook before every install, upgrade and rollback to this release (an Argo CD `PreSync` hook). Today it refuses an install that removes a version a gateway request names, and names the tenant (G.28); the image needs `sh` and `kubectl`; `runAsUser` only for an image that runs as root outside OpenShift. The default image is not tested on OpenShift yet | G.28, G.6 |
| `admission.meshControlPlaneNamespace`, `admission.workloadControllers` | `istio-system`; the Kubernetes and OpenShift controllers that make pods from workloads | who passes the tenant admission policies besides Template Operator: the mesh's control plane passes the policies on kinds, policies and workloads (not exec or tokens), and the controllers pass the workloads policy, as they make pods from workloads it already checked (G.8) | G.8 |
| `admission.virtualServiceGateways` | empty | the gateways outside tenant namespaces a team's `VirtualService` may bind to, as `<namespace>/<name>` or `<namespace>/*` (for example the platform's shared Istio ingress); empty: only the mesh. A listed gateway lets every team publish any Service of the cluster through it, past the backend locks (`test-cluster.md` §6): list one only if the platform accepts that (G.8) | G.8 |
| `admission.ingressClasses` | `["istio"]` | the Ingress classes the mesh's ingress serves: the names of the `IngressClass`es whose controller is `istio.io/ingress-controller`, and `meshConfig.ingressClass`. In a tenant namespace, a team's `Ingress` of such a class is refused: istiod would serve it on the platform's Istio ingress, past the backend lock. With `tenants.mode: list`, this applies only in a listed tenant's namespace. The guard needs `meshConfig.ingressControllerMode` `STRICT` (Istio's default) or `OFF`: in `DEFAULT` mode istiod also serves an `Ingress` with no class, or of a class that does not exist (G.8) | G.8 |
| `admission.extraGatewayPodLabelKeys` | empty | the label keys the cluster puts on every pod (for example by a mutating policy): a policy that selects pods only by these and the gateway pods' own keys is refused (G.8) | G.8 |
| `versions.allowed` | every version the release ships | the versions teams may set in their gateway request's `version`; the platform can allow fewer, for example to stop a version with a security issue; the live preflight refuses removing one that a request names (ADR-0015) | G.28 |
| `gateway.meshRevision.default`, `gateway.meshRevision.tenants` | empty (the mesh's default revision) | the Istio revision each tenant's gateway uses, rendered as the label `istio.io/rev`, for a mesh upgrade one tenant at a time (ADR-0015, M22) | G.28 |
| `istio.rootNamespace` | `istio-system` | where the token floor and default deny live | G.2 |
| `istio.discoverySelectors` | `[]` (every namespace is in the mesh) | the mesh's discovery selectors, as `matchLabels` maps; an API in a namespace that matches none is listed in `outsideMesh` | G.3 |
| `istio.trustDomain` | `cluster.local` | the trust domain in the gateway's principal for the backend lock | G.4 |
| `headers.refusedTargets` | `authorization`, `host`, `cookie`, `x-sub`, `x-roles`, `x-request-id`, `x-forwarded-*`, `x-envoy-*`, tracing headers, `content-*` | header names a team can't map a claim to (ADR-0012) | G.2, G.25 |
| `headers.removed` | `[]` | more header names the header filter removes from callers, beside the claim headers, for example one a team stopped mapping; never `authorization`, `host` or another name the gateway needs (a render check) | G.2, G.25 |
| `correlationId.header` | `x-correlation-id` | the header the correlation-ID knob sets; a product default can't be one customer's name, so the migration sets today's header (docs/migration.md §1); a valid lowercase header name (schema) | G.25 |
| `gateway.backendIdleTimeout` | `4s` | version `1.5.0` or later: the gateway closes a connection to a backend that has been idle this long, before the backend closes it, so a call never meets the backend's close (a `503`). Keep it shorter than every backend's keep-alive timeout (5 s in Node.js, uvicorn, Apache and go-httpbin). Whole seconds; `""` turns it off. A `DestinationRule` per backend Service in the gateway's namespace, for the gateway only; it replaces a team's own `DestinationRule` for the Service, for the gateway's calls. An external backend's `api.<api>.external` gets the same | G.41 |
| `telemetry.defaultAccessLog` | `""` | a provider of `telemetry.accessLogProviders`: the access log of a gateway on version `1.4.0` or later whose request sets no `accessLog`, or a refused one; a team's `accessLog: "off"` turns it off. Empty: no default. The install fails when it is set and not in the list. The default log renders the gateway's `Telemetry`, so with `telemetry.tracing.enabled` that gateway also gets the sampling rate, as one telemetry switch does in today's per-API charts; `off` removes both, unless the team's `traceHeaders` keep the `Telemetry` | G.37 |
| `telemetry.accessLogProviders`, `telemetry.tracing.enabled` | `[]`, `false` | the access log providers a team may choose; whether the mesh has tracing, so trace headers and the sampling rate apply. Off by default because the mesh must define them; the migration sets today's (docs/migration.md §1). The preflight does not check yet that they exist in the mesh configuration (planned, design §9): today it checks only the requests' versions | G.25 |
| `auth.claims.allowedApis` | `allowed_apis` | the list claim with the caller's APIs | G.2, G.3 |
| `auth.claims.caller` | `azp` | the caller's identity: the `x-sub` header and the rate limit counter | G.2, G.5 |
| `auth.headers.caller`, `auth.headers.roles` | `x-sub`, `x-roles` | the headers the gateway sets from the token; a team can turn both off with `callerHeaders` (version `1.4.0`, ADR-0012) | G.2, G.34 |
| `api.rulePrefix` | `api` | the first segment of `api.<tenant>.<api>` | G.24 |
| `migration.legacyRoles` | `{}` | **per API**, `<tenant>.<api>: <old role name>`: the API also accepts `<old>-<tier>` roles, so callers' tokens don't change when it moves; also for a new API while the realm chart makes only old-form roles (ADR-0006) | G.9 |
| `migration.oldGateways` | `{}` | **per backend Service**, `<namespace>/<service>: [<principal>, ...]`, each principal `<istio.trustDomain>/ns/<namespace>/sa/<service account>` (never a pattern; the install fails on another trust domain): the Service's lock also lets every old gateway that calls it pass while they run side by side; one Service can have several. Every template version; `{}` changes no render. It matters only where a gateway's calls pass the waypoint (`istio.io/ingress-use-waypoint=true`, M4) (ADR-0007, docs/migration.md) | G.9 |
| `rateLimit.tiers` | `gold` 100/s, `silver` 50/s, `bronze` 10/s | the tiers and their rates | G.5 |
| the last of `rateLimit.tiers` | `bronze` | the catch-all for a missing or unknown tier; never "no limit" | G.5 |

No platform value is a switch for the token check or the header filter.
The backend lock can be turned off by the team for its API (`backendLock:
"off"`, unless the tenant is in `backendLock.lockedTenants`, ADR-0007). The
rate limit can be turned off: by the team for its API
(the `api` instance's `rateLimit: "off"`, unless the tenant is in
`rateLimit.lockedTenants`), or by the platform (`rateLimit.unlimitedTenants`,
`rateLimit.unlimitedApis`). No parameter of the gateway request names a security setting
(AC-R-3).

## 3. The team's inputs

| Input | Where | Example |
|---|---|---|
| the gateway request | a `TemplateInstance` of `api-gateway`: its namespace and name | `api-gateway` in `team-a-dev` |
| the version | the required parameter `version` of the gateway request: one of `versions.allowed`; the tenant's gateway and all its APIs use it; the team changes it to move, test cluster first (ADR-0015) | `version: "1.1.0"` |
| team settings | five optional parameters of the request: `claimHeaders`, `correlationId`, `accessLog`, `traceHeaders`, `callerHeaders`; each value validated, refused values listed; a misspelt name fails the request (ADR-0012) | `claimHeaders: client_id=x-client` |
| the API | a `TemplateInstance` of `api` in the backend's namespace; its name is the API name, a DNS label unique in the tenant (ADR-0005) | `orders` in `team-a-dev` |
| host, path, rewrite, backend, operations | the `api` instance's parameters `host` (default `<api>.<tenant>.<base domain>`), `path`, `rewrite`, `internalHost` (ADR-0009; `host: "-"` for no public host; both, and a shared host, need version `1.2.0`; from `1.3.0`, `host: "-"` with only an automatic internal host too, G.35), `service` or `externalHost` (with `tls`, `tlsSni`, `tlsSecret`, ADR-0014), `port`, `operations`, `issuers`, `rateLimit`, `backendLock`; checked by the template; APIs share a host by path (ADR-0005) | `orders.team-a.apis.example.com`, `/orders/v2` → `/orders/v1`, Service `orders` port 80 |

The first proposal's six parameters map like this:

| First proposal | This extension (`api` instance, ADR-0005) |
|---|---|
| `apiName` | the instance's name |
| `backendNamespace` | the instance's namespace |
| `backendService` | `service` and `port` |
| `backendPath` | `rewrite` |
| `exposedPath` | `path`, or exact `operations` |
| `externalHost` | `host` (the first proposal's `externalHost` was the published host, not today's `externalHost` parameter for a backend outside the cluster, ADR-0014) |

Between environments, an `api` instance changes only its namespace and its host name
(`orders.team-a…`, `orders-test.team-a…`). The gateway request is made once
per tenant.

## 4. Derived: nobody types these

| What | From |
|---|---|
| the tenant | the request's or the route's namespace, through `tenantOf` (the namespace label) |
| the gateway's name and every gateway-level object name | the request's name |
| the listener host name `*.<tenant>.<base domain>` | the tenant and `gateway.baseDomain` |
| the allowed-API rule `api.<tenant>.<api>` | the prefix, the tenant, the `api` instance's name |
| the backend lock's principal `cluster.local/ns/<namespace>/sa/mto-api-gateway-istio` | the gateway's namespace and name |
| the backend lock's target | the backend `Service` (the policy's `targetRefs`), enforced by the namespace's waypoint |
| which request owns the tenant's gateway | the oldest valid request (`owner`) |

## 5. Fixed: never a parameter

The token floor and the issuer pin; the default deny; the closed allowed-API
rule per API; the header filter (with `callerHeaders: "off"` the gateway
sets no caller headers, and the filter still removes the caller's copies); HTTPS
with TLS terminated at the gateway; `allowedRoutes` from the tenant's
namespaces only, `HTTPRoute` only; sync mode `strict` for the team-facing
Template; no `EnvoyFilter` but the three allowlisted platform filters, and no
Lua (ADR-0003, ADR-0004).

## 6. Open

- **Per-tenant platform values.** `gateway.extraHostnames`, the prefixes in
  `gateway.sharedHosts`, `auth.tenantIssuers`, `rateLimit.unlimitedTenants`,
  `rateLimit.unlimitedApis`, `rateLimit.lockedTenants`,
  `backendLock.lockedTenants`, `backendLock.strictMtlsTenants`,
  `gateway.internalHosts` and
  `gateway.meshRevision.tenants` are per tenant. A per-tenant autoscaling range
  or tier set is not designed. Add it when a tenant needs it, as a platform
  value, never as a team input.
