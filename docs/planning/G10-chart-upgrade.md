# G.10 — The chart upgrade and the rollback, live on each pull request

Story: `docs/roadmap.md` G.10 (status must be 👍 Approved before this
doc is implemented). Acceptance: AC-OPS-9 (new), AC-OPS-4. The Service
Mesh minor upgrade (AC-OPS-3) is split into story G.40, below.

## Why (one paragraph)

The live suite (`make live`, story DX.3) installs the chart of the branch on
a new lab. It never installs one chart over another. So a pull request can
change a published version, rename an object or break `helm rollback`, and
every check stays green, because a new install is always consistent with
itself. A platform team meets these breaks only when it upgrades a cluster
that serves traffic. Support-matrix rule 6 promises that a rollback to the
previous chart works on such a cluster, and nothing tests it.

## Governing constraints

- ADR-0015, CLAUDE.md invariant 13: a published version never changes, and
  object names stay the same across versions. So an upgrade changes none of
  a tenant's objects and replaces none (same `uid`). Only the parts that are
  not per tenant (the root policies, the admission policies, the rate limit
  service) may change, with a rolling restart (AC-OPS-4).
- CLAUDE.md invariant 16: the preflight runs only in its hook `Job`. Its
  hooks are `pre-install`, `pre-upgrade` and `pre-rollback`, so the upgrade
  and the rollback both run it.
- Method invariant 1: this story changes no chart. Its red is a throwaway
  commit that breaks an upgrade, seen to turn the new job red.
- DX.3: reuse `make live` and the `live` workflow. DX.5: no new image;
  `hack/check_images.py` refuses one.
- Support-matrix rules 1 and 6: a version is listed only after the suite ran
  on it; a rollback goes back to the previous chart.
- Public repository: the job needs no secret and names no cluster.

## Design

### Where "the previous chart" comes from

Nothing is released: there is no tag, `main` has no chart yet, and the chart
has been version 0.1.0 since drop 1. So the previous chart is the chart at
another git ref, `FROM`:

- On a pull request: the base branch as it is now. The workflow checks out
  the merge commit with `fetch-depth: 2`, and `FROM` is its first parent,
  `HEAD^1`: the tip of `GITHUB_BASE_REF`, with no second fetch.
- On `main`: `HEAD^1`, the `main` before the merge.
- On a laptop: `make live-upgrade FROM=<ref>`, default `origin/main`.
- After the first release: the last release's tag (a follow-up, not here).

When `FROM` has no chart (a pull request into today's `main`), the
workflow does not run the upgrade, and its job summary says why. `make
live-upgrade` itself fails in that case: only the workflow skips, visibly.

On this pull request, the base and the head charts are the same, so the
upgrade changes nothing. The red run (below) proves that the check catches a
broken upgrade.

### The run

```sh
make live-upgrade FROM=<ref>   # up, mto, chart-from, upgrade-test, chart, chart-test, then down
```

- `hack/lab/lab.sh chart-from`: `git archive` of `FROM`'s
  `charts/mto-extension-api-gateway-bootstrap` and `hack/lab/chart` into
  `hack/lab/.state/from/`, then the same steps as `lab.sh chart` with that
  chart and that lab fixture and values. A real upgrade starts from the
  platform's values of the old release, so the base install uses the base's
  lab values. It adds the ref and its commit to `versions.md`.
- `hack/lab/lab.sh upgrade-test`: `chart-test --only upgrade`.
- `lab.sh chart` and `chart-test`: the head chart again, and the default
  checks on the upgraded cluster.
- `lab.sh chart` and `values` take the chart and the lab folder as
  arguments; their defaults stay this tree's.
- `Makefile`: `live` and `live-upgrade` share one recipe (the cluster guard,
  the `trap`, the step loop); only the steps differ.

### `check_upgrade` (`hack/lab/lib/chart_checks.py`, run only when named)

1. Settle first. Right after an install, the gateway and the waypoint run
   one pod each, and their autoscalers add the others (the lab's minimums:
   2 and 3). A pod that joins while the caller runs would be measured as
   the upgrade's: the first runs on pull request #27 saw it, once as a
   `503`. So the check waits until both run their autoscaler's minimum,
   every pod ready, and `orders` answers `200` five times in a row.
1. Before: team-y's objects (`tenant_objects()`, as G.28's checks compare
   them), their `uid`s and those of every `TemplateInstance` in
   `mto-api-gateways` (the parent and the children), the gateway pods, and
   the release's revision `N`. Fewer than six objects, or no gateway pod,
   fails: two empty lists would pass every compare.
1. Under a caller of `orders` once a second (`Steady`): `helm upgrade` to
   this tree's chart with this tree's lab values.
1. Wait until Template Operator has rendered every `TemplateInstance` of
   the extension from the Template as it is now: for each one,
   `status.resolvedTemplateRef.generation` equals the Template's
   `metadata.generation`, `status.observedGeneration` equals its
   `metadata.generation`, and `status.phase` is `Ready`. Template Operator
   v0.0.8 writes these in one status update after it applied the objects
   and deleted the orphans. A field that is missing counts as not done, so
   the wait never passes on missing data. Without this wait, a compare
   right after the upgrade would pass before Template Operator applied a
   change.
1. Then compare: no object changed, is new or is gone; each keeps its
   `uid`; every gateway pod from before still runs; the caller saw no `5xx`
   and no `403`.
1. `helm rollback` to revision `N` under a new caller, and the same checks
   against the state before the upgrade.

Revision `N` is the one before the check's own upgrade, so the check also
works on a lab where the chart was installed many times. In `make
live-upgrade`, `N` is 1, the `FROM` chart.

### The workflow

`.github/workflows/live.yaml`: the job `live` becomes a matrix of two
entries, each named as its check: `live` (`make live`, unchanged) and
`upgrade` (`make live-upgrade FROM=HEAD^1`). `fail-fast: false`, so one
never cancels the other. Each keeps its own artifact (`live-results`,
`upgrade-results`) and job summary.

**Each pull request, not a schedule.** The base is what a pull request
changes, so only a pull request has a meaningful "before". A schedule on
`main` would upgrade `main` to itself. The two jobs run in parallel, on two
runners, so the wall time stays about one suite. Measured on pull
request #27: `upgrade` 15 minutes 57 seconds, `live` 13 minutes 41 seconds,
at the same time on two runners. So a pull request waits about 2 minutes
more.

### Files

`Makefile`, `hack/lab/lab.sh`, `hack/lab/lib/chart_checks.py`,
`.github/workflows/live.yaml`, `hack/lab/README.md`,
`docs/support-matrix.md`, `docs/method.md`, `docs/acceptance.md`
(AC-OPS-9), `docs/roadmap.md` (G.10 and G.40).

What is NOT changing: the chart, its values, the golden, the default
checks, `make live`.

### The Service Mesh minor upgrade: researched, split into G.40

What upstream Istio says (2026-12-22):

- ztunnel and istio-cni run on each node and upgrade in place only.
  "Upgrading ztunnel in-place will briefly disrupt all ambient mesh
  traffic on the node, even with the use of revisions"; the guide
  recommends to cordon and drain the node first. "Istio does not currently
  support canary upgrades of istio-cni"; during its restart no new pod
  starts on the node
  ([ambient upgrade with Helm](https://istio.io/latest/docs/ambient/upgrade/helm/)).
- istiod runs by revision, side by side; a gateway or a waypoint picks its
  revision with `istio.io/rev`. The chart renders that label from
  `gateway.meshRevision` (G.28, M22).
- "The ztunnel at version 1.x is compatible with the control plane at
  version 1.x+1 and 1.x." A revision-based upgrade may jump two minors;
  an in-place one goes through each minor
  ([canary upgrades](https://istio.io/latest/docs/setup/upgrade/canary/)).

Why it does not fit this pull request:

- **Design.** 1.27.9 to 1.30.8 is three minors: no single supported
  upstream step. The lab would need 1.28 and 1.29 between them, or the
  steps that Service Mesh 3.3 to 3.4 takes, which only OpenShift can show
  (**VERIFY** on Service Mesh 3, M22). On one kind node, the ztunnel
  upgrade cuts all traffic, so AC-OPS-6 ("no failed request") needs a
  second node to drain.
- **Run time.** The suite before and after the upgrade is two suites, about
  30 minutes, plus the upgrade steps.
- **CPU.** Not the limit: a second istiod requests 50m. A second kind node
  adds the kubelet and Istio's node agents to the same 4 CPUs.

Story G.40 (📝 Draft, in `docs/roadmap.md`) holds it, with AC-OPS-3 and the
revision move of AC-OPS-6.

## Tests (red first)

- **Red.** On the throwaway branch `tmp/g10-red`: one commit that changes a
  published version without a new version (in
  `policy-gotemplate.tpl`, the token check's `RequestAuthentication` gets a
  field it did not have), and adds `tmp/g10-red` to the workflow's `push`
  trigger. Its first parent is this branch, so the job upgrades from this
  branch to the broken chart. The `upgrade` job must fail on "none of
  team-y's objects changed" and name the `RequestAuthentication`. The
  default checks of a new install don't look at that field, so only the
  upgrade sees the break. The run URL and its FAIL lines go into the pull
  request; then the remote branch is deleted. No pull request for it.
- **Never passes silently.** A `TemplateInstance` that Template Operator
  can't render after the upgrade fails the wait (phase `Failed`). A
  missing status field fails the wait. A failed `helm upgrade` or `helm
  rollback` fails its row, and the check stops. A step that fails stops
  `make live-upgrade` and names the step.
- **Green.** The `upgrade` job green on this pull request; `make verify`
  green.

## Out of scope

- The Service Mesh minor upgrade: story G.40.
- An upgrade from a released chart (no release yet), and on OpenShift
  (story G.38).
- A rollback past a version that a tenant uses: the preflight runs before a
  rollback too, but no check makes that case.
- AC-OPS-1 (the gateway follows the load). G.10 cites it, but it is not an
  upgrade scenario: this pull request does not test it (open question 1).

## Open questions (answer before 👍 Approved)

1. **AC-OPS-1.** Keep it in G.10, which then needs a load and drain check
   before it is done, or move it to a story of its own?
1. **Istio 1.27.9.** The `upgrade` job runs on the lab's default, Istio
   1.30.8. A second matrix entry on 1.27.9 doubles the cost; this pull
   request does not add one.

## Done means

The roadmap line, plus: the `upgrade` job green on the pull request, with
the run time measured; the red run linked from the pull request; `make
verify` green; `hack/lab/README.md`, `docs/support-matrix.md`,
`docs/method.md` and `docs/acceptance.md` updated. No chart change, so no
golden and no version bump.
