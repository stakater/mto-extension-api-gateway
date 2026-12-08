# ADR-0009: A tenant serves only the hosts and paths it is granted

- **Status:** Proposed
- **Date:** 2026-11-16 (rewritten on 2026-11-19; the first version gave every
  host to one tenant and rejected a shared host, see Alternatives; internal
  hosts added on 2026-11-26; the entry point's details, as built in story
  G.18, added on 2026-12-06; with `tenants.mode: list`, only the listed
  tenants' gateway hosts, added on 2026-12-06, G.32)

## Context

Two tenants must never serve the same API address, and a tenant must not take
over a host or path that belongs to another tenant or to the platform. A
Gateway API listener with a `hostname` only accepts routes whose hostnames
intersect it (A3).

The per-API gateways we replace serve one front-door host for all teams:
the path selects the API, and the OpenShift router sends each path to its
own gateway with one OpenShift `Route` per path. Those gateways run in
production. Moving an API must not change its address for its callers
(AC-MIG-1), so tenants must be able to share a host, split by path.

To split a host by path, the router must read the path, so it terminates TLS
and encrypts again to the gateway (R1). That second connection carries no
TLS server name (SNI), so a listener with a hostname would refuse it (R4,
measured on the kind lab with the OpenShift 4.18 router). For that
connection the router trusts the CA bundle that the ingress operator gives
it, OpenShift's service CA, and it checks that the certificate names
`<Service>.<namespace>.svc` (R3). Routes of one host in several namespaces
need the router's `InterNamespaceAllowed` setting (R2), and that setting
lets any namespace claim a free path of the host.

## Decision

- **Each tenant gateway's listener `tenant` has the hostname
  `*.<tenant>.<base domain>`**, with the base domain a platform value
  (`apis.example.com`).
- **Extra hostnames:** the platform may grant a tenant extra hostnames
  (bootstrap value, per tenant). Each gets its own listener on that tenant's
  gateway. The parent refuses an extra hostname that overlaps the base domain
  (reserved for tenant names, including tenants created later), another
  tenant's extra hostname (a wildcard intersection, not an equality), a
  shared host or an internal host.
- **Shared hosts:** the platform may grant tenants path prefixes on a shared
  host (bootstrap value `gateway.sharedHosts`):

```yaml
gateway:
  sharedHosts:
    - host: front.example.com
      paths:
        team-a: [/orders, /payments]
        team-b: [/billing]
```

The parent refuses a shared host that is not a host name (no wildcard), that
is inside the base domain, that is listed more than once, that is also an
internal host, or that overlaps an extra hostname. It then refuses every
prefix of that entry. It refuses a prefix that is not a valid path prefix
(the `path` rules of ADR-0005, at most 256 characters), and two prefixes of
different tenants on one host where one equals, or is a segment prefix of,
the other: both are refused (`/` overlaps every prefix). Refusals are listed
in the skipped-tenants ConfigMap under `<tenant>.paths`, with the reason.

- **The entry point for a shared host:** the tenant's gateway request renders,
  in the gateway's namespace, one reencrypt OpenShift `Route` per granted
  prefix: host and path, to the Service `mto-api-gateway-istio`, port
  `entryPoint.targetPort`, `insecureEdgeTerminationPolicy: None`,
  `wildcardPolicy: None`, no destination CA. Its name is
  `mto-api-entry-<hash>`, the first 10 hexadecimal characters of the SHA-256
  of the host and the path, so it stays the same across renders. The
  gateway gets one more listener, `entry`, with no hostname, for the
  router's connection; as every listener, it takes routes only from the
  tenant's namespaces.
- **The `entry` listener's certificate comes from OpenShift's service CA.**
  The `Gateway`'s `spec.infrastructure.annotations` carries
  `service.beta.openshift.io/serving-cert-secret-name: mto-api-gateway-entry-tls`.
  Istio copies it to the Service `mto-api-gateway-istio`, and the service CA
  writes a certificate for `mto-api-gateway-istio.<namespace>.svc` into the
  Secret `mto-api-gateway-entry-tls`. That is the name the router checks
  (R3). No cert-manager `Certificate` is made for `entry`.
- **Version 1.2.0:** the entry point is a new feature, so it is a new
  template version (ADR-0015); `1.0.0` and `1.1.0` render the same objects
  as before (only a request's status lists `1.2.0` among the versions the
  platform allows). Only a
  tenant whose gateway request names `1.2.0` or later gets the `entry`
  listener, the `Route`s, `internalHost` and the shared hosts in its `api`
  instances. A tenant on an older version with grants is listed under
  `<tenant>.entry`.
- **An API on a shared host** must have its `path` under one of its tenant's
  prefixes on that host (equal to it, or the prefix and `/`); the `api`
  template refuses any other (ADR-0005).
- **Internal hosts:** the platform may grant a tenant host names on the
  cluster router's own domain (bootstrap values `gateway.internalDomain` and
  `gateway.internalHosts`, per tenant), as today's internal host of each API
  (`<gateway>-<namespace>.<router domain>`):

```yaml
gateway:
  internalDomain: apps.cluster.example.com
  internalHosts:
    team-a: [orders-team-a.apps.cluster.example.com]
```

Each is one DNS label under `internalDomain`, so the router's own wildcard
certificate covers it. The parent refuses every internal host while
`internalDomain` is not set, and an internal host that is not one DNS label
under it, that is inside the base domain, that is granted to two tenants
(refused for both), that is also a shared host, or that overlaps an extra
hostname. Refusals are listed under `<tenant>.internalHosts`. The tenant's
gateway request renders one reencrypt OpenShift `Route` per internal host,
with no path, as the `Route`s above; the gateway gets the `entry` listener.
An API also answers on an internal host when its `api` instance names it in
`internalHost`; with `host: "-"`, it answers only there. An internal host
named in `host` is refused, with a hint to use `internalHost`. APIs share an
internal host by path, as any host (ADR-0005). The API rule and the rate
limit entry name every host of the API, and the API's status gives
`internalUrl` when it has both hosts. A passthrough `Route`
(`entryPoint.passthroughRoutes`) is made only for a host that a listener
with a hostname serves, never for a shared or internal host.

- **Nobody else claims these hosts:** the admission policy
  `mto-api-gateway-tenant-routes` refuses, in every namespace (the router
  serves a `Route` of any namespace on a shared host), a `Route` or an
  `Ingress` for a host of a tenant gateway (two labels or more under the
  base domain), an extra hostname (wildcards included), a shared host (any
  path) or an internal host. It also refuses a wildcard `Route`
  (`wildcardPolicy: Subdomain`) whose domain covers such a host, and a
  `Route` with no host whose generated host (its subdomain, or
  `<name>-<namespace>`, on the domain of a router that admits it) may be
  such a host: its label is the first label of an extra, shared or internal
  host, or, with `gateway.internalDomain`, the host it gets there is one.
  The policy does not know every router's domain, so it also refuses a
  `Route` with no host whose generated label has a dot (its subdomain, or
  a name with a dot): on a router whose domain is the base domain,
  `orders.team-a` would be a tenant gateway's host. It refuses a wildcard
  `Route` with no host too: on a router's domain it may cover every host.
  Template
  Operator passes, and so does a user who may update admission policy
  bindings (a cluster admin, who could remove the binding anyway; the
  platform puts an old release's `Route` back this way when it moves an API
  back). An update that keeps a `Route`'s host, path, subdomain and wildcard
  policy, or an `Ingress`'s rules, passes, except a change to the spec of
  the extension's own `Route`s (ADR-0008).
  With `tenants.mode: list` (G.32), only the listed tenants have a tenant
  gateway, so the policy refuses a host under the base domain only when it
  is one of their gateway hosts (`*.<listed tenant>.<base domain>`), and a
  `Route` with no host whose generated label has a dot only when the label
  holds a listed tenant's name after its first part, or when a wildcard
  extra hostname is listed. The other tenants keep their `Route`s under the
  base domain. The granted hosts (extra, shared, internal) stay refused for
  everyone, whatever tenant they name.
- TLS for the tenant's own and extra hostnames: one certificate per listener
  with a hostname, from a platform-named issuer (Q10). Drop 1 reaches those
  listeners with one passthrough `Route` per API host; G.0 measures the other
  options.

## Consequences

- An API keeps its address and path when it moves from a per-API gateway to
  its tenant's gateway.
- The platform owns the path map of a shared host; a new prefix for a tenant
  is a platform change.
- The `entry` listener accepts any host. For it, the host and path checks are
  the `api` template (only granted hosts and prefixes), the router (only
  granted hosts and paths reach the gateway), and the API rule (host and
  path, ADR-0005). This holds because tenants can't write routes (ADR-0008).
- The router matches a path by segments, longest first (R1, measured on the
  kind lab with the OpenShift 4.18 router): `/orders` takes `/orders` and
  `/orders/...`, not `/ordersx`. The router answers `/ordersx` with its own
  `503`, as it does today, so the caller sees no change.
- `InterNamespaceAllowed` applies to the whole router, so admission is the
  guard for every shared host and the base domain
  (`mto-api-gateway-tenant-routes`, G.18).
- **Limit: admission may not see a tenant's `Route` on OpenShift.** OpenShift
  serves `Route`s from its own API server (openshift-apiserver), not from the
  Kubernetes API server. The Red Hat bug reports OCPBUGS-61056, OCPBUGS-65848
  and OCPBUGS-66920 say that `ValidatingAdmissionPolicy`s did not apply to
  resources that openshift-apiserver serves (they name `BuildConfig`;
  OCPBUGS-61056 gives the fix version 4.21). The reports do not name
  `Route`s, and nobody has tested this on a real OpenShift cluster. On such a
  version the policy stops only `Ingress`es (the Kubernetes API server serves
  them), not a tenant's own `Route`, so a tenant could claim a longer path on
  a shared host. The platform checks its version on a test cluster first: a
  tenant user creates a `Route` for a granted host, and it must be refused.
  Until then, it grants shared hosts only to tenants that trust each other.
- A tenant's own `Route` on a host that the platform grants later keeps
  working until it is deleted: updates that keep its host, path, subdomain
  and wildcard policy pass, and new ones are refused. The router gives the
  host to the oldest `Route`, so the extension's `Route` waits until then.
- Host names under the base domain still show who owns an API; a shared host
  does not.
- An API keeps today's internal host when it moves: the platform grants the
  old name to the tenant. The old gateway's `Route` holds that host until it
  is deleted, and the router then admits the tenant's `Route` (R5: on the
  kind lab, about 1 s later, with no `503` seen); that switch is a step of
  the migration runbook.
- The `entry` listener exists when a tenant on version `1.2.0` or later has
  a shared-host prefix or an internal host.
- With `gateway.sharedHosts`, `gateway.internalHosts` or
  `entryPoint.passthroughRoutes`, the chart needs the `Route` API; without
  it, the install fails and names it.

## Alternatives

- **Every host belongs to one tenant (the first version).** Rejected: every
  caller of a moved API would have to change its address, in production.
- **Passthrough `Route`s for a shared host.** Rejected: the router can't read
  the path of a passthrough connection (R1), so it can't split the host.
- **A platform gateway in front of the tenant gateways** (for example the
  Service Mesh extension's ingress), splitting the shared host by path.
  Rejected for v1: one more hop and one more component in every request's
  path, while the router already splits by path today.
- **Free hostnames, checked at admission.** Rejected: the platform, not the
  tenant, decides which host and path a tenant serves.
- **An internal host derived from the API's name** (`<api>-<tenant>.<router
  domain>`), with no grant. Not chosen: a moved API would change its internal
  host, so its internal callers would have to change.
- **A certificate from the platform's issuer for `entry`.** Not chosen: the
  router checks the name `<Service>.<namespace>.svc` (R3), which the service
  CA gives and rotates by itself.
