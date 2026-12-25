# G.41 — The gateway closes an idle backend connection first

Story: `docs/roadmap.md` G.41 (📝 Draft: the status changes only when a
human approves it). Acceptance: AC-OPS-10 (new); the callers of AC-OPS-5,
AC-OPS-6 and AC-OPS-9. It takes over story G.31, the same race, which was
in the backlog.

## Why (one paragraph)

The live suite's version check failed on pull request #27 with one `503`
in 48 calls (run 51071039990, attempt 1; attempt 2 passed). A `503` during
a version move would be a product bug, and a check that fails at random
turns pull requests red. The reproduction below shows that every `503` is a
race between the tenant gateway and the backend: the gateway keeps an idle
connection to a backend for an hour (Istio's default), the backend closes
it after 5 s (go-httpbin, Node.js, uvicorn, Apache), and a call that comes
in the same moment as the close gets `503`. Neither the move nor the
restarts cause it. Every team whose backend closes idle connections first
has the same race in production.

## The evidence

A throwaway workflow ran `check_versions` 30 times in each of 5 labs on
`ubuntu-latest`, at the head of pull request #27 (830ec2a), with the
gateway's and the waypoint's access logs on, every pod change logged each
second, and ztunnel's log kept. Run:
<https://github.com/stakater/mto-extension-api-gateway/actions/runs/51672736940>.

| What | Result |
|---|---|
| Runs of the check whose caller failed | 17 of 150 (11 %) |
| `503`s of the check's caller | 19 |
| `503`s of drop 4's keep-alive probe (two kept connections, a pause of 4.97 to 5.00 s), 100 calls per lab | 15 of 500, each after a pause of 4.998 to 5.000 s |
| Every other row of the check | passed in all 150 runs |
| Pods of team-y that changed during the moves | none: the move restarts no gateway, waypoint or backend pod |

Each of the 34 `503`s has the same three marks:

- The body is the gateway's own answer: `upstream connect error or
  disconnect/reset before headers. reset reason: connection termination`,
  with `server: istio-envoy`.
- The gateway's access log has `503 UC
  upstream_reset_before_response_started{connection_termination}`, to the
  cluster `outbound|80||orders.team-y-api.svc.cluster.local` and the
  address `envoy://connect_originate/<orders pod>:8080`: the gateway went
  to the backend pod over HBONE, not through the waypoint.
- ztunnel logged the end of that same gateway pod's connection to `orders`
  1 to 10 ms after the call started. The connections had lasted
  5.0 s, 7.0 s, 9.0 s, 15.0 s and so on: some calls, then 5 s with none.

The calls failed at quiet times. 14 came 9 to 24 s after the move to
`1.1.0` began, with no pod change. 4 came in the check's 10 s wait after the
restarts, and 1 during the gateway's rolling restart. The gateway's cluster
for `orders` has no idle timeout in its `config_dump`, so Envoy's default
of 1 hour applies.

The restarts are clean. In 150 rolling restarts of the gateway and 150 of
the waypoint, no call failed for another reason. The gateway runs 2 pods
and the waypoint 3 (their autoscalers' minimum in the lab), each with
`maxSurge` 25 % and `maxUnavailable` 25 % (one extra pod, none
unavailable), a disruption budget of 1, Istio's readiness probe and a
grace period of 30 s. The gateway's calls skip the waypoint (M4), so a
waypoint restart does not touch them.

The history agrees: before this story, the `live` job's caller failed once
in 13 runs that reached it, and the `upgrade` job's caller once in 7 runs
(run 51065594638: one `503` during the rollback; the log keeps no more).
G.10 put that one down to a pod that joined, and its caller now waits for
the pods to settle; this race explains it as well.

## Governing constraints

- ADR-0015, CLAUDE.md invariant 13: a published version never changes. So
  the fix is a new version, and versions `1.0.0` to `1.4.0` keep the race.
  It is a minor version, `1.5.0`, not a patch: it adds a platform value, and
  a team can see a change (the gateway's rule replaces the team's own rule
  for the gateway's calls, below). A team moves when it sets
  `version: "1.5.0"`.
- ADR-0013, CLAUDE.md invariant 3: the tenant's child renders the gateway's
  policy and settings; a team can't write them. The gateway's connection
  settings to its backends are the child's too.
- ADR-0003, CLAUDE.md invariant 1: no new `EnvoyFilter`. A
  `DestinationRule` is Istio's API for an upstream idle timeout
  (`trafficPolicy.connectionPool.http.idleTimeout`).
- ADR-0014: the gateway's `DestinationRule` for an external backend is
  already rendered in the gateway's namespace with `exportTo: ["."]`; the
  new ones follow it.
- CLAUDE.md invariant 14: every name outside `mto-api-gateways` starts with
  `mto-api-` and carries the managed label.
- Istio: for a host, a proxy uses a `DestinationRule` in its own namespace
  first, then one in the Service's namespace, then one in the root
  namespace; rules from two namespaces are not merged. So the gateway's
  rule replaces, for the gateway's calls only, a rule that the team wrote
  for its Service. The team's rule still applies to its other callers.
- Drop 4's validation measured the race and both fixes on the kind lab: a
  retry on `reset` removes the `503` but sends a call twice; an idle
  timeout of 4 s removes it and sends nothing twice
  ([The keep-alive race](../validation/drop-4.md#the-keep-alive-race)). A
  retry is not a fix: a `POST` must not be sent twice.
- DX.5: no new image.

## Design

### The chart (`charts/mto-extension-api-gateway-bootstrap`)

- `values.yaml`, `values.schema.json`: `gateway.backendIdleTimeout`, whole
  seconds (`4s` by default; `""` turns it off). The schema accepts `""` or
  `^[1-9][0-9]*s$`: `0s` would mean no timeout at all in Envoy.
- `templates/_helpers.tpl`: `shippedVersions` adds `1.5.0`.
- `templates/35-policy-template.yaml`: every child Template gets the
  parameter `backends`, `disableOverride`:
  `{"idleTimeout": <gateway.backendIdleTimeout>, "clusterDomain":
  <api.clusterDomain>}`. Every version declares it, since the render tests'
  `params` check reads the declared parameters from the `1.0.0` Template;
  only `1.5.0` reads it, so no tenant object of an older version changes.
- `files/policy-gotemplate.tpl`: `$v15` (version `1.5.0` and later). With
  `$v15` and a timeout, one `DestinationRule` per in-cluster backend Service
  of the tenant's APIs (APIs on one Service share it), and the external
  backend's `DestinationRule` (`api.<api>.external`) gets the same
  `connectionPool`:

  ```yaml
  apiVersion: networking.istio.io/v1
  kind: DestinationRule
  metadata:
    name: mto-api-backend-<first 10 of sha256("<namespace>/<service>")>
    namespace: team-a-dev            # the gateway's namespace
    labels:
      api-gateway.stakater.com/managed: "true"
      api-gateway.stakater.com/version: "1.5.0"
      stakater.com/tenant: team-a
    annotations:
      api-gateway.stakater.com/service: team-a-test/orders
  spec:
    host: orders.team-a-test.svc.cluster.local
    exportTo: ["."]                  # this namespace only
    workloadSelector:                # and there the gateway's pods only
      matchLabels:
        gateway.networking.k8s.io/gateway-name: mto-api-gateway
    trafficPolicy:
      connectionPool:
        http:
          idleTimeout: "4s"
  ```

Not changing: every object of a tenant below `1.5.0`; with the value empty,
`1.5.0` renders as `1.4.0` but the version label; the routes, rules,
filters and locks of `1.5.0`; the waypoint's connections to a backend (the
gateway's calls skip it, M4; other callers are out of scope).

### The lab (`hack/lab/lib/chart_checks.py`)

- `check_idle` (new, in the default run), for AC-OPS-10: team-y on `1.4.0`,
  then on `1.5.0`. On each, once every gateway pod has the version's
  cluster for `orders` (its `config_dump`), one kept connection calls
  `orders` 12 times with a pause of 4.99 to 5.005 s after each answer
  (`client.py keep`). Then ztunnel's log gives each connection from a
  gateway pod to `orders` that ended in that time, and how long it lasted.
    - `1.4.0` (the control): at least one such connection, and every one
      lasted 5 s or more: go-httpbin closed it. The race's `503`s, if any,
      are an `INFO` row.
    - `1.5.0`: at least 6 such connections, and every one lasted 4 to 5 s:
      the gateway closed it after 4 s idle. Every call got `200`.
  team-y goes back to `1.0.0` at the end.
- `Steady` (the caller of AC-OPS-5, AC-OPS-6 and AC-OPS-9) applies a
  `DestinationRule` `lab-backend-idle` in `team-y-gw`, with the idle timeout
  that `1.5.0` renders for `orders`, waits until every gateway pod has the 4 s idle
  timeout for `orders`, and removes the rule after. team-y is on `1.0.0`
  and `1.1.0` there, and those versions keep the race (ADR-0015). With the
  rule, the caller measures the move, the restarts and the upgrade, which
  is what those criteria are about, and a platform on a version before
  `1.5.0` can apply the same rule. The name is not `mto-api-*` and it has
  no managed label, so admission and Template Operator leave it alone, and
  `tenant_objects()` does not count it.

### Docs

- `docs/acceptance.md`: AC-OPS-10.
- `docs/design.md`: the new `DestinationRule` in the table of objects.
- `docs/team-guide.md`: the backend's keep-alive timeout must be longer
  than the gateway's idle timeout; on `1.5.0` the gateway's rule replaces
  the team's own `DestinationRule` for its Service, for the gateway's calls;
  on versions before `1.5.0`, a backend that closes idle connections can
  get rare `503`s.
- `docs/parameters.md`, `charts/README.md`, `README.md`: the version and the
  value. `hack/lab/README.md`: the lab's rule for the callers.
- `docs/adr/0015-*.md` (Proposed, edited in place): the versions of the
  release. `docs/adr/0014-*.md` (Proposed): the external backend's idle
  timeout.
- `docs/validation/drop-4.md`, `docs/planning/G27-stable-issuer-keys.md`:
  the fix is G.41.

## Tests (red first)

1. Render check 36 `idle` (`hack/chart-render-tests.sh`), red before the
   chart change (the release does not ship `1.5.0`). With team-a on `1.5.0`
   (one API on an external backend, the others in the cluster): its child
   has one `DestinationRule` per in-cluster backend Service of its APIs,
   each with the Service's host, `exportTo: ["."]`, a `workloadSelector`
   for the gateway's pods and the value as its idle timeout, in the
   gateway's namespace; its external `DestinationRule`
   has the idle timeout; with the value empty, `1.5.0` renders as `1.4.0`
   but the version label; below `1.5.0` nothing changes (with check 29's
   frozen `1.0.0`); the objects validate against the CRDs; the install
   fails on `0s` and on `4`. Mutations, each caught: the version gate
   opened on `1.4.0`, a constant timeout, `exportTo` dropped, the selector
   for other pods, the host in the gateway's namespace, the external rule
   without the timeout. The selector came from review: without it, a
   waypoint or a backend in the gateway's namespace would use the rule too,
   and it would merge with a team's own rule for a Service there.
1. Live `check_idle`, red before the chart change (admission refuses
   `1.5.0`).
1. The golden (`make golden`) changes: the bootstrap renders the child
   Template `api-gateway-policy-v1-5-0`, and each child Template has the
   parameter `backends`.

## Out of scope

- A lower idle timeout per tenant or per API, for a backend whose
  keep-alive is shorter than 4 s (G.31 named it): a follow-up story if a
  team needs it.
- Patch versions `1.0.1` to `1.4.1` with the fix: teams move to `1.5.0`.
- `check_keys` (not in the default run) keeps the race on `1.0.0`; its
  callers can take the same rule as `Steady` in their own change.
- Reading a team's own `DestinationRule` for the Service and saying in the
  status that the gateway's rule replaces it for the gateway's calls.
- OpenShift Service Mesh: measured on the kind lab's upstream Istio only.

## Done means

The roadmap's Done line; `make verify` green, with check 36; the golden
regenerated; the `live` and `upgrade` jobs green on the pull request; the
throwaway reproduction run again on the fix with the same 5 × 30 runs: no
failed caller, and no `503` for the keep-alive probe on `1.5.0`; the docs
above updated. The chart's own version stays 0.1.0: nothing is released
yet (G.10).
