# G.32 — A chart for some tenants leaves the other tenants alone

Story: `docs/roadmap.md` G.32 (📝 Draft: the status changes only when the
user approves it). Acceptance: AC-ISO-15.

## Why (one paragraph)

The first platform that tries the extension will install it on a shared
cluster for one new tenant (`tenants.mode: list`), while the other teams
still run their own per-API gateways in their own tenant namespaces, deployed
by Argo CD. Today the tenant admission policies (G.8) match every namespace
with the tenant label, whatever `tenants.mode` says. Measured on the kind lab
on 2026-12-06: as the cluster admin, a `Gateway` and an `HTTPRoute` in a
namespace of another tenant were refused. So the install would stop every
other team from making or changing a gateway, a route, an `EnvoyFilter`, a
namespace-wide Istio policy or a sidecar workload. The `Route` policy also
refuses every host two labels or more under `gateway.baseDomain`, for every
tenant. A tenant that the chart does not serve has no tenant gateway, so the
checks of what its team makes for itself only take rights away from it. But
some checks also guard the listed tenants' gateways from it, or keep it from
making, before it is listed, what would act as its gateway after. Those stay.

## Governing constraints

- ADR-0008: in a tenant namespace, only Template Operator and the mesh change
  or act as the tenant gateway; a team's GitOps counts as the team. This
  story keeps that for every tenant the chart serves.
- ADR-0002: the gateway runs in a namespace of its tenant; with
  `tenants.mode: list`, only the listed tenants get one (the parent refuses
  the others' requests).
- ADR-0009: the hosts of a tenant gateway are `*.<tenant>.<baseDomain>`; the
  shared and internal hosts are granted per tenant.
- ADR-0001 and the reserved names (G.29): the names `mto-api-*` and
  `api.<api>` belong to the extension. An object made in advance with such a
  name stays in the extension's place, as no-adoption never takes it over.
- The Multi-Tenant Operator sets the tenant label; only it and cluster
  admins change it (`tenantLabelKey`).

## Design

One helper in `charts/mto-extension-api-gateway-bootstrap/templates/_helpers.tpl`,
`mto-extension-api-gateway-bootstrap.tenantNamespaces`, renders the
namespace selector of the policies that check what a team makes for itself:

```yaml
# tenants.mode: all (as today)
- { key: "stakater.com/tenant", operator: Exists }
# tenants.mode: list, tenants.list: [team-a]
- { key: "stakater.com/tenant", operator: In, values: ["team-a"] }
```

- `templates/25-tenant-admission.yaml`, with `tenants.mode: list`:
    - `tenant-kinds` and `tenant-policies` use the helper. A team's own
      Gateway API objects, `EnvoyFilter`s, `VirtualService`s and policies
      act in its own namespace only.
    - `tenant-workloads` keeps `Exists`. Its rules on pod labels,
      annotations and waypoints (sidecars, `dataplane-mode=none`, the
      waypoint and gateway-name labels) check only the listed tenants'
      namespaces, through a variable `listedNs` from `namespaceObject`. Its
      rules on the names and service accounts `mto-api-*` (a workload that
      runs as one, a gateway-name label `mto-api-*`, a new `Service` or
      `Deployment` named `mto-api-*`, the label `gateway.istio.io/managed`,
      the waypoint scaled to 0) check every tenant.
    - `tenant-exec` and `tenant-tokens` keep `Exists`: they act only on
      `mto-api-*` names, so the other tenants lose nothing, and a token or a
      workload made before a tenant is listed would act as its gateway after.
    - A new policy, `mto-api-gateway-other-tenants`, for the namespaces of
      the tenants not listed (`Exists` and `NotIn` the list). istiod adds an
      Istio `Gateway` from any namespace to every gateway pod its selector
      matches, and sidecars everywhere follow a `VirtualService` for the
      mesh, a `ServiceEntry`, and a Gateway API route whose parent is a
      Service (istiod makes a `VirtualService` for the mesh from it). So it
      refuses:
        - an Istio `Gateway` whose selector may match a listed tenant's
          gateway or waypoint pods. It counts only label keys those pods
          have, or that istiod adds to every proxy (the cluster, the node,
          the region, zone and subzone). It counts a gateway name, canonical
          name, class and tenant only if they may be theirs;
        - a `VirtualService` bound to a gateway `mto-api-*`;
        - a `VirtualService` for the mesh or a `ServiceEntry` with a host
          that names a Service `mto-api-*`, is `*`, or is a wildcard that
          matches the Services of other namespaces. Istio matches a
          wildcard by suffix, so `*.<its own namespace>.svc.<cluster
          domain>` passes. It does not pass in a namespace `svc`, `pod` or
          named as a label of the cluster domain: ztunnel builds names in
          its `.svc` domain from other names. A `VirtualService` host with
          no dot gets the namespace's suffix; a `ServiceEntry` host does
          not;
        - but a `VirtualService` exported only to its own namespace
          (`exportTo` `.` or its name), or to none (`~`, also with other
          names, but not with `*`), passes. A
          `ServiceEntry` does not, whatever its `exportTo`;
        - a `ServiceEntry` with a host under the cluster domain, but for
          its own namespace's Services (`.<its namespace>.svc.<cluster
          domain>`; not for a namespace `svc`, `pod` or named as a label of
          the cluster domain). ztunnel answers a `ServiceEntry`'s hosts in
          every ambient pod's DNS, also for pod names and for the names a
          resolver asks with a search domain added;
        - a `ServiceEntry` with a short form of such a host: one that ends
          with `.svc`, `.svc.cluster`, `.pod` or `.pod.cluster`, or one
          with a dot whose last label is a listed tenant's name or starts
          with it and `-`. ztunnel tries
          these names before the full name, and, for a pod of a headless
          Service or an `ExternalName` Service, before it asks the cluster
          DNS;
        - the rules compare hosts in lower case, as istiod does. So does
          `tenant-kinds`' rule on `mto-api-*` hosts;
        - a `ServiceEntry` exported by name to a namespace that may be a
          listed tenant's (its name, or a name that starts with it and
          `-`). istiod puts it in one list with that namespace's own
          `ServiceEntry` objects, oldest first, and the oldest takes the
          host there. So an older one could take an API's external host
          from the tenant gateway (read in the Istio 1.30.8 source). With
          `*` or `~` in `exportTo`, istiod ignores the names, so it passes;
        - a route whose parent is a Service `mto-api-*`;
        - an Istio `Gateway`, `VirtualService` or `ServiceEntry` that gets
          an annotation `internal.istio.io/*` (istiod's own). With
          `gateway-service` and `parent-namespace`, an Istio `Gateway`
          skips its selector and joins the pods of that Service.

      An update that keeps the spec passes, but for the annotation rule and
      the `Gateway` rule: an update that adds a name `mto-api-*` by an
      annotation is refused. Template Operator
      and the mesh pass, but the annotation rule refuses the mesh too, and
      the mesh may not create a `Deployment`,
      `Service` or `ServiceAccount` named `mto-api-*`, or make or change a
      `Deployment` so that its pods newly run as a service account
      `mto-api-*` or carry a gateway-name label `mto-api-*`:
      `tenant-workloads` lets the mesh through, and istiod makes them for a
      team's own `Gateway` that asks for these names
      (`gateway.istio.io/service-account`, `gateway.istio.io/name-override`,
      or its parameters, also on a change of a `Gateway` it serves).
    - A Gateway API `Gateway` for which istiod would make such names is
      refused at once (round 17), also to the mesh. Else it would never run.
      istiod names the objects of a managed `Gateway` `<name>-<class>`, or
      by the two annotations. The classes `istio-waypoint`,
      `istio-east-west` and `istio-agentgateway` keep `<name>`. An
      unmanaged `Gateway` gets no objects (round 18). On a change, each
      name is compared with the old object's names: a name asked for before
      passes (round 18). So `other-tenants` also checks Gateway API
      `Gateway`s, and its rules on Istio `Gateway`s check the API group.
    - The label keys of the gateway pods (`$gwKeys`), in both modes, get the
      labels istiod adds to every proxy before it matches a selector. A fix
      found in this story's review: `tenant-policies` let an `ALLOW` that
      selects pods only by the cluster apply to the gateway.
    - `tenant-routes` (every namespace, as today): a host under the base
      domain is refused only when it is a host of a listed tenant
      (`<x>.<tenant>.<baseDomain>`, at any depth), and a wildcard only when
      it covers one. A `Route` with no host and a subdomain or name of more
      than one label is refused only when that label holds a listed tenant's
      name as a label after the first, or when the platform lists wildcard
      extra host names (the policy can't know each router's domain). The
      other rules stay for every namespace: the shared, internal and extra
      hosts the platform grants, a generated label that is the first label
      of a granted host, a wildcard `Route` with no host, and the spec of the
      extension's own `Route`s.
- `templates/20-admission.yaml`: `reserved-names` keeps `Exists`, for the
  same reason as the identity rules.
- No change to the policies that match only the extension's own objects
  (`no-adoption`, `rendered-only`, `requests`, `request-finalizer`,
  `not-root`), to the root namespace policies (they select only pods with the
  label `api-gateway.stakater.com/gateway`), or to the RBAC.
- `hack/test-cluster/tenant-precheck.sh`: before the platform adds a tenant
  to the list, it lists what the tenant made that admission would refuse
  then, or that may act on or as its gateway, and what in other namespaces
  may reach it. Read-only; `oc` and `jq`.
- The price, written in the guide and ADR-0008: the backend lock of a listed
  tenant does not stop the other tenants' sidecar pods, or their own
  ingress gateways with a `VirtualService`, as it does not stop a pod
  outside the mesh.
- `values.yaml`: the comment on `tenants` says what the list also scopes.
- Docs: `docs/test-cluster.md` (drop 5; before a tenant is added to the
  list, or removed; Istio `Gateway`s outside tenant namespaces; the backend
  lock), ADR-0008 and ADR-0009 (in place: Proposed), design § on admission,
  `charts/README.md`, `docs/parameters.md`.

## Tests (red first)

- Render check 32 `scope` in `hack/chart-render-tests.sh`, on the chart
  rendered with `tenants.mode: list` and `tenants.list: [team-a]`:
    - `hack/render-fixtures/scope-admission-cases.yaml` through
      `hack/vap-eval`: in a namespace of `team-b` (not listed), as a GitOps
      service account (a `Gateway` and an `EnvoyFilter` as the cluster admin
      too): a `Gateway`, an `HTTPRoute`, an
      `EnvoyFilter`, an Istio `Gateway` for its own pods, a `VirtualService`
      bound to it, a namespace-wide `ALLOW` and `Telemetry`, a
      `RequestAuthentication` on its own `Gateway`, a sidecar `Deployment`, a pod labelled
      `istio.io/dataplane-mode=none`, a pod template annotated to bypass
      inbound capture, a Service labelled `istio.io/use-waypoint`,
      `istio.io/ingress-use-waypoint=false` or with its own gateway's name,
      a `VirtualService` for the mesh over its own namespace's Services, an
      Istio `Gateway` that selects its own gateway by class, canonical name
      or `istio.io/gateway-name`, a `Route` for `orders.team-b.<baseDomain>`
      and a wildcard `Route` for `*.team-b.<baseDomain>`: allowed. The
      control is the red test below; some have a case in a namespace of
      `team-a` too, where they are refused. In `team-b`,
      refused: a `Gateway` named `mto-api-x` (reserved names); an exec into
      a pod `mto-api-*`, a token for and a workload as a service account
      `mto-api-*`, a workload or pod with a gateway-name label `mto-api-*`,
      a Service and the waypoint's Deployment named `mto-api-*`, the
      waypoint scaled to 0, the label `gateway.istio.io/managed` removed;
      an Istio `Gateway` whose selector may match `team-a`'s gateway pods
      (also by class `istio`, by mesh revision or by canonical name), a
      `VirtualService` bound to a gateway `mto-api-*` or for the mesh with a
      host `mto-api-*`, `*` or a wildcard over other namespaces' Services; a
      `Route` for `orders.team-a.<baseDomain>`, deeper under it, or a
      wildcard over it.
    - `scope-two-admission-cases.yaml` on the chart with `team-a` and
      `team-c` listed, and `scope-wild-admission-cases.yaml` on the chart
      with a wildcard extra hostname.
    - Round 3 cases: in `team-b`, an `HTTPRoute` and a `TLSRoute` whose
      parent is `team-a`'s gateway Service, a `ServiceEntry` with its host or
      a wildcard over the cluster's Services, an Istio `Gateway` by class
      `istio-waypoint`, and istiod's `ServiceAccount`, `Deployment` and
      `Service` with the gateway's names or identity: refused. A route on
      `team-b`'s own Service, a `ServiceEntry` for a partner's host,
      istiod's objects for `team-b`'s own `Gateway`, Template Operator and
      the mesh making an Istio `Gateway`, and the cluster admin changing an
      Istio `Gateway`, an `ALLOW` and a `Deployment`'s sidecar: allowed.
    - Round 4 cases: in `team-b`, an Istio `Gateway` that selects by the
      cluster, the node, the zone, or the region and subzone; istiod changing
      a gateway `Deployment` of `team-b` to run as `mto-api-gateway-istio`
      or to carry the gateway-name label `mto-api-gateway`, or making one
      with `istio.io/gateway-name: mto-api-gateway`; a `GRPCRoute` whose
      parent is `team-a`'s gateway Service, an update that moves an
      `HTTPRoute`'s parent there, and a `ServiceEntry` with the host
      `*local`: refused. In `team-a`, an `ALLOW` that selects by the cluster:
      refused. istiod updating a `Deployment` it made before (also one named
      `mto-api-gateway-istio`), a `VirtualService` for the mesh with the host
      `*local`, and an `HTTPRoute` whose parent is `team-a`'s `Gateway`
      itself: allowed.
    - Round 5 and 6 cases: in `team-b`, a `TCPRoute` and a `UDPRoute` whose
      parent is `team-a`'s gateway Service: refused; a `VirtualService` for
      the mesh that names its own Service, and a `ServiceEntry` over its own
      namespace's Services: allowed. In a namespace of no tenant, an Istio
      `Gateway` with no selector: allowed (`other-tenants` must not act
      there).
    - Round 6 cases: in `team-b`, an Istio `Gateway` made with, or changed
      to have, istiod's annotations `internal.istio.io/gateway-service` and
      `internal.istio.io/parent-namespace` for `team-a`'s gateway Service
      (also by the cluster admin, also a changed value), and a
      `VirtualService` and a `ServiceEntry` with an annotation
      `internal.istio.io/*`: refused. An Istio `Gateway` made before the
      chart with such an annotation that loses a finalizer, and one with
      the team's own annotations: allowed.
    - Round 7 cases: in `team-b`, the mesh making an Istio `Gateway` with an
      annotation `internal.istio.io/*`; istiod changing a gateway
      `Deployment` of `team-b` to carry `istio.io/gateway-name:
      mto-api-gateway`, or to run as `mto-api-gateway-istio` in the old
      field `serviceAccount`; an Istio `Gateway` that selects only by each
      label key of the gateway pods that no other case covers: refused.
      A `VirtualService` for the mesh with a wildcard over every Service,
      exported only to its own namespace (`.` or its name): allowed;
      exported to `team-a-gw`, to `.` and `*`, or with an empty `exportTo`:
      refused (round 8: a `ServiceEntry` so exported, refused). An Istio `Gateway` made before the chart
      with istiod's internal annotations that changes its servers: refused.
    - Round 8 cases: a `Service` with an annotation `internal.istio.io/*`,
      a `VirtualService` for the mesh over every Service exported to no
      namespace (`~`), a `VirtualService` for the mesh for a Service of
      another namespace by its full name, a `ServiceEntry` for a name in
      its own namespace, and one for an external host exported only to its
      namespace: allowed. A `ServiceEntry` over every Service exported only
      to its namespace or to none, over `*.cluster.local` exported to its
      namespace by name, for the gateway Service's or a backend's name with
      another namespace's search domain, and for a Service of another
      namespace by its full name: refused.
    - Round 9 cases: a `ServiceEntry` in `team-b`'s namespaces for
      `orders.team-a-dev`, `*.team-a-dev`, `*.team-a-gw`, `orders.team-a`,
      `*.svc`, `orders.team-a-dev.svc` and `*.svc.cluster`, for the gateway
      Service's short name and its name alone, and for
      `orders.team-a-api.svc.cluster.local` from a namespace named `api`:
      refused. A `ServiceEntry` for
      `github.com` and `*.github.com`, for `legacy.team-b-dev` and
      `legacy.team-b-api` (`team-b`'s own), for `legacy.team-ab-dev` (it
      does not start with `team-a-`), and for `legacy.team-a-ext-dev` from
      that namespace of a tenant `team-a-ext`: allowed. A `VirtualService` for the
      mesh with the gateway Service's host in upper case, or with
      `*.svc.Cluster.local`: refused.
    - Round 10 cases: a `ServiceEntry` in `team-b`'s namespaces for
      `*.kafka-headless.team-a-prod` and `kafka-0.kafka-headless.team-a-prod`
      (the pods of a headless Service), `*.team-a-prod.team-a-dev` and
      `*.local.team-a-dev` (the names `team-a-dev`'s pods type, with that
      namespace added), and for `orders.TEAM-A-API` and
      `orders.team-a-api.SVC.cluster.local` (in round 12:
      `.svc.CLUSTER.LOCAL`): refused. A `ServiceEntry` for
      a partner's hosts of three labels, for `api.team-a-dev.example.org`
      (only the last label counts), for pod names in `team-b`'s own
      namespaces and in `team-ab-dev`, and for `web-0.web` and `legacy`
      (admission can't tell them from an external host; a known limit):
      allowed. With two tenants listed, a `ServiceEntry` for
      `orders.team-c-dev`: refused. With `api.clusterDomain`
      `corp.example.internal`, the short forms are `.svc`, `.svc.corp`,
      `.svc.corp.example`, `.pod`, `.pod.corp` and `.pod.corp.example`, in
      the chart and in the precheck.
    - Round 11 cases: a `ServiceEntry` in `team-b`'s namespaces for
      `*.local.cluster.local`, for an `ExternalName` full name with
      `.cluster.local` added, for pod DNS names (`*.team-a-prod.pod.cluster.local`,
      `*.pod.cluster.local`), and for `*.pod`, `*.team-a-prod.pod` and
      `*.pod.cluster`: refused. In namespaces named `local`, `svc` and `pod`,
      a `ServiceEntry` over the namespace's own Services, and in `svc` one
      for a name in its `.svc` domain and a `VirtualService` for the mesh
      over its Services: refused. These are allowed:
        - a `ServiceEntry` for `pod.local.example.org` and
          `*.cluster.example.org`;
        - a `ServiceEntry` for names of one label that start as a listed
          tenant's namespace;
        - a `VirtualService` for the mesh with a backend's short name;
        - in a namespace named as a listed tenant's headless Service, a
          `ServiceEntry` over its own Services (a known limit).
    - Round 12 cases. Refused:
        - a `ServiceEntry` for a full name with the cluster domain in
          upper case;
        - a `ServiceEntry` exported by name to `team-a-gw`, to `team-a`,
          or to its own namespace and `team-a-prod`;
        - with two tenants listed, one exported to `team-c-dev`.

      Allowed:
        - a `VirtualService` for the mesh with a name
          `<service>.<namespace>.svc`;
        - a `ServiceEntry` for `api.mycluster.local`;
        - a `ServiceEntry` exported to every namespace, to its own
          namespaces, to `team-ab-dev`, or by name to its own namespace
          `team-a-shared`;
        - a `VirtualService` exported by name to `team-a-dev`.

      With `api.clusterDomain` `corp.example.internal`, a `ServiceEntry`
      for a name in its own namespace or over it, and a `VirtualService`
      over its own namespace, are allowed. One for another namespace's
      Service is refused. The precheck lists:
        - a `ServiceEntry` over its own Services in a namespace named
          `cluster`, or `corp` with that cluster domain;
        - a `ServiceEntry` exported by name to a namespace of the tenant,
          to its name, to a later name, or to an unprefixed namespace of
          the tenant. It does not list one in the tenant's own namespace.
    - Round 13 cases. Allowed: a `ServiceEntry` exported to `*` or to `~`
      and by name to `team-a-gw`, and a `VirtualService` for the mesh over
      every Service exported to `~` and to `team-a-gw` (istiod ignores the
      names). Refused: a `VirtualService` over every Service exported to
      `*` and `~`, or to `.` and `team-a-gw`. With the cluster domain
      `corp.example.internal`, the precheck leaves a team's own Service
      names alone and lists a `ServiceEntry` over its own Services in a
      namespace named `corp`.
    - Round 14: the precheck lists a `VirtualService` for the mesh over
      every Service exported to `.` and to `team-x-gw`.
    - Round 15 cases. Allowed: istiod makes the `ServiceAccount` of
      `team-b`'s own gateway. Refused: `team-b` removes the spec of its
      Istio `Gateway`. The gateway-name label message says "with a value
      `mto-api-*`" only to a tenant that is not listed. On the clean
      fixture, the precheck leaves alone a policy with `targetRefs` on a
      team's own Service, and a `Route` and an `Ingress` for a host that
      only ends with the tenant's domain text.
    - Round 16 cases. Refused: `team-b` labels a Service with the gateway
      name `mto-api-gateway` (the message says "with a value
      `mto-api-*` on a Service"). On the clean fixture, the precheck leaves
      alone a `Route` with no host whose subdomain only ends with the
      tenant's name text (`orders.myteam-x`).
    - Round 17 cases. Refused: `team-b` makes a `Gateway` `mto-api` of
      class `istio`, or `mto` of a class `api-edge`. Refused: a `Gateway`
      with `gateway.istio.io/name-override` or
      `gateway.istio.io/service-account` `mto-api-*`, or `mto-api` with only
      the name override. Refused: an update that adds such an annotation.
      Allowed: `mto-api` with both annotations, the waypoint `mto-api`, and
      a change of an older `Gateway` `mto-api`. Allowed: a `Route` with no
      host whose subdomain holds a longer tenant name in the middle
      (`orders.myteam-a.v2`). With `api.clusterDomain`
      `corp.example.internal`, refused: a `VirtualService` for the mesh over
      another namespace or over `*.example.internal`. With `tenantLabelKey`
      `example.com/team`, the chart names only that key. Every case of
      `scope-admission-cases.yaml` passes with that key. Every policy has
      `failurePolicy: Fail`. The precheck gives the same results with
      `TENANT_LABEL` `example.com/team`. When discovery fails on the fixture
      with findings, it still exits with 2.
    - Round 18 cases. Allowed: a `Gateway` `mto-api` of class
      `istio-east-west` or `istio-agentgateway`, and an unmanaged `Gateway`
      that asks for such names. Refused: the mesh makes a `Gateway`
      `mto-api`. Refused: an update that adds a name `mto-api-*` to a
      `Gateway` that asked for another one before, or that makes an
      unmanaged `Gateway` `mto-api` managed. Allowed: an `HTTPRoute` and an
      Istio `Gateway` with the annotation `gateway.istio.io/name-override`.
      On the clean fixture, the precheck leaves alone an `Opaque` `Secret`
      with the gateway's service account annotation.
    - Round 19 cases. A `Gateway` with an empty address list is managed:
      `orders` is allowed, `mto-api` is refused. A `Gateway`
      `team-b-mto-api` is allowed.
    - Round 21 cases. A name that holds `mto-api-` inside it is the team's
      own. The mesh makes `team-b-mto-api-istio` for `team-b`'s `Gateway`
      `team-b-mto-api`. `team-b` selects, routes to, labels or runs as
      such a name. All of these are allowed. Each rule that reads a name
      `mto-api-*` reads only its start: in `other-tenants`, in the older
      policies (`admission-cases.yaml`), and in the precheck (the clean
      fixture).
    - Rounds 17 to 20 found gaps in each procedure for a namespace that
      moves into or out of a listed tenant: what it holds stays (policies,
      routes, the extension's requests, the gateway's TLS keys). So the
      guide now says the extension does not support such a move: make a
      new namespace in the other tenant instead. (Round 21: this is true
      for any tenant that the chart serves, also with `tenants.mode: all`.
      Round 21 also found that the team can make objects between the
      precheck and the `helm upgrade`. So the guide now runs the precheck
      again after the upgrade, before the tenant has a gateway.)
    - The red test: each case of a tenant that is not listed that wants
      "allowed" fails on the chart rendered with `tenants.mode: all`. Two
      kinds are left out: the cases named "loses a finalizer", and the
      cases named "(also with tenants.mode all)", which must pass there
      too.
      (Round 16: before, it read only the `team-b` cases.)
    - The selectors: `tenant-kinds` and `tenant-policies` select exactly the
      listed tenants; `tenant-workloads`, `tenant-exec`, `tenant-tokens` and
      `reserved-names` keep `Exists`; `other-tenants` selects the tenants
      not listed, and only with `tenants.mode: list`.
    - Mutations, each must fail a case: a scoped policy back to `Exists`; a
      policy that checks every tenant scoped to the list; `other-tenants`
      removed; each `listedNs` guard left out, and turned round; the
      gateway-name value rule for both kinds of tenant; each part of
      `other-tenants`' rules (gateway name, canonical name, class value and
      key, tenant, gateway binding, each kind of mesh host, the
      `ServiceEntry` hosts and their short forms, the rule on the cluster
      domain and its namespace exception, the lower-case compare,
      the route parent, each identity rule, the
      internal annotation rule, its update exemption and its refusal of the
      mesh, each label key of the gateway pods, the exemptions of
      Template Operator and the mesh, each part of the `Gateway` name rule),
      and of the Route policy's list-mode rules, left out. With
      `tenantLabelKey` `example.com/team`: the default key written in the
      listed namespaces' rule, in `other-tenants`' selector, or in the
      Istio `Gateway` tenant rule.
    - `tenant-precheck.sh` uses the chart's gateway pod label keys. Offline,
      with a fake `oc` (`hack/render-fixtures/precheck/`): it lists each
      object it must find (`want.txt`), nothing on a clean cluster, and exits
      with 2 when it may not read a resource or finds no namespace of the
      tenant. It also lists the names reserved for the extension (for
      example a `ConfigMap` `mto-api-gateway-infra`), every kind of route
      with a Service parent `mto-api-*`, a `WorkloadEntry` with a pod's
      IP address, and an Istio `Gateway` with an annotation
      `internal.istio.io/*`; it reads the chart fixture's ingress classes
      and extra label keys. It skips a `VirtualService` exported only to
      its own namespace, or to none, but not in the tenant's own
      namespaces; never a `ServiceEntry`. It lists these `ServiceEntry`s:
        - one with a host under the cluster domain but for its own
          namespace's Services (not in a namespace `svc`, `pod` or named
          as a label of the cluster domain), or a short form of a
          Service's or pod's name. It uses the tenant's real namespaces,
          and the names it may get later: its name, or a name that starts
          with it and `-`;
        - one with a host `<pod>.<service>` or `<service>` for the tenant's
          headless and `ExternalName` Services, also under `.svc` and the
          cluster domain;
        - one outside the tenant's namespaces, exported by name to one of
          them, or to a name that may be one later;
        - one whose address is, or may hold, the IP of a `Service` or a pod.

      It compares hosts in lower case. 147 mutations of the script, each
      must change what it lists or its exit code.
    - `tenants.mode: all` renders as before, but for two fixes: the label
      keys of the gateway pods, and `tenant-kinds`, which now compares a
      `VirtualService`'s hosts in lower case. The golden changes in those
      two lines.
- Live, `hack/lab/lab.sh chart-test --only scope` (AC-ISO-15): the release
  with `tenants.mode: list` and only `team-y` listed; `team-z` (a tenant
  with no gateway request) is the other tenant, in `team-z-dev`. As the
  cluster admin and as a service account with the lab's
  `lab-tenant-mesh-editor` role (as a team's Argo CD): the objects above
  are accepted in `team-z-dev` and refused in `team-y-gw`, each by the
  policy named. In `team-z-dev`, the identity objects, an Istio `Gateway`
  that selects `mto-api-gateway` and a `VirtualService` for the mesh with
  `team-y`'s gateway Service, a `Deployment` with the gateway-name label
  `mto-api-gateway`, and an `HTTPRoute` whose parent is `team-y`'s gateway
  Service, are refused, by the policy named; istiod (impersonated) may not
  make a `ServiceAccount` `mto-api-gateway-istio` there, but may make one
  for `team-z`'s own `Gateway`. A
  `Gateway` of class `istio`, an `HTTPRoute` and an `EnvoyFilter` that
  `team-z` makes serve a call from the outsider pod; a change of the
  `HTTPRoute` and the removal of the filter show in the next calls. An
  Istio `Gateway` in a namespace of no tenant adds a listener to `team-y`'s
  gateway pod (the known limit, measured). `tenant-precheck.sh` lists what
  `team-z` made, and nothing of its backend; after the cleanup, only what
  it listed before. The `team-y` API calls still get `200` and `403` as
  before. Then the release goes back to the lab values.

## Out of scope

- A shared host that other teams' old gateways still use. While a host is in
  `gateway.sharedHosts`, only cluster admins make a `Route` for it (G.18).
  A path-scoped rule for shared hosts is a later story, if a move needs it.
- A check that runs by itself when the platform adds a tenant to the list
  (a preflight). The script runs by hand; a preflight is a later option.
- The preflight of every install (G.28) checks the version of every
  `api-gateway` request, also of a tenant that is not listed. Older than
  this story; a team that does not use the extension has no request.
- The migration case where one tenant has both old gateways and the tenant
  gateway (docs/migration.md): its namespaces are checked as before.

## Done means

The roadmap's Done line for G.32, plus: `make verify` green with check 32
mutation-tested; the golden changed only by the two fixes (label keys, lower-case hosts); no Chart.yaml change; docs updated
(`docs/test-cluster.md`, ADR-0008, ADR-0009, design, values comment,
`charts/README.md`); `hack/test-cluster/tenant-precheck.sh`;
`hack/lab/lab.sh chart-test --only scope` passes on the kind lab, and the
older lab checks still pass; `docs/validation/drop-5.md` with pictures.
