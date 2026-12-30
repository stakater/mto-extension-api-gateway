# G.38 — The acceptance suite runs on OpenShift

Story: `docs/roadmap.md` G.38 (status must be 👍 Approved before this
doc is implemented). Acceptance: AC-AUTH-1, AC-AUTH-2 (in part), AC-AUTH-3,
AC-AUTH-4, AC-RL-1, AC-ISO-2, AC-ISO-5, AC-ISO-6, AC-OPS-5, and in part
AC-LIFE-2, AC-LIFE-6, AC-LIFE-7, AC-KNOB-1. AC-ISO-3 and AC-LIFE-1 are not
proven here (see "Cases").

## Why (one paragraph)

Only the kind lab tests the extension today. What only OpenShift has is not
tested: the router and its passthrough `Route`s, Service Mesh 3 from its
operator, the Multi-Tenant Operator from OperatorHub with the tenant owner's
generated group, and security context constraints. The public tutorial
(post 13 of the blog series, "Hands-on: an API gateway for each tenant on
OpenShift Service Mesh") ran on an OpenShift 4.21 cluster on 2026-12-21, by
hand. `hack/test-cluster/smoke-test.sh` reads objects and makes a few calls,
prints PASS and FAIL lines, and runs only when a person runs it. This story
turns the tutorial's flow into a bats suite that a workflow runs nightly, on
a release tag and on demand, and keeps the report.

## Governing constraints

- Method invariant 1, red first: the suite adds no chart change. Its "red"
  is a deliberate break (a wrong expected status in a local run) that turns
  the right case red, shown in the pull request.
- CLAUDE.md "Public repository": no customer name, host, cluster, realm or
  token in any file. Tenant names, namespaces, hosts and Keycloak details
  come from environment variables, with the tutorial's values as defaults
  (`team-a`, `team-b`, `orders`, realm `apis`). The base domain is read from
  the cluster (`ingresses.config.openshift.io/cluster`), as the tutorial
  does, so no file names a cluster domain.
- Acceptance rules (`acceptance.md`): call as the caller, with a real token,
  through the real OpenShift `Route`, never a port-forward to a gateway pod;
  a denial counts only with its status code and a matching allow by a caller
  who should pass. The suite reaches the router through
  `oc port-forward svc/router-internal-default` in `openshift-ingress`
  (the tutorial's troubleshooting step, for a router whose wildcard DNS
  covers one level only), or through DNS (`ROUTER=dns`). Both pass the
  router and the passthrough `Route`.
- DX.5: every image the suite runs passes `hack/check_images.py`. The only
  one is the curl pod of the backend lock case: the approved
  `registry.access.redhat.com/ubi9/ubi-minimal` by digest, the image the
  smoke test used.
- DX.4 (pull request #25, not merged) counts an acceptance id named in
  `test/openshift/*.bats` as tested. So each test names its ids in a
  comment, and a skipped case names no id it does not prove.
- Tokens and secrets: read into shell variables only, as the tutorial does.
  A token reaches `curl` on its standard input (`-H @-`), never on a
  command line or in a file. No test prints one.
- The shared test cluster (rules for this story's runs): the suite uses
  only the tenants it is given, and changes no tenant, chart value,
  subscription or cluster-wide object. It makes its own objects, each named
  with one run prefix (`RUN_ID`, default `ocp-<6 hex digits>`) and labelled
  `test-run=<RUN_ID>`, waits for conditions, and deletes them all at the
  end, also when a case fails.

## Design

### Precondition

The tutorial ran through step 10 on the cluster: the extension is installed,
the tenants have their namespaces, `team-a`'s gateway request is `ok`, the
API `orders` and its echo backend run, and Keycloak's realm has the callers
`shop` (`api.team-a.orders.silver`) and `bare` (no API role). The suite does
not install anything. It checks the precondition in `setup_suite` and stops
with the reason when it does not hold.

### Files

| File | What |
|---|---|
| `test/openshift/setup_suite.bash` | Reads the settings, checks the tools and the login, writes the CA to a temporary file, starts the port-forward to the router, writes `versions.md`, and exports the run prefix. `teardown_suite` deletes every object with the run's label, waits until it and what it rendered are gone, lists them in `cleanup.txt`, and stops the port-forward. |
| `test/openshift/helpers.bash` | Shared helpers: `oc_as` (act as a tenant owner, with the group the Multi-Tenant Operator generates), `token` (client credentials grant, into a variable), `http` (one call through the router), `expect_code` (call until the wanted status, waiting out a used-up rate limit window), `wait_for` (poll a command until it holds or a timeout), `refused` (a server dry run that admission must refuse with a given text). |
| `test/openshift/01-platform.bats` | The parent and the Templates are ready, both tenants' gateways are `ok` and `Programmed` on ClusterIP Services, their pods run under `restricted-v2`, the router admits every `mto-api-*` `Route`, and no other `Route` holds their hosts or an automatic internal host. |
| `test/openshift/02-tokens.bats` | Steps 6 and 7 of the tutorial on `orders`: the token checks and the forged headers. |
| `test/openshift/03-requests.bats` | Steps 4 and 5 as the tenant owner: a gateway request (server dry run), and a new `api` request, called through the router, then deleted. |
| `test/openshift/04-isolation.bats` | Steps 8 and 10: the backend lock, the other tenant's API on this tenant's host, the hand-written route, and the smoke test's admission probes. |
| `test/openshift/05-ratelimit.bats` | Step 7's rate limit. |
| `test/openshift/06-versions.bats` | Step 9: versions. |
| `test/openshift/README.md` | How to run it, the variables, and what each case needs. |
| `Makefile` | Target `openshift`: runs the suite with bats at a pinned version, writes the TAP output and a JUnit report to `OPENSHIFT_REPORT` (default `test/openshift/.report`, ignored by git). |
| `.github/workflows/openshift.yaml` | The workflow (below). |
| `hack/test-cluster/smoke-test.sh` | Deleted: the suite replaces it. |
| `hack/check_images.py` | Skips the generated `test/openshift/.report/`, as it skips `hack/lab/.state/`; a unit test pins it. `make lint` skips it too. |

Docs: `docs/test-cluster.md` section 5 runs the suite instead of the smoke
test; `CLAUDE.md` names the suite; `docs/test-images.md` names
`test/openshift/`; `docs/method.md` names the nightly run in the live
validation row; `docs/roadmap.md` gets the "Planning:" line, and the story
stays 📝 Draft.

### bats (decision)

bats-core 1.13.0 from npm (`npx --yes bats@1.13.0`), pinned in the
`Makefile` as `BATS_VERSION`, the way `make lint` pins markdownlint. It runs
the same on a laptop and in CI, needs only Node, which `make lint` already
needs, and no Homebrew. `setup_suite` and `teardown_suite` need bats 1.5 or
later.

### Settings

Every value has the tutorial's default and an environment variable:
`TENANT`, `NS`, `OWNER` (team-a, team-a-dev, anna), `OTHER_TENANT`,
`OTHER_NS`, `OTHER_OWNER` (team-b, team-b-dev, ben), `OWNER_GROUP`,
`OTHER_OWNER_GROUP` (found on the cluster, as the tutorial finds them),
`PLATFORM_NS` (mto-api-gateways), `GATEWAY_REQUEST`,
`OTHER_GATEWAY_REQUEST` (api-gateway), `API`, `OPEN_PATH` (orders,
/healthz), `APPS_DOMAIN` (read from the cluster), `BASE_DOMAIN` (`apis.`
and the apps domain), `KEYCLOAK_URL` (`https://keycloak.<apps domain>/realms/apis`),
`KEYCLOAK_NS`, `CALLERS_SECRET`, `CALLER`, `BARE_CALLER` (keycloak,
api-callers, shop, bare), `CA_SECRET`, `CA_NS` (tutorial-ca, cert-manager),
`RL_LIMIT` (10, the tier `silver` per minute), `ROUTER` (port-forward),
`ROUTER_SERVICE` (openshift-ingress/router-internal-default),
`CURL_IMAGE`, `MOVE_TO` (empty), `RUN_ID`. The API's URL, host, path and
backend come from its status ConfigMap, `api.<API>`.

### Cases

Each case waits for a condition (a status, a code, a pod's annotation),
never a fixed time. A case that can't run calls `skip` with the reason.

| File | Case | Ids | On the shared cluster |
|---|---|---|---|
| 01 | The parent, the Templates of each tenant's version, none stuck in deletion | — | runs |
| 01 | Each tenant's gateway request is `ok`, its Gateway `Programmed`, its Service ClusterIP, its pods labelled and under `restricted-v2` | — | runs |
| 01 | The router admits each extension `Route`; no other `Route` holds its host or an automatic internal host | — | runs |
| 02 | No token, a token in the query string only: 403; `shop`: 200 | AC-AUTH-1 | runs |
| 02 | Not a token, and `shop`'s claims signed by another key: 401; `shop`: 200 | AC-AUTH-2 (in part) | runs |
| 02 | `bare`: 403; `shop`: 200 | AC-AUTH-3 | runs |
| 02 | Forged `x-sub`, `x_sub`, `x-roles` never reach the backend; the gateway sets them from the token | AC-AUTH-4 | runs |
| 02 | The team's correlation ID: set when the caller sends none, kept when it sends one | AC-KNOB-1 (in part) | runs when the team turned it on |
| 03 | The owner may make a gateway request (server dry run); the other tenant's owner may not | — | runs |
| 03 | The owner publishes an API: status `ok`, route accepted, the router admits its `Route` | AC-ISO-6 | runs |
| 03 | Through the router, the new host reaches the gateway; `shop` is refused there and served on `orders` | AC-AUTH-3 | runs |
| 03 | Deleting the API removes its route, rule and `Route`; `orders` still serves | AC-LIFE-2 (in part) | runs |
| 04 | A pod of the other tenant, in the mesh, calls the backend: 403 from the waypoint; the open path answers; `shop` through the gateway: 200 | AC-ISO-5 | runs |
| 04 | The other tenant's API on this tenant's host is refused, with the reason; `orders` still serves | AC-ISO-2 | runs |
| 04 | A hand-written route and a `valueFrom` parameter are refused | AC-ISO-6 | runs |
| 04 | A reserved name, the extension's label, and removing the request's finalizer are refused | AC-LIFE-7, AC-LIFE-6 (in part) | runs |
| 04 | A caller of another tenant's API is refused | — | skip: the tutorial's realm has no caller with a role for another tenant's API (the scenario's `bank`) |
| 05 | `shop` calls in one window: the tier's limit of 200s, then 429s | AC-RL-1 | runs |
| 06 | A version the platform does not allow, and no version, are refused; `mto-api-gateway-versions` lists each tenant's version | AC-OPS-5 | runs |
| 06 | The gateway moves to `MOVE_TO` and back with no pod restart, and a client sees no 5xx and no 403 | AC-OPS-5 | skip unless `MOVE_TO` is set: it changes the tenant's gateway request, which the run does not own |

The two gateway cases name no id: AC-LIFE-1 (a new tenant's first
request gets its gateway) needs a real request, which the shared cluster's
rules leave out. DX.4 lists AC-LIFE-1 as untested; a case "in part" would
take it off that list.

The story's id list says AC-ISO-3 for the case "the other tenant's API on
this tenant's host". That case is AC-ISO-2 (a host outside the tenant's
host names is never served). AC-ISO-3 (a caller with a role for another
tenant's API) needs a second caller in the realm. The skipped case names no
id, so DX.4 keeps AC-ISO-3's exemption row.

Two Done items do not run on a shared cluster, by the rules above:

- **A gateway request, made for real.** The tenant has its gateway request
  already, and a second one in the same tenant risks the tutorial's
  gateway (AC-LIFE-5). The owner's right to make one is proven with a
  server dry run, and the tutorial's request is checked.
- **The version move.** With `MOVE_TO=<version>`, the case moves the
  tenant's gateway request to that version while a client calls `orders`
  once a second, checks that no gateway pod restarted and that the other
  tenant did not move, moves it back, and restores the request in
  `teardown_file` also on a failure. Run it only on a cluster where the
  suite may change that request.

### The rate limit

`shop` may make 10 calls a minute on `orders`, and the cases before the rate
limit case use some of them. `expect_code` calls again while it gets 429,
until the window turns, for up to 70 seconds; any other wrong status fails
at once. The rate limit case waits until the gateway's own clock (its
`date` header, read from a call without a token, which the limit does not
count) is in the first seconds of a minute, then makes `RL_LIMIT + 5` calls
one after the other, and expects exactly `RL_LIMIT` 200s, then 429s.

### The workflow (decision)

`.github/workflows/openshift.yaml`: on `schedule` (nightly, 02:30 UTC), on
`push` of a tag `v*`, and on `workflow_dispatch`. One job, one run at a
time (`concurrency: openshift`, not cancelled), so two runs never share the
cluster. It needs the repository secret **`OPENSHIFT_TEST_KUBECONFIG`**: a
kubeconfig of a cluster admin of the test cluster. It does not exist yet. A
repository admin of `stakater/mto-extension-api-gateway` adds it (Settings,
Secrets and variables, Actions), with the test cluster's owner. When the
secret is missing, the job writes that in its summary and ends green, with
no other step. Else it installs `kubectl` at a pinned version, runs
`make openshift`, writes the versions and the failed cases to the summary,
and uploads the report (TAP, JUnit, `versions.md`, `cleanup.txt`) as an
artifact, also on a failure.

What is NOT changing: the chart, its values, the render tests, the lab,
`hack/test-cluster/tenant-precheck.sh`, and the example values in
`hack/test-cluster/`.

## Tests (red first)

- Red: one local run with a deliberately wrong expected status (for
  example `bare` expected 200) turns that case, and only it, red; the TAP
  line is in the pull request. Then the change is dropped.
- Green: the full suite on the OpenShift test cluster, the TAP summary in
  the pull request, every skip with its reason.
- Cleanup: after the last run, no object with the label `test-run` and
  nothing the run's requests rendered (their ConfigMaps, `HTTPRoute`s,
  rules and `Route`s) is on the cluster; `cleanup.txt` lists what the run
  made.
- `make verify` green: `check_images.py` passes with the curl pod's image
  in `test/openshift/`.

## Out of scope

- Installing the platform (operators, mesh, Keycloak, the chart, the
  tenants) from the suite: the tutorial does it once per cluster.
- A second caller in the realm for AC-ISO-3, an expired token and a token
  for another audience (AC-AUTH-2): each needs a realm change.
- Shared and internal hosts, backends outside the cluster, claim headers
  and caller headers off: the tutorial leaves them out. The kind lab covers
  them.
- The smoke test's object checks that a call or an admission case already
  proves (the token check, the filters and the root policies exist, the
  admission policies and their bindings exist, the rate limit service
  runs, the backend lock's policy and its waypoint), and its checks of the
  team settings the tutorial does not set (claim headers, caller headers
  off, the access log's `Telemetry`) and of backends outside the cluster.
- Adding the kubeconfig secret: a repository admin does it.

## Done means

The roadmap Done line, plus: `make verify` green; the full suite green on
the OpenShift test cluster with the TAP summary in the pull request; the red
proof; the cleanup proof; `docs/test-cluster.md`, `test/openshift/README.md`,
`docs/test-images.md`, `docs/method.md` and `CLAUDE.md` updated. No chart
change, so no golden and no version bump. The story stays 📝 Draft until a
human approves it; the version move and a real gateway request need a run
on a cluster where the suite may change the tenant's gateway request.

## Follow-up: other platform setups, and the idle case of G.41

### Why

A run of the suite on a second OpenShift cluster, with another platform
setup, failed in cases where the extension worked as designed. The suite
assumed the tutorial's setup: two served tenants, a caller with no API
role, passthrough `Route`s, caller headers on, the rate limit on, the
API's own role names, an echo backend that reports each header as one
string under its lower-case name, and the callers' client secrets in a
Secret on the cluster. The same run showed that the suite has no case for
the `503` of G.41 (AC-OPS-10), so on OpenShift Service Mesh nothing proves
that version `1.5.0` closes the race.

### What changes

No chart change. Each setting is optional, and its default keeps the
tutorial's behaviour.

| Setting or case | Change |
|---|---|
| `OTHER_TENANT=` (empty) | One served tenant. The loops over the tenants' namespaces take `NS` only, and `setup_suite` looks for no second owner group. AC-ISO-5, AC-ISO-2 and the other owner's half of the gateway request case skip with the reason. The tenant's own owner writes AC-ISO-6's hand-written route, in its own namespace. AC-OPS-5 checks the listed version of this tenant only. |
| `BARE_CALLER=` (empty) | The realm has no caller without an API role: AC-AUTH-3 skips. |
| `callerHeaders: off` on the gateway request | AC-AUTH-4 skips: the backend gets no `x-sub` and no `x-roles` by design. The kind lab checks that setting (G.34). |
| The rate limit off for the API | AC-RL-1 skips, with the API's `rateLimit` status. |
| `LEGACY_ROLE` | A migrated API (ADR-0006): the caller's token may hold `<LEGACY_ROLE>-<tier>` in place of `api.<tenant>.<api>.<tier>`. |
| The echo backend | `echoed` matches a header name in any case, and takes the first value of a list (go-httpbin). The forged-header check reads list values too. |
| `CALLER_SECRETS_DIR` | The client secret of each caller comes from the file `<dir>/<client>`, not from the Secret `CALLERS_SECRET`. |
| `PASSTHROUGH_ROUTES=false` | The chart's `entryPoint.passthroughRoutes` is off. The new API of `03-requests.bats` has the host `-` and answers on its automatic internal host, `<api>-<namespace>.<INTERNAL_DOMAIN>` (default: the apps domain). `CA_FILE` must trust the router's certificate for that domain. |
| An empty token | `token` fails at once with `no token for <client> from <realm>`, so a case never fails later with a misleading `403`. |
| `07-idle.bats` (new) | AC-OPS-10, below. |

### The idle case (AC-OPS-10, G.41)

The case skips, with the version, when the tenant's gateway request is on a
version before `1.5.0`. On `1.5.0` or later:

1. The gateway's `DestinationRule` for the API's backend Service (the
   managed label, and the annotation `api-gateway.stakater.com/service:
   <namespace>/<service>`) has the idle timeout `BACKEND_IDLE_TIMEOUT`
   (default `4s`, the chart's `gateway.backendIdleTimeout`).
1. Each running gateway pod's Envoy has that idle timeout on the backend's
   cluster. The case reads it from the pod's `config_dump` with `oc exec`
   and `pilot-agent request`, which changes nothing.
1. With the rate limit on, the case waits for a new rate limit window, as
   AC-RL-1 does. The cases before use up the caller's window, and the
   calls below take about 55 s.
1. One TLS connection goes through the router, the same way as every other
   call. It sends a GET to the API, then one more GET after each pause in
   `IDLE_PAUSES` (default 4.9 to 7 s, around the 5 s after which go-httpbin
   and many other servers close an idle connection). The token goes to
   `openssl s_client` on its standard input. `CA_FILE` checks the
   certificate.
1. The case passes when every call gets an answer, each answer is `200` or
   `429`, and at least 6 are `200`. A `429` is the rate limit's answer,
   given before the backend, so it says nothing about the backend
   connection. The 6 make sure that the case can't pass on `429`s.

The run on the shared test cluster skips the case: its tenants are on
`1.4.0`, and the run must not move them.

### Review fixes

A review of the merged follow-up found six faults, fixed with no chart
change. The idle case checks first that `openssl s_client` knows
`-verify_hostname` (macOS's LibreSSL does not), and reports openssl's
error lines. It counts a status line that follows a body with no final
newline. It wants `200` from 6 calls, or from all calls when there are
fewer. It fails at once with no pause, or with the rate limit on and
`RL_LIMIT` below that number: only the first `RL_LIMIT` calls reach the
backend, so the longer pauses would not be tested. With `OTHER_TENANT=`,
AC-OPS-5 reads no other tenant. `OTHER_NS` and `OTHER_OWNER` take their
defaults when they are empty. A case skips only on a value that says so:
AC-RL-1 and the idle case's rate window on `off`, and an empty version
fails the idle case. No cluster run: each fix has a proof in the pull
request.

### Tests

- `make verify` green.
- One run on the OpenShift test cluster with two tenants: every case
  passes or skips with its reason, and the idle case skips on `1.4.0`.
- On the same cluster, the new connection helper and the `config_dump`
  read run once on `1.4.0` from a scratch file outside the repository: the
  helper gets one answer per call, and the backend's cluster has no idle
  timeout.
- The one-tenant setup, the settings above, and the idle case on `1.5.0`
  are not run on a cluster in this change. Their first run is on a cluster
  with that setup.

## Follow-up: a backend outside the cluster (AC-EXT-1, G.16)

### Why

A customer asked for proof that an API with a backend outside the cluster
works through the tenant gateway on OpenShift. Only the kind lab tests it
today (`check_external` in `hack/lab/lib/chart_checks.py`); "Out of scope"
above left it to the lab. On OpenShift, more can go wrong: the gateway
resolves the host with the cluster's DNS, calls it through the router, and
reads the CA from a Secret with Service Mesh 3's own istiod.

### What changes

No chart change. A new file, `test/openshift/08-external.bats`.

- **The external host.** By default, the file makes its own: a namespace
  `<RUN_ID>-ext` with no mesh label, the pinned go-httpbin (`ECHO_IMAGE`,
  the lab's image), its Service, and an edge `Route` with the router's
  default certificate. The gateway reaches it as it reaches a host outside
  the cluster: by DNS, through the router, over TLS. The CA in `tlsSecret`
  comes from the cluster: the router's chain in
  `openshift-config-managed/default-ingress-cert` and the cluster's trusted
  roots in `trusted-ca-bundle` (a public chain ends below its root).
  `EXTERNAL_HOST`, `EXTERNAL_PORT` (default `443`) and `EXTERNAL_CA_FILE`
  point the file at a real outside host instead, which must echo a request
  at `/anything` as httpbin does.
- **The API.** The tenant's owner makes a Secret `<RUN_ID>-ext-ca` with
  `ca.crt` in the gateway's namespace and an `api` instance `EXT_API`
  (default `partner`, the acceptance name) with `externalHost`, `port`,
  `tls: SIMPLE`, `tlsSecret`, the path `/v1` and the rewrite
  `/anything/<EXT_API>`.
- **The caller.** `EXT_CALLER` (default `CALLER`) must hold
  `api.<tenant>.<EXT_API>`. The name is fixed, so a realm can give a caller
  that role. The tutorial's realm has no such caller, and this change does
  not change the realm, so the cases that need it skip with the reason.
- `route_admitted` moves from `03-requests.bats` to `helpers.bash`.
- `teardown_suite` also deletes the run's labelled Secrets and namespaces,
  and `cleanup.txt` lists them.
- **Review fixes.** Before it makes anything, the file stops when the
  tenant has an `api` request named `EXT_API`, or when an `api` request
  names `EXTERNAL_HOST`: the parent refuses every API of a tenant that
  names one external host with other TLS settings. The first case waits
  for the gateway's `ALLOW` for the request, with the role, and gives the
  cleanup the gateway's objects only when the API is `ok`. The deletion
  case checks that `ALLOW` before it deletes. The `403` case calls no other
  API. A token without the role skips a case only when `EXT_CALLER` is
  not set. AC-EXT-1 is covered in part: not the rate limit, not `MUTUAL`.
- **Second review.** The wrong CA call gets a new path each run, and with no access log line it must get the `503` 5 more times; a token without the role fails a case when `EXT_CALLER` is set, also to `CALLER`; the cleanup waits for the API's `Route` by name.

### Cases

| Case | Ids | Without a caller with the role |
|---|---|---|
| The owner publishes the API: status `ok`, `backend` lists it as external; the `ServiceEntry` and the `DestinationRule` (`SIMPLE`, the SNI, the Secret) only for the gateway's namespace; the `ExternalName` Service; the route accepted and resolved; the router admits its `Route`; the gateway's `ALLOW` for the request names the role | AC-EXT-1 | runs |
| `EXT_CALLER` gets `200` from the host, which saw its own name in `Host`, the rewritten path, `x-sub` and `x-roles`, and no `Authorization` | AC-EXT-1 | skips |
| A token without the API's role (`CALLER`, else `BARE_CALLER`) gets the gateway's `403`, from the `ALLOW` that the first case found; `EXT_CALLER` gets `200` | AC-EXT-1 | the `403` runs, the `200` skips |
| A wrong CA in the Secret: the gateway's `503` (`upstream connect error`), its access log shows `CERTIFICATE_VERIFY_FAILED` for the call (with no access log, the `503` 5 more times, and the case says so), and the host logs no request; the right CA again: `200` | AC-EXT-1 | skips |
| `tls: MUTUAL` | none | skips: it needs an echo that asks for a client certificate (go-httpbin does not), a passthrough `Route`, a second Secret, and a Role and RoleBinding for the gateway; the kind lab checks it |
| Deleting the API removes its route, rule, `ExternalName` Service, `ServiceEntry`, `DestinationRule` and `Route`; the tutorial's API still serves | AC-LIFE-2 (in part) | runs |

The host log check runs only on the file's own host. It first finds a
call that reached the host, so it can't pass on a log that records
nothing.

### Tests

- `make verify` green.
- One run of `08-external.bats` on the OpenShift test cluster: every case
  passes or skips with its reason, and the cleanup lists nothing left.
- The full case needs a realm caller with the role; its first run is on a
  cluster where the realm has one.
