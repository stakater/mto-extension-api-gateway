# Migration runbook: from per-API gateways to tenant gateways

What each feature of today's charts becomes: [`parity.md`](parity.md).

How an API moves from its own gateway (one Helm release per API, the pattern
we replace) to its tenant's gateway, **with no change for its callers**. The
per-API gateways serve production, so every step can be undone and every API
moves on its own. Story G.9 rehearses this runbook on a lab; acceptance
scenarios AC-MIG-1 to AC-MIG-4 prove it.

Running example: tenant `team-a`, API `orders`, today on its own gateway with
the public path `/orders-v2/v1` on the shared front host `front.example.com`,
backend path `/orders/v1`, Service `orders` port 80, and caller roles named
`api-orders-consumer-<tier>`.

## The rules

1. **Callers change nothing:** the same address, path, token and answers.
1. **One API at a time, on the test cluster first,** then production.
1. **Old and new run side by side.** One change moves the API's path to the
   tenant gateway; one change moves it back.
1. **Nothing changes in the identity provider.** Today's tokens work on the
   tenant gateway through the platform's old-role mapping (ADR-0006).
1. **Measure before and after,** and move back when the numbers say so.

## What changes, and what doesn't

| Part | Changes? |
|---|---|
| Identity provider, realm chart, roles, callers' tokens | no |
| Callers: address, path, token | no |
| Callers' status codes | two change: a path or method that no API serves gets `403`, not `404`; a token of an issuer the gateway doesn't trust gets `401`, not `403` (design §4). Callers and end-to-end checks that test those codes are updated (step 3.e) |
| Callers' limits | no, except where today's tier lookup was wrong (step 3.c); counters start fresh at the move |
| Backend code | no: it gets the same `x-sub` and `x-roles` values, or none where today's chart did not forward them (`callerHeaders: "off"`, step 2) |
| Backend namespace | joins the mesh, if it isn't in it yet (section 2); its waypoint label moves to the new waypoint at clean-up (step 3.h) |
| Per-API gateway release | its backend lock turned off before the test (step 3.d); removed at the end (step 3.h) |
| Dashboards and alerts on the old gateway names | follow the new gateway's names |

## 1. Once per cluster (platform team)

1. **Install the bootstrap chart.** Template Operator v2 must be running.
1. **Set its values to match today's behaviour:**
    - `auth.issuers`: the identity provider that issues today's tokens, with
      `jwksUri` when its host is not reachable from the cluster;
      `auth.defaultIssuers` names it (ADR-0004).
    - `rateLimit.tiers`: the same rates as today's shared rate limit
      configuration (for example gold 100, silver 50, bronze 10 per second);
      the failure mode as today (`rateLimit.failureModeAllow: true`, fail
      open, the default).
    - `rateLimit.redis.*`: the platform's Redis. If it is today's Redis, which
      allows only today's rate limit service, add the new service's principal
      (`cluster.local/ns/mto-api-gateways/sa/ratelimit`) to its access policy
      first; today's service keeps working until the last API moves.
    - `gateway.sharedHosts`: the shared front host, with each tenant's path
      prefixes (ADR-0009). Grant a prefix that is **shorter** than the paths of
      today's per-API routes, and that the API's path is under segment by
      segment (ADR-0005), for example `/orders-v2` for `/orders-v2/v1`, not
      `/orders` (see step 3.f).
    - `migration.legacyRoles`: for each API that moves, its old role name,
      for example `team-a.orders: api-orders-consumer` (ADR-0006).
    - `migration.oldGateways`: for each backend Service of an API that
      moves, the principals of **every** old gateway that calls it today, so
      the new lock lets them all pass while they run side by side (ADR-0007).
      One Service can be called by several old gateways. The key is
      `<namespace>/<service>`; each principal is
      `<istio.trustDomain>/ns/<namespace>/sa/<service account>`, as today's
      lock names the old gateway, for example
      `team-a-dev/orders: [cluster.local/ns/team-a-dev/sa/orders-gateway-istio]`.
      Set it before step 3.a: the new lock comes with the `api` instance.
    - `backendLock.existingWaypoints`: each namespace that keeps today's
      waypoint (for example `api-waypoint`, or one in another namespace), so
      the extension renders no second one there (ADR-0007).
    - `backendLock.publicPaths`: the same open paths as today's
      `security.publicPaths` (default `/metrics`, `/health`, `/health/live`,
      `/health/ready`, `/healthz`).
    - `gateway.internalDomain` and `gateway.internalHosts`: the router's
      domain, and for each tenant the internal hosts of its APIs that callers
      use today (`<gateway>-<namespace>.<router domain>`) (ADR-0009). The
      shared hosts and the internal hosts need the tenant's gateway on
      version `1.2.0` or later (section 2). After the install, read the
      skipped-tenants ConfigMap: a refused grant is listed under
      `<tenant>.paths` or `<tenant>.internalHosts`, with the reason.
    - `rateLimit.service.*`, `monitoring.podMonitor.*`,
      `gateway.autoscaling.*` and `telemetry.tracing.samplingPercentage`: the
      defaults are today's values; change them only where today's differ (a
      small test cluster may run one rate limit pod).
    - Values whose defaults can't be today's, so set them here:
      `correlationId.header` (today's header name),
      `telemetry.accessLogProviders` (today's log providers),
      `telemetry.defaultAccessLog` (the provider that each API logs to today
      when its values set nothing; it must be in the list above),
      `telemetry.tracing.enabled: true` (today's gateways trace every
      request).
1. **Label the extension's namespace** `mto-api-gateways` with the mesh's
   discovery label and `istio.io/dataplane-mode: ambient` (design §10).
1. **Check the cluster:** OpenShift 4.20 or later and the Service Mesh and
   Template Operator floors (docs/support-matrix.md); Service Mesh upgrades
   pinned (`Manual` approval or a pinned version); istiod trusts the issuers'
   CA. The preflight checks most of this, and names what fails.
1. **Check the mesh and the router** (already so where gateways share a host
   today):
    - Istio's key reload interval is 3 minutes (design §10).
    - The router that serves the shared host has
      `routeAdmission.namespaceOwnership: InterNamespaceAllowed` (R2).
    - OpenShift applies the admission policy `mto-api-gateway-tenant-routes`
      to `Route`s: as a tenant user, create a `Route` for a granted host; it
      must be refused (docs/test-cluster.md, known limits). Until it is,
      grant shared hosts only to tenants that trust each other.

## 2. Once per tenant (the team, with the platform)

1. **Backend namespaces in the mesh, with a waypoint.** The tenant's backend
   namespaces carry the ambient mesh label and `istio.io/use-waypoint`, set
   through the Multi-Tenant Operator `Tenant` (M5, ADR-0007). Keep today's
   value (for example `api-waypoint`, and `istio.io/use-waypoint-namespace`
   for a waypoint in another namespace) during the move, and list the
   namespace in `backendLock.existingWaypoints`: the new lock is enforced by
   whichever waypoint the namespace uses. A backend in a shared
   namespace or outside the mesh moves with `backendLock: "off"`, as today's
   `allowDirectBackendAccess`.
1. **Request the tenant gateway:** one `TemplateInstance` of `api-gateway`,
   with parameters that repeat today's gateway settings (ADR-0012):

```yaml
apiVersion: templates.v2.stakater.com/v2alpha1
kind: TemplateInstance
metadata:
  name: api-gateway
  namespace: team-a-dev
spec:
  templateRef: { name: api-gateway, namespace: mto-api-gateways }
  parameters:
    - { name: version,       value: "1.4.0" }                # required; 1.2.0 or later for shared and internal hosts; 1.4.0 for callerHeaders and the default access log
    - { name: claimHeaders,  value: "client_id=x-client" }   # today's extra claim headers
    - { name: correlationId, value: "on" }                   # if today's gateway adds it
    - { name: accessLog,     value: json-default }           # today's log provider, from the platform list; with none, the platform's default (1.4.0)
    - { name: callerHeaders, value: "off" }                  # only if today's chart did not forward azp and allowed_apis (1.4.0)
```

Today, `auth.jwt.forwardClaims` (`azp` to `x-sub`, `allowed_apis` to
`x-roles`) is set per API. The gateway request holds one `callerHeaders`
for all APIs of the tenant. An API whose chart did not forward them moves with
its team's `callerHeaders: "off"` (version `1.4.0`): its backend then gets
neither header, as today. APIs of one tenant that need different choices wait
for a second gateway per tenant (G.12) or keep their old gateway.

Today each API writes an access log to a common provider when its values set
nothing. The platform sets `telemetry.defaultAccessLog` to that provider
(step 1), so a gateway on `1.4.0` keeps that log with no `accessLog`. Set
`accessLog` only where today's API uses another provider, or `"off"` where it
has no log.

1. **Check its status:** `mto-api-gateway-status.api-gateway` says `ok`, and the settings are
   listed as accepted in `mto-api-gateway-apis`.

## 3. For each API

An API that still accepts tokens from a retired issuer (today's legacy mode:
fixed keys and a list of client IDs) can't move: the tenant gateway doesn't
support that mode (ADR-0004). It moves after its callers use the identity
provider's tokens.

### 3.a Create the `api` instance from today's values

| Today's per-API values | `api` instance parameter |
|---|---|
| `gateway.hosts.external` (the shared host) | `host` |
| `gateway.hosts.external: ""` (an API with only an internal host) | `host: "-"` with `internalHost` |
| the internal host, when callers use it | `internalHost`: the old name, granted to the tenant |
| `gateway.pathPrefix` | `path` |
| `backend.internal.pathPrefix`, when different | `rewrite` |
| `backend.internal.service`, `.port` | `service`, `port` |
| `backend.external.host`, `.port`, `.pathPrefix` | `externalHost`, `port`, `rewrite` (ADR-0014) |
| `backend.external.tls.mode`, `.sni`, `.credentialName` | `tls`, `tlsSni`, `tlsSecret`; copy the Secret into the tenant gateway's namespace |
| `gateway.matches` (exact path and method) | `operations` |
| `rateLimit.enabled: false` | `rateLimit: "off"` |
| `security.allowGatewayAccessOnly: true` | `backendLock: "on"` (the default) |
| `security.allowDirectBackendAccess: true` | `backendLock: "off"` |
| `auth.jwt.host` and `realm`, when not the default issuer | `issuers` (the platform registers it first) |

```yaml
apiVersion: templates.v2.stakater.com/v2alpha1
kind: TemplateInstance
metadata: { name: orders, namespace: team-a-dev }    # the backend's namespace
spec:
  templateRef: { name: api, namespace: mto-api-gateways }
  parameters:
    - { name: host,    value: front.example.com }
    - { name: path,    value: /orders-v2/v1 }
    - { name: rewrite, value: /orders/v1 }
    - { name: service, value: orders }
    - { name: port,    value: "80" }
```

**One API on two public paths today** (two per-API gateways for one backend):
create one `api` instance per path, with two names, and map both to the same
old role name in `migration.legacyRoles`.

Check `api.orders` says `ok`, and `mto-api-gateway-apis` lists the API with no
conflict.

### 3.b Check the caller-facing details

| Check | How | If found |
|---|---|---|
| Tokens sent in the URL (`?access_token=`) | the old gateway's access log | the tenant gateway refuses them (M15): ask those callers to use the `Authorization` header first |
| Callers on the old internal host (`<gateway>-<namespace>.<router domain>`) | the router's access log | grant the old name to the tenant and set `internalHost`; it moves in step 3.f |
| Headers the backend reads | ask the API team | AC-MIG-3 compares them through both gateways |
| Callers that test for `404` on an unknown path, or `403` for another issuer's token | the API team and the end-to-end checks | the tenant gateway answers `403` and `401` there: update those checks |
| APIs that share a tenant but today use different claim headers or log formats | their values files | gateway settings are per tenant (design §12): agree on one set, or keep the old gateway (G.12) |
| An API with no token check today (`auth.enabled: false`) | its values file | it can't move as it is (design §12) |

### 3.c Check the tiers

Today's tier lookup put every caller on the lowest tier when the API name
has a hyphen (M11). The tenant gateway reads the tier by exact text, so those
callers get the tier their role names. **Before such an API moves, its owner
confirms the backend can take the higher rates.** If it can't, the API
waits.

Today's rule accepts any tier in a role name (`api-orders-consumer-*`). The
tenant gateway accepts only the tiers the platform defines (ADR-0006). A
caller whose role names another tier (for example `-platinum`) gets a
defined tier role first, or it is refused after the move.

### 3.d Hand over the backend lock

Today's lock is an `ALLOW` that lets only the old gateway through. While it
exists, Istio refuses every request that no `ALLOW` matches, so it would also
refuse the new gateway. Several old gateways can call one backend Service,
each with its own `ALLOW`. Both locks meet a gateway's calls only where they
pass the backend's waypoint: an Istio ingress gateway's calls skip it unless
the Service or its namespace has the label
`istio.io/ingress-use-waypoint=true` (M4, measured on kind; G.0 checks
Service Mesh). So:

1. Check that the new lock exists (`mto-api-gateway-lock-orders`) and lets every
   gateway that calls the Service pass (`migration.oldGateways` lists all of
   their principals for that Service).
1. Turn off the lock of **every** old release that calls that Service, in one
   change (`security.allowGatewayAccessOnly: false`,
   `security.allowDirectBackendAccess: true`), but keep the waypoint: the
   namespace still uses it.

From then on the new lock guards the backend for both gateways, with the same
open paths; there is no moment without a lock.

Once the `api` instance exists (step 3.a), and while the old gateway still
takes calls for the API, roll the bootstrap chart forward, never back to a
version from before `migration.oldGateways` (story G.9). That chart's lock
is a `DENY` for every caller but the tenant gateway, and Istio applies a
`DENY` before any `ALLOW` (M12). So the old gateway gets `403` wherever its
calls pass the waypoint, even with the old `ALLOW` back.

To roll back anyway, first compare `helm get values` of the two revisions: a
rollback also drops every value set after the old revision. Then do steps 1
and 2 below for each Service in `migration.oldGateways` whose old gateway
still takes calls, and step 3 once. In this order the backend always has a
lock, and the old gateway keeps its calls:

1. Put the old `ALLOW` back: give **every** old release that calls the
   Service its lock values from before step 3.d.2 again, in one change
   (for a locked release, `security.allowGatewayAccessOnly: true`,
   `security.allowDirectBackendAccess: false`). The new lock still lets the
   old gateways pass, because `migration.oldGateways` lists them. From now on
   the tenant gateway gets `403`, so first move back any API on this
   Service that the tenant gateway already serves (3.g).
1. Check that each old release's `AuthorizationPolicy` exists in the
   namespace. Then,
   in a separate change, take the new lock off the Service: set
   `backendLock: "off"` on **every** `api` instance of that Service (the
   lock is per Service), where `backendLock.lockedTenants` allows it, or
   delete those instances.
1. Roll the bootstrap chart back, once for all tenants. `helm rollback`
   restores the old values. For `helm upgrade` or a GitOps sync, pass the
   full values without `migration.oldGateways` and without
   `--reuse-values`: the old chart's schema refuses the key, even as `{}`.

Limits: after the rollback, an API already switched (3.f) can move back
(3.g) only after steps 1 and 2 for its Service. Moving back an API with an
automatic internal host deletes its instance, so do step 1 right before;
its callers get `403` in between. A Service that also serves an API with
no old gateway can't roll back past G.9 with a lock.

If the chart is already back, roll it forward again with
`migration.oldGateways`: the old gateway gets its calls back at once, with a
lock. Then follow the steps above. Taking the new lock off first is faster,
but the backend has no lock until the old `ALLOW` is back.

### 3.e Test through the new gateway

Before the switch, call the API through the tenant gateway with real tokens,
one per tier, and compare with the old gateway: status codes, the tier limit,
and the headers at the backend (AC-MIG-2, AC-MIG-3).

Point the API's end-to-end runner at the tenant gateway too. Its `429` check
assumes a bronze client: a client that gets its real, higher tier after the
move (step 3.c) needs a longer burst.

### 3.f Switch: one change

Remove the old gateway's OpenShift `Route` for the API's path (in the old
release: no external host, or the route turned off). The tenant's `Route` for
the shorter prefix now takes the path.

An API with an internal host also removes the old gateway's internal `Route`
(`<gateway>-internal`) in the same change. The tenant's `Route` for that host
waits behind it, because the router gives a host to the oldest `Route`; the
router admits it when the old one is gone (R5). To move back, the platform
removes the grant, and the old release renders its internal `Route` again.
With an automatic internal host (G.35) the host has no grant to remove:
the admission policy `mto-api-gateway-auto-hosts` refuses the old `Route`
to everyone but a cluster admin, and the entry `Route`, now the older one,
keeps the host. To move back, delete the `api` instance first: the parent
frees the host and removes the entry `Route`, and the old release makes its
`Route` again.
On the kind lab with the OpenShift 4.18 router (one replica), the router
admitted the waiting `Route` at once, the calls reached the new backend
within about 1 s, and a call every 0.2 s saw no `503`. **G.0 measures it on
the target OpenShift, with its router replicas.**

Why this is one change: while the old `Route` exists, the router prefers its
longer path (R1), so the old gateway keeps the traffic. The router matches a
path by segments, so the tenant's prefix `/orders-v2` takes `/orders-v2` and
`/orders-v2/...`, never `/orders-v2x` (measured on the kind lab with the
OpenShift 4.18 router; a path of no `Route` gets the router's own `503`, as
today). On the kind lab, an old `Route`'s longer path (`/billing/old`) won
over a tenant's prefix (`/billing`), and the path went to the tenant's
gateway when that `Route` was deleted (3.g). **G.0 confirms this on the
target OpenShift before any production move.**

### 3.g Measure, and move back if needed

For the agreed period, compare the error rate, the p95 latency, and the
count of `401`, `403` and `429` on the path with the period before the
switch (AC-MIG-4). To move back, put the old `Route` back: its longer path
takes the traffic again at once (AC-MIG-1).

In every namespace, the admission policy `mto-api-gateway-tenant-routes`
refuses a new `Route` for a granted host to everyone except Template
Operator and a user who may update admission policy bindings. So the
platform puts the old `Route` back as such a user (a cluster admin, or the
platform's Argo CD when it has that right); a team, or a team's Argo CD,
can't. On the kind lab with the OpenShift 4.18 router, an admin put an old
`Route` with a longer path back on a shared host: the router sent that path
to the old backend and every other path to the tenant's gateway, and after
the old `Route` was deleted the path went back to the gateway.

### 3.h Clean up

After the agreed period:

1. If the namespace should use the extension's waypoint: move its
   `istio.io/use-waypoint` label to `mto-api-gateway-waypoint`, and remove
   `istio.io/use-waypoint-namespace` if it has one (both through the
   `Tenant`), then remove the namespace from
   `backendLock.existingWaypoints`; check the lock still refuses `intruder`.
   If it keeps its waypoint, leave both as they are.
1. Uninstall the per-API gateway release: its Lua filter, its policies, its
   waypoint (unless the namespace keeps it), its pods and its `Route`s. The
   label must move first, or the namespace would point to a waypoint that no
   longer exists.
1. Remove the old gateway's principal from `migration.oldGateways`.
1. The realm chart's notes still mention `realmRevision`; the tenant gateway
   doesn't need it (it reloads keys every 3 minutes).
1. Move dashboards and alerts to the tenant gateway's names.

## 4. After all APIs of a tenant moved

- The old role names can stay; the mapping keeps them working.
- Renaming the roles to `api.<tenant>.<api>.<tier>` is a later, separate
  change: it changes every caller's token, and a realm import without a
  pinned key gives new signing keys (design §12,
  [issuer-keys.md](issuer-keys.md)). When it is done, remove the API's entry
  from `migration.legacyRoles`.
- After the last API on the cluster moved: remove today's rate limit service,
  and its entry in Redis' access policy.

## Open before the first production move

| Item | Where |
|---|---|
| Service Mesh 3's proxy includes the expression rate limit descriptor (M20) | G.0 |
| The router prefers the longest path on a shared host (R1). The segment match and two nested paths are measured on the kind lab with the OpenShift 4.18 router; confirm both on the target OpenShift | G.0 |
| A reencrypted connection reaches the `entry` listener (R4, Q17). On the kind lab: no SNI, and the call reaches a tenant gateway's `entry` listener; confirm on the target OpenShift | G.0 |
| The router admits the tenant's internal `Route` when the old one is deleted, and how long the host has no backend (R5). On the kind lab: at once, the traffic moved within about 1 s, no `503` seen, one router replica; confirm on the target OpenShift with its replicas | G.0 |
| OpenShift applies the admission policy `mto-api-gateway-tenant-routes` to `Route`s (OCPBUGS-61056, OCPBUGS-65848, OCPBUGS-66920; not tested on a real OpenShift cluster) | test cluster, G.0 |
| The tier expression never fails, with odd tokens | G.19 |
