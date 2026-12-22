# Scenarios without a test

Every scenario in [`acceptance.md`](acceptance.md) is named by a test, or has
a row here. A test names a scenario when its id, such as `AC-ISO-5`, appears
in a render check (`hack/chart-render-tests.sh`), a render case
(`hack/render-fixtures/*.yaml`), a lab check (`hack/lab/lib/*checks.py`) or
an OpenShift check (`test/openshift/*.bats`). `make method` checks it
(story DX.4, [planning doc](planning/DX4-test-citations.md)).

A row names the scenario, the story that will add its test, the last day
the row is valid, and why there is no test. `make method` fails when:

- a scenario has no test and no row;
- a row's date has passed, or is more than 90 days ahead;
- a row names a story that is not in [`roadmap.md`](roadmap.md), or an id
  that is not a scenario;
- a test now names the row's scenario: delete the row.

The check reads today's date, so an expired row turns CI red on the next
day with no commit. Write the test, or renew the row with a new date and a
reason in a pull request.

"May cover" means a render or lab check for the area exists but does not
name the id. Read that check against the scenario. If it proves the
scenario, add the id to the check and delete the row; if not, write the
missing part.

| Scenario | Story | Expires | Why |
|---|---|---|---|
| AC-AUTH-12 | G.13 | 2027-03-19 | No check registers an issuer while a client calls, and looks for restarts and `5xx`. |
| AC-ISO-1 | G.38 | 2027-03-19 | The render check `listener` (AC-R-5) and `check_routes` (lab, cites G.3) may cover parts. Only G.1, which is Done, claims it. |
| AC-ISO-3 | G.38 | 2027-03-19 | `check_rule` (lab, cites ADR-0006) may cover it: another tenant's API gets `403`. |
| AC-ISO-4 | G.24 | 2027-03-19 | The golden holds the rules of the prefix tenant `team`, and `check_edges` (lab, cites ADR-0006) refuses a role that is a prefix of a rule; the lab has no prefix tenant. |
| AC-ISO-8 | G.2 | 2027-03-19 | The render check `root` may cover the empty `ALLOW` and its mutation; no live check on the extra hostname's listener. |
| AC-ISO-9 | G.38 | 2027-03-19 | The render checks `trust` and `params` may cover it; no live check. Only G.1, which is Done, claims it. |
| AC-ISO-14 | G.4 | 2027-03-19 | `check_waypoints` (lab, cites G.4 and AC-ISO-7) may cover `existingWaypoints` and the idle waypoint. |
| AC-LIFE-1 | G.2 | 2027-03-19 | The render checks `emission` and `requests` may cover it; no live check for a new tenant's first request. |
| AC-LIFE-5 | G.38 | 2027-03-19 | The render check `emission` may cover one gateway per tenant; no live check. Only G.1, which is Done, claims it. |
| AC-MIG-2 | G.9 | 2027-03-19 | The migration rehearsal is not written yet. |
| AC-MIG-3 | G.9 | 2027-03-19 | The migration rehearsal is not written yet. |
| AC-MIG-4 | G.9 | 2027-03-19 | The migration rehearsal is not written yet. |
| AC-OPS-1 | G.10 | 2027-03-19 | No check for scaling under load or the `PodDisruptionBudget` in a node drain. |
| AC-OPS-3 | G.10 | 2027-03-19 | No run of the suite before and after a Service Mesh minor upgrade. |
| AC-OPS-8 | G.6 | 2027-03-19 | `check_routes` and `check_waypoints` (lab, cite G.6) may cover the `PodMonitor`s; no check reads Prometheus. |
| AC-R-1 | G.2 | 2027-03-19 | The render checks `filters` and `ratelimit` may cover it. |
| AC-R-2 | G.2 | 2027-03-19 | The render checks `root`, `token`, `filters` and `ratelimit` may cover it. |
| AC-R-3 | G.25 | 2027-03-19 | The render check `params` may cover it. |
| AC-R-4 | G.24 | 2027-03-19 | The render check `rules` may cover it. |
| AC-R-6 | G.24 | 2027-03-19 | The render check `rules` may cover it. |
