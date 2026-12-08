# The kind lab (story G.19)

A kind cluster with upstream Istio in ambient mode, the Gateway API, two lab
token issuers, echo backends, the rate limit service with Redis and, when you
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

On an arm64 machine (Apple silicon), the Multi-Tenant Operator image is amd64
and runs emulated. Its pods then crash now and then ("fatal error: fault",
"concurrent map writes") and restart, and its webhook refuses a Tenant change
for a moment. The checks that change the Tenant try again for 3 minutes. A
check that still fails on the Tenant webhook is the lab, not the chart: run it
again with `hack/lab/lab.sh chart-test --only <check>`.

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
label, and the lab does not change its IntegrationConfig. `lib/keycloak.py`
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
| `mto-api-gateways` | the rate limit service and Redis |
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
| `lab.sh` | `up`, `test`, `down` |
| `lib/tokens.py` | the issuers' keys, their JWKS, RS256 tokens |
| `lib/client.py` | the HTTP client in `intruder` and `outsider` (from a ConfigMap) |
| `lib/ratelimit_filter.py` | the rate limit `EnvoyFilter` of design §3.3 |
| `manifests/` | the fixture, in the order it is applied |
| `to/` | the Templates and RBAC of the Template Operator checks |
| `router/` | the OpenShift router and its setup (story G.18) |
| `keycloak/`, `lib/keycloak.py` | the lab Keycloak and its realm (story G.27) |
