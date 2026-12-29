# ADR-0008: Tenants never create gateways, gateway policies or filters directly

- **Status:** Proposed
- **Date:** 2026-11-16 (the scope with `tenants.mode: list` added on
  2026-12-06, G.32)

## Context

A tenant that can create a `Gateway`, an `EnvoyFilter`, a `WasmPlugin`, or an
Istio policy on a gateway can open a new entry point or change what a gateway
does. The Service Mesh extension (in design) refuses tenant-created
`Gateway`s, `EnvoyFilter`s and `WasmPlugin`s at admission, and allows tenants
`HTTPRoute`s. The tenant gateway runs in a tenant namespace (ADR-0002), and an
Istio policy that targets it must be in that namespace (M6). Istio has no
overrides: an extra `ALLOW` policy adds access, and an extra
`RequestAuthentication` adds an issuer (ADR-0004).

## Decision

- **Only the platform and Template Operator create** `Gateway`s, the
  gateway's `RequestAuthentication` and `AuthorizationPolicy` objects, its
  `EnvoyFilter`s, the backend locks for this extension, and the `HTTPRoute`s
  of APIs. Tenants create only `TemplateInstance`s: one
  `api-gateway` for the gateway (ADR-0002) and one `api` per API
  (ADR-0005). Template Operator renders both in strict mode, so the tenant
  can't edit or delete what they render.
- **Which tenants admission checks.** Every tenant namespace with
  `tenants.mode: all`. With `tenants.mode: list` (G.32), a tenant the chart
  does not serve has no tenant gateway. So on a shared cluster its team
  keeps its own gateways, routes, filters, policies and sidecar workloads,
  as before the install. The checks of what a team makes for itself apply
  only in the namespaces of the listed tenants. What may act as, or on, a
  listed tenant's gateway stays refused in the other tenants' namespaces
  too:
    - the reserved names and the gateway's identity, and a gateway-name
      label `mto-api-*`: an object made in advance would act as the gateway
      once the tenant is listed;
    - an Istio `Gateway` whose selector may match its pods. istiod adds one
      from any namespace, and also matches the labels it adds to every
      proxy;
    - a `VirtualService` bound to it, or, for the mesh, one that names its
      Service or matches the Services of other namespaces. Sidecars in
      every namespace follow it;
    - a `ServiceEntry` with such a host, or exported by name to its
      namespaces;
    - a Gateway API route whose parent is its Service;
    - the names and identity that istiod would make for a team's own
      `Gateway` that asks for them, and such a `Gateway` itself;
    - a `Route` for a host the platform granted (ADR-0009).

  When the platform adds a tenant to the list, what the tenant made before
  stays, as at an install. `hack/test-cluster/tenant-precheck.sh` lists it
  first (docs/test-cluster.md).
- **Defence in depth, in this order:**
    1. RBAC: the tenant roles grant no write on those kinds (Q9 checks what the
       Multi-Tenant Operator's roles and the products' aggregated roles give
       today).
    1. Admission: a `ValidatingAdmissionPolicy` refuses a tenant's
       `Gateway`, `EnvoyFilter`, `WasmPlugin` and `TrafficExtension`; a
       `RequestAuthentication`, `AuthorizationPolicy` or `Telemetry` that
       targets a `Gateway` or selects a gateway's pods; a pod that uses a
       gateway's service account; `exec`, `attach` and `port-forward` into a
       gateway's pods; an `HTTPRoute` in a tenant namespace (ADR-0005); a
       `valueFrom` parameter on an `api` or `api-gateway` instance (T9); the label
       `istio.io/dataplane-mode` on a tenant pod (M8); the labels
       `istio.io/use-waypoint` and `istio.io/use-waypoint-namespace` on a
       tenant's Service or pod, which would skip the backend lock (ADR-0007);
       and a tenant's OpenShift `Route` for a host under the base domain, for a
       shared host or for a granted internal host (ADR-0009). The policy
       lets through only Template Operator, which renders the gateway and its
       policies in the tenant's namespace (ADR-0002). It checks every other
       user, also a service account: a team's Argo CD applies what the team
       puts in Git, so the policy treats it like the team. During a move,
       today's per-API releases keep their `Route`s, so the move can be undone
       (docs/migration.md): the `Route` rule lets through an update that
       keeps a `Route`'s host, path, subdomain and wildcard policy, and it
       does not check a delete. It also lets through a user who may update
       admission policy bindings (a cluster admin, who could remove the
       binding anyway): that user puts an old release's `Route` back during a
       move back (story G.18).
       When the Service Mesh extension is
       installed, its policies cover the shared kinds and this extension adds
       only its own.
    1. The token floor: even an `ALLOW` policy that got through can't let in
       a request without a valid platform token; `DENY` wins (ADR-0004).

## Consequences

- The platform owns every object that decides security; tenants say what to
  route through their `api` instances (ADR-0005).
- The two extensions must agree on one list of refused kinds (G.23).
- The gateway runs in a tenant namespace (ADR-0002), so this minimum is built
  before any API is served (G.8), not after.
- A tenant that needs a custom filter asks the platform, which may add it for
  all tenants.

## Alternatives

- **Trust RBAC alone.** Rejected: aggregated roles change when a product is
  installed; one missed rule opens a write.
- **Check every tenant namespace, also with `tenants.mode: list`** (the
  version before 2026-12-06). Rejected: on a shared cluster, the install
  stopped every other team from making or changing its own gateway, route,
  `EnvoyFilter`, namespace-wide policy or sidecar workload. It stopped
  cluster admins and Argo CD too. On the kind lab, a `Gateway` of another
  tenant was refused to the cluster admin, and to a service account with the
  rights of a team's Argo CD. The other kinds follow from the same rules.
  The price of the choice: admission does not check the pod labels of
  the tenants that are not listed. So the backend lock of a listed tenant
  does not stop another tenant's pods with a sidecar. It does not stop
  that tenant's own ingress gateway with a `VirtualService` to the listed
  tenant's Services either. In the same way, the lock does not stop a pod
  outside the mesh (docs/test-cluster.md, The backend lock).
- **Check only the listed tenants' namespaces, with every rule** (the first
  draft of G.32). Rejected: a tenant not listed could add an Istio
  `Gateway` to a listed tenant's gateway pods. It could also make a
  workload, a token or a Service that would act as its own gateway once it
  is listed.
- **Let tenants write route-level policies.** Rejected: Istio has no
  overrides, so a tenant's `ALLOW` would widen the allowed-API rule, and a
  tenant-written rule is free text again (ADR-0006).
