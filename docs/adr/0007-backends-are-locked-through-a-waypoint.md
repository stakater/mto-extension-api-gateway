# ADR-0007: A backend is locked to its tenant gateway through a waypoint; its team can turn the lock off

- **Status:** Proposed
- **Date:** 2026-11-16 (rewritten on 2026-11-25; the first version locked the
  backend pod at L4 with no waypoint, see Alternatives; STRICT mTLS per tenant,
  existing waypoints, the waypoint's lifecycle and the opt-out labels added on
  2026-11-26; object names, the lock of refused requests and the namespace
  checks made exact on 2026-12-05, when the lock was built; a missing
  waypoint, a waypoint with no ready pod and headless Services measured on
  2026-12-05; the old gateways' principals made exact on 2026-12-28, when
  story G.9 built them)

## Context

The gateway's checks mean nothing if a caller inside the cluster can call the
backend directly with its own `x-sub` and `x-roles` headers.

The per-API gateways we replace let each team choose, per API:

1. **A lock:** a waypoint in the backend's namespace (the namespace label
   `istio.io/use-waypoint`) and an L7 `ALLOW` on the backend Service: the
   health and metrics paths for anyone, every other path only for the
   gateway's identity. Ten of the twelve values files we studied use it.
1. **No lock,** for a backend in a shared namespace or outside the mesh; the
   backend must then check the caller itself. Two files use it.

In ambient mode an L7 rule needs a waypoint (M4). A waypoint sees traffic
addressed to the Service. Traffic to a pod's IP, and traffic from outside the
mesh, doesn't pass it (M21). The ingress gateway's own traffic skips the
destination waypoint by default (M4), so the lock never stands in the
gateway's way.

The first version of this ADR locked the pod itself, at L4, with no waypoint.
That also stops calls to a pod's IP, but it refuses monitoring and other
scrapers on the API's port, which work today. The per-API gateways serve
production, and an API must move with nothing broken (docs/migration.md).

## Decision

- **The lock follows today's pattern: a waypoint and an L7 rule.** For the
  backend Service of every API with the lock on, the tenant's child renders,
  in the Service's namespace:
    1. the waypoint `mto-api-gateway-waypoint` (class `istio-waypoint`), one per
       namespace, autoscaled with platform values (default 3 to 5 pods at
       80 % CPU, with a disruption budget of 1, through its own
       `parametersRef` ConfigMap `mto-api-gateway-waypoint-infra`, as today),
       with a `PodMonitor` for its metrics when the platform's monitoring is on
       (M23, as today). **Unless the namespace already uses another
       waypoint:** for a namespace in the platform value
       `backendLock.existingWaypoints` (`<namespace>: <waypoint>` or
       `<namespace>: <namespace>/<waypoint>` for a waypoint in another
       namespace, as today's `security.waypoint.create: false`), the extension
       renders no waypoint and no waypoint `PodMonitor` there; the lock is
       enforced by that waypoint;
    1. an `AuthorizationPolicy` `mto-api-gateway-lock-<service>` on the
       backend Service, enforced by the waypoint: **`DENY`** a request to any
       path but the open paths, from any identity but the tenant gateway's
       service account. This is today's behaviour; written as a `DENY`,
       another policy can't widen it. Several APIs on one Service share one
       policy; its annotation `api-gateway.stakater.com/apis` names them.
- **A request the platform refuses keeps its lock.** The lock follows the
  `api` requests, not only the APIs served: a request that the platform
  refuses (a bad value, a host it doesn't grant) keeps the lock of its
  Service, so a mistake in a request never opens a backend. The exception is
  a request whose refused value is read with `valueFrom`: the platform can't
  trust its Service name (ADR-0005).
- **Open paths are a platform value** (`backendLock.publicPaths`, default
  today's list: `/metrics`, `/health`, `/health/live`, `/health/ready`,
  `/healthz`), exact paths, never a pattern: `/actuator/*` would also open
  `/actuator/env`.
- **The backend's namespace must use a waypoint:** the label
  `istio.io/use-waypoint` (and `istio.io/use-waypoint-namespace` for a
  waypoint in another namespace), and must be in the ambient mesh (the label
  `istio.io/dataplane-mode: ambient`, and inside `istio.discoverySelectors`
  when the platform sets them), all set through the Multi-Tenant Operator
  `Tenant`. The extension doesn't label namespaces or Services. The status
  checks the label's value, not only that it exists: it must name
  `mto-api-gateway-waypoint` or the namespace's `existingWaypoints` entry.
  Otherwise the policy is not enforced, so the API fails closed: no
  allowed-API rule, and the tenant's status (`outsideMesh`) and the API's
  status say why. The status checks the label, not that the waypoint runs.
  Measured on Istio 1.30.8:
    - while the label names a waypoint that is missing or still starts, Istio
      sends the calls straight to the Service, past the lock: it fails open.
      The Service's condition `istio.io/WaypointBound` is `False` (reason
      `WaypointIsNotReady`), and the tenant's status lists the Service in
      `lockNotReady` until Istio binds it. The API is served all the same:
      holding it back would not stop the direct calls;
    - once bound, a waypoint with no ready pod fails closed: other pods' calls
      to the namespace's Services fail, while the gateway's calls still pass.
      The Service stays bound, so the status can't show it; the chart's
      optional alert does (`monitoring.waypointAlert`).

  **The label puts every Service
  of the namespace behind the waypoint**, not only the APIs' backends; the
  other Services pass it with no policy.
- **The waypoint stays while the namespace's label names it,** also when the
  namespace has no locked API left, so traffic to the namespace's other
  Services never meets a missing waypoint. The tenant's status reports such a
  waypoint, so the platform can move the label and let it go.
- **Tenants can't opt a Service or pod out of the waypoint:** admission
  refuses the labels `istio.io/use-waypoint` and
  `istio.io/use-waypoint-namespace` on a tenant's Service or pod (a value of
  `none` would skip the lock, also for a locked tenant; ADR-0008, story
  G.8). Until then, and as a second check, an API whose backend Service
  carries one of them is not served, and the tenant's status lists the
  Service (`lockBypass`). A headless Service (`clusterIP: None`) skips the
  waypoint too: its callers get the pods' addresses and call them directly
  (measured on Istio 1.30.8). An API on a headless Service is not served
  either, and the status lists it in `lockBypass`.
- **The team can turn the lock off** for its API with the `api` instance's
  `backendLock: "off"` (default `"on"`, ADR-0005), as today's
  `allowDirectBackendAccess`. The backend must then check the caller itself
  and must not take the headers as proof. The platform can stop this for a
  tenant (`backendLock.lockedTenants`); a refused `"off"` keeps the lock, and
  the API's status says why. The tenant's status lists every API without a
  lock.
- **Fail closed when the lock is on and can't work:** an `ExternalName` that
  the extension didn't render (ADR-0014), a namespace outside the mesh or
  without the right waypoint label, or, for a STRICT tenant, a Service with
  no selector (the `PeerAuthentication` needs the pods' labels) gets no
  allowed-API rule. The API's own status still says `ok`, because its
  request is valid; the tenant's status says why it doesn't serve. Named
  target ports are fine: the waypoint enforces the lock on the Service.
- **STRICT mTLS per tenant, a platform choice, off by default.** For a tenant
  in `backendLock.strictMtlsTenants`, the child also renders, for every
  locked backend Service, a `PeerAuthentication`
  `mto-api-gateway-lock-<service>` in the Service's namespace: the Service's
  pod selector, mode `STRICT`. Then a caller
  outside the mesh is refused on every path, the open paths included; kubelet
  probes and the gateway still pass (observed, M24). Today's chart has the
  same option (`backendPodLabels`), unused. The platform turns it on for a
  tenant whose scrapers are in the mesh, or that reads its backends' metrics
  another way. It is never rendered for a Service that no API locks.
- **During migration** the platform can add old gateways' identities to the
  lock of a backend Service (`migration.oldGateways`, keyed by
  `<namespace>/<service>`, a list of principals), so every gateway that calls
  that Service today passes while they run side by side; one Service can be
  called by several of today's gateways (docs/migration.md; story G.9).
  Each principal is `<istio.trustDomain>/ns/<namespace>/sa/<service
  account>`, never a pattern; the install fails on a principal of another
  trust domain, which would never match. The lock lets the tenant gateway
  pass first, then those old gateways; every other lock stays as it is. It
  is a platform value for every template version, and with `{}`, the
  default, no version renders differently (ADR-0015). It matters only where
  a gateway's calls pass the waypoint: an Istio ingress gateway's calls
  skip it unless the Service or its namespace has
  `istio.io/ingress-use-waypoint=true` (M4, measured on kind).
- The trust domain in the gateway's principal is a platform value
  (`istio.trustDomain`, default `cluster.local`).

## Consequences

- A call through the Service from a mesh workload that isn't the gateway gets
  `403` from the waypoint (observed on kind); the health and metrics paths stay open, as today.
- **Only mesh callers that use the Service pass the waypoint, as today.** A
  pod outside the mesh, calling the Service or a pod's IP, and a mesh pod
  calling a pod's IP, reach the backend directly and can set their own
  headers (observed on kind, M21). This is a known limit (design §12). For a
  tenant in `backendLock.strictMtlsTenants`, callers outside the mesh are
  refused too, and so is a scraper outside the mesh on the backend's
  `/metrics`. A mesh pod on the pod's IP still passes; an L4 lock on the pod
  (the first version of this ADR) would stop it, at the same cost to
  scrapers.
- Istio warns when the lock is created: a `DENY` with HTTP attributes "will
  deny all traffic to TCP ports under its scope". The waypoint handles a
  Service port as HTTP also with no port name, or a name other than `http`:
  the open paths stay open and the other paths get `403` (observed on kind).
  API backends are HTTP, so the warning doesn't apply to them.
- A `PeerAuthentication` applies to every pod that the Service selects. A
  Service whose selector also matches other pods makes them STRICT too.
- More pods than the first version: one waypoint per backend namespace with a
  locked API, as today.
- With the lock off, any caller in the cluster can skip the gateway for that
  API. The lock is per Service: when another API on the same Service keeps
  its lock, the Service stays locked. The tenant's status lists every API
  without a lock (`unlocked`), and the platform can lock the whole tenant
  (`backendLock.lockedTenants`).
- The lock trusts the gateway's service account. Admission must refuse
  pods that run as it in the gateway's namespace (ADR-0008, story G.8);
  until G.8, an owner of the tenant can run such a pod and pass the lock of
  the tenant's own backends.
- The lock lives in the tenant's child. When the tenant has no gateway (its
  request deleted or refused, or no valid issuer), the child goes, and the
  locks and waypoints go with it: the backends are open to callers in the
  cluster, as before the extension, while the APIs serve nothing. The
  namespaces' labels still name the waypoint; Istio then sends the calls
  straight to the Services, so the backends keep working (measured). A child
  that keeps only the locks for a tenant with API requests is a possible
  later story.
- Other internal callers of the API's paths are refused; naming them is story
  G.17. A backend outside the cluster has no lock (ADR-0014).

## Alternatives

- **An L4 `DENY` on the pod, enforced by ztunnel, with no waypoint (the first
  version).** Not chosen: it also refuses monitoring and scrapers on the API's
  port, which work today, so a production move could break them. It needs no
  waypoint pods and also stops calls to a pod's IP; it stays an option for
  backends whose metrics are on another port.
- **STRICT mTLS for every tenant.** Not chosen: a scraper outside the mesh
  could no longer read a backend's `/metrics`, so a production move could
  break monitoring.
- **STRICT mTLS as a team switch on the `api` instance** (as today's chart).
  Not chosen: it changes what the tenant's monitoring can reach, which is the
  platform's concern.
- **Today's `ALLOW` form.** Rejected: the same behaviour, but another `ALLOW`
  on the Service widens it.
- **No team switch.** Rejected: a backend in a shared namespace or outside
  the mesh couldn't move; two such APIs exist today.
- **A `NetworkPolicy` only.** Rejected: an L3 rule allows by pod and namespace
  labels, not by mTLS identity; kept as the platform's own layer.
