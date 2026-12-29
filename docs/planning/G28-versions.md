# G.28 — Teams choose their version

Story: `docs/roadmap.md` G.28 (📝 Draft: the status changes only when the
user approves it). Acceptance: AC-OPS-4, AC-OPS-5, AC-OPS-6 (the rolling
restarts; the move to another Istio revision and back is not run yet).

## Why (one paragraph)

Drop 1 shipped one version, `1.0.0`, and the required `version` parameter.
Before the pilot team depends on the gateway, a release must be able to add
a version without changing any tenant, and each team must move, and move
back, when it chooses, with no failed call (ADR-0015, design §13). A
platform change must never take a tenant's gateway away: not a release that
drops a version, and not a narrowed `versions.allowed`.

## Governing constraints

- ADR-0015: semantic versions; the team's request names its version; the
  platform allows a subset; the platform never moves a team; no downtime.
- ADR-0013: the per-tenant child renders the tenant's policy; one child
  Template per version, `api-gateway-policy-v<version>`.
- ADR-0001: Template Operator renders everything; the chart uses no
  `lookup` (design §9), so a check of the live state is a hook `Job`.
- M22: a Gateway API `Gateway` picks its Istio revision with the label
  `istio.io/rev`.
- Measured on the kind lab: Istio copies a `Gateway`'s
  `infrastructure.labels` to its Deployment, not the `Gateway`'s own
  labels, so a label on the `Gateway` restarts no pod.

## Design

- One set of template files ships every version. A change for version
  `1.1.0` or later is inside `if $v11` (`semverCompare ">=1.1.0"`), so
  `1.0.0` renders exactly as before, but one fix of the G.8 review for
  every version: a backend Service labelled `gateway.istio.io/managed` is
  listed in `lockBypass` and its API is not served. `1.1.0` adds the label
  `api-gateway.stakater.com/version` to every object a tenant's version
  renders (not to `infrastructure.labels`, so no pod restarts), and the
  team's status lists the allowed versions.
- `_helpers.tpl`: `shippedVersions` (`["1.0.0","1.1.0"]`),
  `allowedVersions` (`versions.allowed`, or every shipped version when it is
  empty, the new default), `meshRevisions`. `versions.allowed` must be a
  subset of the shipped versions.
- `templates/35-policy-template.yaml`: one child Template per shipped
  version; each knows its own version (`templateVersion`).
- The parent elects an owner whose version the release ships, even when the
  platform no longer allows that version. So a narrowed list never removes
  a gateway, even when the preflight did not run. Admission still refuses
  that version on a new or changed request. It passes the tenant's
  version to the `api` Template (`tenantVersion`) and the child's
  `templateRef` follows it. It renders `mto-api-gateway-versions` in the
  platform namespace: each tenant and its version, marked when the platform
  no longer allows it. The team's status then has a `notice`.
- `gateway.meshRevision.default` and `.tenants`: the label `istio.io/rev` on
  the tenant's `Gateway`, for every version; empty renders nothing.
- `templates/70-preflight.yaml`: a hook `Job`
  (`pre-install,pre-upgrade,pre-rollback`; Argo CD runs it as `PreSync`)
  with a read-only `ClusterRole`. It lists the gateway requests (a
  go-template in `kubectl` keeps only the extension's own requests, so a
  field of another `TemplateInstance` can't shift a row) and fails, naming
  each tenant and request, when one names a version the install does not
  allow. `preflight.enabled`,
  `preflight.image`, `preflight.runAsUser`.

Not changing: object names (a move updates objects in place); the request's
Template (`api-gateway`); the `api` Template's name.

## Tests (red first)

- Render check `versions` (`hack/chart-render-tests.sh`, 29): every tenant
  object of the fixture on `1.0.0` equals the frozen
  `hack/render-fixtures/golden-1.0.0.yaml` (written once with
  `FREEZE_1_0_0=1`; `make golden` never touches it); `team-b` moved to
  `1.1.0` changes only its own objects, and only by the label and the status
  list; a narrowed `versions.allowed` keeps `team-a`'s gateway with a notice
  and the mark in `mto-api-gateway-versions`; `gateway.meshRevision` labels
  one tenant's `Gateway`. Check 14 (`rbaccover`) covers the preflight's
  read-only RBAC. Two mutations in the check must fail it: a gate
  that also labels `1.0.0`, and an owner election on the allowed list.
- Render check `preflight` (30): the hooks and weights, the
  allowed list in the `Job`, nothing with `preflight.enabled=false`, no
  `lookup`, no hook on a Template, the security context. The check also
  runs the `Job`'s script with a stub `kubectl`: it fails and names the
  tenant on a version not allowed, passes when all are allowed, and fails
  when `kubectl` fails.
- Schema: a version named twice; a mesh revision that is not a DNS label;
  `versions.allowed` naming a version the release lacks.
- Render check `admission`: by default the requests policy allows
  `["1.0.0","1.1.0"]`; `check_versions` checks it live.
- Lab `check_versions`: AC-OPS-4 (team-y's objects before and after the
  install, from a snapshot that `lab.sh chart` takes before an upgrade from
  a release without 1.1.0, drop 2; after any other install the check
  records INFO only), AC-OPS-5 (move to `1.1.0` and
  back with a caller once a second: no `5xx`, no `403`; the objects equal
  `1.0.0`'s except the label; the same gateway pods; `mto-api-gateway-versions`; admission), AC-OPS-6
  (rolling restarts of the gateway and the waypoint under the same caller),
  and the preflight refusing `versions.allowed=["1.1.0"]` and naming
  team-y. A crafted `TemplateInstance` with a `|` in its `templateRef` and
  its version must not fail the next install.

## Out of scope

- The status warning when a tenant is on the oldest allowed version: it
  shows only with a third version, and adding it to `1.0.0` would change
  `1.0.0`'s objects. It comes with the first release that drops a version.
- The other live checks of design §9 (GatewayClass, floors, objects with a
  reserved name): G.6.
- A move to another Istio revision on the lab: the label renders and is
  tested offline; a second control plane did not fit the lab machine.
- The default preflight image on OpenShift: not tested yet
  (`test-cluster.md`).

## Done means

The roadmap Done line; `make verify` green; the frozen 1.0.0 golden and the
golden regenerated; the lab's `check_versions` passes; `parameters.md`,
`test-cluster.md` and `values.yaml` updated.
