# Drop 3: how it was tested

Drop 3 adds three stories (`docs/roadmap.md`): G.8 admission, G.28
versions and G.7 lifecycle. This page shows what runs on the test cluster,
how each story was tested, and the results. The stories stay 📝 Draft until
they are approved.

## What drop 3 adds

- **G.8, admission (AC-ISO-6, AC-LIFE-6).** A tenant's gateway runs in a
  namespace of that tenant. Five new `ValidatingAdmissionPolicy`s stop the
  tenant's users, platform admins and a team's GitOps from changing the
  gateway or acting as it. They refuse gateway objects, a policy that
  reaches the gateway pods, a pod that runs as the gateway's identity, and
  a pod or Service that leaves the ambient mesh or the waypoint. They also
  refuse a shell in a gateway pod, and a token for the gateway's identity.
  Template Operator and the mesh's control plane still make the gateway.
  Only an admin who may change admission bindings may open a shell in a
  gateway pod.
- **G.28, versions (AC-OPS-4, AC-OPS-5, AC-OPS-6).** The release ships
  versions 1.0.0 and 1.1.0 side by side. Installing the release changes no
  tenant. A team moves to 1.1.0, and back, with its request's `version`. A
  preflight `Job` stops an install that would take away a version a
  request still names.
- **G.7, lifecycle (AC-LIFE-2, AC-LIFE-3, AC-LIFE-4, AC-LIFE-6).** An API
  deleted takes only its own objects. A hand edit is refused or reverted.
  A tenant deleted takes its gateway, its policy and its line in
  `mto-api-gateway-versions`, and nothing of other tenants.

## The test cluster

![The kind lab cluster after drop 3: what runs where](../images/drop-3/cluster.png)

The lab is a one-node kind cluster with Istio 1.30.8 in ambient mode,
Template Operator v2 and the Multi-Tenant Operator (Basic edition, tenants
`team-y` and `team-z`). Objects new in drop 3 have a red border. The
cluster's setup is in [test-cluster.md](../test-cluster.md).

## How it was tested

1. **Offline, on every change.** `make verify` runs the markdown and link
   checks, the method checks, the unit tests, and 30 render checks. The
   render checks render the chart and every template as Template Operator
   does. For admission, `hack/vap-eval` runs 247 cases (191 of them for
   G.8) from `hack/render-fixtures/admission-cases.yaml` on the rendered
   policies with the Kubernetes API server's own CEL code. Every expression
   must first compile with the CEL functions that a Kubernetes 1.30 API
   server, the oldest the chart supports, accepts in a new policy.
   The version checks compare every 1.0.0 object with a frozen copy, then
   move one tenant, and then every tenant, to 1.1.0. The preflight's query
   runs on crafted requests, and its script runs against a stub `kubectl`.
1. **Review, round after round.** Each round had two separate reviewers:
   one looked for ways around admission in the Istio and Kubernetes
   source, the other for tests that can't fail and docs that claim too
   much. Every finding was fixed, with a case or a check that fails without
   the fix, or written down as a known limit. Then the next round started.
   Rounds 4 to 12 each found at least one more way past the backend lock,
   for example a label, an annotation, an `Ingress`, a `VirtualService`
   host, a `Deployment` made before istiod, and a waypoint scaled to 0.
   Round 13 found no new bug; its two notes are now known limits.
1. **On the lab, an upgrade from drop 2.** The lab ran the drop 2 chart,
   then installed drop 3 over it, as a platform team would. The check for
   AC-OPS-4 saved team-y's objects before the install and compared them
   after.
1. **On the lab, every check.** `hack/lab/lab.sh chart-test` ran every lab
   check of drops 1 to 3, with real tokens, through the real gateway: once
   right after the upgrade, and once near the end. The G.8 checks ran again
   after the last admission change.

## Results

**Offline: `make verify` passes.**

![make verify: every check passes](../images/drop-3/d3-01-verify.png)

**Admission cases: each rule refuses what it must and lets the rest
through.** A part of the 247 cases:

![Admission cases, refused and allowed](../images/drop-3/d3-02-admission-cases.png)

**G.8 on the lab.** As `alice`, a tenant user with Istio and Gateway API
rights, each way the lab tries to change or act as the gateway is refused,
and her own work is not. As `dave`, the tenant's owner, a shell in a gateway pod is
refused. `namespace_allow` shows why a namespace-wide `ALLOW` is refused: it
lets a token for another API through the gateway.

![G.8 on the kind lab](../images/drop-3/d3-03-g8-lab.png)

**G.28 on the lab.** The install from drop 2 changed none of team-y's
objects. team-y moved to 1.1.0 and back while a caller sent one request a
second: no `5xx`, no `403`, and the gateway pods did not restart. An install
that drops 1.0.0 while team-y uses it is stopped by the preflight, which
names the tenant.

![G.28 on the kind lab](../images/drop-3/d3-04-g28-lab.png)

**G.7 on the lab.** An API deleted takes its route, rule and lock, and
nothing else. An admin's edit of the token check is refused or reverted.
Tenant `team-z` deleted takes its gateway and its child. The gateway request
deleted takes the gateway; put back, the API serves again.

![G.7 on the kind lab](../images/drop-3/d3-05-g7-lab.png)

**Every lab check.** The first full run gave 373 results and 7 failed rows.
One row is older than drop 3, four were faults in the lab checks, and one
is a stale Istio status. In one more row, 1 of 49 calls during the version
move got another answer than `200`; the check did not record which, so it
now names it, and the reruns had no such call. The checks were fixed. The
last full run gave 380 results, and none failed. It ran before the last
admission changes (wildcard `VirtualService` hosts with no dot, policies
that target a Service `mto-api-*`, the removal of an
`istio.io/ingress-use-waypoint` label, a `Deployment` named `mto-api-*`
made by hand, and the waypoint scaled to 0); the G.8 checks ran again
after them, with 68 results and no failure.

![Every lab check: the last full run, and what the first one found](../images/drop-3/d3-06-full-run.png)

The lab's Multi-Tenant Operator quota controller restarts often on this
lab, so a new pod can start minutes late. That made two checks slow, not
wrong. It is a fault of this lab's install, not of the extension.

## What is not tested yet

- **OpenShift.** Every live check ran on kind. The preflight's default
  image never ran: offline, a stub replaces `kubectl`. The OpenShift web
  console's restart and the OpenShift controllers are tested offline only,
  as admission cases.
- **A move to another Istio revision and back (AC-OPS-6).** The chart
  renders the revision label for each tenant, and the render checks test
  it. The lab has one Istio revision, so the move itself is not run.
- **Every API on 1.1.0, live.** The live checks run on 1.0.0. On 1.1.0 the
  render checks compare every object, and the live check calls one API.
- **Some single rules, live.** The lab runs at least one live case for
  each tenant policy. Other rules are tested offline only, for example
  `pods/attach`, the `PeerAuthentication` rule, a paused waypoint, an
  `istio.io/rev` change and wildcard `VirtualService` hosts.
- **The AC-RL-8 rollout.** In some runs, a few calls get `500` while the
  rate limit service rolls out in fail-closed mode. This is older than
  drop 3, and the default (fail open) is not affected.

The limits a platform team must know are in
[test-cluster.md §6](../test-cluster.md#6-known-limits), for example a
second Service that selects a locked backend's pods, and a stale
`Programmed` status after a slow gateway start.
