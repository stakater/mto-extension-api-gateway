# The kind lab (story G.19)

A kind cluster with upstream Istio in ambient mode, the Gateway API, two lab
token issuers, echo backends, the rate limit service with Valkey (a Redis) and, when you
give it the source, Template Operator v2. It checks the Istio, Envoy and
Template Operator behaviours the design depends on, on objects written by hand
in the shapes of [design §3](../../docs/design.md). No chart renders them yet.
The results are in
[`docs/spikes/g19-kind-findings.md`](../../docs/spikes/g19-kind-findings.md),
and each one is cited by its row in
[`gateway-baseline.md`](../../docs/gateway-baseline.md).

## Run it

Needs Docker (8 GB of memory is enough), `kind`, `kubectl`, `helm`,
`python3` and `openssl`.

```sh
make lab-up                          # Istio 1.30.8 (Service Mesh 3.4)
make lab-test                        # results: hack/lab/.state/results-1.30.8.md
make lab-down

ISTIO_VERSION=1.27.9 make lab-up lab-test   # Service Mesh 3.3's Istio
```

With Template Operator: set `TO_SRC` to a Template Operator v2 source tree. The
lab builds the image (`TO_IMAGE`, default `local/template-operator-v2:lab`) when
it is missing, loads it into kind, and installs cert-manager and the operator
from the tree's `config/default`. Without `TO_SRC`, the Template Operator
checks are skipped and the run says so.

`LAB_OFFLINE=1` skips the one check that needs internet (an external backend at
a public echo host).

`make lab-test` writes the shapes of design §3 by hand, so it runs on a new
lab, before the chart and the Multi-Tenant Operator are installed. On a lab
with them, their admission refuses those objects and namespaces, and the run
stops at once and says so. Then run `hack/lab/lab.sh chart-test`.

The chart checks need the Multi-Tenant Operator and a Template Operator:

```sh
hack/lab/lab.sh mto          # the Multi-Tenant Operator, Basic edition, and the fixture's two tenants
hack/lab/lab.sh chart        # the bootstrap chart of this branch and the drop-1 fixture
hack/lab/lab.sh chart-test   # results: hack/lab/.state/results-1.30.8-drop1.md
```

`lab.sh mto` installs the Multi-Tenant Operator, Basic edition (two tenants,
no license), from its public chart (`MTO_VERSION`, default 1.11.1). It turns
on the Template Operator that the Multi-Tenant Operator ships (Managed mode),
then applies the Quota and the two tenants of `chart/fixture.yaml`, `team-y`
and `team-z`. With `TO_SRC`, the Template Operator built from the tree stays
the only one, and Managed mode stays off. `lab.sh chart` and `chart-test` find
the lab's Template Operator and give its service account to the chart and to
the checks.

On an arm64 machine (Apple silicon), the Multi-Tenant Operator image is amd64
and runs emulated. Its pods then crash now and then ("fatal error: fault",
"concurrent map writes") and restart, and its webhook refuses a Tenant change
for a moment. The checks that change the Tenant try again for 3 minutes. A
check that still fails on the Tenant webhook is the lab, not the chart: run it
again with `hack/lab/lab.sh chart-test --only <check>`.

## In CI (story DX.3)

The workflow `live` (`.github/workflows/live.yaml`) runs `make live` on each
pull request and on `main`. The same target runs on a laptop:

```sh
make live    # its own lab: lab.sh up, mto, chart, chart-test, then down
```

`make live` makes its own kind cluster (`LIVE_CLUSTER`, default `api-gw-live`)
and deletes it after the run, also after a failure. It refuses a cluster that
exists, so it never deletes a lab that you keep. It runs the default checks,
not the `--only` ones. It fails when a step fails, when a check fails, or when
the run has no results. Before it deletes the lab, a failed run prints the
cluster state (`lab.sh dump`).

The job summary gives the versions that ran and each failed check with its
name: `hack/lab/lab.sh chart-test --only <name>` runs one again on your lab.
The artifact `live-results` keeps the results file, the versions and the log.
The job needs no secret: every chart and image it pulls is public.

One run takes about 15 minutes on `ubuntu-latest` (amd64, so nothing runs
emulated): 14 minutes 41 seconds, measured on pull request #24. A run with
failed checks takes longer (28 minutes with the backend lock removed),
because each failed check waits for its timeout.

The runner has 4 CPUs, and the Multi-Tenant Operator and the kind control
plane request most of them. So `lab.sh` installs Istio with small CPU
requests (istiod 50m, each gateway and waypoint pod 10m). Requests only
place pods; no check reads them.

## The upgrade and the rollback (story G.10)

`make live-upgrade` installs the chart of another git ref first, then
upgrades it to the chart of this tree and rolls it back:

```sh
make live-upgrade FROM=<ref>   # its own lab: up, mto, chart-from, upgrade-test, chart, chart-test, then down
```

The same steps on a lab you keep, after `lab.sh up` and `lab.sh mto`:

```sh
FROM=<ref> hack/lab/lab.sh chart-from   # the chart and the lab folder (values, fixture) of <ref>
hack/lab/lab.sh upgrade-test             # results: hack/lab/.state/results-1.30.8-drop1-only-upgrade.md
```

Nothing is released yet, so the chart to upgrade from is the chart at a git
ref (`FROM`, default `origin/main`). `chart-from` copies the ref's chart and
its `hack/lab/chart/` folder to `hack/lab/.state/from/` and installs them as
`lab.sh chart` does. A ref with no chart fails: there is nothing to upgrade
from.

`upgrade-test` runs `check_upgrade`. It first waits until the gateway and
the waypoint run their autoscaler's minimum replicas, every pod ready, and
`orders` answers `200` five times in a row: right after an install each runs
one pod, and a pod that joins later would be measured as the upgrade's.
Then it notes the release's revision and, under a caller of `orders` once a
second, runs `helm upgrade` to the chart of this tree, and then `helm
rollback` to that revision. After each, it waits until Template Operator
has rendered every request from the Templates now installed. Then it checks
that none of team-y's objects changed, is new or is gone, that each keeps
its `uid`, that every gateway pod from before still runs, and that the
caller saw no `5xx` and no `403` (AC-OPS-9). A published
version never changes (ADR-0015), so any difference fails. After the
rollback, `make live-upgrade` installs the chart of this tree again and runs
the default checks on the upgraded lab.

**The caller and the backend's idle timeout.** The caller of `orders` in
`check_versions` (AC-OPS-5, AC-OPS-6) and `check_upgrade` (AC-OPS-9) runs
with a `DestinationRule` `lab-backend-idle` in `team-y-gw`: the gateway
closes an idle connection to `orders` after 4 s, as version `1.5.0` does
(story G.41). team-y is on `1.0.0` or `1.1.0` there, and those versions keep
an idle connection for 1 hour. `orders` (go-httpbin) closes one after 5 s,
so without the rule a call that comes at that moment gets `503` from the
gateway, with no move and no restart. The rule is in place, on every
gateway pod, before the caller starts, and goes when it stops. Its name is
not `mto-api-*` and it has no managed label, so admission, Template
Operator and the object comparisons leave it alone. `check_idle` tests the
race itself: on `1.4.0` the backend closes the gateway's idle connections,
and on `1.5.0` the gateway closes them first and a caller that pauses 5 s
gets only `200`.

In CI, the workflow `live` runs it as the job `upgrade`, beside the job
`live`, each on its own runner, on each pull request and on `main`. It
starts from the first parent of the commit under test: on a pull request,
the tip of the base branch; on `main`, the `main` before the merge. When
the first parent has no chart (today's `main`), the job writes so in its
summary and runs nothing. The artifact `upgrade-results` keeps the results
of both runs, the versions (with the commit it upgraded from) and the log.

One run of `upgrade` takes about 16 minutes on `ubuntu-latest`: 15 minutes
57 seconds on pull request #27, where `live` took 13 minutes 41 seconds on
the runner beside it. The two jobs run at the same time, so a pull request
waits about 2 minutes more than before.

## Two nodes, the load and the drain (story G.40)

`make live-mesh` makes a lab with two kind nodes on Istio 1.27.9
(`MESH_FROM`), installs the Multi-Tenant Operator and the chart, runs the
default checks, then the gateway under load and in a node drain (AC-OPS-1):

```sh
make live-mesh   # its own lab: up, mto, chart, chart-test, ops-test, then down
```

The same steps on a lab you keep:

```sh
LAB_NODES=2 ISTIO_VERSION=1.27.9 make lab-up
hack/lab/lab.sh mto && hack/lab/lab.sh chart
hack/lab/lab.sh ops-test     # results: hack/lab/.state/results-<istio>-drop1-only-drain-load.md
```

`LAB_NODES` sets the number of kind nodes (default 1): one control plane
and the others workers. kind keeps the control plane's `NoSchedule` taint
when it has workers; the lab removes it, so that a drain of either node has
another to move to. Each kind node reports all the runner's CPUs to the
scheduler, but the two nodes share them.

`ops-test` needs two nodes. It installs metrics-server for the time of the
run (the autoscalers' resource metrics, which OpenShift's monitoring
serves), runs `chart-test --only load,drain`, and uninstalls it. In every
other check no autoscaler acts: a pod that one adds or removes would be read
as a restart.

- `check_load`: idle, team-y's gateway runs its autoscaler's minimum (2 in
  the lab values). Then 16 callers of `orders` for 240 seconds from
  `outsider` (`client.py load`); at least 95% of their calls must get
  `200`, so that the load is what raises the CPU. The gateway must get more
  ready pods during the load, and go back to its minimum after it. The
  autoscaler waits 5 minutes before it removes a pod, so the check waits up
  to 10 minutes.
- `check_drain`: the gateway's `PodDisruptionBudget` keeps 1 pod. The check
  puts every gateway pod on one node (it cordons the other node and deletes
  the gateway pods there), then drains that node while it counts the ready
  gateway pods twice a second. The drain must end, its output must show an
  eviction of a gateway pod refused for the disruption budget, and the
  count must never fall below 1.

A drain deletes a pod that has no owner for good, so every drain leaves the
lab's two client pods, `intruder` and `outsider`: they have the label
`lab.stakater.com/client`.

In CI, the workflow `mesh` runs `make live-mesh` nightly, on demand
(`workflow_dispatch`), and on a pull request that changes the workflow
file; no other pull request runs it. The artifact `mesh-results` keeps the
results, the versions and the log.

## Images (story DX.5)

The lab runs images that Stakater ships or approves, pinned by digest, and
the platform under test. `make method` checks every image that a file here
names (`hack/check_images.py`); the rule, the platform list and the dated
exemptions are in [`docs/test-images.md`](../../docs/test-images.md).

| What runs | Image | Status |
|---|---|---|
| The kind node | `kindest/node` | platform |
| Istio: istiod, ztunnel, the CNI, gateways and waypoints | `docker.io/istio/*` | platform |
| The rate limit service's store (Deployment `redis`) | `ghcr.io/stakater/ubi/valkey` | approved |
| The chart's preflight Job | `ghcr.io/stakater/ubi/kubectl` | approved |
| Pods that admission refuses, and dry runs | `registry.access.redhat.com/ubi9/ubi-micro` | approved |
| The client pods `intruder` and `outsider`, and the external echo server | `registry.access.redhat.com/hi/python` | exempt |
| The API backends (go-httpbin echoes the request) | `ghcr.io/mccutchen/go-httpbin` | exempt |
| The rate limit service of `lab.sh up` | `envoyproxy/ratelimit` | exempt (story G.39) |
| Keycloak, for `--only keys` | `quay.io/keycloak/keycloak` | exempt |
| metrics-server, in `lab.sh ops-test` | `registry.k8s.io/metrics-server/metrics-server` | exempt (story G.40) |
| The OpenShift router, for `--only entry` and `--only scope` | `quay.io/openshift/origin-haproxy-router` | platform |
| The Template Operator built from `TO_SRC` | `local/template-operator-v2` | platform |

The lint does not see what the platform's releases name: the Multi-Tenant
Operator's chart and the Template Operator it ships, cert-manager, the
Gateway API, and the chart's own defaults (in `lab.sh chart`, the rate
limit service's image: story G.39).

The Python image has no shell and no `sleep`: run `python3` in its pods, as
every check does. The factory's Valkey and kubectl images are amd64 only, so
on Apple silicon they run emulated, as the Multi-Tenant Operator does. If
the preflight Job or the `redis` pod crashes there, run the step again.

On a lab made before story DX.5, `lab.sh up` can't change the command of the
client pods: delete `intruder` (namespace `team-a-test`) and `outsider`
(namespace `team-a-outside`) first.

## The OpenShift router and a Keycloak (drop 4)

Two checks of `lab.sh chart-test` need more than the lab gives by default, so
they run only when named:

```sh
hack/lab/router/setup.sh                         # the OpenShift router (amd64 image, emulated on arm64)
hack/lab/lab.sh chart-test --only entry          # story G.18: shared and internal hosts through the router

kubectl apply -f hack/lab/keycloak/keycloak.yaml  # a Keycloak in the namespace default
hack/lab/lab.sh chart-test --only keys           # story G.27: stable issuer keys, about 15 minutes
```

`router/setup.sh` installs the Route CRD, a lab CA that stands in for
OpenShift's service CA, and the router in `openshift-ingress`, with the
namespace ownership check off (`InterNamespaceAllowed`). The router's domain
is `apps.lab`. `router/setup.sh cert <name> <dns>...` makes a serving
certificate signed by the lab CA: the entry check makes each gateway's entry
certificate with it, as the service CA would on OpenShift.

`keycloak/keycloak.yaml` runs Keycloak in the namespace `default`: the
Multi-Tenant Operator's webhook refuses a new namespace without a tenant
label, and the lab adds no privileged namespace to its IntegrationConfig. `lib/keycloak.py`
imports the realm `apis` (with a pinned key or with Keycloak's own), mints
tokens and rotates the keys; `keycloak.py proof` runs the Keycloak side of
story G.27 alone.

## The fixture

The names of [`acceptance.md`](../../docs/acceptance.md):

| Namespace | What runs there |
|---|---|
| `team-a-dev` | the gateway `mto-api-gateway`, the API `orders`, the waypoint `mto-api-gateway-waypoint` |
| `team-a-test` | the API `payments` on the same host as `orders`, and `intruder`, a pod in the mesh |
| `team-a-outside` | `outsider`, a pod outside the mesh; callers come from here, as from the router |
| `mto-api-gateways` | the rate limit service and its Redis (Valkey) |
| `istio-system` | the token floor and the default deny |

Token issuers `a` and `b` are trusted by the floor; the gateway trusts `a`
only. Issuer `c` is used for a key address that can't be reached. The keys are
made at run time in `hack/lab/.state/`, which git ignores; no key or token is
in the repo.

## What it checks

`lib/checks.py` (Istio and Envoy) and `lib/to_checks.py` (Template Operator),
each check with its baseline row or acceptance id. Each denial has a matching
allow. Some checks first remove a guard on purpose, as the red control: the
takeover without the admission policy, the outsider without STRICT mTLS, and
the attackers while the tenant's policies are missing. Rows marked `NOTE`
record a behaviour without judging it.

| File | What it is |
|---|---|
| `lab.sh` | `up`, `test`, `mto`, `chart`, `chart-test`, `chart-from`, `upgrade-test`, `ops-test`, `dump`, `down` |
| `mto.sh` | `lab.sh mto`: the Multi-Tenant Operator and the Template Operator it ships (story DX.3) |
| `lib/tokens.py` | the issuers' keys, their JWKS, RS256 tokens |
| `lib/client.py` | the HTTP client in `intruder` and `outsider` (from a ConfigMap) |
| `lib/ratelimit_filter.py` | the rate limit `EnvoyFilter` of design §3.3 |
| `manifests/` | the fixture, in the order it is applied |
| `to/` | the Templates and RBAC of the Template Operator checks |
| `router/` | the OpenShift router and its setup (story G.18) |
| `keycloak/`, `lib/keycloak.py` | the lab Keycloak and its realm (story G.27) |
