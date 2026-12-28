# G.40 — A Service Mesh minor upgrade keeps every tenant

Story: `docs/roadmap.md` G.40 (status must be 👍 Approved before this
doc is implemented). Acceptance: AC-OPS-1, AC-OPS-3, AC-OPS-6 (the move to
another revision).

## Why (one paragraph)

Support-matrix rule 3 says that the platform upgrades the mesh only to a
version on that page, and that the upgrade suite adds a version there. No
such suite exists. The live jobs (DX.3, G.10) make a lab with one node on
one Istio version, and nothing upgrades the mesh under the extension. Also
nothing loads a gateway until its autoscaler adds pods, or drains a node
under it (AC-OPS-1): one kind node has nowhere to drain to. A platform team
meets these cases at its first mesh upgrade, on a cluster that serves
traffic.

## Governing constraints

- ADR-0015, CLAUDE.md invariant 13: a published version never changes. A
  gateway moves to another Istio revision by a platform value,
  `gateway.meshRevision`, which renders `istio.io/rev` on its `Gateway`
  (G.28). The move changes nothing else.
- M3: Istio makes the gateway's autoscaler and `PodDisruptionBudget` from
  the infrastructure `ConfigMap` (`parametersRef`). The chart sets both
  (`gateway.autoscaling`, `gateway.podDisruptionBudget`); the lab values
  give 2 to 3 pods.
- M22: two Istio revisions run side by side; a `Gateway` picks its revision
  with `istio.io/rev`.
- Method invariant 1: this story changes no chart. Each red is a throwaway
  commit that breaks the behaviour, seen to turn the right check red.
- Support-matrix rules 1 and 3: a version is written there only after the
  suite ran on it.
- DX.5: every image the lab names is approved, platform or exempt
  (`hack/check_images.py`).
- CPU: the runner has 4 CPUs. The Multi-Tenant Operator requests 1.63, and
  the lab sets small Istio requests. A second kind node shares the same 4
  CPUs; each node reports all 4 to the scheduler.
- Public repository: the job needs no secret and names no cluster.

### Facts (researched 2026-12-28, nothing run on OpenShift)

Upstream Istio:

- A revision-based upgrade may jump two minors; an in-place one goes
  through each minor
  ([canary upgrades](https://istio.io/latest/docs/setup/upgrade/canary/)).
- "The ztunnel at version 1.x is compatible with the control plane at
  version 1.x+1 and 1.x", and the same for the CNI. "Istio does not
  currently support canary upgrades of istio-cni". An in-place ztunnel
  upgrade "will briefly disrupt all ambient mesh traffic on the node", so
  the guide recommends to cordon and drain the node first
  ([ambient upgrade with Helm](https://istio.io/latest/docs/ambient/upgrade/helm/)).
- The ztunnel chart's `revision` picks its istiod (`istiod-<revision>`).
  The ztunnel and istio-cni charts have `updateStrategy`
  (default `RollingUpdate`); `OnDelete` lets the lab update one node at a
  time.
- A `Gateway`'s own `istio.io/rev` label wins over its namespace's. A
  `Gateway` with no label belongs to the istiod that holds the `default`
  tag, else to the default revision (`pkg/revisions/tag_watcher.go`). So a
  waypoint, which has no `meshRevision`, moves with the `default` tag.

OpenShift Service Mesh (Red Hat docs, not verified on a cluster):

- Service Mesh 3.4 is Istio 1.30 (3.4.5 is 1.30.8), and "jumps 2 minor
  Istio releases from OpenShift Service Mesh 3.3"
  ([3.4 announcement](https://www.redhat.com/en/blog/introducing-red-hat-openshift-service-mesh-34)).
  So **3.3 is Istio 1.28**, not 1.27: 1.27 is Service Mesh 3.2. The lab
  README, `gateway-baseline.md` and `support-matrix.md` call 1.27.9 "Service
  Mesh 3.3's Istio" (open question 1).
- "The best practice for ambient mode is to keep InPlace as the update
  strategy. The other strategy (RevisionBased) has limitations with ambient
  mode." In place, a gateway reconnects to the updated control plane; there
  is no second revision to move a tenant to (open question 2).
- For ztunnel, Red Hat gives the same per-node method: `OnDelete`, then
  cordon, drain, delete the pod, uncordon.

## Design

Two units, each its own pull request into `feat/g19-kind-lab`, both citing
G.40. The second is stacked on the first. Each ends in a green job and a red
run (principle: one verifiable unit at a time). The first makes the lab
that the second upgrades, and shows the suite green on it before any
upgrade.

### The workflow

`.github/workflows/mesh.yaml`, job `mesh`: `make live-mesh` on
`ubuntu-latest`. On a schedule (nightly), on demand
(`workflow_dispatch`), and on a pull request only when the pull request
changes this workflow file, so that the pull requests of this story prove
themselves; no other pull request runs it. The artifact `mesh-results`
keeps the results, the versions and the log; the job summary lists each
failed check, as the `live` workflow does.

`Makefile`: `live-mesh` uses the recipe of `live` and `live-upgrade`
(`live_run`, which now also takes settings) with `LAB_NODES=2` and
`ISTIO_VERSION=$(MESH_FROM)`, default 1.27.9.

### Unit 1: two nodes, the load and the drain (AC-OPS-1)

`make live-mesh`: `up mto chart chart-test ops-test`.

- `hack/lab/lab.sh up`: `LAB_NODES` (default 1) kind nodes, one control
  plane and the others workers. kind keeps the control plane's `NoSchedule`
  taint when it has workers; the lab removes it, so that a drain of either
  node has another to move to. With 1 node nothing changes, so `make live`
  and `make live-upgrade` stay as they are.
- `lab.sh ops-test`: needs two nodes. It installs metrics-server (the
  resource metrics API that OpenShift's monitoring serves), runs
  `chart-test --only load,drain`, and uninstalls metrics-server. Without
  it, no autoscaler acts in the other checks, where a pod that an autoscaler
  adds or removes would be read as a restart.
- `hack/lab/lib/client.py load`: n threads, each on its own kept-open
  connection, for s seconds; prints the status counts.
- `check_load` (`chart_checks.py`, run only when named):
  1. The autoscaler's maximum is above its minimum, and it reads the
     gateway's CPU (`ScalingActive`).
  1. Idle: the gateway runs its minimum, every pod ready.
  1. 16 callers of `orders` for 240 s from `outsider`. At least 95% of
     their calls get `200`, so the load is what raises the CPU. During the
     load the gateway gets more ready pods than its minimum; the detail
     gives the time and the highest CPU the autoscaler saw.
  1. After the load: back to the minimum (the autoscaler waits 5 minutes
     before it scales down), within 10 minutes.
- `check_drain` (run only when named):
  1. The gateway's `PodDisruptionBudget` keeps 1 pod; the gateway runs its
     minimum.
  1. Every gateway pod is put on one node: the other node is cordoned, the
     pods there are deleted, the node is uncordoned when their replacements
     are ready.
  1. `kubectl drain` of that node, while a thread counts the ready gateway
     pods twice a second. The drain ends; its output shows an eviction of a
     gateway pod refused for the disruption budget; the count never falls
     below 1.
  1. After: the minimum ready on the other node, and `orders` serves.
- A drain deletes a pod that has no owner for good. The lab's two client
  pods (`intruder`, `outsider`) get the label `lab.stakater.com/client`,
  and every drain leaves them (`--pod-selector`).
- metrics-server's image is not on the approved list:
  `registry.k8s.io/metrics-server/metrics-server:v0.9.0` by digest gets a
  dated row in `docs/test-images.md`. The load runs in `outsider`, with
  the Python image the lab already runs: no other new image.

### Unit 2: the mesh upgrade (AC-OPS-3, AC-OPS-6)

`make live-mesh`: `up mto chart chart-test mesh-upgrade chart-test
ops-test`, from Istio 1.27.9.

**The steps.** 1.27.9 to 1.30.8 is three minors. The control plane could
make it in two revision steps, but ztunnel and the CNI may be at most one
minor behind the control plane, and they upgrade only in place. So the lab
takes three hops, each inside the skew that upstream documents:
1.27.9 → 1.28.10 → 1.29.10 → 1.30.8 (`MESH_STEPS`). 1.28.10 is the Istio
of Service Mesh 3.3, and 1.30.8 that of 3.4.5, so the chain also passes
Service Mesh 3.3's version.

**One hop** (`hack/lab/mesh.sh`, `lab.sh mesh-upgrade`), to version `V`,
revision `R` (`V` with dashes):

1. `istio-base` to `V` (the CRDs); the default validator stays on the
   current revision.
1. `istiod-R` from the `V` chart, with `revision=R` and the lab's settings,
   next to the current istiod.
1. Last hop only: `chart-test --only mesh_move` (below).
1. The `default` tag to `R` (the chart's `revision-tags-mwc.yaml`, as the
   upstream guide applies it), and `istio-base` with `defaultRevision=R`.
   Istio moves every gateway and waypoint with no label to `R`.
1. istio-cni and ztunnel (`revision=R`) to `V` with `updateStrategy`
   `OnDelete`; then for each node: cordon, drain, delete its CNI and
   ztunnel pods, wait for the new ones, uncordon.
1. The old istiod release goes.
1. `chart-test --only mesh_hop`: one istiod, `R`, ready; every gateway and
   waypoint pod, and each node's ztunnel and CNI pods, run `V`; every node
   takes pods; `orders` serves (AC-OPS-3).

**`check_mesh_move`** (AC-OPS-6, M22), under a caller of `orders` once a
second (`Steady`): a `helm upgrade` with
`gateway.meshRevision.tenants.team-y=R`. team-y's `Gateway` gets
`istio.io/rev: R` and its pods run `V`, every one ready, while every other
gateway and waypoint stays on the current version (one tenant at a time).
Then a `helm upgrade` without it: the label goes, and the pods run the
current version again. The caller sees no failed request.

After the hops, `chart-test` runs the default checks again, on 1.30.8. Its
results file is named with the Istio version that istiod runs, so the two
suites keep two files. `versions.md` gets the steps.

**Run time.** Two suites (about 15 minutes each), three hops with two
drains each, and `ops-test`: about 70 minutes, measured in the pull
request. The job's timeout is 150 minutes.

### Files

Unit 1: `.github/workflows/mesh.yaml`, `Makefile`, `hack/lab/lab.sh`,
`hack/lab/mto.sh` (the node count in `versions.md`),
`hack/lab/lib/chart_checks.py`, `hack/lab/lib/client.py`,
`hack/lab/manifests/80-clients.yaml`, `hack/lab/README.md`,
`docs/test-images.md`, `docs/test-exemptions.md` (the AC-OPS-1 row goes),
`docs/support-matrix.md`.

Unit 2: `hack/lab/mesh.sh`, `hack/lab/lab.sh`, `Makefile`,
`.github/workflows/mesh.yaml`, `hack/lab/lib/chart_checks.py`,
`hack/lab/README.md`, `docs/test-exemptions.md` (the AC-OPS-3 row goes),
`docs/support-matrix.md`, `docs/method.md`.

What is NOT changing: the chart, its values, the golden, the default
checks, `make live` and `make live-upgrade` (one node, one version).

## Tests (red first)

- **Red, unit 1.** On `tmp/g40-red-pdb`: one commit that removes
  `podDisruptionBudget` from the gateway's infrastructure `ConfigMap`
  (`team-gotemplate.tpl`), and adds the branch to the workflow's `push`
  trigger. `check_drain` must fail on the budget and on "at least one
  gateway pod was ready"; every other check passes.
- **Red, unit 2.** On `tmp/g40-red-move`: one commit that stops the chart
  from rendering `istio.io/rev` on the `Gateway`. `check_mesh_move` must
  fail on team-y's pods running 1.30.8; every other check passes.
- **Never passes silently.** The load counts its answers: a load that did
  not reach `orders` fails, and so does a load that never raised the CPU
  over the target. The drain needs a refused eviction in its own output:
  two pods on two nodes, which no budget has to protect, fail. An empty
  sample list fails. A hop that leaves one proxy on the old version fails
  its check, and a step of `mesh-upgrade` that fails stops the run and
  names the step.
- **Green.** The `mesh` job green on each pull request, with its run time;
  `make verify` green.

## Out of scope

- The upgrade on OpenShift: Service Mesh 3.3 to 3.4 (**VERIFY** on
  OpenShift first, M22), in G.0 and G.38.
- Moving a tenant's waypoints one at a time: they have no `meshRevision`
  and follow the `default` tag.
- The chart upgrade and rollback (G.10), which stays on one node and one
  version.

## Open questions (answer before 👍 Approved)

1. **Service Mesh 3.3 is Istio 1.28.** The lab README,
   `gateway-baseline.md` (M1) and `support-matrix.md` say 1.27.9. Fix them,
   and decide whether the floor stays 1.27 (Service Mesh 3.2), in its own
   pull request.
1. **In place on Service Mesh.** Red Hat recommends `InPlace` for ambient
   mode, where there is no second revision; `gateway.meshRevision` then
   moves nothing. Decide whether a tenant-by-tenant move stays in the design
   (ADR-0015, M22), on Service Mesh 3.3 to 3.4.
1. **The schedule.** Nightly costs about 70 runner minutes a night; weekly
   would do if the cost matters.

## Done means

The roadmap Done line, plus: the `mesh` job green on each pull request,
with its run time; the two red runs linked from the pull requests; `make
verify` green; the AC-OPS-1 and AC-OPS-3 rows gone from
`test-exemptions.md`; `hack/lab/README.md`, `docs/test-images.md`,
`docs/support-matrix.md` and `docs/method.md` updated, and the versions
written into `support-matrix.md` only after the job ran on them. No chart
change, so no golden and no version bump.
