# Roadmap

Phases → milestones → user stories. **Every story delivers a demo-able outcome.**

## How we work

- **Story format:** *As a `<role>`, I want `<capability>`, so that `<value>`.*
  Every story has a **Done:** line and cites the acceptance scenarios it
  satisfies (`acceptance.md`, e.g. **AC-ISO-1**).
- **Lifecycle:** **📝 Draft** (written, not agreed — may be re-scoped or killed)
  → **👍 Approved** (a human said build it) → **🔨 In progress** → **✅ Done**
  (Done line met, `make verify` green, planning doc linked). Nothing moves from
  Draft to In progress without explicit approval.
- **One story at a time**, end to end. Walking skeleton first: one tenant, one
  API, one caller, checked and proven, then thicken.
- **Reuse, don't redesign.** The bootstrap chart shape, the per-tenant
  fan-out, the skipped-tenants ConfigMap, the render harness and the version
  rules come from `mto-extension-vault-enterprise` (ADR-0001).
- The method: `method.md`.

## Phases

| Phase | Demo outcome |
|---|---|
| **0 · Prove the ground** | Every open question in `gateway-baseline.md` answered: on kind with upstream Istio (ambient) and Template Operator first, then on a live OpenShift with Service Mesh 3; ADRs moved to Accepted or superseded. |
| **1 · Walking skeleton** | A team asks for its tenant's gateway → it appears in the team's namespace and scales → the team creates one `api` instance → `shop` gets `200`, a caller without the API gets `403`, too fast gets `429`, a pod calling the backend directly is refused → the team tunes its claim headers and correlation ID with annotations. |
| **2 · Trustworthy** | Status and preflight, lifecycle, admission, migration from per-API gateways, an upgrade test — ready for a design partner. |
| **3 · Complete** | RHBK roles from the route, a second gateway for a tenant only if a need arises (G.12), observability per tenant, docs. |

## Drops for the pilot

The first pilot team tests on a test cluster in drops, so it can start
early (agreed 2026-12-04). A drop groups stories; each story keeps its own
status below. A drop is ready when its stories pass `make verify` and the kind
lab, and [`test-cluster.md`](test-cluster.md) works on the test cluster.

| Drop | Stories | The pilot team can |
|---|---|---|
| 1 | G.21, G.29, G.2, G.13, G.26, G.24, G.18 (simple form: one passthrough `Route` per API host) | ask for its gateway, publish an API, call it with a token |
| 2 | G.5, G.25, G.4, G.16, G.3, G.6 | limit the rate, tune its gateway, lock its backends, use backends outside the cluster, read the full status |
| 3 | G.8, G.28, G.7 | all of admission, versions and lifecycle |
| 4 | G.18 (the full entry point, version `1.2.0`: shared hosts and internal hosts through the router's reencrypt `Route`s), G.27 (stable issuer keys: a runbook and a live check, no chart change) | share a front-door host with other tenants, split by path, keep an API's internal host on the cluster router, and import a realm or change its key with no refused call |
| 5 | G.32 | get its gateway on a shared cluster, with the chart for its tenant only, while other teams keep their own gateways |
| 6 | G.35 | get an internal host for each API with no change to the platform values |
| 7 | G.34, G.37 | turn off the caller headers its per-API gateway did not send (a team setting), and keep the access log its per-API gateway wrote (a platform default, no team setting) |

Drop 1 already has the parts of G.8 and G.28 it needs: the required `version`
(only `1.0.0`) and the admission policy for requests. Migration (G.9), the
upgrade suite (G.10) and Phase 3 are in no drop yet.

---

## Phase 0 — Prove the ground

**Story G.19 — Kind spike** ✅ *Done* (2026-11-26; planning: [`planning/G19-kind-spike.md`](planning/G19-kind-spike.md); the lab: [`hack/lab/`](../hack/lab/README.md), `make lab-up lab-test`, 81 of 81 checks on Istio 1.27.9 and 1.30.8)

As the engineer building the extension, I want the riskiest Istio and
Template Operator assumptions tested on a kind cluster first, so that every
chart story builds on observed behaviour, not on docs alone.

Done: the lab in `hack/lab/` (kind, Gateway API, upstream Istio in ambient
mode, Template Operator v2 with a stub `Tenant` CRD, a lab issuer, an echo
backend, the rate limit service with Redis), with no customer data; evidence
in `docs/spikes/g19-kind-findings.md` on Istio 1.27.9 and 1.30.8 for: root
namespace `selector` policies combined with `targetRefs` policies on a
gateway; the empty `ALLOW` denying and `rules: [{}]` allowing; claim headers
overwritten and caller copies removed, `x_sub` included; virtual-host rate
limit actions with no name (M14) and one entry per API (M18), a missing `azp`, an unknown tier, and the tier expression with odd tokens (no
roles, one role as a string, several tiers, hyphenated API names; M20); a token of another tenant's issuer (M17, Q18); an unreachable issuer's keys
while the other issuers keep working (Q19); a root-namespace policy change and
open connections (Q20); an external backend through an `ExternalName`
Service, `ServiceEntry` and `DestinationRule` (Q22); the waypoint lock: other callers of the Service refused, the gateway's traffic and
the open paths allowed, probes and monitoring working, and which calls bypass
the waypoint (M4, M21, Q5, Q21); Template Operator's empty LIST
and missing-key behaviour (T6, T7); the default Service type of a gateway
(M13); that an `AuthorizationPolicy` scoped by host and path keeps two APIs
on one host apart, with segment prefixes, `//`, `/./`, `/../`, `%2F`, a query
string, a path in another case, and a rewrite on the route (M16, Q16); that a
name an existing object holds is refused by the admission policy, so Template
Operator applies nothing, and that deleting a request never removes such an
object (T4, T10, issue #11; first observed with Template Operator v0.0.8 and
main on 2026-11-26); that no request passes while the policies are applied in any order
(issue #10); the metrics port of the gateway and the waypoint (M23); kubelet
probes under STRICT mTLS (M24); a change of the rate limit configuration (S1);
`gateway-baseline.md` rows updated.

**Story G.0 — Live spike on OpenShift** 📝 *Draft*

As the engineer building the extension, I want the OpenShift-only questions
answered on a live cluster, so that the entry point and the Service Mesh
operator behave as the charts expect.

Done: on an OpenShift lab with Service Mesh 3 (ambient) and Template Operator:
the SNI a reencrypt and a passthrough `Route` send to a gateway with
hostname-bound listeners (R4); a wildcard passthrough `Route` on a dedicated
IngressController; one shared host split by path between two tenants'
gateways with reencrypt `Route`s, `InterNamespaceAllowed`, the `entry`
listener and the service CA certificate (R1–R3, Q17); an internal host on the
cluster router moved from one gateway's `Route` to another's, and how long it
has no backend (R5); the Service Mesh control
plane's key reload interval set to 3 minutes, and how long tokens are refused
after an issuer's keys change (M19); that Service Mesh 3's proxy includes the
expression rate limit descriptor (M20; if not, ADR-0003's tier claim fallback);
the Service Mesh operator's `istio` GatewayClass, port
mapping and `parametersRef`; the open questions in `gateway-baseline.md` that
kind can't answer; evidence in `docs/spikes/g0-findings.md`; each ADR
Accepted or superseded. Planning:
[`planning/G0-live-spike.md`](planning/G0-live-spike.md).

---

## Phase 1 — Walking skeleton

**Story G.1 — A gateway per tenant, on request** ✅ *Done*

As an API team, I want to ask for my tenant's gateway with one
`TemplateInstance`, so that I get a gateway with the platform's settings
without configuring one; as a platform team, I want each tenant to have at most
one, and to decide everything about it.

Done: bootstrap chart with the parent `Template` and `TemplateInstance`; the
parent publishes the `api-gateway` Template (only tenant namespaces, sync
`strict`, every parameter `disableOverride`: `tenantOf`, `owner`, granted
extra host names, gateway settings); a team's parameterless request renders,
in its own namespace, `Gateway` `<request>` (renamed `mto-api-gateway` in G.29) with the listeners of ADR-0002 and
ADR-0009, its autoscaling ConfigMap and its certificates, or only a status
ConfigMap that says why not; one owner per tenant (the oldest valid request);
invalid tenant names, refused host names and refused requests listed; the
render harness (golden, CRD validation against vendored Gateway API and
cert-manager CRDs, listener, trust and forbidden-kind checks) wired into
`make verify`. Live checks wait for G.0. Satisfies **AC-ISO-1**,
**AC-ISO-2**, **AC-ISO-9**, **AC-R-1**, **AC-R-5**, **AC-LIFE-1**,
**AC-LIFE-5**. Planning:
[`planning/G1-gateway-per-tenant.md`](planning/G1-gateway-per-tenant.md).
Code: the branch `feat/g1-bootstrap-chart` (PR #14).

**Story G.20 — The harness renders like Template Operator** 📝 *Draft*

As the engineer building the extension, I want the offline render to fail
where Template Operator fails, so that a green `make verify` means the chart
renders live.

Done: a Go renderer in `hack/render/` (Go templates with Sprig, as Template
Operator's engine, and `missingkey=error`) replaces the helm `tpl` shim for
every gotemplate; Istio CRDs (`security.istio.io`, `networking.istio.io`,
`telemetry.istio.io`) vendored for `crd-validate`; fixtures for an empty
LIST and for listed objects without annotations, each failing offline as it
would live; a check that fails if a Template carries a Helm hook annotation,
since Template Operator doesn't run hooks (#6), or if the bootstrap chart uses
`lookup`, which returns nothing under Argo CD (H1), or if a LIST parameter's
JSONPath is not `.items` (an empty list then fails the whole render, T7); the
renderer prints `<no value>` for a missing key read with `index`, as Template
Operator does (T6); the render tests pass
`--api-versions`, as Argo CD does (H2); golden unchanged.

**Story G.21 — Gateways are internal and labelled** 📝 *Draft*

As a platform team, I want every tenant gateway reachable only through the
entry point and recognisable by one label, so that no tenant gets a load
balancer and the cluster-wide floor finds every gateway.

Done: the team render sets `networking.istio.io/service-type: ClusterIP` in
the `Gateway`'s own annotations (Istio ignores it in `infrastructure`, M13)
and the platform label in the `Gateway`'s `infrastructure`; render check and
mutation test; golden regenerated. Satisfies **AC-R-7**.

**Story G.29 — The extension never takes over a live object** 📝 *Draft*

As a platform team, I want the extension to leave alone every object that it
didn't create, so that no request can change or delete a production gateway
(issue #11).

Done: the gateway is always `mto-api-gateway`, and every object rendered
outside `mto-api-gateways` has a name that starts with `mto-api-` or `api.`
and the label `api-gateway.stakater.com/managed` (the G.1 code moves from
`<request>` names); the bootstrap chart's `ValidatingAdmissionPolicy`
`mto-api-gateway-no-adoption`, applied before the parent; the preflight check
for a reserved name without the label; render checks for the names and the
label, with mutation tests; live on the kind lab with Template Operator: a
hand-made object with a reserved name makes the instance apply nothing and
its status name the object, the object stays unchanged, and deleting the
request leaves it; another extension's takeover still works (ADR-0001,
ADR-0002). Satisfies **AC-LIFE-7**.

**Story G.2 — The security baseline** 📝 *Draft*

As a security owner, I want every tenant gateway to refuse a request without
a valid token and to deny by default, before any API exists, so that no API is
ever served without the checks.

Done: the bootstrap chart renders, in the Istio root namespace, the
issuer-pinned `DENY` floor and the empty `ALLOW`, both selecting the gateway
label; the parent emits the per-tenant child `TemplateInstance` (ADR-0013),
which renders the `RequestAuthentication` (token from the `Authorization`
header only) and the header-removal `EnvoyFilter`; the `EnvoyFilter`
allowlist check replaces the forbidden-kind check; render checks and mutation
tests; live on the kind lab: no token, an invalid token, a token in the query
string, and a valid token without an API rule are all refused. Satisfies
**AC-R-1**, **AC-R-2**, **AC-ISO-8**, **AC-AUTH-1**, **AC-AUTH-2**,
**AC-AUTH-6**, **AC-AUTH-7**, **AC-AUTH-9**, **AC-LIFE-1**.

**Story G.13 — One issuer, many, one per tenant, or one per API** 📝 *Draft*

As a platform team, I want to trust one issuer, several, or a tenant's own
issuer for that tenant only, so that environments and teams with their own
Keycloak share one cluster without trusting each other's tokens.

Done: bootstrap values `auth.issuers`, `auth.defaultIssuers` and `auth.tenantIssuers`
(ADR-0004); the floor lists every issuer; each tenant's
`RequestAuthentication` and API rules name only its issuers; the parent
refuses an unknown name, a duplicate URL, and a tenant-run issuer used by
another tenant, and skips a tenant with no issuer; render checks for one,
two and per-tenant issuers; live on the kind lab with two lab issuers: each
tenant accepts its own tokens and refuses the other's, also with a forged
claim for its API; an API that names its tenant's registered issuer in
`issuers` is the only one that trusts it; adding an issuer restarts no pod.
Satisfies **AC-AUTH-10**, **AC-AUTH-11**, **AC-AUTH-12**, **AC-R-2**.

**Story G.8 — Admission, before any API is served** 📝 *Draft*

As a security owner, I want a tenant user refused when it tries to change or
impersonate its gateway, so that the gateway's namespace being the tenant's
doesn't weaken the checks.

Done: a `ValidatingAdmissionPolicy` and binding in the bootstrap chart, in
tenant namespaces, for platform admins and a platform's GitOps too (Template
Operator and the mesh's control plane change the gateway's objects; exec,
attach, port-forward and debug pass only for a user who may change admission
bindings; a token only for a node's kubelet),
refusing: a `Gateway`, `EnvoyFilter`, `WasmPlugin` or
`TrafficExtension`; a `RequestAuthentication`, `AuthorizationPolicy` or
`Telemetry` that targets a `Gateway` or selects gateway pods; a pod using a
gateway's service account; `exec`, `attach` and `port-forward` into gateway
pods; the label `istio.io/dataplane-mode=none` on a pod; the labels
`istio.io/use-waypoint` and `istio.io/use-waypoint-namespace` on a tenant's
Service or pod; an `HTTPRoute` in a
tenant namespace; a `valueFrom` parameter on an `api` or `api-gateway`
instance (T9, ADR-0005); Template Operator and
Istio's own writes allowed; a ClusterRole for `templateinstances` aggregated
to `edit` and `admin`, so tenant editors and owners can create their requests
and `api` instances (T11); render checks; live as a tenant editor on the kind
lab with the Multi-Tenant Operator. Satisfies **AC-ISO-6**.

**Story G.26 — An API is a `TemplateInstance`** 📝 *Draft*

As an API team, I want to publish an API with one `TemplateInstance` that
names its host, path and backend, so that I never write a route and the
platform can check every route it serves.

Done: the parent publishes the `api` Template (tenant namespaces only, platform
parameters `disableOverride`, `strict`); an instance renders the `HTTPRoute`
`api.<api>` (prefix or exact operations, rewrite, backend in its namespace,
`host: "-"` for an API with only an internal host,
the annotation) and the ConfigMap `api.<api>`; each check of ADR-0005 has a
render test, and an invalid parameter or a tenant with no gateway renders
`refused` and no route; live: `orders` and `payments` attach to `team-a`'s
gateway. Satisfies **AC-AUTH-8** (refused parts), **AC-LIFE-2**.

**Story G.3 — The tenant's routes, listed** 📝 *Draft*

As an API team, I want to see which of my `api` instances serve and which
routes are not APIs, and why, so that I can fix an API before anyone calls it.

Done: the child lists the tenant's `TemplateInstance`s, `HTTPRoute`s and
`Service`s by the tenant label; the status ConfigMap `mto-api-gateway-apis` in the gateway's namespace lists
APIs, routes that are not APIs, duplicate API names (oldest wins), path
conflicts on one host (ADR-0005) and invalid backends; a tenant with no
routes renders cleanly. Satisfies **AC-OPS-2** (route parts).

**Story G.4 — The backend lock** 📝 *Draft*

As an API team, I want my backend to accept calls only from my tenant's
gateway, so that nobody in the cluster can skip the gateway's checks.

Done: per backend namespace with a locked API, a waypoint
`mto-api-gateway-waypoint` (autoscaled, platform values); per backend Service, an
Istio `AuthorizationPolicy` on the Service, enforced by the waypoint: `DENY`
every path but `backendLock.publicPaths` from every identity but the tenant
gateway's (ADR-0007); the team's `backendLock: "off"` and
`backendLock.lockedTenants`; a request the platform refused keeps its lock; a
backend that can't be locked (`ExternalName`, a namespace outside the mesh
or without the ambient and waypoint labels, a Service with a waypoint label
of its own, for a STRICT tenant a Service with no selector) gets no API rule
and is listed; `backendLock.strictMtlsTenants`: a STRICT
`PeerAuthentication` on the pods of each locked Service of those tenants
(ADR-0007); `backendLock.existingWaypoints` (no waypoint of ours where a
namespace keeps its own, also one in another namespace); the waypoint kept
while the namespace's label names it; the label's value checked; the
statuses `lockBypass`, `idleWaypoints` and `unlocked`; live: `intruder` refused through the Service,
also after an extra `ALLOW`; the open paths, probes and monitoring work; the
gateway allowed; calls to a pod's IP recorded (Q21); with STRICT, `outsider`
refused and probes passing. Satisfies **AC-ISO-5**,
**AC-ISO-7**, **AC-ISO-11**, **AC-ISO-12**, **AC-ISO-14**.

**Story G.16 — Backends outside the cluster** 📝 *Draft*

As an API team, I want to publish an API whose backend runs outside the
cluster, as I can today, so that every API of the per-API gateways can move.

Done: the `api` instance's `externalHost`, `tls`, `tlsSni` and `tlsSecret`
(exactly one of `service` and `externalHost`); the `api` instance renders the
`ExternalName` Service and the route with the `Host` rewrite; the child
renders the `ServiceEntry` and the `DestinationRule` in the gateway's
namespace, as today's chart (ADR-0014); no lock, no token forwarding; the
status lists the API as `external`; live on the kind lab with a TLS host
outside the mesh, `SIMPLE` and `MUTUAL`. Satisfies **AC-EXT-1**,
**AC-EXT-2**.

**Story G.24 — An API's route gets its rule** 📝 *Draft*

As an API team, I want my `api` instance to publish my API with the right
allowed-API rule, so that I never write a security rule and never get one
wrong.

Done: per valid API route, one `ALLOW` in the gateway's namespace scoped to
the route's host and path (or exact operations), with the closed rule of
ADR-0006 and `azp` required; overlapping paths on one host fail closed; live:
`shop` `200` with headers set from the token, `bank`, `near`, `bare` `403`,
`plain` and `plain-extra` serve nothing, the prefix tenant isolated,
`payments` on `orders`' host isolated from `orders`, an overlapping
`orders-admin` closes both.
Satisfies **AC-ISO-3**, **AC-ISO-4**, **AC-AUTH-3**, **AC-AUTH-4**,
**AC-AUTH-5**, **AC-AUTH-8**, **AC-R-4**, **AC-R-6**, **AC-LIFE-2**.

**Story G.5 — Rate limit tiers** 📝 *Draft*

As a platform team, I want each authenticated caller limited by its tier on
every API, so that no caller uses more than its share of a tenant's gateway.

Done: the bootstrap chart deploys the rate limit service with its tier
configuration from bootstrap values, with today's values as defaults
(autoscaler, disruption budget, spread, resources, probes, the image by digest;
Redis as one server or Sentinel, its address and Secret as values); the
configuration `ConfigMap` named by a hash of its content, and the image
pinned by the digest of a multi-arch image (S1); the ServiceAccount
`ratelimit`, `appProtocol: grpc`, no debug port on the Service, and an
`AuthorizationPolicy` that lets only tenant gateways call it (each tenant's
child allows its own gateway's exact identity); one replica
allowed on a small cluster, with no disruption budget then; a Redis password
change restarts it (`rateLimit.redis.passwordRevision`); fail open by
default; the
child renders the rate limit `EnvoyFilter` (one entry per API, matched on
its host and path; descriptors `tenant`, `api`, `tier` from the caller's
role for the API by exact text, the lowest when none (ADR-0003, M20), `azp`); the team's `rateLimit` switch per API, `lockedTenants`, `unlimited`
per tenant and per API, and the failure mode as platform values; live: `429` at the limit, per API and caller, a missing or unknown
tier at `bronze`, an exempt tenant and an exempt API unlimited; a change of
the tiers rolls the service one pod at a time, under load, with no failed
request. Satisfies **AC-RL-1**,
**AC-RL-2**, **AC-RL-3**, **AC-RL-4**, **AC-RL-5**, **AC-RL-6**, **AC-RL-7**,
**AC-RL-8**, **AC-RL-9**.

**Story G.25 — Team settings on the gateway request** 📝 *Draft*

As an API team, I want to set my backend's claim headers, a correlation ID and
my access logs and traces myself, so that I don't wait for the platform team
for settings that can't weaken security.

Done: the `api-gateway` Template declares the four optional parameters
`claimHeaders`, `correlationId`, `accessLog` and `traceHeaders`; the parent
reads them from the owner request and checks each value (ADR-0012); the child renders the claim-header extras, the
correlation-ID `EnvoyFilter` and the `Telemetry` (with the platform's trace
sampling rate, default 100 %, and trace tags for the correlation header and
every claim header, as today); mapped claims optional, only `azp` required;
the header filter's two lists, `headers.refusedTargets` and `headers.removed`,
with a render check that it never removes `authorization` or `host`; refused
values listed with the reason, and a misspelt name failing only the request; live: a mapped header set from the token and the
caller's copy removed, the correlation header added when absent and kept when
sent. Satisfies **AC-KNOB-1**, **AC-KNOB-2**, **AC-KNOB-3**, **AC-R-3**.

**Story G.18 — The entry point** 📝 *Draft*

As a platform team, I want tenants to share a front-door host split by path,
and to keep each API's internal host on the cluster router, so that an API
moves to its tenant's gateway without a change for its callers (ADR-0009).

Done: version `1.2.0` of the templates (ADR-0015; `1.0.0` and `1.1.0` render
the same objects as before, also with grants; a tenant below `1.2.0` with
grants is listed under `<tenant>.entry`); the platform values
`gateway.sharedHosts`,
`gateway.internalDomain` and `gateway.internalHosts`, each grant checked by
the parent and each refusal listed with its reason under `<tenant>.paths` or
`<tenant>.internalHosts` (a shared host that is not a host name, inside the
base domain, listed twice, also an internal host or overlapping an extra
hostname; a prefix that is not a path prefix; two tenants' prefixes where
one equals, or is a segment prefix of, the other, refused for both; an
internal host with no `internalDomain`, not one DNS label under it, inside
the base domain, granted to two tenants, also a shared host or overlapping
an extra hostname), and an extra hostname that overlaps a shared or internal
host refused; on `1.2.0`, the gateway's listener `entry` with no hostname
and its certificate `mto-api-gateway-entry-tls` from OpenShift's service CA
(the infrastructure annotation; no cert-manager `Certificate`), and one
reencrypt `Route` `mto-api-entry-<hash>` per granted prefix and per internal
host, to `mto-api-gateway-istio`, with no plain HTTP and no wildcard; the
request's status lists `sharedHosts` and `internalHosts`; the `api`
instance's shared host (its path under a tenant prefix), `internalHost`,
`host: "-"`, an internal host in `host` refused with a hint, `internalUrl`
in its status, the API rule and the rate limit entry for every host of the
API, and passthrough `Route`s only for listener hosts; the chart fails
without the `Route` API when these values or `entryPoint.passthroughRoutes`
are set; the admission policy `mto-api-gateway-tenant-routes` (a tenant's
`Route` or `Ingress` for a host the extension serves, a wildcard `Route`
that covers one, a `Route` whose generated host may be one; an update that
keeps the host, path, subdomain and wildcard policy passes, but not for the
extension's own `Route`s); render check 31 (`entry`) with its
mutations and `entry-admission-cases.yaml`; live on the kind lab with the
OpenShift 4.18 router: a shared host split per tenant, `/ordersx` answered
`503` by the router, an internal host, no SNI at the gateway, a tenant's own
`Route` and `Ingress` refused, and an old-version tenant's `<tenant>.entry`
line; the docs (ADR-0009, design, parameters, team guide, test cluster,
migration). Drop 1 built the simple form for the tenant's own and extra
hostnames: one passthrough `Route` per API host. Not in this story: a
wildcard passthrough `Route` on a dedicated IngressController for those
hosts (a new story, if G.0 shows the need), and every check on a real
OpenShift cluster (G.0), among them whether OpenShift applies the admission
policy to `Route`s (test-cluster.md, known limits). Satisfies
**AC-ISO-2** (live), **AC-ISO-10**, **AC-ISO-13**. Planning:
[`planning/G18-entry-point.md`](planning/G18-entry-point.md).

---

## Phase 2 — Trustworthy

**Story G.6 — Status, monitoring and preflight** 📝 *Draft* — gateway
`Programmed`, refused knobs, and a `Route` the router didn't admit, in the
request's status; namespaces outside the mesh and hosts
outside the tenant's hostnames in `mto-api-gateway-apis`; a `PodMonitor` per gateway
and per waypoint (`monitoring.podMonitor.*`, M23); the preflight in three
layers (values schema, APIs by `.Capabilities`, a hook `Job` for the live
state) for Service Mesh, the Gateway API and Istio APIs, Template Operator,
the issuer and Redis, and the version floors in
[`support-matrix.md`](support-matrix.md), the same under Helm and Argo CD
(design §9). Satisfies **AC-OPS-2**, **AC-OPS-7**, **AC-OPS-8**.

**Story G.7 — Lifecycle** 📝 *Draft* — `api` instance deleted, request deleted,
tenant deleted, a hand edit reverted or refused; nothing left behind, nothing
else touched. Satisfies **AC-LIFE-2**, **AC-LIFE-3**, **AC-LIFE-4**,
**AC-LIFE-6**.

**Story G.23 — Admission, agreed with the Service Mesh extension** 📝 *Draft* —
one shared list of refused kinds with the Service Mesh extension (it also
decides on `ServiceEntry`, `Sidecar` and `WorkloadEntry`: a `WorkloadEntry`
with a gateway pod's IP address takes the pod's Services); a `parentRef`
to another tenant's gateway; a tenant's OpenShift `Route` under the base
domain, for a shared host or for a granted internal host (ADR-0009; drop 4
builds this part as `mto-api-gateway-tenant-routes`, story G.18).
Satisfies **AC-ISO-6** (shared list).

**Story G.9 — Migration from per-API gateways** 📝 *Draft* — the per-API
gateways serve production, so the runbook in
[`migration.md`](migration.md) and a lab rehearsal that move one API at a
time (several old gateways on one backend Service, which the backend lock
lets pass with the platform value `migration.oldGateways` while they run
side by side, today's Redis allowing the
new rate limit service, existing waypoints kept), on the test cluster first, with no change for callers: today's tokens
work through the platform's old-role mapping (ADR-0006); the headers each
backend reads compared through both gateways; a values file turned into an
`api` instance on the same shared host and path; an internal host granted to
the tenant and moved with its `Route`; one change that moves the
path's entry point and one that moves it back; the error rate, latency and
`401`/`403`/`429` counts compared before and after; the old gateway removed
after the agreed period. Satisfies **AC-MIG-1**, **AC-MIG-2**, **AC-MIG-3**,
**AC-MIG-4**. Planning (the old gateways on the backend lock):
[`planning/G9-old-gateways.md`](planning/G9-old-gateways.md).

**Story G.10 — Upgrades prove themselves** 📝 *Draft* — the live suite runs
after a chart upgrade, from the chart of the pull request's base to the
branch's; a rollback to the previous chart on a cluster that serves
traffic; through both, no tenant object changed or replaced, and a caller
sees no `5xx` and no `403`; the runs kept as evidence, and the tested
versions written into [`support-matrix.md`](support-matrix.md) (#7). The
Service Mesh minor upgrade is story G.40 (split on 2026-12-22), and so is
AC-OPS-1 (moved on 2026-12-24). Satisfies **AC-OPS-4**, **AC-OPS-9**.
Planning:
[`planning/G10-chart-upgrade.md`](planning/G10-chart-upgrade.md).

**Story G.28 — Teams choose their version** 📝 *Draft* — semantic versions;
the gateway request's required `version`; the parent, the child and the `api`
Template rendering each tenant's version; `versions.allowed`, by default
every version the release ships; admission refuses a missing or unallowed
version; the live preflight refuses an install or a `versions.allowed` change
that removes a version in use, and names the tenant;
`mto-api-gateway-versions`; `gateway.meshRevision` for a mesh upgrade one
tenant at a time; live: an install changes no tenant, a team moves and moves
back, an install that drops a version in use is refused; no dropped requests
(ADR-0015, issue #8). Satisfies **AC-OPS-4** (live on 1.0.0, the version
every tenant uses; on 1.1.0 the render checks compare every object, and the
live check calls one API), **AC-OPS-5**, **AC-OPS-6** (the rolling restarts;
the move to another Istio revision is not run yet).

**Story G.41 — The gateway closes an idle backend connection first** 📝 *Draft*

As a team whose backend closes idle connections after a few seconds, I want
the tenant gateway to close them first, so that no caller gets a `503` when
a call comes in the same moment as the backend's close. Found on
2026-12-24: the live suite's caller of `orders` failed in 17 of 150 runs of
the version check, each with this `503` and with no pod change. It takes
over G.31, the same race, kept in the backlog on 2026-12-06.

Done: version `1.5.0` of the policy Template renders, in the gateway's
namespace, one `DestinationRule` per in-cluster backend Service of the
tenant's APIs, for the gateway only (`exportTo: "."`), with the platform
value `gateway.backendIdleTimeout` (`4s` by default) as its idle timeout;
an external backend's `DestinationRule` gets the same; versions before
`1.5.0` do not change. The team guide says that a backend's keep-alive
timeout must be longer than this value. Render: check `idle`,
mutation-tested. Live: on `1.4.0` the backend closes the gateway's idle
connections; on `1.5.0` the gateway closes them after 4 s, and a caller
that pauses 5 s between calls gets no `503`. The lab's callers through a
version move, the restarts and an upgrade (AC-OPS-5, AC-OPS-6, AC-OPS-9)
run with the same idle timeout, since `1.0.0` and `1.1.0` keep the race
(ADR-0015). Satisfies **AC-OPS-10** (new). Planning:
[`planning/G41-idle-backend-connections.md`](planning/G41-idle-backend-connections.md).

**Story G.32 — A chart for some tenants leaves the other tenants alone** 📝 *Draft*
— with `tenants.mode: list`, a tenant that is not listed keeps its own
gateways, routes, filters, policies and sidecar workloads. So a platform can
try the extension with one new tenant on a cluster where other teams still
run their own gateways. The tenant admission policies (G.8) check what a
team makes for itself only in the listed tenants' namespaces. The `Route`
policy (G.18) refuses only the listed tenants' gateway hosts under
`gateway.baseDomain`. What may act as, or on, a listed tenant's gateway
stays refused in the other tenants' namespaces too:

- the names `mto-api-*` and `api.<api>` of the extension's kinds;
- a workload that runs as a service account `mto-api-*` or has a
  gateway-name label `mto-api-*`, and a token for such an account;
- an Istio `Gateway` whose selector may match its pods;
- a `VirtualService` bound to it, or, for the mesh, one that names its
  Service or matches other namespaces' Services;
- a `ServiceEntry` with such a host, or exported by name to its namespaces;
- a route whose parent is its Service;
- what istiod would make with its names or identity, also on an update of
  what it made, and a `Gateway` for which istiod would make such names.

The extra, shared and internal hosts the platform grants stay refused in
every namespace. With `tenants.mode: all`, nothing changes but two fixes. A
policy whose selector uses only the labels istiod adds to every proxy
(cluster, node, region, zone, subzone) is refused. A `VirtualService`'s
hosts are compared in lower case. `hack/test-cluster/tenant-precheck.sh`
lists what a tenant made, before and after it is added to the list.

Render: admission cases for a listed and an unlisted tenant. The unlisted
tenant's allowed cases fail on a chart that checks every tenant, but for
those that pass in both modes. Live: as the cluster admin and as a GitOps
service account, a `Gateway`, `HTTPRoute`, `EnvoyFilter`, Istio `Gateway`,
`AuthorizationPolicy` for the whole namespace and a sidecar `Deployment` are
allowed in an unlisted tenant's namespace and refused in a listed one. A
gateway of the unlisted tenant serves calls, and the script lists what it
made. Satisfies **AC-ISO-15**.

**Story G.33 — An outside backend's certificate holds its host** 📝 *Draft*
— the tenant gateway checks the name in the TLS certificate of a backend
outside the cluster (G.16, ADR-0014). For an API with `externalHost`, the
extension's `DestinationRule` sets `subjectAltNames` to the name the gateway
asks for (`tlsSni`, or else `externalHost`). Then an older `ServiceEntry`
of another team for the same host, exported to the gateway's namespace,
can't take the API's calls: its server has no certificate for that name,
so the TLS handshake fails, and no request reaches it. The team guide says
that the backend's certificate must hold that name. Live, on the kind lab,
with `SIMPLE` and `MUTUAL`: a backend whose certificate holds its host
answers; with an older `ServiceEntry` for the same host that points to
another server, the call fails and that server gets no request. Today's
charts have the same gap: no `subjectAltNames`, and no admission. Kept in
the backlog on 2026-12-07: the first chart ships without it.

**Story G.34 — A team can turn the caller headers off** 📝 *Draft*

As an API team whose backends don't read `x-sub` and `x-roles`, I want to
turn those two headers off on my gateway request, so that a backend gets the
same headers from its tenant gateway as from its per-API gateway today (G.9).
Today each API's chart chooses them: some backends get them, some don't. So
it is a team setting, not a platform value.

Done: a fifth team setting on the gateway request (ADR-0012),
`callerHeaders: "on"` or `"off"`, turns off the two headers that the gateway
sets from the token (`auth.headers.caller`, `auth.headers.roles`). They stay
on by default, so nothing changes for a team that does not set it. `off`
needs template version `1.4.0` (ADR-0015): on an older version it is
refused, with a reason that names `1.4.0` and the version in use, and the
headers stay on. Any value but `on` or `off` is refused. Off, the gateway
sets neither header, and its `RequestAuthentication` has no
`outputClaimToHeaders` entry for them (no such key when no claim header is
left). Its header filter still removes the caller's copies of both names,
in both spellings, before the token check, so a backend that trusts one
later never gets a forged copy. The names stay reserved: a claim header
still can't map to them (ADR-0012). The API rule still requires `azp`
(ADR-0005). The claim headers, the correlation ID and the rate limit don't
change: the rate limit reads the roles from the token, not from `x-roles`.
The status lists `callerHeaders: off`. With no `callerHeaders`, `1.4.0`
renders as `1.3.0`, but the version label. ADR-0003, ADR-0012 and the design
say the two headers are on unless the team turns them off. Render: check
`callerheaders` (with the setting off, no `outputClaimToHeaders` entry for
the two names, and no key with no claim header; both names still in the
header filter; every other object as with the setting on; `off` refused on
`1.3.0`; `1.4.0` without the setting is `1.3.0` but the version; a mutation
per guard). Live: with the headers off, a caller with a valid token that
also sends `x-sub` and `x-roles` gets `200`, the echo backend reports
neither, and a mapped claim header is still set from the token; with the
headers on, both come from the token as before. Satisfies **AC-AUTH-4** and
**AC-KNOB-3**, both amended for the headers off.

**Story G.35 — An API gets its internal host without a grant** 📝 *Draft*

As a platform team, I want each API of a served tenant to get an internal
host on the cluster router by itself, so that a new team or a new API needs
no change to the platform values, as with today's per-API gateway charts.

Done: `gateway.automaticInternalHosts` turns it on; off, the default,
internal hosts come only from `gateway.internalHosts`, as now (G.18), and the
install fails when it is on with no `gateway.internalDomain`, or with one
that is `gateway.baseDomain` or under it. On, with
template version `1.3.0` (ADR-0015), every `api` instance of a served tenant
gets the internal host `<api>-<namespace>.<gateway.internalDomain>`, the form
of today's per-API gateway charts and of the host OpenShift gives a `Route`
without one, with a reencrypt `Route` as for a granted host. The API answers
on it too; with `host: "-"`, only on it. With the value off, `1.3.0` renders
as `1.2.0`, but the version label. A tenant on an older version that has an
API gets no automatic host, and a line in the skipped-tenants `ConfigMap`
that says why. An automatic host is refused, fail closed, when its first
label is not a DNS label of at most 63 characters, when it is a granted
internal host or a shared host, or when it overlaps an extra hostname. When
two APIs get the same host (`a-b` in `c` and `a` in `b-c`), the older keeps
it, as for an API name, and the newer is refused. The reason is in the
skipped-tenants `ConfigMap`, with the names, and in the API's status, where it
names nothing of another tenant. The API's status gives `url`, `internalUrl`
and, for the automatic host, `automaticUrl`. A granted internal host still
works. The parent keeps the host of every live API in the `ConfigMap`
`mto-api-gateway-auto-hosts`, a refused one's too, so no one else takes it
while its API lives, and a new admission policy, `mto-api-gateway-auto-hosts`,
reads it as its parameter: it refuses anyone else a `Route` or an `Ingress`
for such a host in any namespace, with or without a path, and a wildcard on
the internal domain. With no `ConfigMap` yet, it refuses nothing. A `Route` of
another owner that already has the host keeps it until it is deleted: the
router does not admit the extension's `Route` (`HostAlreadyClaimed`), or
admits the other one beside it on its path. When it is deleted, only a cluster
admin can make it again, and the extension's `Route` takes the host. The
smoke test (since G.38, the OpenShift suite) names each such `Route`, with its namespace and path, and the router's reason, and
each `Route` that the extension did not make and that holds a host of the
`ConfigMap`, with the API. Not in this story (G.36): refusing an automatic
host that such a `Route` holds, and an age order that counts every live
`api` request of a served tenant; here it counts only those of tenants on
`1.3.0` or later with a gateway, so a host can move to an older request
whose tenant gets there later. Open for review: this form, or
one host per tenant, `<tenant>-<suffix>`, with the APIs split by path; there
the fixed suffix reserves the names, so the admission needs no list. Render:
check `autohosts` (the `Route`, the listener and rule hosts, the status, each
refusal, the `ConfigMap`, the admission cases, and a mutation per guard).
Live as for AC-ISO-13, with an automatic host. Satisfies **AC-ISO-13**,
amended for the automatic host.

**Story G.36 — An automatic host never takes a host that another Route holds** 📝 *Draft*

As a platform team, I want the parent to refuse an automatic internal host
that a `Route` of another owner already holds, so that an API's name can't
reserve the host of an existing application, such as the OpenShift console,
and take it when that `Route` is deleted.

Done: the parent reads the cluster's `Route`s as a Template Operator `LIST`
parameter, not with a lookup, and refuses, fail closed, an automatic host
that a `Route` the extension did not make already holds. The refusal is
listed under `<tenant>.internalHosts` with the reason, and the host is not
reserved in `mto-api-gateway-auto-hosts`. The age order of automatic hosts
counts every live `api` request of a served tenant, whatever its version
and whether it has a gateway, so a host never moves while the request that
holds it lives. ADR-0009 and the team guide say both. Render: a `Route` of
another owner on an automatic host refuses the API and leaves the host out
of the `ConfigMap`; a request that gets the host of an older request of a
tenant below `1.3.0`, or with no gateway, is refused from the start, and
nothing moves when that tenant moves to `1.3.0`; a mutation per guard
fails. Live: an API whose automatic host is the OpenShift console's is
refused, and the console's `Route` can be deleted and made again.

**Story G.37 — The platform sets a default access log** 📝 *Draft*

As a platform team whose per-API gateways write an access log to one
provider when an API sets nothing, I want one platform value for that
default, so that every API keeps its access log when it moves to its tenant
gateway (G.9), with no setting per team.

Done: the platform value `telemetry.defaultAccessLog`, empty by default,
names a provider of `telemetry.accessLogProviders`; the install fails when
it names one that is not in that list. A tenant whose gateway request is on
template version `1.4.0` (ADR-0015) and sets no `accessLog` gets the default:
the gateway's `Telemetry` names that provider, and the status says
`accessLog: <provider> (platform default)`. `accessLog: "off"` turns it off:
no `accessLogging`, and no `Telemetry` when nothing else needs one. A
provider of the list picks that one. A refused `accessLog` gets the default,
as a refused setting gets its default (ADR-0012). Below `1.4.0`, nothing
changes: no default. With the value empty, `1.4.0` renders as `1.3.0`, but
the version label. The access log is not a security setting: the team may
turn it off (ADR-0012). Render: check `defaultlog` (the `Telemetry` and the
status of a request with no `accessLog`, with `off`, with a provider, and
on `1.3.0`; the install that names a provider not in the list fails; a
mutation per guard). Live: with `telemetry.defaultAccessLog: envoy`, a
request on `1.4.0` with no `accessLog` gets a `Telemetry` with `envoy`, and a
call is a line in the gateway pod's log; with `accessLog: "off"` the call is
not. Satisfies **AC-KNOB-4**.

**Story G.38 — The acceptance suite runs on OpenShift** 📝 *Draft*

As a platform team that runs the extension on OpenShift, I want the live
acceptance checks to run on a real OpenShift cluster on a schedule and
before each release, so that what only OpenShift has (the router, Service
Mesh 3 from its operator, the Multi-Tenant Operator from OperatorHub,
security context constraints) is tested as often as the kind lab.

Done: `test/openshift/*.bats` replaces `hack/test-cluster/smoke-test.sh`
and runs, on an OpenShift test cluster, the flow of the public tutorial with
two tenants: a gateway request and an `api` request as the tenant owner,
the token checks, the forged header, the rate limit, a caller in the other
tenant refused by the backend lock, the other tenant's API on this tenant's
host refused, a hand-written route refused, a version move with no restart.
Each case waits for a condition, never a fixed time; a case that can't run
calls `skip` with the reason. A workflow runs it nightly and on a release
tag, and keeps the report. Satisfies **AC-AUTH-1**, **AC-AUTH-2**,
**AC-AUTH-3**, **AC-AUTH-4**, **AC-RL-1**, **AC-ISO-2** (the other tenant's
API on this tenant's host), **AC-ISO-5**, **AC-ISO-6**, **AC-OPS-5** on
OpenShift. AC-ISO-3 waits for a caller with a role for another tenant's API
in the tutorial's realm. Planning:
[`planning/G38-openshift-suite.md`](planning/G38-openshift-suite.md).

**Story G.39 — The rate limit service runs a hardened image** 📝 *Draft*

As a platform team whose cluster can't pull from Docker Hub, I want the
chart's default rate limit image to be a hardened image from our registry,
pinned by digest, so that the install works with no mirror.

Done: `rateLimit.service.image` defaults to the hardened build of the same
upstream commit, by digest; the render test checks that no default image
comes from Docker Hub. Found in the public tutorial's validation run on
OpenShift (2026-12-21): the pull from Docker Hub failed. Satisfies
**AC-RL-1**.

**Story G.40 — A Service Mesh minor upgrade keeps every tenant** 📝 *Draft*

As a platform team, I want the live suite to run before and after a Service
Mesh minor upgrade, with each tenant's gateway moved to the new control plane
one at a time, so that the platform upgrades the mesh only to a version this
extension was tested on (support-matrix rule 3). Split from G.10 on
2026-12-22: the steps between Istio 1.27 and 1.30, the second kind node and
the run time did not fit its pull request
([planning](planning/G10-chart-upgrade.md#the-service-mesh-minor-upgrade-researched-split-into-g40)).

Done: a workflow on a schedule and on demand makes the lab with two kind
nodes on Istio 1.27.9, installs the Multi-Tenant Operator and the chart, and
runs the default checks. It installs istiod 1.30.8 as a second revision,
through the steps upstream Istio supports or those Service Mesh 3.3 to 3.4
takes (VERIFY on OpenShift first, M22). It moves team-y's gateway to the new
revision with `gateway.meshRevision` and back under a caller of `orders`. It
upgrades istio-cni and ztunnel one node at a time, each node cordoned and
drained first, then runs the default checks again. No failed request during
the gateway's moves; the whole suite green before and after; the versions
written into [`support-matrix.md`](support-matrix.md). One commit that breaks
the move is seen to turn the job red. On the same two nodes, a load on
team-y's gateway scales it up from its minimum and back down, and a node
drain keeps one gateway pod (its `PodDisruptionBudget`). Satisfies
**AC-OPS-1** (moved from G.10 on 2026-12-24: the drain needs the second
node), **AC-OPS-3**, **AC-OPS-6** (the move to another revision).

---

## Phase 3 — Complete

**Story G.11 — Identity-provider roles from the route** 📝 *Draft* — the
`api.<tenant>.<api>.<tier>` roles and the API's client created in RHBK from the
`api` instance, so that the three owners of a new API become one request.
Needs a supported way to configure RHBK from the cluster; decided in its
planning doc.

**Story G.12 — More than one gateway per tenant, if a need arises** 📝 *Draft* —
not in v1: v1 keeps one tenant, one gateway (ADR-0002). If a tenant later
needs a second gateway (an API whose load must not reach the others, gateway
settings that differ from the tenant's other APIs, or a second environment on
the same cluster), the design can support it like this, decided then in an
ADR:

- the platform allows a tenant more than one gateway, for example a limit per
  tenant with a default of 1, so tenants don't go back to one gateway per API;
- gateway names are unique in a tenant, and the oldest request is the
  tenant's default gateway;
- an API names its gateway with a `gateway` parameter on its `api` instance,
  for example `gateway: extra`; without it, the API uses the default;
- the tenant's child renders the policy, filters, status and rate limit
  entries for each gateway, and the backend lock allows each gateway that
  sends traffic to the backend;
- on a shared host, an API on another gateway gets its own entry `Route` for
  its path, which is longer than its tenant's prefix, so the router sends it
  there; a host that is not shared is served by one gateway of the tenant.

Considered on 2026-11-19 and left out of v1: no customer API needed it, and
it adds parts to every layer.

**Story G.27 — Stable issuer keys** 📝 *Draft* — no `401` when an issuer's
realm changes: a signing key that stays the same across realm imports (the
customer's realm chart already has a pinned-key option, switched off), key
rotation by overlap (the new key first, the old key published until its
tokens expire), and a live check that a realm import refuses no token. Until
then, the mesh reloads keys every 3 minutes (M19, design §12). Built in drop 4
with no chart change: the runbook [`issuer-keys.md`](issuer-keys.md), a lab
Keycloak, and the live check `chart-test --only keys`. Planning:
[`planning/G27-stable-issuer-keys.md`](planning/G27-stable-issuer-keys.md).

**Story G.30 — Self-service issuers** 📝 *Draft* — a team trusts its own
Keycloak without a platform change: the platform lists, per tenant, the issuer
URL prefixes it allows, and the token floor lists them; the team names an
issuer under one of them on its own request; only that tenant's token check
and API rules trust it; Istio fetches keys only from allowed addresses; live:
another tenant's gateway refuses those tokens, a URL outside the allowlist is
refused with the reason. Decided in its own ADR first (ADR-0004,
Alternatives).

**Story G.14 — Observability per tenant** 📝 *Draft* — gateway access logs in
the platform's JSON format, traces and metrics labelled with the tenant and the
API, delivered through the Multi-Tenant Operator's telemetry gateways.

**Story G.15 — Documentation** 📝 *Draft* — the extension's page in the
Multi-Tenant Operator docs, and a tutorial that fits the free edition (two
tenants).

**Story G.17 — Internal callers of an API backend** 📝 *Draft* — an API team
names ServiceAccounts of its own namespace that may also call the backend's
API ports, so internal callers don't have to go through the gateway.

---

## Developer experience — enforcing the method

The method (`method.md`) is enforced by `make verify` and the PR workflow. These
stories close the gaps it lists under "Known enforcement gaps".

**Story DX.1 — CI is a merge gate** 📝 *Draft*

As a reviewer, I want a red `verify` check to block the merge, so that the
method can't be skipped by merging past a failing check.

Done: `verify` listed in the required status checks for this repo in
`stakater-ab/stakater-github-config`; a PR with a failing check can't be
merged.

**Story DX.2 — The method on every edit** 📝 *Draft*

As an engineer or agent, I want the fast checks to run after every edit, so
that a broken rule shows up while I work rather than at the PR.

Done: a Claude Code PostToolUse hook in `.claude/settings.json` runs
`make method links` after each edit to a Markdown file; the hook is documented
in `CLAUDE.md`.

**Story DX.3 — The live suite runs on every pull request** 📝 *Draft*

As a reviewer, I want the kind lab's live checks to run on every pull
request, so that a change that breaks the security contract is red before
the merge, not at the next validation by hand.

Done: `make live` creates the kind lab, installs the Multi-Tenant Operator
(Basic edition, the two fixture tenants) with the Template Operator it
ships, installs the chart from the branch, runs `lab.sh chart-test` and
deletes the lab, the same on a laptop and in CI. The Multi-Tenant Operator
comes from its public chart, so the job needs no secret and runs for a pull
request from a fork too. The workflow `live` runs it on each pull request
and on `main`, keeps the results as an artifact, and fails on any failed
check. One commit that breaks the backend lock is seen to turn the job red. Planning:
[`planning/DX3-live-suite-in-ci.md`](planning/DX3-live-suite-in-ci.md).

**Story DX.4 — Every acceptance scenario names its test** 📝 *Draft*

As a reviewer, I want each scenario in `acceptance.md` to name the test that
proves it, so that a scenario with no test is visible and can't be
forgotten.

Done: `make method` fails when a scenario id in `acceptance.md` is cited by
no render check, no lab check and no OpenShift check, and is not in
`docs/test-exemptions.md` with a story and an expiry date at most 90 days
ahead. The first list holds the 20 scenarios that no test names today:
AC-ISO-1, AC-ISO-3, AC-ISO-4, AC-ISO-8, AC-ISO-9, AC-ISO-14, AC-AUTH-12,
AC-OPS-1, AC-OPS-3, AC-OPS-8, AC-MIG-2, AC-MIG-3, AC-MIG-4, AC-LIFE-1,
AC-LIFE-5, AC-R-1, AC-R-2, AC-R-3, AC-R-4, AC-R-6. Planning:
[`planning/DX4-test-citations.md`](planning/DX4-test-citations.md).

**Story DX.5 — Tests run only pinned, hardened images** 📝 *Draft*

As a reviewer, I want every image a test runs to be a hardened or Red Hat
image pinned by digest, so that a test does not break when Docker Hub
refuses a pull, and does not run code we don't ship.

Done: the lab and the OpenShift tests name images only as
`ghcr.io/stakater/...@sha256:...` or an approved `registry.access.redhat.com`
image by digest, on Stakater's approved list (`stakater/hardened-images`)
(today: python, redis and go-httpbin from Docker Hub or ghcr by tag, the
smoke test's `ubi9/ubi` with no tag); a lint in `make verify` refuses any
other image named in `hack/lab/`, `hack/test-cluster/` and `test/`. The
exceptions are a short platform list, each with its reason (the kind node,
Istio's hub, the OpenShift router, a Template Operator built locally), and
dated exemptions in `docs/test-images.md`, each with its follow-up, at most
90 days ahead. Planning:
[`planning/DX5-pinned-images.md`](planning/DX5-pinned-images.md).

**Story DX.6 — The scenarios without a test get one** 📝 *Draft*

As a platform team that takes the extension into use, I want every
acceptance scenario that a render or lab check can prove to name that
check, so that the exemption list holds only the scenarios that wait for
another story, each with its reason.

Done: each row of `docs/test-exemptions.md` is read against its scenario.
A row goes only when render and lab checks prove every sentence of the
scenario and name its id; a check that proved only part is extended first,
and each new guard is seen red on a mutation or a throwaway commit. The
new live checks run in the default `lab.sh chart-test` and wait on a
condition, never a fixed time. The kept rows say what is missing. `make
verify` and the `live` workflow are green. Planning:
[`planning/DX6-scenario-coverage.md`](planning/DX6-scenario-coverage.md).

---

## Not on the roadmap (non-goals)

Running the identity provider · installing Service Mesh, Redis or the
Gateway API CRDs · mesh membership and east-west traffic · a platform
gateway in front of the tenant gateways (ADR-0009) · API management features.
See `vision.md`.
