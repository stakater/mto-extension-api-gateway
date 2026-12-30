# The OpenShift suite

Story G.38. These bats tests run the flow of the public tutorial, "Hands-on:
an API gateway for each tenant on OpenShift Service Mesh", on an OpenShift
cluster where the tutorial ran. They test what only OpenShift has: the
router and its passthrough `Route`s, Service Mesh 3 from its operator, the
Multi-Tenant Operator's tenant owners, and security context constraints.
Plan: [G38-openshift-suite.md](../../docs/planning/G38-openshift-suite.md).

## Run it

Log in as a cluster admin, then run:

```sh
make openshift
```

`make openshift` runs bats-core from npm at the version that the
`Makefile` pins (`BATS_VERSION`), so it needs Node, as `make lint` does. It
also needs `oc` or `kubectl`, `curl`, `jq` and `openssl`. The idle case
needs OpenSSL 1.1.1 or later, whose `s_client` has `-verify_hostname`.
macOS's own `openssl` is LibreSSL, which does not: put OpenSSL first in
`PATH`. It writes the TAP
output, a JUnit report, `versions.md` and `cleanup.txt` to
`test/openshift/.report` (`OPENSHIFT_REPORT`). It exits 1 when a case fails.

To run one file, run bats directly, for example
`npx --yes bats@1.13.0 test/openshift/02-tokens.bats`.

## What it needs on the cluster

The tutorial ran through step 10: the extension is installed, the tenants
have their namespaces, the first tenant's gateway request is `ok`, its API
`orders` and the echo backend run, and the Keycloak realm has the callers
`shop` and `bare`, whose client secrets are in a Secret. The suite installs
nothing. It stops with the reason when the API is not `ok`.

## What it changes

Only its own objects. Each is labelled `test-run=<RUN_ID>` and named
with the run's prefix (`RUN_ID`, default `ocp-` and 6 hex digits): an
`api` request of each tenant, a curl pod, and for the external backend
case a namespace with its echo host and a Secret with a CA. One is not
named with the prefix: the external backend case's `api` request,
`EXT_API` (default `partner`), a fixed name so that a realm can give a
caller its role. The admission cases are server dry runs, which make
nothing. At the end, also when a case fails, the suite deletes them, waits
until they and what their requests rendered are gone, and lists them in
`cleanup.txt`. It changes no tenant, chart value or cluster-wide object
that it did not make.

The external backend case makes nothing, and fails, when its API would
collide with an `api` request on the cluster. An API of the tenant named
`EXT_API` keeps the name, so the case's API would be refused. An API in
any namespace with `EXTERNAL_HOST` as its backend would stop serving: in
a tenant, the gateway serves one TLS setting per external host, and the
parent refuses every API that names the host while their settings differ.

One case changes an object it does not own, and only when you ask:
`MOVE_TO=<version>` moves the first tenant's gateway request to that
version and back. Without `MOVE_TO`, the case is skipped.

## Settings

Each setting has the tutorial's value as its default. The settings after
`RUN_ID` are for a platform set up in another way than the tutorial.

| Variable | Default | What |
|---|---|---|
| `TENANT`, `NS`, `OWNER` | `team-a`, `team-a-dev`, `anna` | The tenant with the API, its namespace, its owner |
| `OTHER_TENANT`, `OTHER_NS`, `OTHER_OWNER` | `team-b`, `team-b-dev`, `ben` | The other tenant. `OTHER_TENANT=` (empty): one served tenant, and the cases that need a second tenant skip |
| `OWNER_GROUP`, `OTHER_OWNER_GROUP` | `<tenant>-owner-group-<id>`, found on the cluster | The group the Multi-Tenant Operator generates for each tenant's owners |
| `GATEWAY_REQUEST`, `OTHER_GATEWAY_REQUEST` | `api-gateway` | The tenants' gateway requests |
| `API`, `OPEN_PATH` | `orders`, `/healthz` | The tenant's API, and an open path of its backend |
| `PLATFORM_NS` | `mto-api-gateways` | The chart's namespace |
| `APPS_DOMAIN` | read from the cluster | The cluster's apps domain |
| `BASE_DOMAIN` | `apis.<apps domain>` | The chart's `gateway.baseDomain` |
| `KEYCLOAK_URL` | `https://keycloak.<apps domain>/realms/apis` | The realm |
| `KEYCLOAK_NS`, `CALLERS_SECRET` | `keycloak`, `api-callers` | The Secret with the callers' client secrets |
| `CALLER`, `BARE_CALLER` | `shop`, `bare` | A caller with the API's role, and one with no API role. `BARE_CALLER=` (empty): the realm has no such caller, and AC-AUTH-3 skips |
| `CA_SECRET`, `CA_NS` | `tutorial-ca`, `cert-manager` | The CA of Keycloak's and the gateways' certificates; `CA_SECRET=` uses the system's trust |
| `RL_LIMIT` | `10` | The caller's calls per minute (the tier `silver`) |
| `ROUTER` | `port-forward` | `port-forward`: through `oc port-forward` to the router's Service (`ROUTER_SERVICE`, default `openshift-ingress/router-internal-default`), for a router whose DNS does not cover the API hosts. `dns`: as the host names resolve. Both pass the router and the API's `Route`. |
| `CURL_IMAGE` | the approved `ubi9/ubi-minimal`, by digest | The curl pod's image ([test-images.md](../../docs/test-images.md)) |
| `ECHO_IMAGE` | the lab's `go-httpbin`, by digest | The image of the external backend case's own host |
| `MOVE_TO` | empty | A version to move the first tenant's gateway to and back |
| `RUN_ID` | `ocp-<6 hex digits>` | The prefix of what the run makes |
| `LEGACY_ROLE` | empty | The old role name of a migrated API: the caller's token may hold `<LEGACY_ROLE>-<tier>` in place of the API's role |
| `CALLER_SECRETS_DIR` | empty | A directory with one file per caller, `<dir>/<client>`, that holds its client secret. Empty: the Secret `CALLERS_SECRET` |
| `PASSTHROUGH_ROUTES` | `true` | `false` when the chart's `entryPoint.passthroughRoutes` is off: the new API of `03-requests.bats` answers on its automatic internal host only. `CA_FILE` must trust the router's certificate for that host |
| `INTERNAL_DOMAIN` | the apps domain | The chart's `gateway.internalDomain` |
| `BACKEND_IDLE_TIMEOUT` | `4s` | The chart's `gateway.backendIdleTimeout` |
| `IDLE_PAUSES` | `4.9 4.95 5 5 5.05 5.1 5.2 5.5 6 7` | The pauses, in seconds, between the calls of the idle case |
| `EXT_API`, `EXT_CALLER` | `partner`, `CALLER` | The external backend case's API, and a caller whose token holds `api.<tenant>.<EXT_API>`. The tutorial's realm has no such caller: with `EXT_CALLER` not set, the cases that need one skip. With `EXT_CALLER` set, also to `CALLER`, a token without the role fails them |
| `EXTERNAL_HOST`, `EXTERNAL_PORT`, `EXTERNAL_CA_FILE` | empty, `443`, empty | A real host outside the cluster for the external backend case, the port it serves TLS on, and a file with the CA of its certificate. The host must echo a request at `/anything` as httpbin does. Empty `EXTERNAL_HOST`: the case makes its own host |

No file of this repository names a cluster, its domain or its address. The
reports leave the domain out.

## Cases

Each case waits for a condition, never a fixed time, and names its
acceptance ids from [acceptance.md](../../docs/acceptance.md). A case that
can't run is skipped with the reason.

| File | Tutorial step | Cases |
|---|---|---|
| `01-platform.bats` | 2 to 4 | The parent and the Templates; each tenant's gateway `ok`, `Programmed`, ClusterIP, under `restricted-v2`; the router admits the extension's `Route`s, and no other `Route` takes their hosts |
| `02-tokens.bats` | 6, 7 | AC-AUTH-1, AC-AUTH-2 (in part), AC-AUTH-3, AC-AUTH-4, AC-KNOB-1 (in part) |
| `03-requests.bats` | 4, 5 | The owner may ask for a gateway (a server dry run); the owner publishes an API, the router serves it, deleting it removes it |
| `04-isolation.bats` | 8, 10 | AC-ISO-5, AC-ISO-2, AC-ISO-6, AC-LIFE-7, AC-LIFE-6; skipped: a caller with a role for another tenant's API |
| `05-ratelimit.bats` | 7 | AC-RL-1 |
| `06-versions.bats` | 9 | AC-OPS-5; the move is skipped without `MOVE_TO` |
| `07-idle.bats` | none | AC-OPS-10 (story G.41), on version `1.5.0` or later; skipped on an older version |
| `08-external.bats` | none | AC-EXT-1 (in part, story G.16), AC-LIFE-2 (in part); the cases that need a caller with the API's role skip without one, when `EXT_CALLER` is not set; `tls: MUTUAL` is skipped |

Some cases skip on a platform set up in another way than the tutorial,
each with the reason: AC-AUTH-4 when the gateway request turns
`callerHeaders` off, and AC-RL-1 when the rate limit is off for the API.

The idle case checks that the gateway's `DestinationRule` for the API's
backend has the idle timeout, and that each gateway pod's Envoy has it.
It reads the Envoy configuration with `oc exec` and `pilot-agent request`,
which changes nothing. Then it makes one TLS connection through the router,
calls the API on it once, and calls again after each pause of
`IDLE_PAUSES`. Each call must get `200`, or `429` from the rate limit, and
at least 6 must get `200`, or all calls when there are fewer. With the
rate limit on, only the first `RL_LIMIT` calls reach the backend: the case
fails at once when `RL_LIMIT` is lower than that, and otherwise first waits
for a new rate limit window.

The external backend case makes its own host outside the mesh: a
namespace with no mesh label, go-httpbin, its Service, and an edge `Route`
with the router's default certificate. The gateway reaches the host as a
host outside the cluster: by DNS, through the router, over TLS. The CA in
the API's `tlsSecret` comes from the cluster: the router's chain in
`openshift-config-managed/default-ingress-cert`, and the cluster's trusted
roots in `trusted-ca-bundle`, as a public chain ends below its root. The
tenant's owner makes the Secret and an `api` request with `externalHost`,
`port`, `tls: SIMPLE`, the path `/v1` and the rewrite `/anything/<EXT_API>`.

The Secret holds a wrong CA first, so the wrong CA case comes before any
call reaches the host: a connection that the gateway opened with the right
CA could stay open and serve after the change. With the wrong CA, the
gateway must answer `503` (`upstream connect error`), and the host's log
must show no such call. The body of the `503` does not name the cause, so
the case reads it from the access log of the gateway's pods (`oc logs`,
the last 5 minutes): the gateway must log the call, whose path is new in
each run of the case, with `CERTIFICATE_VERIFY_FAILED`. Lines for the call
without it fail the case. With no line for the call, as when the mesh's
access log is off, the same call must get the `503` 5 more times, about 2
seconds apart. That and the rest of the case are then the proof, and the
case says so in a TAP comment.
Then the owner puts the right CA in the Secret, the call gets `200`, and
the host's log shows it, so the log check can't pass on a log that
records nothing. `tls: MUTUAL` is skipped: go-httpbin neither asks for nor
reports a client certificate, and the case would need a second Secret and
a Role for the gateway. The kind lab checks it.

The first case also waits for the gateway's `ALLOW` for the API: rendered
for the case's request, with the role `api.<tenant>.<EXT_API>`. The `403`
case needs it, because the gateway answers `403` to any call that no
`ALLOW` matches, also when the API has no rule. Without a caller with the
role, the `403` case skips its `200` half, and calls no other API. The
deletion case checks the `ALLOW` before it deletes the request, then
checks that it is gone.

AC-EXT-1 is covered in part. Two of its checks do not run on OpenShift:
the rate limit on the API, and `tls: MUTUAL`. The kind lab checks
`tls: MUTUAL`. The rate limit is checked only on APIs with a backend in
the cluster, by AC-RL-1 here and in the kind lab.

## In CI

`.github/workflows/openshift.yaml` runs `make openshift` nightly, on a tag
`v*`, and on demand, and keeps `test/openshift/.report` as an artifact. It
needs the repository secret `OPENSHIFT_TEST_KUBECONFIG`; without it, the job
says so in its summary and ends green.
