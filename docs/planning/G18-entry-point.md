# G.18 — The entry point

Story: `docs/roadmap.md` G.18 (📝 Draft: the status changes only when the
user approves it). Acceptance: AC-ISO-10, AC-ISO-13, AC-ISO-2 (live), and
the internal-host part of AC-MIG-1.

## Why (one paragraph)

Drop 1 reaches a tenant's gateway only through one passthrough `Route` per
API host (the simple form of G.18). Today's per-API gateways also serve a
front-door host that all teams share, split by path, and an internal host per
API on the cluster router's domain; callers use both. An API can't move to
its tenant's gateway without a change for those callers until the gateway
serves them too (ADR-0009, AC-MIG-1). The router can split a host by path
only when it ends TLS and encrypts again to the gateway, and that second
connection carries no TLS server name (R4), so the gateway needs a listener
without a host name, a certificate the router trusts, and one `Route` per
granted prefix and internal host. A shared host also lets any namespace
claim a free path (R2), so admission must refuse a tenant's own `Route` on
it. Drop 4 builds this before the pilot team moves an API from the shared
host.

## Governing constraints

- ADR-0009: a tenant serves only the hosts and paths the platform grants;
  shared hosts split by path with reencrypt `Route`s; internal hosts granted
  per tenant; the `entry` listener with no host name; admission refuses a
  tenant's own `Route`. This story edits ADR-0009 in place (it is Proposed).
- ADR-0015: a new feature is a new template version, `1.2.0`; `1.0.0` and
  `1.1.0` render exactly as before; the platform never moves a team.
- ADR-0005: an API's path checks (segments, no `.` or `..`), APIs share a
  host by path, overlapping APIs on one host fail closed; the same rules hold
  for a granted prefix.
- ADR-0002 and CLAUDE.md invariant 9: every listener takes routes only from
  its tenant's namespaces; the only listener without a host name is `entry`.
- ADR-0008: tenants create only `TemplateInstance`s; only Template Operator
  makes the extension's `Route`s.
- ADR-0001 and CLAUDE.md invariant 14: every rendered name starts with
  `mto-api-` and carries the label `api-gateway.stakater.com/managed`.
- CLAUDE.md invariant 16 and design §9: no `lookup`; the `Route` API is
  checked with `.Capabilities`.
- R1 (measured on the kind lab with the OpenShift 4.18 router): a path
  matches by segments; `/orders` takes `/orders` and `/orders/...`, not
  `/ordersx`, which gets the router's own `503`. The router prefers the
  longest path (documented, not measured).
- R2 (measured on the kind lab): with the ownership check off
  (`InterNamespaceAllowed`), two `Route`s of one host with different paths
  in two namespaces are both admitted; the same host and path in two
  namespaces: the newer one gets `HostAlreadyClaimed`.
- R3 (measured on the kind lab with a lab CA in place of the service CA): a
  reencrypt `Route` with no destination CA trusts the router's default
  destination CA, which the ingress operator sets to the service CA bundle,
  and checks the name `<Service>.<namespace>.svc` (`verifyhost`).
- R4 (measured on the kind lab): the reencrypted connection carries no SNI.
- R5 (measured on the kind lab, one router replica): the router admits the
  waiting `Route` when the older one is deleted, and the calls move within
  about 1 s, with no `503` seen.
- T6, T7: templates survive empty lists and missing keys (`index` with
  `default`).
- The limit of OCPBUGS-61056, OCPBUGS-65848 and OCPBUGS-66920 (design §12,
  test-cluster.md known limits): `ValidatingAdmissionPolicy`s may not apply
  to resources that openshift-apiserver serves; not tested on OpenShift for
  `Route`s.

## Design

Chart `charts/mto-extension-api-gateway-bootstrap`:

- `values.yaml` and `values.schema.json`: `gateway.sharedHosts` (a list of
  `{host, paths: {<tenant>: [<prefix>, …]}}`), `gateway.internalDomain` (a
  DNS name or empty), `gateway.internalHosts` (`{<tenant>: [<host>, …]}`).
  `entryPoint.targetPort` is also the port of the new `Route`s.
- `templates/_helpers.tpl`: `shippedVersions` is
  `["1.0.0","1.1.0","1.2.0"]`; the chart fails when `gateway.sharedHosts`,
  `gateway.internalHosts` or `entryPoint.passthroughRoutes` is set and the
  cluster has no `route.openshift.io/v1/Route`.
- `templates/30-parent-template.yaml`: the parent's new parameters
  `sharedHosts`, `internalDomain`, `internalHosts`, `targetPort`, all
  `disableOverride`.
- `files/parent-gotemplate.tpl`: checks every grant (ADR-0009). A shared
  host is refused (with every prefix of its entry) when it is not a host
  name, is inside the base domain, is listed twice, is also an internal
  host, or overlaps an extra hostname. A prefix is refused when it is not a
  path prefix; two tenants' prefixes on one host are refused for both when
  one equals, or is a segment prefix of, the other. An internal host is
  refused with no `internalDomain`, when it is not one DNS label under it,
  is inside the base domain, is granted to two tenants (both), is also a
  shared host, or overlaps an extra hostname. An extra hostname that
  overlaps a shared or internal host is refused. The helper `hostOverlap`
  compares two host names, wildcards included. Refusals go to the
  skipped-tenants ConfigMap under `<tenant>.paths`,
  `<tenant>.internalHosts` and `<tenant>.hostnames`; a tenant below `1.2.0`
  with grants gets `<tenant>.entry`. The parent passes `sharedPathsOf` and
  `internalHostsOf` (only allowed tenants, only accepted grants) to the
  `api-gateway` and `api` Templates, and each tenant's version and grants to
  the API check.
- `files/team-gotemplate.tpl`: `$v12` (`1.2.0` or later). With grants, the
  `Gateway` gets the listener `entry` (no `hostname`, Secret
  `mto-api-gateway-entry-tls`) and the infrastructure annotation
  `service.beta.openshift.io/serving-cert-secret-name: mto-api-gateway-entry-tls`.
  One `Route` per grant:

  ```yaml
  apiVersion: route.openshift.io/v1
  kind: Route
  metadata:
    name: mto-api-entry-<first 10 hex of sha256(host + path)>
    labels: { stakater.com/tenant: <tenant>, api-gateway.stakater.com/managed: "true", api-gateway.stakater.com/version: <version> }
    annotations: { api-gateway.stakater.com/host: <host>, api-gateway.stakater.com/path: <path> }
  spec:
    host: <host>
    path: <prefix>                  # none for an internal host
    to: { kind: Service, name: mto-api-gateway-istio, weight: 100 }
    port: { targetPort: <entryPoint.targetPort> }
    tls: { termination: reencrypt, insecureEdgeTerminationPolicy: None }
    wildcardPolicy: None
  ```

  The status ConfigMap gets `sharedHosts` (`<host><prefix>`) and
  `internalHosts`. cert-manager `Certificate`s are made only for listeners
  with a host name.
- `files/api-check.tpl`: from `1.2.0`, `internalHost` (one of the tenant's
  internal hosts), `host: "-"` (needs `internalHost`), a shared host as
  `host` with the path under one of the tenant's prefixes there (equal, or
  the prefix and `/`), an internal host in `host` refused with a hint.
  Before `1.2.0`, `internalHost` and `host: "-"` are refused with the old
  text. Out: `hosts` (every host of the API) and `listenerHosts` (those a
  listener with a host name serves). The overlap check of APIs on one host
  runs on every host of each API.
- `files/api-gotemplate.tpl`: the `HTTPRoute` names every host of the API;
  the status gets `internalUrl` when the API has both hosts.
- `files/policy-gotemplate.tpl`: from `1.2.0`, the API rule and the rate
  limit entry's `:authority` match every host of the API; a passthrough
  `Route` only for `listenerHosts`; the `apis` status line gives every URL.
- `templates/25-tenant-admission.yaml`: the sixth tenant policy,
  `mto-api-gateway-tenant-routes`, with a `Deny` binding. In every
  namespace (the router serves a `Route` of any namespace on a shared host),
  on `CREATE` and `UPDATE` of `routes.route.openshift.io` and
  `ingresses.networking.k8s.io`, all users but Template Operator and a user
  who may update admission policy bindings: refused
  when a claimed host is two labels or more under the base domain, an extra
  hostname (wildcard suffixes too), a shared host or an internal host; a
  wildcard `Route` (`Subdomain`) whose domain covers one; a `Route` with no
  host whose generated label (its subdomain, or `<name>-<namespace>`) is the
  first label of an extra, shared or internal host, or has a dot, or, with
  `internalDomain`, whose generated host is one; a wildcard `Route` with no
  host. An update that keeps the host, path, subdomain and wildcard
  policy (an `Ingress`: its rules) passes, except a change to the spec of
  the extension's own `Route`s (its label, or a name `mto-api-*`). The chart
  then has twelve admission policies, six for tenant namespaces (the last
  also for every other namespace).

Not changing: the `tenant` and `extra-<n>` listeners; the passthrough
`Route`s of drop 1 for listener hosts; any object of a tenant on `1.0.0` or
`1.1.0`; the names of every existing object; the root-namespace policies;
the rate limit service.

## Tests (red first)

Render (`hack/chart-render-tests.sh`), written before the change:

- Check 31 `entry` (values `hack/render-fixtures/entry-values.yaml`, API
  requests `entry-instances.yaml`, expected status texts
  `entry-api-instances.txt`; `team-b` on `1.2.0`, `team-a` on `1.0.0`):
    - without the `Route` API, the install fails and names it;
    - each refused grant listed with its reason: overlapping prefixes (both
      tenants), a shared host listed twice (both entries), a prefix with a
      trailing `/`, a shared host inside the base domain, a shared host that
      overlaps an extra hostname, an internal host with two labels, outside
      the domain, granted to two tenants (both); `team-a.entry` for the
      `1.0.0` tenant; nothing more;
    - the grants the parent passes (`sharedPathsOf`, `internalHostsOf`);
    - `team-a` on `1.0.0` renders as without the grants;
    - `team-b`'s listeners (`entry` with no host name and the
      `mto-api-gateway-entry-tls` Secret), the service CA annotation, its five
      `Route`s field by field (unique names), its status keys, and
      `Certificate`s only for the listener with a host name;
    - no `Route` and no `entry` listener for a tenant without a grant or
      below `1.2.0`;
    - each API request's status, and the reasons: a path outside the
      tenant's prefixes, an internal host of another tenant, an internal host
      in `host`, `host: "-"` without `internalHost`, overlapping paths on an
      internal host, a refused prefix's host, `internalHost` on `1.0.0`, a
      shared host on `1.0.0`;
    - the `HTTPRoute` host names, `url` and `internalUrl`;
    - the child: each API rule names every host of its API and only those;
      the rate limit entry's host match; no passthrough `Route` for a shared
      or internal host; the `apis` status line;
    - every new object validates against the vendored CRDs (the `Route` CRD
      `hack/crds/route.openshift.io_routes.yaml` is new);
    - `1.2.0` with no grant renders as `1.1.0`, but the version;
    - every case of `entry-admission-cases.yaml` passes with `hack/vap-eval`
      (a longer path and a free path on a shared host, an internal host, a
      generated host and a subdomain that hit an internal host or a shared
      host's first label, a wildcard `Route` on the router's domain, an
      `Ingress` for a shared host refused; a host next to a shared host,
      Template Operator's `Route` and an update that keeps the host
      allowed).
    - Mutations that must fail the check: a version gate that opens on
      `1.0.0`; a shared-host path check that never refuses; an `edge`
      `Route`, one that allows plain HTTP, one to another Service, and one
      with the path `/`; a policy that skips the generated host on
      `internalDomain`; an `entry` listener with a host name.
- Check 13 `schema`: a shared host with no paths, an internal domain with a
  wildcard, internal hosts as a list.
- Check 21 `admission`: twelve policies, six for tenant namespaces.
- Check 15 `crd`: the `Route` group is owned (the exact object count).
- Also in check 31 (added in review): a shared host that is not a host
  name, one that is also an internal host, one covered by a wildcard extra
  hostname; the same prefix for two tenants; a prefix `/` next to another
  tenant's prefix; a `..` segment; an internal host with no
  `internalDomain`, inside the base domain, or overlapping an extra
  hostname; an extra hostname refused because it overlaps a shared or
  internal host; a grant to a name that is no tenant; two prefixes of one
  tenant on one host (two `Route` names); a tenant with internal hosts
  only; an API path that starts with a prefix but is not under it
  (`/billingx`); a route that no `api` instance made on an internal host.
  Below `1.2.0` the grants change nothing: team-a on `1.0.0` and on
  `1.1.0` renders every object, its child too, as with no grant.

Live, on the kind lab with the OpenShift 4.18 router (`hack/lab/router/`,
the ownership check off as for `InterNamespaceAllowed`; the lab plays the
service CA, so it makes `mto-api-gateway-entry-tls` for
`mto-api-gateway-istio.<namespace>.svc` with the lab CA that the router
trusts). Install the chart with grants (`front.example.com`: `/orders` to
`team-a`, `/billing` to `team-b`; one internal host per tenant), move both
tenants to `1.2.0`, and call through the router's Service with real tokens:

- AC-ISO-10: `shop` gets `200` from `orders` on `/orders/v2/x`, `bank` gets
  `200` from `billing` on `/billing/x`, each through its own tenant's
  gateway; `/ordersx` gets the router's `503` and reaches no gateway; an
  `api` instance of `team-a` on `/billing/x` is refused;
- AC-ISO-13: `shop` gets `200` on the internal host and `/orders/v2/x`, and
  `403` on a path of no API there;
- no SNI at the gateway: the calls reach the `entry` listener (the router's
  rendered configuration has no `sni` on the gateway's server line); the
  Service `mto-api-gateway-istio` carries the copied annotation;
- as a tenant user: a `Route` for a granted host and an `Ingress` for an
  internal host are refused by `mto-api-gateway-tenant-routes` (on kind the
  `Route` API is a CRD of the Kubernetes API server; this says nothing
  about OpenShift);
- a tenant moved back to `1.1.0` with grants: `<tenant>.entry` in the
  skipped-tenants ConfigMap, no `entry` listener, no `Route`, its shared and
  internal host APIs refused;
- AC-MIG-1, internal host: an old `Route` for the host in another namespace
  holds it; after it is deleted, the router admits the tenant's `Route`;
  a caller once a second sees no `5xx`.

Run on the kind lab with `hack/lab/lab.sh chart-test --only entry`
(`check_entry`; the lab's tenants are `team-y` and `team-z`, the shared host
`front.lab` and the internal host `orders-team-y.apps.lab`): 38 results, 0
failed. It covers the items above, except that the internal host's hand-over
(R5) is the router spike's measurement, not this check's. It adds the move
back on a shared host: a cluster admin puts an old `Route` with a longer path
back, the router sends that path to the old backend, and after the delete
the path is the gateway's again.

## Out of scope

- Every check on a real OpenShift cluster: the service CA's certificate,
  `InterNamespaceAllowed` on an IngressController, several router replicas,
  a Service Mesh 3 gateway behind the router, and whether OpenShift applies
  admission policies to `Route`s (G.0; test-cluster.md known limits).
- A wildcard passthrough `Route` on a dedicated IngressController for the
  tenant's own hosts: a new story, if G.0 shows the need.
- Rehearsing the whole move and move back of a real API (migration.md): G.9.
- One shared list of refused kinds with the Service Mesh extension: G.23.
- DNS for shared and internal hosts, and the router's own certificates: the
  platform's.

## Done means

The roadmap Done line of G.18; `make verify` green (check 31 and its
mutations, the admission cases); the golden regenerated after the intended
change, and the frozen `golden-1.0.0.yaml` unchanged; the live checks above
passing on the kind lab, with the results in `hack/lab/.state/`; the docs
updated: ADR-0009, design (§3, §6, §7, §9, §10, §12), parameters,
`charts/README.md`, team guide (section 16), test-cluster (drop 4, known
limits), migration (the open items), parity, acceptance, gateway-baseline
R1 to R5. The chart version in `Chart.yaml` is not bumped: nothing is
released yet.
