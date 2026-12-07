# Drop 5: how it was tested

Drop 5 adds one story (`docs/roadmap.md`): G.32, a chart for some tenants
that leaves the other tenants alone. This page shows what runs on the test
cluster, how the story was tested, and the results. The story stays 📝 Draft
until it is approved.

## What drop 5 adds

- **G.32, other teams' gateways on the same cluster (AC-ISO-15).** With
  `tenants.mode: list`, only the listed tenants get a tenant gateway. Before
  this story, the tenant admission policies checked every tenant namespace
  in both modes. So on a shared cluster, an install for one new tenant
  refused the objects of every other team: a `Gateway`, an `HTTPRoute`, an
  `EnvoyFilter`, a namespace-wide policy and a sidecar workload. It refused
  them to cluster admins and Argo CD too. Now, with `tenants.mode: list`:
    - the checks of what a team makes for its own gateways apply only in the
      listed tenants' namespaces;
    - what may act as a listed tenant's gateway stays refused in every
      tenant namespace:
        - the reserved names;
        - a workload that runs as a service account `mto-api-*`, or that
          has a gateway-name label `mto-api-*`;
        - a token for such an account, and a shell in a gateway pod;
    - a new policy, `mto-api-gateway-other-tenants`, refuses in the other
      tenants' namespaces what may reach a listed tenant's gateway. It
      refuses an Istio `Gateway` whose selector may match its pods, and a
      `VirtualService` bound to it. It refuses a `VirtualService`,
      `ServiceEntry` or route that sends the mesh's calls for its Service
      elsewhere. It refuses an Istio `Gateway`, `VirtualService` or
      `ServiceEntry` with istiod's own annotations `internal.istio.io/*`.
      It refuses a `ServiceEntry` exported by name to a listed tenant's
      namespace. It also refuses what istiod would make, for a team's own
      `Gateway`, with the names or the identity of a tenant gateway;
    - the `Route` policy refuses only the listed tenants' gateway hosts
      under `gateway.baseDomain`. The shared, internal and extra hosts the
      platform grants stay refused in every namespace.

  A new read-only script, `hack/test-cluster/tenant-precheck.sh`, lists what
  a tenant made that would act on its gateway. The platform runs it before
  it adds the tenant to the list, and again after, before the tenant has a
  gateway.

  With `tenants.mode: all`, the chart renders the same objects as before,
  except for two fixes that the review found:
    - istiod matches a selector against the labels of a proxy, and also
      against the cluster, node, region, zone and subzone that it adds. A
      team's `ALLOW` that selected pods only by these labels applied to its
      gateway. Admission now refuses it, in both modes.
    - istiod matches a `VirtualService`'s hosts in lower case. A team's
      `VirtualService` for the mesh with the gateway's Service in upper
      case passed admission. Admission now compares hosts in lower case,
      in both modes.

## The test cluster

![The kind lab cluster during the drop 5 check: what runs where](../images/drop-5/cluster.png)

The lab is a one-node kind cluster with Istio 1.30.8 in ambient mode,
Template Operator v2 and the Multi-Tenant Operator (Basic edition, tenants
`team-y` and `team-z`). For the drop 5 check, the release runs with
`tenants.mode: list` and only `team-y` listed. `team-z` is the other team:
it runs its own gateway in `team-z-dev`. The check acts as the cluster
admin, and as a service account with the lab's `lab-tenant-mesh-editor`
role, as a team's Argo CD would. At the end, the release goes back to the
lab values. The cluster's setup is in [test-cluster.md](../test-cluster.md)
and [hack/lab/README.md](../../hack/lab/README.md).

## How it was tested

1. **The problem first.** On the lab, with the chart before this story, a
   `Gateway` and an `HTTPRoute` in a namespace of another tenant were
   refused to the cluster admin. The lab check keeps this as its control: on
   the lab values (`tenants.mode: all`), `team-z`'s `Gateway` is refused.
1. **Offline, on every change.** `make verify` runs the markdown and link
   checks, the method checks, the unit tests, and 32 render checks. Render
   check 32 (`scope`) does these steps:
   - It renders the chart with `tenants.mode: list` five times: one tenant
     listed, two tenants listed, a wildcard extra host name, the cluster
     domain `corp.example.internal`, and the tenant label key
     `example.com/team`.
   - With that cluster domain, it checks that the short forms and the
     own-namespace exceptions follow the domain, in the chart and in
     `tenant-precheck.sh`.
   - `hack/vap-eval` runs 293 admission cases on these renders, with the
     Kubernetes API server's own CEL code.
   - In `scope-admission-cases.yaml`, some cases must let the object of a
     tenant that is not listed pass. The check also runs each of these
     cases on the chart with `tenants.mode: all`, where it must fail. So
     the cases show the change. Some cases must pass in both modes, and
     their names say so. They must pass on that chart too. The cases named
     "loses a finalizer" are left out.
   - With that tenant label key, it checks that the chart names only that
     key, and runs the cases of one tenant listed again.
   - It compares the namespace selector of each policy, and checks that
     each policy refuses when it can't run (`failurePolicy: Fail`).
   - It runs `tenant-precheck.sh` with a fake `oc` on 231 objects that
     it must list or leave out. It runs it again on a clean cluster, with
     an API that it can't read, and with another tenant label key.
   - It breaks the chart on purpose 178 times, and the script
     147 times. Each break of the chart must fail a case. Each break of
     the script must change what it lists, or its exit code.
   - With `tenants.mode: all`, the golden file changes in two lines: the
     two fixes above.
1. **Review, round after round.** Each round had two separate reviewers:
   - one looked for ways to act on a listed tenant's gateway from another
     tenant, and for objects of other teams that the chart still refuses;
   - the other looked for tests that can't fail, and for docs that claim
     too much.

   Every finding was fixed, with a case or a check that fails without the
   fix, or written down as a known limit. Then the next round started.
   There were 21 rounds. No round was fully clean. In rounds 19 to 21,
   the first reviewer found no new bug in the policies. Round 21 found a
   test gap: no case had a team's own name with `mto-api-` in the middle,
   such as `team-b-mto-api`. It also found that the team can make objects
   between the precheck and the `helm upgrade`. Both are fixed. The
   review stopped after round 21 by choice, not because a round was
   clean.
1. **On the lab, the new check.** `hack/lab/lab.sh chart-test --only scope`
   runs AC-ISO-15 on the live cluster.
1. **On the lab, every older check.** `hack/lab/lab.sh chart-test` ran
   the lab checks of drops 1 to 4 again on the drop 5 chart, with real
   tokens, through the real gateway. It does not run the checks `scale`,
   `entry` and `keys`: they run only when named. The drop 5 chart changes
   the rule on `Route` hosts, so `chart-test --only entry` ran again too.
   `keys` tests the Keycloak realm, and `scale` times many API requests.
   Drop 5 changes neither, so they did not run again.

## Results

**Offline: `make verify` passes.**

![make verify: every check passes](../images/drop-5/d5-01-verify.png)

**Admission cases: other teams keep their objects, and what may reach a
listed tenant's gateway stays refused.** The 293 G.32 cases, run with the
Kubernetes API server's own CEL code:

![Admission cases for G.32, refused and allowed](../images/drop-5/d5-02-admission-cases.png)

**G.32 on the lab.** The check acts as `team-z`'s GitOps service account
and as the cluster admin:

- With the lab values (`tenants.mode: all`), a `Gateway` in `team-z-dev` is
  refused to both. This is the problem of the story.
- With `tenants.mode: list` and only `team-y` listed, both make in
  `team-z-dev` a `Gateway`, an `HTTPRoute`, an `EnvoyFilter`, an Istio
  `Gateway` with a `VirtualService`, namespace-wide policies, a sidecar
  workload, a waypoint label and an `Ingress`. The same objects in
  `team-y-gw` stay refused.
- `team-z` runs its own gateway, route, filter and backend. A call through
  its gateway gets `200`. Then `team-z` changes its route and deletes its
  filter, and the next calls show the change.
- In `team-z-dev`, a `Gateway` `mto-api` of class `istio` is refused at
  once: istiod would name its objects `mto-api-istio`, and could not make
  them. The waypoint `mto-api` and the east-west gateway `mto-api` keep
  their name, so they are accepted.
- In `team-z-dev`, what may reach `team-y`'s gateway stays refused:
    - its names and identity;
    - an Istio `Gateway` that selects its pods;
    - a `VirtualService` for the mesh that names its Service, or one over
      every Service;
    - a route with its Service as parent;
    - istiod's internal annotations;
    - a `ServiceEntry` over every Service, also when it is exported only to
      its own namespace;
    - a `ServiceEntry` for a backend's name with `team-y-dev`'s search
      domain, or for a short name of `team-y`'s Services (for example
      `orders.team-y-api`), also in upper case;
    - a `ServiceEntry` for the name of a pod of a headless Service in
      `team-y-api`;
    - a `ServiceEntry` for an external host, exported by name to
      `team-y-gw`.
- `team-y`'s API answers as before: `200` with a valid token, and `403`
  with no token or with a token for another API.
- An Istio `Gateway` in `default`, a namespace of no tenant, is accepted,
  and istiod adds it to `team-y`'s gateway pod. This is a known limit, and
  the check shows it.
- At the end, the release goes back to the lab values.

The last run gave 105 results, and none failed. After that run, the
chart's rules did not change: only its comments did.

![G.32 on the kind lab](../images/drop-5/d5-03-scope-lab.png)

**The precheck script on the lab.** It lists what `team-z` made that would
act on its gateway once `team-z` is listed, and nothing of its backend:

![tenant-precheck.sh for team-z on the lab](../images/drop-5/d5-04-precheck.png)

**Every older lab check, on the drop 5 chart.** The last full run gave 381
results, and 2 failed:

- `versions` timed out while the lab was overloaded. It passed in the
  rerun.
- AC-RL-8: while the rate limit service rolls out, 2 calls of 900 got
  `500`. In the rerun, 1 call got `500`. This check is older than this
  drop. It passed in the two runs before, and the rate limit parts did not
  change in drop 5.

Two earlier runs failed for lab reasons:

- One run gave 2 failed rows: a waypoint that did not come back with 3
  ready pods in time.
- One run gave 14 failed rows after the lab's Multi-Tenant Operator lost
  its leader election and waypoint pods could not start. A rerun of those
  checks gave 68 results, and none failed.

During the rerun, Docker stopped on the lab host. The release stayed in
`pending-upgrade`, and some policies stayed in list mode. The lab was put
back to the lab values before the next run.

The review rounds after the full run changed three things:

- `mto-api-gateway-other-tenants`, which the chart renders only with
  `tenants.mode: list`. The `scope` check above ran on the chart as it is
  now.
- In `mto-api-gateway-tenant-kinds`, the lower-case compare of the two
  fixes above. A rerun of the `tenant_admission` check on the chart as it
  is now gave 57 results, and none failed.
- In `mto-api-gateway-tenant-workloads`, the message for a gateway-name
  label in a tenant that is not listed. The chart renders it only with
  `tenants.mode: list`.

With the lab values, the chart renders the same objects as drop 4, except
for the two fixes above. The label-key fix was on the lab before the full
run. So the full run holds for the chart as it is now.

The `entry` check (G.18, through the real router) ran on the chart as it
is now. It gave 38 results, and none failed.

![Every older lab check](../images/drop-5/d5-05-full-run.png)

## What is not tested yet

- **OpenShift.** Every live check ran on kind. On OpenShift, `Route`s are
  served by another API server, which may not apply admission policies
  before about version 4.21 (drop 4).
- **An Istio `Gateway` in a namespace of no tenant.** istiod adds it to
  every gateway pod its selector matches. Admission does not check such a
  namespace. It is a known limit, measured on the lab
  ([test-cluster.md](../test-cluster.md#6-known-limits)).
- **The backend lock against other tenants' sidecars.** The backend lock of
  a listed tenant does not stop the other tenants' pods with a sidecar. It
  does not stop their own ingress gateways with a `VirtualService` either.
  In the same way, it does not stop a pod outside the mesh. This is the
  price of the design (ADR-0008), not a gap in the tests.
- **A `WorkloadEntry` with the IP address of a gateway pod.** Found in
  review round 5, in the Istio source, and older than drop 5: admission
  can't know pod IP addresses. Not measured on the lab. The precheck script
  lists such a `WorkloadEntry`; story G.23 decides on the kind.
- **A namespace moved between tenants.** Admission does not check what
  the namespace holds. So the extension does not support a move into or
  out of a tenant that the chart serves (a listed tenant, or any tenant
  with `tenants.mode: all`). [test-cluster.md](../test-cluster.md#6-known-limits)
  says how to make a new namespace instead.
- **What istiod does with a `VirtualService` exported only to its own
  namespace.** Admission lets such a `VirtualService` of another tenant
  pass with any host (`exportTo` `.` or its name, or `~` for none). We
  read in the Istio 1.30.8 source that istiod then gives it to no sidecar
  or gateway of another namespace. The lab checks only that admission
  accepts it. A `ServiceEntry` gets no such exemption: review round 8
  found in the source that ztunnel takes every `ServiceEntry`, whatever
  its `exportTo`.
- **A `ServiceEntry` with the IP address of a `Service` or a pod.** Found
  in review round 8, in the ztunnel source, and older than drop 5:
  admission can't know these IP addresses. Not measured on the lab. The
  precheck script lists such a `ServiceEntry`.
- **What ztunnel answers for a short name.** We read this in the ztunnel
  1.30.8 source in review rounds 9 to 11. The lab checks only that
  admission refuses such a `ServiceEntry` host:
    - ztunnel tries the name a pod typed with the search domain taken off
      (`<service>.<namespace>`, and with `.svc`) before the full name.
    - For a name it does not serve itself, it tries such names of any
      length, and each name the resolver asks with a search domain added.
      Such names are a pod of a headless Service, an `ExternalName`
      Service, and a pod's DNS name.
    - Admission refuses a `ServiceEntry` host with a dot whose last label
      may be a listed tenant's namespace, but for its own namespace. It
      refuses every host under `cluster.local`, but for its own
      namespace's Services.
    - Admission does not know the namespaces of a listed tenant. So it
      protects only the namespaces named after the tenant (`<tenant>` or
      `<tenant>-*`). The precheck script reads the tenant's real
      namespaces.
    - Admission can't tell `<pod>.<service>` or a name of one label from
      an external host. The precheck script lists these for the tenant's
      headless and `ExternalName` Services.
- **A `ServiceEntry` exported by name to a tenant's namespace.** Found in
  review round 12, in the Istio 1.30.8 source. istiod puts it in one list
  with that namespace's own `ServiceEntry` objects, oldest first, and the
  oldest one takes the host there. So an older one could take an API's
  external host from the tenant gateway. Not measured on the lab: the lab
  checks only that admission refuses it. A listed tenant can still do
  this, and with `tenants.mode: all` any tenant can (G.23). The precheck
  script lists such a `ServiceEntry`. Story G.33, in the backlog, makes the
  gateway check the name in the backend's certificate, so that such a
  `ServiceEntry` can't take the calls.
- **A tenant removed from the list.** The guide says to delete the
  tenant's gateway request first. This order is not tested on the lab.
- **A check that runs by itself when a tenant is added to the list.** The
  precheck script runs by hand. The team can still make objects between
  the first run and the `helm upgrade`. So the guide runs the script again
  after the upgrade, before the tenant has a gateway (round 21). This
  order is not tested on the lab.

The limits a platform team must know are in
[test-cluster.md §6](../test-cluster.md#6-known-limits).
