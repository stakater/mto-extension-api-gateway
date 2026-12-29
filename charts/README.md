# Charts

> **Not released.** Drops 1 to 3 are render-tested and checked on the kind lab
> (`../hack/lab/README.md`). Drop 4 is render-tested; the router behaviour it
> relies on is measured on the kind lab with the OpenShift 4.18 router image.
> [test-cluster.md](../docs/test-cluster.md) tries it on an OpenShift test
> cluster.

| Chart | Installed | What it does |
|---|---|---|
| [mto-extension-api-gateway-bootstrap](mto-extension-api-gateway-bootstrap/) | once per cluster, by the platform | Publishes the `api-gateway` and `api` Templates. A team asks for its tenant's gateway with a `TemplateInstance` of `api-gateway`, and publishes each API with a `TemplateInstance` of `api`. |

Drop 1 has the gateway, the token check, the API rule, the API request and the
simple entry point. Drop 2 adds the team settings, the rate limit, external
backends, the backend lock and the tenant's API status. Drop 3 adds tenant
admission, versions and lifecycle. Drop 4 adds the full entry point on
OpenShift, in version `1.2.0`: hosts that several tenants share, split by
path, and internal hosts on the cluster router (story G.18). Drop 6 adds,
in version `1.3.0`, an automatic internal host for each API (story G.35, in
progress). Drop 7 adds, in version `1.4.0`, the team setting `callerHeaders`
to turn `x-sub` and `x-roles` off (story G.34) and the platform's default
access log (story G.37). Version `1.5.0` closes an idle connection to a
backend after `gateway.backendIdleTimeout`, before the backend does, so a
call never gets `503` from that race (story G.41). The roadmap (`../docs/roadmap.md`) lists what comes next.

## Requirements

- OpenShift 4.17 or later (the admission policies need
  `admissionregistration.k8s.io/v1`), with OpenShift Service Mesh 3 in ambient
  mode and its `istio` GatewayClass. The OpenShift-provided `openshift-default`
  class is not supported (`../docs/design.md` §9).
- Template Operator v2 with typed, required and `disableOverride` parameters
  and its admission webhook (sync mode `strict` depends on it).
- The Multi-Tenant Operator. It labels each tenant namespace
  `stakater.com/tenant: <tenant>`; the charts key on that label.
- cert-manager, only if `gateway.tls.certManager.issuerRef.name` is set.
- OpenShift's `Route` API (`route.openshift.io/v1`), only with
  `gateway.sharedHosts`, `gateway.internalHosts` or
  `entryPoint.passthroughRoutes`. Without it, the install fails and names it;
  `helm template` needs `--api-versions route.openshift.io/v1/Route`.
- For a shared host of several tenants, the router that serves it with
  `routeAdmission.namespaceOwnership: InterNamespaceAllowed` on its
  IngressController. The router trusts the service CA by default; the
  `entry` listener's certificate comes from it.

## How it fits together

```text
Istio root namespace (istio.rootNamespace)
  AuthorizationPolicy mto-api-gateway-token-floor    DENY a call without a token of a registered issuer
  AuthorizationPolicy mto-api-gateway-default-deny   ALLOW nothing: only an API rule lets a call in
    both select every gateway pod by api-gateway.stakater.com/gateway: "true"

platform namespace mto-api-gateways
  parent TemplateInstance (mto-extension-api-gateway-parent)
    reads every Tenant, Namespace and TemplateInstance
    publishes Template api-gateway        a team sets only version; every other parameter is locked
    publishes Template api                a team sets the API's host, path, backend and options
    makes TemplateInstance api-gateway-policy-<tenant>   one per tenant with a gateway
    ConfigMap mto-extension-api-gateway-skipped-tenants  what was skipped or refused, and why
    ConfigMap mto-api-gateway-auto-hosts  with gateway.automaticInternalHosts: host -> the API that holds it
  Template api-gateway-policy-v1-0-0      the tenant's token check and API rules, one per
  Template api-gateway-policy-v1-1-0      version the release ships (1.0.0 to 1.5.0)
  Template api-gateway-policy-v1-2-0
  Template api-gateway-policy-v1-3-0
  Template api-gateway-policy-v1-4-0
  Template api-gateway-policy-v1-5-0

the gateway namespace of a tenant, e.g. team-a-gw
  TemplateInstance api-gateway            the team's request: version 1.0.0, 1.1.0, 1.2.0, 1.3.0, 1.4.0 or 1.5.0
    Gateway mto-api-gateway               listener "tenant": *.<tenant>.<baseDomain>
                                          listener "extra-<n>": each granted host name
                                          listener "entry" (1.2.0): no host name, for the router
    ConfigMap mto-api-gateway-infra       autoscaler and disruption budget
    Certificate mto-api-gateway-tls…      one per listener with a host name, when cert-manager is on
    Secret mto-api-gateway-entry-tls      made by OpenShift's service CA, for "entry"
    Route mto-api-entry-<hash>            1.2.0: one reencrypt Route per granted shared-host
                                          prefix and per internal host; 1.3.0: and per
                                          automatic internal host of a served API
    ConfigMap mto-api-gateway-status.<request>   ok, or refused and why
  from the tenant's policy:
    RequestAuthentication mto-api-gateway-jwt    the token only from Authorization;
                                                 sets x-sub and x-roles from the token
                                                 (not with callerHeaders off, 1.4.0)
    EnvoyFilter mto-api-gateway-strip-headers    removes a caller's own x-sub and x-roles
    AuthorizationPolicy api.<api>                one ALLOW per API
    DestinationRule mto-api-backend-<hash>       1.5.0: per backend Service, for the gateway
                                                 only: closes an idle connection after
                                                 gateway.backendIdleTimeout
    Route mto-api-route-<hash>                   one passthrough Route per API host (entryPoint)
    ConfigMap mto-api-gateway-apis               the tenant's APIs, and the refused ones

a namespace of the tenant with a backend, e.g. team-a-dev
  TemplateInstance <api>                  the team's API
    HTTPRoute api.<api>                   to the tenant's gateway
    ConfigMap api.<api>                   ok with the URL and the rule, or refused and why
```

Service Mesh deploys the gateway's pods and Service as `mto-api-gateway-istio`
in the gateway namespace. The Service is `ClusterIP`. The pods count against
the tenant's quota.

**One gateway per tenant.** The oldest valid request in a tenant's namespaces
owns it. Every other request renders only its status ConfigMap, which names
the owner. A request is refused when its namespace belongs to no tenant that
may request a gateway, when its name is not a DNS label, or when this release
does not ship its version. A version the release ships but the platform took
out of `versions.allowed` keeps the gateway, and the ConfigMap
`mto-api-gateway-versions` tells the team to move. Admission refuses a new
request, or a change, with a version not in `versions.allowed`, and a request
that sets any parameter other than `version` and the five team settings.

**An API.** Its URL is `https://<api>.<tenant>.<baseDomain><path>`, or a host
the tenant has. From version `1.2.0`, it may also be on a shared host, with
its path under one of the tenant's prefixes there, and it may also answer on
one of the tenant's internal hosts (`internalHost`; with `host: "-"`, only
there). A caller needs a token from an issuer the API trusts, with
`azp` and the value `api.<tenant>.<api>` in the roles claim. Two APIs of a
tenant with the same name, or with overlapping paths on one host, are refused:
the oldest name wins; an overlap refuses both.

**The team can't change what it got.** Every platform value is a locked
parameter, the tenant comes from the platform's `tenantOf`, and the Templates
sync `strict`: Template Operator's admission webhook refuses an edit or delete
of anything they rendered.

## Install (platform)

```sh
helm upgrade --install mto-api-gateway charts/mto-extension-api-gateway-bootstrap \
  -n mto-api-gateways --create-namespace -f <values file> --wait
```

The values file sets at least `gateway.baseDomain`, one issuer in
`auth.issuers` and `auth.defaultIssuers`. See
[values.example.yaml](../hack/test-cluster/values.example.yaml).

## Request a gateway and an API (team)

See [requests.example.yaml](../hack/test-cluster/requests.example.yaml). Then
read `mto-api-gateway-status.<request>` and `api.<api>` in the same
namespaces.
The [team guide](../docs/team-guide.md) shows each step on a live cluster.

The gateway request may also set five team settings (ADR-0012). The parent
checks them on the tenant's owner request; the gateway uses the valid ones,
and `mto-api-gateway-apis` in the gateway's namespace lists the refused ones
with the reason (`refusedSettings`).

- `claimHeaders`: `claim=header,…`, at most 5. The gateway sets each header
  from the token's claim, and removes the caller's own copy.
- `correlationId`: `on` or `off`. With `on`, the gateway sets the platform's
  correlation header from its request id when the caller sent none.
- `accessLog`: a provider from `telemetry.accessLogProviders`, or `off`.
  From version `1.4.0`, with no value (or a refused one), the gateway uses
  `telemetry.defaultAccessLog`; `settings` then says
  `accessLog: envoy (platform default)`, with the provider's name. Below
  `1.4.0` there is no default.
- `traceHeaders`: `header,…`, at most 5, recorded on the gateway's traces.
  Only when the platform has tracing (`telemetry.tracing.enabled`).
- `callerHeaders`: `on` (default) or `off`. With `off`, the gateway sets
  neither `x-sub` nor `x-roles` from the token, and the `RequestAuthentication`
  keeps only the team's claim headers in `outputClaimToHeaders` (no such key
  when there is none). The header filter still removes the caller's copies of
  both names, in both spellings; both names stay reserved; the API rule still
  requires `azp`; the rate limit reads the roles from the token. `settings`
  then has the line `callerHeaders: off`. `off` needs version `1.4.0` or
  later; on an older version it is refused with `off needs version 1.4.0 or
  later of the gateway; it uses 1.3.0, so the gateway still sets the caller
  and roles headers` (the version in use in place of 1.3.0), and the headers
  stay on. Any other value is refused: `"<value>" is not on or off`.

The platform may grant a tenant path prefixes on a shared host
(`gateway.sharedHosts`) and internal hosts on the cluster router's domain
(`gateway.internalHosts`, ADR-0009). They need version `1.2.0` or later on
the gateway request. The gateway then gets the listener `entry`, with no
host name: the router's reencrypted connection carries no TLS server name.
Its certificate is the Secret `mto-api-gateway-entry-tls`, which OpenShift's
service CA makes for the gateway's Service `mto-api-gateway-istio`. The
router reaches the gateway through one reencrypt `Route`
`mto-api-entry-<hash>` per granted prefix and per internal host.
`mto-api-gateway-status.<request>` lists them (`sharedHosts`,
`internalHosts`). The `api` request then may set:

- `host`: a shared host, with `path` under one of the tenant's prefixes
  there (equal to it, or the prefix and `/`). The router sends only those
  paths to the tenant's gateway; another tenant's paths go to its own.
- `internalHost`: one of the tenant's internal hosts. The API also answers
  there, on the same path, and `api.<api>` gives `internalUrl`. With
  `host: "-"`, the API answers only on its internal host. An internal host
  named in `host` is refused: name it in `internalHost`.

A tenant that moves back below `1.2.0` loses the `entry` listener and its
`Route`s, and its APIs that use these hosts are refused. A tenant below
`1.2.0` with grants is listed under `<tenant>.entry` in the skipped-tenants
ConfigMap; a refused grant is listed under `<tenant>.paths` or
`<tenant>.internalHosts`, with the reason.

With `gateway.automaticInternalHosts: true` (story G.35), each API of a
tenant on version `1.3.0` or later also gets the internal host
`<api>-<namespace>.<internalDomain>`, with no grant, and its own reencrypt
`Route`; with `host: "-"`, the API answers only there. The API answers on
its hosts in this order: its `host` (none with `host: "-"`), its
`internalHost`, its automatic host. `api.<api>` gives `url`, the first,
`internalUrl`, the second, when there is one, and `automaticUrl`, the
automatic host, each with the API's path. The parent refuses an automatic
host, for
that API only, when `<api>-<namespace>` is over 63 characters, when it is a
granted internal host or a shared host, or when it overlaps an extra host
name. Of two APIs with one host, the older keeps it and the newer is
refused. The reason is in `<tenant>.internalHosts`, with the names, and in
`api.<api>` (`internalHostNote`), with no other tenant's names. A tenant
below `1.3.0` with an API gets none, and a line under
`<tenant>.automaticInternalHosts`. The install fails when `internalDomain`
is `baseDomain` or under it. With the value off, `1.3.0` renders as `1.2.0`,
but the version label.

An API's backend can be outside the cluster (ADR-0014). The `api` request
sets `externalHost` instead of `service`, with `port`, and optionally:

- `tls`: `SIMPLE` (the default: the host's certificate is checked), `MUTUAL`
  (the gateway also shows a client certificate) or `DISABLE` (plain HTTP).
- `tlsSni`: the name the gateway sends in TLS; default `externalHost`.
- `tlsSecret`: a Secret in the gateway's namespace. For `SIMPLE`, with
  `ca.crt` when the host's CA is not a public one. For `MUTUAL`, required,
  with `tls.crt`, `tls.key` and `ca.crt`.

The host gets the headers set from the token, never the token. For `MUTUAL`,
the team must also let the gateway read Secrets in its namespace, or istiod
does not give the gateway its client key:

```sh
oc create role gateway-reads-secrets -n <gateway namespace> --verb=list --resource=secrets
oc create rolebinding gateway-reads-secrets -n <gateway namespace> --role=gateway-reads-secrets \
  --serviceaccount=<gateway namespace>:mto-api-gateway-istio
```

An API has a rate limit when the platform turns it on (`rateLimit.enabled`,
ADR-0004). Each caller (the token's `azp`) has a counter per API and tier; its
tier is its highest tier role for the API (`api.<tenant>.<api>.<tier>`), or
the last tier when it has none. The `api` request may set `rateLimit: "off"`,
unless its tenant is in `rateLimit.lockedTenants`. `api.<api>` says
`rateLimit: on` or `off` with the reason.

The rate limit needs a Redis that the platform runs: the chart deploys the
rate limit service (Envoy's), not Redis. The gateway pods must see the
service: with `PILOT_FILTER_GATEWAY_CLUSTER_CONFIG` on in the mesh, a gateway
only knows the services its routes use, so calls are never limited (or, with
`failureModeAllow: false`, refused); keep it off. Only the tenant gateways
may call the service: each tenant's policy allows its own gateway's identity,
`mto-api-gateway-ratelimit-<tenant>` in the release namespace. Until story
G.8, a tenant owner can run a pod as that identity in the gateway's
namespace (docs/test-cluster.md, known limits).

An API's backend is locked to its tenant's gateway (ADR-0007). The tenant's
policy renders, in the Service's namespace, a waypoint
`mto-api-gateway-waypoint` and a `DENY` `mto-api-gateway-lock-<service>` on
the Service: every caller but the gateway is refused, except on the open
paths (`backendLock.publicPaths`). The backend's namespace needs the labels
`istio.io/dataplane-mode: ambient` and
`istio.io/use-waypoint: mto-api-gateway-waypoint` (or its
`backendLock.existingWaypoints` entry); the platform sets them through the
`Tenant`, as the extension never labels namespaces. Without them, the API is
not served. The `api` request may set `backendLock: "off"`, unless its
tenant is in `backendLock.lockedTenants`; its backend must then check the
caller itself. A request the platform refused keeps the lock of its Service.
`api.<api>` says `backendLock: on` or `off`, with the reason when the
platform refused `off`.

`mto-api-gateway-apis`, in the gateway's namespace, lists every API that
serves (`apis`) and every API that does not, with the reason (`refused`). It
also lists:

- `notApis`: routes on the tenant's gateway that no `api` request made. No API
  rule allows them, so they serve nothing. When such a route is on an API's
  host and path, it could get that API's calls, so the API is not served
  until the route goes or moves (it is in `refused`). A route with no host
  names is on every host of the gateway. A route that an `api` request made
  is never in this list, also in the short time before the platform checks
  a new request.
- `invalid`: APIs whose Service is missing or lacks the port. Their calls
  fail until it is fixed. An API whose Service is an `ExternalName` Service is
  not served: use `externalHost`.
- `unattached`: APIs whose route the gateway did not accept, or whose
  references do not resolve, with Istio's reason.
- `outsideMesh`: APIs in a namespace that the mesh ignores
  (`istio.discoverySelectors`), and, with the backend lock on, APIs in a
  namespace whose labels don't make the lock work (not ambient, or no
  `istio.io/use-waypoint` that names the expected waypoint). They are not
  served.
- `lockBypass`: APIs whose Service carries `istio.io/use-waypoint`,
  `istio.io/use-waypoint-namespace` or `gateway.istio.io/managed`, so its
  calls may skip the lock, or is
  headless (`clusterIP: None`), so its calls go to the pods' addresses and
  skip the waypoint. They are not served until the label goes or the API uses
  a Service with a cluster IP.
- `lockNotReady`: locked Services that Istio has not bound to their waypoint
  yet, for example while a new waypoint starts. Calls to them skip the lock
  until it is ready. Their APIs are served; the line goes by itself. A
  waypoint that is down (no ready pod) is not listed: other pods' calls then
  fail. `monitoring.waypointAlert` alerts on it.
- `idleWaypoints`: namespaces whose label still names the waypoint, though no
  locked API is left there. The waypoint stays until the platform moves the
  label.
- `unlocked`: APIs whose team turned the backend lock off, and refused `off`
  settings with the reason.

## Values

| Value | Default | Meaning |
|---|---|---|
| `gateway.baseDomain` | `""` | **Required.** Each tenant's gateway serves `*.<tenant>.<baseDomain>`. |
| `gateway.port` | `443` | Listener port. |
| `gateway.extraHostnames` | `{}` | Extra host names per tenant, `{team-a: [api.team-a.example.org]}`; each gets its own listener. One that overlaps another tenant's, a shared host or an internal host is refused. |
| `gateway.sharedHosts` | `[]` | OpenShift. Hosts that several tenants share, split by path: `[{host: front.example.com, paths: {team-a: [/orders], team-b: [/billing]}}]`. Each prefix gets a reencrypt Route to its tenant's gateway (version `1.2.0` or later). Refused, and listed under `<tenant>.paths`: a host that is not a host name, inside `baseDomain`, listed twice, also an internal host, or overlapping an extra host name; a prefix that is not a path prefix; two tenants' prefixes where one equals, or is a segment prefix of, the other (both). |
| `gateway.internalDomain` | `""` | OpenShift. The cluster router's domain, for internal hosts. Empty: every internal host is refused. |
| `gateway.internalHosts` | `{}` | OpenShift. Internal hosts per tenant, `{team-a: [orders-team-a.apps.cluster.example.com]}`, each one DNS label under `internalDomain`, so the router's wildcard certificate covers it. Each gets a reencrypt Route with no path to its tenant's gateway (version `1.2.0` or later). Refused, and listed under `<tenant>.internalHosts`: one not one label under the domain, inside `baseDomain`, granted to two tenants (for both), also a shared host, or overlapping an extra host name. |
| `gateway.automaticInternalHosts` | `false` | OpenShift. Each API of a tenant on version `1.3.0` or later gets the internal host `<api>-<namespace>.<internalDomain>`, with no grant, and a reencrypt Route to its tenant's gateway; `api.<api>` gives it as `automaticUrl`. Needs `internalDomain`, outside `baseDomain`. Refused, and listed under `<tenant>.internalHosts`: a label over 63 characters, a granted internal host, a shared host, a host that overlaps an extra host name, or a host an older API has. Adds the admission policy `mto-api-gateway-auto-hosts`, which keeps the host of every API, a refused one's too. |
| `gateway.backendIdleTimeout` | `4s` | Version `1.5.0` or later: the gateway closes a connection to a backend that has been idle this long, before the backend closes it, so a call never meets the backend's close (a `503`). Keep it shorter than every backend's keep-alive timeout (5 s in Node.js, uvicorn, Apache and go-httpbin). Whole seconds; `""` turns it off. A `DestinationRule` `mto-api-backend-<hash>` per backend Service, in the gateway's namespace, for the gateway only: for the gateway's calls it replaces a team's own `DestinationRule` for that Service. An external backend's `api.<api>.external` gets the same. |
| `gateway.autoscaling` | 3 to 5 replicas at 80 % CPU | Applied by Service Mesh to the gateway Deployment. `minReplicas` is at least 2. |
| `gateway.podDisruptionBudget.minAvailable` | `1` | Must be below `minReplicas`, so a node drain can evict a gateway pod. |
| `gateway.tls.certManager.issuerRef` | `ClusterIssuer`, no name | With a name, cert-manager issues one Certificate per listener. Without one, provide the Secrets `mto-api-gateway-tls` and `mto-api-gateway-tls-extra-<n>` (`<n>`: the host's place in `gateway.extraHostnames.<tenant>`, from 1). |
| `versions.allowed` | `[]` | The versions a team may request. Empty: every version the release ships (1.0.0, 1.1.0, 1.2.0, 1.3.0, 1.4.0 and 1.5.0). The preflight refuses an install that removes a version a request still names. |
| `preflight.enabled` / `.image` / `.runAsUser` | `true` / the cluster's `cli` image / empty | A hook `Job` before every install, upgrade and rollback (an Argo CD `PreSync` hook): it fails when a gateway request names a version this install does not allow, and names the tenant. The image needs `sh` and `kubectl`. `runAsUser` only for an image that runs as root outside OpenShift. |
| `gateway.meshRevision.default` / `.tenants` | empty | The Istio revision of each tenant's gateway (the label `istio.io/rev`), to move the mesh one tenant at a time. Empty: the mesh's default revision. |
| `istio.rootNamespace` | `istio-system` | Where the token floor and the default deny go. |
| `istio.trustDomain` | `cluster.local` | The mesh's trust domain, in the gateway's identity that the backend lock lets through. |
| `istio.discoverySelectors` | `[]` | The mesh's discovery selectors, as `matchLabels` maps, when the mesh sets them. An API in a namespace that matches none is listed in `outsideMesh`. Empty: every namespace is in the mesh. |
| `monitoring.podMonitor` | on, `30s` | A `PodMonitor` per tenant gateway, for the gateway pods' metrics. Needs the `monitoring.coreos.com/v1` API; set `enabled: false` without it. |
| `monitoring.waypointAlert` | off, `5m`, `warning` | A `PrometheusRule` `mto-api-gateway-waypoints`: the alert `MtoApiGatewayWaypointDown` when a namespace's waypoint has no ready pod, so other pods' calls to its Services fail. It reads kube-state-metrics for every tenant namespace; `labels` lets your Prometheus select it. On OpenShift's user workload monitoring, exempt the release namespace from the namespace limit on queries (`namespacesWithoutLabelEnforcement`), or the alert never fires. Not tested on OpenShift yet. |
| `auth.issuers` | `{}` | **Required.** Every token issuer, by name: `url` (the exact `iss`, `https://`), `audiences`, and optionally `jwksUri` or `jwks`, and `tenant` (only that tenant may use it). One per Keycloak realm. |
| `auth.defaultIssuers` / `auth.tenantIssuers` | `[]` / `{}` | The issuers a tenant's APIs trust by default; per tenant, instead of the defaults. |
| `auth.claims` | `allowed_apis`, `azp` | The roles claim and the caller claim. |
| `auth.headers` | `x-sub`, `x-roles` | The headers the gateway sets from those claims. |
| `headers.refusedTargets` | `authorization`, `host`, `cookie`, `x-request-id`, `x-forwarded-*`, `x-envoy-*`, tracing headers and more | Header names a team may never map a claim to or record on its traces. A name ending in `*` is a prefix. Must keep `authorization`, `host`, `cookie` and `x-request-id`. |
| `headers.removed` | `[]` | More header names the gateway removes from every caller, for example one a team stopped mapping while its backend still trusts it. |
| `correlationId.header` | `x-correlation-id` | The header a team's `correlationId: on` sets. |
| `telemetry.accessLogProviders` | `[]` | The access log providers a team may choose; each an extension provider of the mesh. Empty: no access logs. |
| `telemetry.defaultAccessLog` | `""` | A provider of `telemetry.accessLogProviders`: the access log of a gateway on version `1.4.0` or later whose request sets no `accessLog`, or a refused one. A team's `accessLog: "off"` turns it off. Empty: no default. The install fails when it is set and not in the list (`telemetry.defaultAccessLog <name> is not in telemetry.accessLogProviders [...]`). The default log renders the gateway's `Telemetry`, so with `telemetry.tracing.enabled` that gateway also gets the sampling rate, as one telemetry switch does in today's per-API charts; `off` removes both, unless the team's `traceHeaders` keep the `Telemetry`. |
| `telemetry.tracing` | off, 100 % | `enabled`: the mesh has a tracing provider, so teams may set `traceHeaders`. `samplingPercentage`: the share of requests a gateway with telemetry traces. |
| `api.rulePrefix` | `api` | The first part of `api.<tenant>.<api>`. |
| `api.clusterDomain` | `cluster.local` | The cluster's DNS domain. An API's `externalHost` may not be in it. |
| `rateLimit.enabled` | `false` | `true` deploys the rate limit service in the release namespace and the rate limit filter on every tenant gateway. Needs `rateLimit.redis`. |
| `rateLimit.tiers` | gold 100, silver 50, bronze 10 per second | Highest first: `name`, `requestsPerUnit`, `unit` (`second`, `minute`, `hour`, `day`). The last tier is for callers with no tier role, or one not listed. |
| `rateLimit.failureModeAllow` | `true` | The service down or slow: `true` lets the call through; `false` refuses it with 500. |
| `rateLimit.timeout` | `0.25s` | How long a gateway waits for the service. |
| `rateLimit.unlimitedTenants` / `.unlimitedApis` | `[]` | No limit for these tenants, or these APIs (`<tenant>.<api>`). |
| `rateLimit.lockedTenants` | `[]` | Tenants whose APIs may not turn their limit off. |
| `rateLimit.service` | 3 to 8 pods at 70 % CPU, at least 2 available, the image by digest | The rate limit service. A small cluster may run 1 pod (`autoscaling.enabled: false`, `replicas: 1`); no disruption budget then. |
| `rateLimit.redis` | `sentinel`, master set `mymaster`, no address | `type: sentinel` with `sentinel.masterSet` and `sentinel.addresses`, or `type: single` with `address` (`host:port`); `tls`; `passwordSecret` and `passwordKey` (`redis-password`): a Secret in the release namespace. Change `passwordRevision` after a password change: the service restarts and reads it again. |
| `backendLock.publicPaths` | `/metrics`, `/health`, `/health/live`, `/health/ready`, `/healthz` | Paths on a locked backend that any caller may use. Exact paths, never a pattern; empty: none. |
| `backendLock.waypoint` | 3 to 5 pods at 80 % CPU, at least 1 available | Each backend namespace's waypoint. `minReplicas` is at least 2; `minAvailable` must be below it. |
| `backendLock.existingWaypoints` | `{}` | Per namespace, a waypoint it already uses: `<waypoint>` or `<namespace>/<waypoint>`. The extension makes no waypoint there. |
| `backendLock.lockedTenants` | `[]` | Tenants whose APIs may not turn the backend lock off. |
| `backendLock.strictMtlsTenants` | `[]` | Tenants whose locked backends also get STRICT mTLS (`PeerAuthentication`): callers outside the mesh are refused on every path, scrapers outside the mesh too. A Service with no selector then can't be locked, and its API is not served. |
| `migration.legacyRoles` | `{}` | Per API `<tenant>.<api>`: an old role name; the API also accepts `<old>-<tier>`. |
| `migration.oldGateways` | `{}` | Per backend Service `<namespace>/<service>`: the principals (`<istio.trustDomain>/ns/<namespace>/sa/<service account>`) of the old gateways that its lock also lets pass during a move. |
| `entryPoint.passthroughRoutes` / `.targetPort` | `false` / `443` | OpenShift: one passthrough Route per API host that a listener with a host name serves (not for a shared or internal host). `targetPort`: the gateway Service's port every Route sends to, the reencrypt Routes of shared and internal hosts too. |
| `tenants.mode` / `tenants.list` | `all` / `[]` | `list` lets only the listed tenants request a gateway. The other tenants then keep their own gateways, routes, filters, policies and workloads; admission still refuses them what may act as, or on, a listed tenant's gateway (G.32). |
| `tenantLabelKey` | `stakater.com/tenant` | The Multi-Tenant Operator's namespace label. |
| `templateOperator.serviceAccountName` / `.namespace` | `template-operator-template-operator-v2` / `stakater-template-operator` | The identity the chart grants RBAC to, and the only one admission lets create the extension's objects. |
| `teamAccess.templateInstances` | `false` | `true` adds a ClusterRole for `TemplateInstance`s, aggregated into `admin` and `edit`, so tenant owners and editors can make requests. It applies in every project, and to every Template that allows the namespace, not only this extension's. Turn it on only when that is acceptable, or grant the right in another way. |
| `admission.meshControlPlaneNamespace` | `istio-system` | The mesh's control plane: its service accounts pass the tenant policies on kinds, policies and workloads (not exec or tokens). |
| `admission.workloadControllers` | the Kubernetes and OpenShift controllers that make pods from workloads | They pass the tenant workloads policy, as they make pods from workloads it already checked. |
| `admission.virtualServiceGateways` | `[]` | The gateways outside tenant namespaces a team's `VirtualService` may bind to, `<namespace>/<name>` or `<namespace>/*`. Empty: only the mesh. A listed gateway lets every team publish any Service of the cluster through it, past the backend locks. List one only if the platform accepts that. |
| `admission.ingressClasses` | `["istio"]` | The Ingress classes the mesh's ingress serves: a team's `Ingress` of such a class is refused. Needs the mesh's `ingressControllerMode` `STRICT` (Istio's default) or `OFF`. |
| `admission.extraGatewayPodLabelKeys` | `[]` | Label keys the cluster puts on every pod: a policy that selects pods only by these and the gateway pods' own keys is refused. |
| `templateSync.mode` | `revert` | The parent's sync mode: `revert` or `strict`; never `off`. The team-facing Templates are always `strict`. |

## Trust boundary

- **The `stakater.com/tenant` label on a namespace decides its tenant**: which
  tenant's gateway a request in it gets, and which gateway its routes can
  attach to. Only the Multi-Tenant Operator and cluster admins may set it.
- **Template Operator writes gateways, routes, policies, telemetry and Routes
  in tenant namespaces** (a cluster-wide grant, as tenant namespaces come and go). Its
  admission webhook must be running: without it, `strict` can't refuse a
  team's edit.
- **Admission.** Twelve `ValidatingAdmissionPolicy`s, thirteen with
  `tenants.mode: list`, and one more with `gateway.automaticInternalHosts`. The chart refuses to
  install when the cluster has no `ValidatingAdmissionPolicy` API
  (`admission.required`). Six guard the extension's own objects:
    - `mto-api-gateway-requests` refuses a request with `valueFrom`, a
      parameter its Template does not offer, an empty value or one over 4096
      characters, a name that is not a DNS label (an API name: at most 46
      characters), or a version not in `versions.allowed`. It checks a request when it is
      made or its spec changes, so Template Operator can always remove its
      finalizer.
    - `mto-api-gateway-request-finalizer` lets only Template Operator (or a
      user with the `templateinstances/finalizers` right) remove its finalizer
      from a request. Without it, a deleted request leaves its objects
      behind, and nothing guards them any more.
    - `mto-api-gateway-no-adoption` refuses taking over an object the
      extension did not render, and lets only Template Operator add, change
      or remove the label `api-gateway.stakater.com/managed`.
    - `mto-api-gateway-rendered-only` lets only Template Operator create an
      object with the label `api-gateway.stakater.com/managed`, so no one can
      make one in advance for it to take over. Services are not checked: Service
      Mesh creates the gateway's Service with the label.
    - `mto-api-gateway-reserved-names` lets only Template Operator create,
      in a tenant namespace, an object whose name starts with `mto-api-`, or a
      ConfigMap, route, AuthorizationPolicy, ServiceEntry or DestinationRule
      named `api.<api>` or `api.<api>.external`. An object made in advance
      without the label is never taken over, so it would stay in the
      extension's place (for example an infrastructure ConfigMap that changes
      the gateway's Deployment). A cluster admin is refused too.
    - `mto-api-gateway-not-root` refuses Template Operator any write of the
      extension's Istio policy in the Istio root namespace, where a policy
      applies to the whole mesh. Other products that share Template Operator
      are not affected.

  Six guard the gateway (G.8, G.18), seven with `tenants.mode: list`
  (G.32), and one more, `auto-hosts`, with `gateway.automaticInternalHosts`
  (G.35). Five are in tenant namespaces, and the two Route ones are in every
  namespace. `other-tenants` is in the namespaces of the tenants not
  listed. With `tenants.mode: list`, `tenant-kinds` and `tenant-policies`
  check only the listed tenants' namespaces. `tenant-workloads` checks its
  pod label, annotation and waypoint rules only there. A gateway-name label
  `mto-api-*` stays refused in every tenant namespace. These policies
  refuse platform admins and a team's Argo CD too. These users pass:
    - Template Operator and the mesh's control plane pass `tenant-kinds`,
      `tenant-policies` and `tenant-workloads`.
    - Template Operator passes `other-tenants`. The mesh's control plane
      passes it too, but not its rules on the gateway's names and identity,
      its `Gateway` rule, and its rule on `internal.istio.io/*`
      annotations.
    - Template Operator and a user who may change admission bindings pass
      the Route ones. They also let through an update that keeps a `Route`'s
      host.
    - Kubernetes' controllers pass the workloads one.
    - Only a user who may change admission bindings passes the exec
      policy, and only a node's kubelet the token policy.

  The policies:
    - `mto-api-gateway-tenant-kinds`: Gateway API objects, `EnvoyFilter`s,
      Istio `Gateway`s, `extensions.istio.io` objects, and a `VirtualService`
      bound to a gateway other than the mesh and
      `admission.virtualServiceGateways`, or that names a Service `mto-api-*`
      (by name or a wildcard host); an `Ingress` of a class in
      `admission.ingressClasses` (istiod would serve it past the lock).
    - `mto-api-gateway-other-tenants` (`tenants.mode: list` only). In the
      namespaces of the tenants not listed, it refuses:
        - an Istio `Gateway` whose selector may match a listed tenant's
          gateway or waypoint pods (only their label keys, and a gateway
          name, canonical name, class and tenant that may be theirs);
        - a `VirtualService` bound to a gateway `mto-api-*`;
        - a `VirtualService` for the mesh or a `ServiceEntry` with a host
          that names a Service `mto-api-*`, is `*`, or is a wildcard that
          matches the Services of other namespaces. Istio matches a
          wildcard by suffix. `*.<its namespace>.svc.<cluster domain>`
          passes, but not in a namespace `svc`, `pod` or named as a label
          of the cluster domain. A `VirtualService` exported only to its
          own namespace or to none passes too;
        - a `ServiceEntry` with a host under the cluster domain, but for
          its own namespace's Services, or with a short form of such a
          host. A short form ends with `.svc`, `.svc.cluster`, `.pod` or
          `.pod.cluster`, or has a dot and a last label that may be a
          listed tenant's namespace. ztunnel answers a `ServiceEntry`'s
          hosts in every ambient pod's DNS, whatever its `exportTo`, and
          tries these names first;
        - a `ServiceEntry` exported by name to a namespace that may be a
          listed tenant's. istiod puts it with that namespace's own
          `ServiceEntry` objects, and the oldest takes the host there. With
          `*` or `~` in `exportTo`, istiod ignores the names, so it passes;
        - a Gateway API route whose parent is a Service `mto-api-*`.
          istiod makes a `VirtualService` for the mesh from it;
        - an Istio `Gateway`, `VirtualService` or `ServiceEntry` that gets
          an annotation `internal.istio.io/*`, also from the mesh's control
          plane. These are istiod's own: with them an Istio `Gateway` skips
          its selector.

      The rules compare hosts in lower case, as istiod does. The mesh's
      control plane may not create a `Deployment`, `Service` or
      `ServiceAccount` named `mto-api-*` there. It may not make or change a
      `Deployment` so that its pods newly run as a service account
      `mto-api-*` or carry a gateway-name label `mto-api-*`. istiod makes
      them for a team's own `Gateway` that asks for these names
      (`gateway.istio.io/service-account`,
      `gateway.istio.io/name-override`, or its parameters). A `Gateway`
      that asks for them by its name or these annotations is refused at
      once, as it would never run. istiod names the objects of a managed
      `Gateway` `<name>-<class>`, so a `Gateway` `mto-api` of class `istio`
      is refused. The classes `istio-waypoint`, `istio-east-west` and
      `istio-agentgateway` keep `<name>`. An unmanaged `Gateway` gets no
      objects, so it passes: it has more than one address, or one address
      that is not of type `IPAddress`. (Read in the Istio 1.30.8 source;
      not measured.)
    - `mto-api-gateway-tenant-policies`: an `AuthorizationPolicy`,
      `RequestAuthentication`, `Telemetry` or `ProxyConfig` that reaches the
      gateway pods, or targets a Service `mto-api-*`; in a tenant of `backendLock.strictMtlsTenants`, a
      `PeerAuthentication` with a selector that is not `STRICT`.
    - `mto-api-gateway-tenant-workloads` refuses:
        - a pod or workload with a service account `mto-api-*`;
        - the pod labels and annotations that take a pod out of the ambient
          mesh;
        - the waypoint labels (`gateway.istio.io/managed` too, and
          `istio.io/ingress-use-waypoint` other than `true`);
        - the gateway-name labels. With `tenants.mode: list`, a tenant that
          is not listed may use them, but not with a value `mto-api-*`;
        - a Service named `mto-api-*`, a new Deployment of that name, or the
          removal of their label `gateway.istio.io/managed`;
        - the waypoint scaled to 0 or paused.

      The controllers in `admission.workloadControllers` pass.
    - `mto-api-gateway-tenant-exec`: exec, attach, port-forward and debug
      containers on a gateway pod, unless the user may change admission
      bindings.
    - `mto-api-gateway-tenant-tokens`: a token for a service account
      `mto-api-*`, except a node's own.
    - `mto-api-gateway-tenant-routes` (in every namespace, not only the
      tenants'; a user who may update admission policy bindings passes): a
      `Route` or an `Ingress` for a host the extension serves: a host of a tenant gateway (two labels or more
      under `baseDomain`), an extra host name (wildcards included), a shared
      host (any path) or an internal host; a wildcard `Route` whose domain
      covers one; a `Route` with no host whose generated host may be one
      (its label is the first label of such a host, or, with
      `gateway.internalDomain`, the host it gets there is one), or whose
      generated label has a dot (its subdomain, or a name with a dot); a
      wildcard `Route` with no host. With `tenants.mode: list`, it refuses
      only the listed tenants' gateway hosts under `baseDomain`, and a
      `Route` with no host and a dotted label only when the label holds a
      listed tenant's name after its first part, or when a wildcard extra
      host name is listed. The granted hosts stay refused. An
      update that keeps a `Route`'s host, path, subdomain and wildcard
      policy, or an `Ingress`'s rules, passes, so an existing `Route` keeps
      working until it is deleted; a change to the spec of the extension's
      own `Route`s does not. OpenShift serves `Route`s from its own API
      server: on a version that does not apply admission policies there, this
      policy stops only `Ingress`es. Check it on a test cluster first: a
      tenant user's `Route` for a granted host must be refused
      (`../docs/test-cluster.md`, known limits).
    - `mto-api-gateway-auto-hosts` (only with
      `gateway.automaticInternalHosts`; in every namespace): a `Route` or an
      `Ingress` for an automatic internal host, a wildcard on
      `internalDomain` while an API has one, and a `Route` with no host whose
      generated host there is one. It reads the hosts from the ConfigMap
      `mto-api-gateway-auto-hosts`, which the parent keeps: the host of
      every API on `1.3.0` or later, a refused one's too, so no one takes a
      host while its API lives. With no ConfigMap yet, it refuses nothing.
      The same users and updates pass as for `tenant-routes`.
- **Values from a team are text.** A refusal reason quotes the team's value
  and cuts it at 80 characters; the status ConfigMaps hold it as quoted text,
  never as YAML of its own. A value read with `valueFrom` is never quoted:
  the parent refuses such a request first.

## Testing

`make charts` runs the Go tests of `hack/` and `hack/chart-render-tests.sh`.
The render tests render the whole chain as
Template Operator does, from the real objects: the bootstrap chart, the parent,
every fixture request, every fixture API and every tenant's policy, with
`hack/render` (Template Operator's engine and parameter merge). Then it runs
33 checks: structure, parameters, sync modes, golden, emission, requests,
trust, listeners, extra host names, Envoy filters, namespaces, certificates,
schema, RBAC coverage, CRD validation, APIs, token check, API rules, root
policies, Routes, admission, team settings, external backends, rate limit,
the tenant's routes, the backend lock, reserved names, alerts, versions, the
preflight, the entry point, the tenant scope (G.32) and the automatic
internal hosts (G.35). The golden holds the bootstrap's own objects
(but RBAC, the gotemplates and the preflight hook) and every render. After an intended change,
review the render, then run `make golden`. Some checks don't use the golden,
so `make golden` can't hide a change there:

- RBAC: every rule and binding is listed in the test.
- Admission: `hack/vap-eval` runs every case of
  `hack/render-fixtures/admission-cases.yaml` on the rendered policies, with
  the API server's own CEL code, and the cases of
  `hack/render-fixtures/entry-admission-cases.yaml` on the chart rendered
  with shared and internal hosts, and the cases of
  `hack/render-fixtures/autohosts-admission-cases.yaml` on the chart
  rendered with automatic internal hosts, with the parent's ConfigMap
  `mto-api-gateway-auto-hosts` as the policy's parameter.
- Versions: each 1.0.0 object must equal its copy in
  `hack/render-fixtures/golden-1.0.0.yaml`, which `make golden` never
  changes. With grants, a tenant on 1.0.0 renders as without them, and 1.2.0
  with no grant renders as 1.1.0, but the version. 1.3.0 with
  `gateway.automaticInternalHosts` off renders as 1.2.0, but the version.
  1.4.0 with no `callerHeaders: "off"` and no `telemetry.defaultAccessLog`
  renders as 1.3.0, but the version. 1.5.0 with no
  `gateway.backendIdleTimeout` renders as 1.4.0, but the version.
- Preflight: the hook's query runs on crafted requests (`hack/gotpl`, as
  kubectl runs it), and its script runs with the Job's own settings against
  a stub `kubectl`.
- Tenant scope (G.32): `hack/vap-eval` runs the cases of
  `hack/render-fixtures/scope*-admission-cases.yaml` on the chart rendered
  with `tenants.mode: list`. `hack/test-cluster/tenant-precheck.sh` runs
  with a fake `oc` on `hack/render-fixtures/precheck/`.
