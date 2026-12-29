# G.9 — The backend lock lets the old gateways pass during a move

Story: `docs/roadmap.md` G.9 (📝 Draft: the status changes only when a
human approves it). Acceptance: AC-MIG-1 (one new sentence: the lock side).
This doc plans one part of G.9, the platform value `migration.oldGateways`.
The rest of G.9 (the runbook rehearsal, AC-MIG-2, AC-MIG-3, AC-MIG-4) is not
in it, and those rows stay in [`test-exemptions.md`](../test-exemptions.md).

## Why (one paragraph)

The first APIs move from their per-API gateways to the tenant gateway in
January. During a move, the old gateway and the tenant gateway run side by
side and call the same backend Service, and one Service can have several
old gateways. The backend lock (ADR-0007, story G.4) lets only the tenant
gateway pass. Where a gateway's calls go through the backend's waypoint
(below), the lock refuses every old gateway, so the API has an outage
during the move. The only way round it today is `backendLock: "off"` on
every API of that Service, which opens the backend to every mesh pod for
the whole move. `docs/parameters.md`, `docs/migration.md` and ADR-0007
already describe `migration.oldGateways`, but the chart's schema refuses
the key.

## Governing constraints

- ADR-0007, CLAUDE.md invariant 10: the lock is a `DENY` on the backend
  Service, never an `ALLOW`. The old gateways join the lock's
  `notPrincipals`, beside the tenant gateway. Nothing else in the lock
  changes: the open paths, the waypoint, the fail-closed rules.
- ADR-0013, CLAUDE.md invariant 3: the tenant's child renders the lock. A
  team can't set the value: it is a platform value, `disableOverride` in
  the child Template, as the rest of `backendLock`.
- ADR-0015, CLAUDE.md invariant 13: a published version never changes, and
  the platform never moves a team. See "Template versions" below.
- CLAUDE.md invariant 16: no `lookup`; the install checks are the schema
  and `fail` in `templates/_helpers.tpl`.
- `gateway-baseline.md` M4, measured on the kind lab
  ([findings, 2026-11-30](../spikes/g19-kind-findings.md#migration-todays-lock-and-the-new-lock-side-by-side-2026-11-30)):
  an Istio ingress gateway's calls skip the backend's waypoint, so no lock
  stops them, unless the Service or its namespace has the label
  `istio.io/ingress-use-waypoint=true`. With that label, the lock refuses
  every gateway it does not name. So the value matters where that label is
  set, and on Service Mesh if G.0 finds that its gateways' calls pass the
  waypoint (M4 **VERIFY**). The live check sets the label, or it would pass
  without the value.
- DX.4: the live check names AC-MIG-1. DX.5: no new image.

## Design

### The value

```yaml
migration:
  oldGateways:
    team-a-dev/orders:                   # <namespace>/<service>
      - cluster.local/ns/team-a-dev/sa/orders-gateway-istio
      - cluster.local/ns/team-a-dev/sa/payments-gateway-istio
```

- The key is `<namespace>/<service>`: a DNS label, `/`, a Service name
  (a DNS label that starts with a letter).
- Each entry is a principal in the form the chart uses for the tenant
  gateway, `<istio.trustDomain>/ns/<namespace>/sa/<service account>`, as
  today's per-API locks name the old gateway. Lowercase DNS names only, so
  no `*`: Istio reads `*` as a prefix or suffix match, which could let
  every identity pass. No entry twice.
- The trust domain must be `istio.trustDomain`. A principal in another
  trust domain never matches, so that old gateway would get `403` in the
  move. The schema can't compare two values, so `templates/_helpers.tpl`
  fails the install, as it does for `migration.legacyRoles`.

### The chart (`charts/mto-extension-api-gateway-bootstrap`)

- `values.yaml`: `migration.oldGateways: {}`, with a comment.
- `values.schema.json`: the key pattern, an array of unique principals for
  each key, the principal pattern.
- `templates/_helpers.tpl` (`validate`): the trust domain check.
- `templates/35-policy-template.yaml`: the `backendLock` parameter of every
  child Template gets `oldGateways`. No new parameter.
- `files/policy-gotemplate.tpl`: the lock of a Service that the map names
  lists the tenant gateway first, then the old gateways, in the order the
  platform gives:

  ```yaml
  rules:
    - from:
        - source:
            notPrincipals: ["cluster.local/ns/team-a-test/sa/mto-api-gateway-istio", "cluster.local/ns/team-a-dev/sa/orders-gateway-istio", "cluster.local/ns/team-a-dev/sa/payments-gateway-istio"]
  ```

  A lock of a Service the map does not name renders as before, byte for
  byte. A key for a Service with no lock (no API, or every API on it with
  `backendLock: "off"`) renders nothing.

Not changing: which Services are locked, the waypoints, STRICT mTLS, the
API rules, the status ConfigMap, the parent.

### Template versions

No new version. The value applies to every shipped version, `1.0.0` to
`1.5.0`. Why this is the smallest route that ADR-0015 allows:

1. With `migration.oldGateways: {}`, the default, every version renders
   every tenant object as before. Check 29 keeps `1.0.0`'s tenant objects
   equal to the frozen `golden-1.0.0.yaml`, and the `upgrade` job (G.10)
   checks that no tenant object changes or is replaced on the upgrade. So
   no published version changes, and the install moves no team.
1. It is a platform value aimed at one named backend Service, for the
   platform's own move, as `migration.legacyRoles` (per API) and
   `gateway.meshRevision.tenants` (per tenant) are, and both apply to every
   version. Versions `1.4.0` and `1.5.0` gate their platform values
   (`telemetry.defaultAccessLog`, `gateway.backendIdleTimeout`) because
   each changes every tenant at once; the gate keeps that change the
   team's own.
1. A version gate would only delay the move: every team is on `1.0.0` to
   `1.5.0` today, so each would have to move its gateway first, and the
   platform's move would wait on each team's upgrade.

The team's own request does not change, and its status does not change.

### The lab (`hack/lab/lib/chart_checks.py`)

`check_old_gateways` (new, in the default run, after `check_backend_lock`),
for AC-MIG-1:

1. A Service `mig` in `team-y-api` (the `orders` pods) with the label
   `istio.io/ingress-use-waypoint=true`, an `api` instance `mig` on it, and
   two old gateways `lab-old-a` and `lab-old-b` (Gateway API, class
   `istio`), each with a route to `mig`, made as Template Operator, as
   objects made before the install are (admission refuses a team's
   `Gateway` and `HTTPRoute`).
1. Control, nothing listed: the tenant gateway gets `200`, `lab-old-a` gets
   `403`. This proves that the label sends the gateways' calls through the
   waypoint, so the rows after it test the value.
1. `lab-old-a` listed for `team-y-api/mig`: `lab-old-a` and the tenant
   gateway get `200`; `lab-old-b`, which is not listed, gets `403`;
   `intruder` gets `403` on the API's path and passes on `/healthz`.
1. Both listed: both old gateways and the tenant gateway get `200`;
   `intruder` still gets `403`.
1. Cleanup: the values back, then the routes, the gateways, the instance
   and the Service go; the lock of `mig` goes with its API.

### Docs

- `docs/roadmap.md`: the G.9 story names `migration.oldGateways`; the
  marker stays.
- `docs/acceptance.md`: AC-MIG-1 states the lock side.
- `docs/adr/0007-*.md` (Proposed, edited in place): the value is in the
  chart; the principal form and the trust domain rule.
- `docs/parameters.md`, `charts/README.md`: the value's form.
- `docs/design.md`: the lock's row names the old gateways.
- `docs/migration.md`: the value's form, and when the lock meets a
  gateway's calls at all (M4).

## Tests (red first)

1. Render (`hack/chart-render-tests.sh`), red before the chart change:
    - check 26 `backendlock`: with three keys (`team-a-dev/orders` with two
      old gateways, `team-a-dev/nolock`, which no API locks, and
      `team-b-dev/catalog`), the lock of `team-a-dev/orders` lists the
      tenant gateway and then both old gateways; `team-b-dev/catalog`'s
      lock lists `team-b`'s gateway and its old gateway; every other object
      of both tenants equals the render without the value, so nothing
      extra for `team-a-dev/nolock`; the lock is the same on every shipped
      version; the renders validate against the CRDs. Mutations, each
      caught: the old gateways left out; the map read by the Service's
      name only.
    - check 13 `schema`: the install fails for a key without the namespace,
      a principal with `*`, a service account name instead of a principal,
      one string instead of a list, a principal twice, and a principal in
      another trust domain.
1. Live `check_old_gateways`, red before the chart change (the schema
   refuses the value). Shown red in CI on a throwaway pull request whose
   chart takes the value but leaves it out of the lock: `lab-old-a` gets
   `403` when it is listed. The throwaway branch and pull request are
   deleted after.
1. The golden (`make golden`) changes: the `backendLock` parameter of each
   child Template has `oldGateways`. `golden-1.0.0.yaml` does not change.
1. Review fixes. The schema made `migration.oldGateways` required, so
   `helm upgrade --reuse-values` from a release before G.9 fails. The key
   becomes optional; check 13 shows, red first, that the chart renders the
   same without the key as with `{}`. `docs/migration.md` step 3.d warns
   that, once the `api` instance exists, a chart before G.9 refuses the
   old gateway even with the old `ALLOW` back, because its lock is a
   `DENY`. Its rollback steps keep a lock: for each Service, put the old
   `ALLOW` back first (the new lock still lets the listed old gateway
   pass), then take the new lock off every `api` instance of the Service;
   then roll back once, without `migration.oldGateways` in the values. In
   `check_old_gateways`, a row whose verdict a change of the lock alters
   waits until 18 calls in a row give it, so that every waypoint pod has
   the change; every other row makes 18 calls once, with no retry. One
   row failed once in CI with `403`.

## Out of scope

- The runbook rehearsal on a lab, and AC-MIG-2, AC-MIG-3, AC-MIG-4: the
  rest of G.9.
- A line in the tenant's status that names the old gateways of each lock.
- A guard for the old gateways' service accounts: while one is listed, a
  pod that runs as it passes the lock, as with today's lock. Remove the
  entry when the old gateway goes (`docs/migration.md`, step 3.h).
- Service Mesh: G.0 confirms whether its gateways' calls pass the waypoint
  (M4).

## Done means

`make verify` green, with check 26 and check 13 red before the chart
change; `make golden` run once, for the `backendLock` parameter only; CI
`verify`, `live` and `upgrade` green on the pull request's head; the docs
above updated; no Chart.yaml version bump (nothing is released, as for
G.41); the story's marker as a code owner sets it.
