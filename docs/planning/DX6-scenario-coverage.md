# DX.6 — The scenarios without a test get one

Story: `docs/roadmap.md` DX.6 (status must be 👍 Approved before this
doc is implemented; the marker stays as a code owner sets it). Acceptance:
the rows of `docs/test-exemptions.md` on 2026-12-28: AC-AUTH-12, AC-ISO-1,
AC-ISO-3, AC-ISO-4, AC-ISO-8, AC-ISO-9, AC-ISO-14, AC-LIFE-1, AC-LIFE-5,
AC-OPS-8, AC-R-1, AC-R-2, AC-R-3, AC-R-4, AC-R-6. AC-MIG-2, AC-MIG-3,
AC-MIG-4, AC-OPS-1 and AC-OPS-3 are not this story's (see Out of scope).

## Why (one paragraph)

DX.4 made `make method` fail on a scenario that no test names and that
has no dated row in `docs/test-exemptions.md`. Its first list had 20 rows.
Ten of them say a render or lab check "may cover" the scenario: a check
for the area exists, but nobody has read it against the scenario's text.
Three need a live check that does not exist. A platform team that takes
the extension into use reads `acceptance.md` as the contract, so a
scenario that a check could prove today, but that the list still
exempts, is a claim nobody stands behind. After this story, a row stays
only when the scenario waits for another story's work, and it says what
is missing.

## Governing constraints

- `docs/method.md`, "Every scenario has a test": a test names a scenario
  by its id in a render check, a render case, a lab check or an OpenShift
  check; `make method` fails on a row whose scenario a test names. So an
  id goes into a test only when the tests prove every sentence of the
  scenario. A scenario proved in part keeps its row, and its id goes into
  no test file.
- `hack/chart-render-tests.sh`, rule 1 and the CLAUDE.md conventions: a
  check that can pass on its own failure is worse than no check; every
  guard has a positive control and a mutation that turns it red.
- The live-test rules (CLAUDE.md, from mto-extension-vault-enterprise):
  assert as the caller; a denial is paired with an allow.
- `hack/lab/README.md`: a check waits on a condition with `until()`,
  never a fixed sleep. The lab has two tenants, `team-y` (gateway in
  `team-y-gw`, APIs in `team-y-api`) and `team-z` (`team-z-dev`, no gateway
  request): the Basic edition's limit. A check that changes the release's
  values puts them back in `finally`.
- DX.5: a new lab image must be on the approved list or get a dated row in
  `docs/test-images.md`. This story adds no image.
- CLAUDE.md "Public repository": fixture names only.

## Design

One row at a time. For each: the scenario's sentences, the check that
proves each, and what the check lacked.

### Render rows (`hack/chart-render-tests.sh`)

| Row | Check | What is added |
|---|---|---|
| AC-R-1 | `filters`, new `allrenders` | `filters` also reads `team.yaml` and `child.yaml`, with four more mutations: a Lua filter, a strip that matches another HTTP filter, a correlation filter that names one, a strip with no workload selector. `allrenders` holds every team, api and child render of the run (every case, every shipped version, 1.0.0 to 1.5.0) to the same rules, and fails when a version is missing. |
| AC-R-2 | `root`, `token`, `filters`, new `baseline` | `baseline`: every gateway namespace of the team renders has the child's `RequestAuthentication`, header strip filter and rate limit filter, and no child renders one elsewhere. Mutations: each of the three removed, and the root's default deny removed. |
| AC-R-3 | `params` | No `api-gateway` parameter is named for the rate limit or the backend lock; a mutation that opens a platform parameter (`disableOverride` removed) turns the check red. |
| AC-R-4 | `rules`, `schema` | Each API rule's values are exactly `api.<tenant>.<api>`, `api.<tenant>.<api>.*`, then `<old>-<tier>` for each tier only when `migration.legacyRoles` maps the API (today a legacy-looking value passes on any API). Mutations: a legacy role on an API with none, a tier missing. `schema`: a rule prefix with a dot or a wildcard, and a legacy role with a wildcard, fail the install. |
| AC-R-6 | `rules`, `allrenders` | Each API rule's hosts are its route's host names (each with and without `:*`), its paths the route's path and `<path>/*` (or its operations), and its issuers the API's issuers. A `jq` program reads the api render and the child render together; `allrenders` runs it on every directory. Mutations: hosts, paths and the `azp` condition dropped; another host, path or issuer. |
| AC-ISO-8 (render) | `root` | The mutation the scenario names: the default deny with `rules: [{}]`. |
| AC-ISO-9 (render) | `trust`, `params` | A request that sets `tenantOf` is refused (`disableOverride`), beside `baseDomain`. |

AC-LIFE-1 and AC-LIFE-5 get no new render case: the lab checks below
prove every sentence of both, and `emission` and `requests` already hold
the render side (one child per tenant with a request, the oldest valid
request owns the gateway, the others render only their status).

### Lab rows (`hack/lab/lib/chart_checks.py`, default run)

| Row | Check | What is added |
|---|---|---|
| AC-ISO-1 (live) | `check_routes` | The hand route `g3other` in `team-z-dev` on `team-y`'s gateway: its status says `Accepted=False` for that parent; a call on its path is served by `team-y`'s own API, never routed to it; `team-y`'s route is `Accepted=True`. |
| AC-ISO-3 | `check_rule` | A caller with only `team-z`'s API role is refused `orders` (`403`); `shop`'s token gets `200` on the same path. |
| AC-ISO-8 (live) | new `check_extra_listener` | The platform grants `team-y` the extra hostname `api.team-y.example.org`; a hand route without the annotation on it (`plain-extra`) and one on `plain.team-y.apis.example.com` (`plain`) are accepted by the listener and refused for every caller; `orders` still serves; the values go back. |
| AC-ISO-9 (live) | `check_lifecycle_g7`, `check_admission` | `team-z`'s gateway request carries the label `stakater.com/tenant: team-y`: its listener takes `team-z`'s namespaces and `*.team-z.apis.example.com`. A gateway request that sets `tenantOf` is refused. |
| AC-ISO-14 | `check_waypoints` | The idle waypoint comes from an API: `team-y-dev` gets an API, its lock and its waypoint; the API deleted, the lock goes, the waypoint stays (same `uid`) and is listed under `idleWaypoints`. |
| AC-LIFE-1 (live) | `check_lifecycle_g7` | Before `team-z`'s request: no `Gateway`, no child. After it, with only `version`: `Programmed=True`, the autoscaler, status `ok`, and the child's token check and strip filter in `team-z-dev`. |
| AC-LIFE-5 (live) | `check_second_request` | The refusal names the owner `team-y-gw/api-gateway`; a request in a namespace of no tenant renders nothing; the owner deleted, `extra` becomes the owner and `team-y-api` gets the gateway; then the lab is put back. |
| AC-AUTH-12 | new `check_issuer_live` | A client calls `orders` once a second over one kept-open connection (`client.py keep`) while the platform registers issuer `c` (for `team-y`: `tenant: team-y`, as the lab's `defaultIssuers` are `[a]`) and an API starts to use it (a token of `c` gets `200`). No gateway, rate limit or backend pod is replaced or restarts, the client sees no `5xx`, and the reconnects are recorded (Q20). The rate limit is on for the check, so its pods exist. |

### Rows this story keeps

- AC-ISO-4: the live half needs a tenant whose name is a prefix of
  another's (`team` and `team-a`); the lab's two tenants are `team-y` and
  `team-z`, the Basic edition's limit.
- AC-OPS-8: no Prometheus in the lab; one needs an approved image (DX.5).

What is NOT changing: the chart, the golden, `hack/check_method.py`.
The `filters` check's host pattern takes literal alternatives
(`a\.example\.com|b\.example\.com`): from 1.2.0 an API can have two host
names, and `allrenders` reads those renders.

## Tests (red first)

Each extended render check is first run with its new mutation and seen
red without the new guard, then green. Each new live check is seen red in
the `live` workflow on a throwaway commit that breaks what it checks, then
the commit is dropped. The pull request lists each red run.

## Out of scope

- AC-MIG-2, AC-MIG-3, AC-MIG-4: the migration rehearsal (G.9).
- AC-OPS-1, AC-OPS-3: scale under load and the Service Mesh minor upgrade
  (G.40, paused).
- The OpenShift suite (`test/openshift/`): G.38.

## Done means

The roadmap Done line, plus: `make verify` green; the `live` workflow
green on the pull request (known flakes rerun once and named); each
removed row's id named by the checks above; each kept row's reason
updated; this doc linked from the story.
