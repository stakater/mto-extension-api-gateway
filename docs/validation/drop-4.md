# Drop 4: how it was tested

Drop 4 adds two stories (`docs/roadmap.md`): G.18, the full entry point, and
G.27, stable issuer keys. This page shows what runs on the test cluster, how
each story was tested, and the results. The stories stay 📝 Draft until they
are approved.

## What drop 4 adds

- **G.18, the entry point (AC-ISO-2, AC-ISO-10, AC-ISO-13).** Version
  `1.2.0` of the templates. The platform gives a tenant a path prefix on a
  shared front-door host (`gateway.sharedHosts`), or an internal host on the
  cluster router's domain (`gateway.internalDomain`,
  `gateway.internalHosts`). On `1.2.0`, the tenant's gateway gets the
  listener `entry`, with no host name and a certificate from OpenShift's
  service CA. The extension makes one reencrypt `Route` per prefix and per
  internal host, to that gateway. So tenants share one host, split by path,
  and an API keeps its internal host when it moves to its tenant's gateway.
  A tenant below `1.2.0` with a grant gets no `Route`, and the status says
  why. A new admission policy, `mto-api-gateway-tenant-routes`, refuses a
  `Route` or an `Ingress` that takes one of these hosts, in any namespace.
  Versions `1.0.0` and `1.1.0` render the same objects as before, also
  with grants.
- **G.27, stable issuer keys (AC-AUTH-1).** No chart change. The runbook
  [issuer-keys.md](../issuer-keys.md) says how a Keycloak realm keeps its
  signing key across a realm import, and how to change the key by overlap.
  A lab Keycloak and a live check prove that neither refuses a token.

## The test cluster

![The kind lab cluster after drop 4: what runs where](../images/drop-4/cluster.png)

The lab is a one-node kind cluster with Istio 1.30.8 in ambient mode,
Template Operator v2 and the Multi-Tenant Operator (Basic edition, tenants
`team-y` and `team-z`). Drop 4 adds the OpenShift 4.18 router, from its
release image, and an upstream Keycloak 26.4.7. Objects new in drop 4 have a
red border. The cluster's setup is in
[test-cluster.md](../test-cluster.md) and
[hack/lab/README.md](../../hack/lab/README.md).

## How it was tested

1. **The router first, alone.** Before the chart changed, a spike ran the
   OpenShift 4.18 router on the lab with test backends. It measured the five
   facts that the design depends on
   ([gateway-baseline](../gateway-baseline.md), R1 to R5). For example, a
   path matches by segment, so `/orders` does not take `/ordersx`, and the
   router sends no TLS server name to the gateway.
1. **Offline, on every change.** `make verify` runs the markdown and link
   checks, the method checks, the unit tests, and 31 render checks.
   Render check 31 (`entry`) renders the chart with shared and internal
   hosts and checks every grant, every refusal and every `Route`. Then it
   breaks the chart on purpose, and each break must fail a check. For
   admission, `hack/vap-eval` runs 299 cases (52 of them for G.18) on the rendered policies with the Kubernetes API server's own CEL
   code. Every `1.0.0` object is compared with a frozen copy, and `1.1.0`
   with `1.0.0`. A tenant on `1.0.0` or `1.1.0` renders the same objects
   with grants as without.
1. **Review, round after round.** Each round had two separate reviewers:
   one looked for ways around the new admission policy and the `Route`s, the
   other for tests that can't fail and docs that claim too much. Every
   finding was fixed, with a case or a check that fails without the fix, or
   written down as a known limit. Then the next round started. There were
   four rounds. In round 4, neither reviewer found a new bug.
1. **On the lab, the new checks.** `hack/lab/lab.sh chart-test --only entry`
   runs G.18 through the real router. `chart-test --only keys` runs G.27: a
   caller calls an API every second through a tenant gateway, while the
   realm is imported again and its key is changed.
1. **On the lab, every older check.** `hack/lab/lab.sh chart-test` ran
   every lab check of drops 1 to 3 again on the drop 4 chart, with real
   tokens, through the real gateway. (It does not run the two checks
   above: they need the router and Keycloak.)

## Results

**Offline: `make verify` passes.**

![make verify: every check passes](../images/drop-4/d4-01-verify.png)

**Admission cases: the new policy refuses what it must and lets the rest
through.** The 52 G.18 cases:

![Admission cases for G.18, refused and allowed](../images/drop-4/d4-02-admission-cases.png)

**G.18 on the lab.** The platform gives `front.lab` to two tenants:
`/orders` to team-y and `/billing` to team-z. It also gives team-y the
internal host `orders-team-y.apps.lab`. Each tenant's `Route` is admitted by
the router. A call with a token reaches only its own tenant's gateway, and
`/ordersx` gets the router's own `503`. The router sends no TLS server name.
As `alice`, a tenant user, a `Route` or an `Ingress` for these hosts is
refused, and a `Route` for her own host is not. When team-y goes back to
`1.1.0`, its `Route`s go, its status line says why, and team-z still serves.
A platform admin can put an old `Route` back for a host during a move, as
[migration.md](../migration.md) describes. The check gave 38 results, and
none failed.

![G.18 on the kind lab](../images/drop-4/d4-03-entry-lab.png)

**G.27 on the lab.** While a caller sent one request a second, the realm was
deleted and imported again with its pinned key. Then a second key was
published, made the signing key, and the first key was removed. No call got
`401`. The control, a realm imported with Keycloak's own new keys, got `401`
until the gateway's next key reload. The control shows that the check can
fail.

One row failed in the last run: while key 2 was published, 1 call of 198 got
`503`, not `200`. The gateway said "upstream connect error or
disconnect/reset before headers. reset reason: connection termination". It
came 24 s after istiod read the new key set and pushed new configuration to
every gateway. In 4 runs, this happened in 2 runs, once each, always in this
phase. It is not a refused token. Its exact cause is not known yet: no pod
started or stopped at that time, and the waypoints do not carry the keys.

![G.27 on the kind lab](../images/drop-4/d4-04-keys-lab.png)

**Every older lab check, on the drop 4 chart.** The last full run gave 386
results and none failed. The first run, on the chart before the review
fixes, gave 6 failed rows. Two lab checks were wrong: one expected the
message of one policy where two refuse, and one scaled a waypoint to 0,
which drop 3's admission refuses. The other rows came from the slow lab, and
one is AC-RL-8, older than this drop. A second run, during the review, gave 3
failed rows: the lab's Multi-Tenant Operator webhooks were down for some
minutes, and one call of 137 got `503` during a version move. The picture
lists each row and what was done.

![Every older lab check](../images/drop-4/d4-05-full-run.png)

## What is not tested yet

- **OpenShift.** Every live check ran on kind, with the OpenShift router
  from its release image. The service CA, the `Route` API server and the
  OpenShift ingress operator are not on the lab: the lab's own CA makes the
  gateway's entry certificate, and the `Route` objects are a custom resource.
- **The admission policy for `Route`s on OpenShift.** On the lab, the API
  server checks `Route`s with the policy. On OpenShift, `Route`s are served
  by another API server, and before about version 4.21 it may not apply
  admission policies. Then only the `Ingress` part of the policy works
  ([test-cluster.md](../test-cluster.md#6-known-limits)).
- **A `Route` the router does not admit.** The request's status does not
  show it yet (story G.6).
- **The `503` after a key publish.** The cause of the one `503` above is
  open. A retry on a reset before headers, for calls that are safe to send
  again, may remove it; that is not built or tested.
- **The Red Hat build of Keycloak.** The lab runs upstream Keycloak. The
  realm format is the same, but the Red Hat build, its operator's realm
  import, and a Keycloak with several pods are not tested.
- **A wildcard passthrough `Route` on a dedicated IngressController.** Not
  in this drop; a new story, if G.0 shows the need.

The limits a platform team must know are in
[test-cluster.md §6](../test-cluster.md#6-known-limits).
