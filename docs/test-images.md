# The images the tests run

Story DX.5. Every image that the kind lab (`hack/lab/`) and the OpenShift
tests (`hack/test-cluster/` and `test/openshift/`) name is an image
that Stakater ships or approves, pinned by digest. Then a test does not
break when a registry refuses a pull, and it runs no code that we did not
choose.

`hack/check_images.py` checks it in `make method`, so in `make verify` and
in CI. Plan: [planning/DX5-pinned-images.md](planning/DX5-pinned-images.md).

## The rule

An image passes when one of these is true:

1. It is **approved**: named with its registry and by digest
   (`registry/repository:tag@sha256:…`), its tag is not `latest`, and the
   digest is on Stakater's approved list, `approved/images.yaml` in
   [stakater/hardened-images](https://github.com/stakater/hardened-images),
   at the commit that `hack/hardened-images.env` pins. It is the same rule,
   with the same reasons, as that repository's `scripts/approved.sh check`
   and the catalog's chart check.
1. Its repository is in **Platform images** below: the platform under test,
   which the lab runs as customers do.
1. The exact reference is in **Exemptions** below, until its date.

The lint reads every file in those folders but Markdown,
`hack/lab/.state/` and the suite's report, `test/openshift/.report/`. It finds a YAML `image:`, a JSON or Python
`"image": "…"`, a `--image=…` flag, an assignment to a name that ends in
`IMAGE` or `HUB` (or the default of such a variable, `${CURL_IMAGE:-…}`),
and any reference pinned by digest. It does not see the images that the
platform's own releases name (the Multi-Tenant Operator's chart,
cert-manager, Gateway API) or the defaults of the chart under test.

## How to pass it

- **A helper image** (a shell, curl, kubectl, Python): use an approved one.
  `ubi9/ubi-micro` and `ubi9/ubi-minimal` (with curl) from
  `registry.access.redhat.com`, and the factory's
  `ghcr.io/stakater/ubi/kubectl` (bash, grep, sed, awk, curl, kubectl) are on
  the list. Take the digest from `approved/images.yaml`.
- **An image the list does not have**: ask for it under the list's own
  process, and add a row to **Exemptions** meanwhile: the exact reference
  pinned by digest, why, the follow-up that ends it (a story, or the
  request), and a date at most 90 days ahead. The lint fails after that
  date, so the row can't be forgotten.
- **A newer approved digest**: move `HARDENED_IMAGES_COMMIT` in
  `hack/hardened-images.env` to a newer commit of hardened-images `main`
  first, in its own pull request.

Run it alone with `python3 hack/check_images.py`. It fetches the list once
per pinned commit and keeps it in the system's temporary folder; it needs
`yq`. `APPROVED_LIST=<file>` reads a local copy of the list instead.

## Platform images

Allowed by repository, with any tag. The lint fails when no file names one
any more.

| Repository | Why |
|---|---|
| `kindest/node` | The kind node: kind's own image is the cluster, and there is no hardened build of it. |
| `docker.io/istio` | Istio's hub (`ISTIO_HUB` in `hack/lab/lab.sh`). Upstream Istio stands in for OpenShift Service Mesh 3, the platform under test; Red Hat's Service Mesh images need a Red Hat login. |
| `quay.io/openshift/origin-haproxy-router` | The OpenShift router (OKD's build), for the opt-in `entry` and `scope` checks: the platform, not ours. Red Hat's build needs a Red Hat login. |
| `local/template-operator-v2` | The Template Operator built on this machine from `TO_SRC` (`lab.sh up`): loaded into kind, never pulled. |

## Exemptions

Each row: the exact reference, why it is not approved yet, the follow-up
that ends the exemption, and the last day it holds (at most 90 days ahead).
The lint fails on a row past its date, a row whose image no file names, and
a row whose image is approved now.

| Image | Why | Follow-up | Until |
|---|---|---|---|
| `registry.access.redhat.com/hi/python:3.12@sha256:8d57908dc9803b7de941083cbad2383f897edead5e301d5918395ffd3fba9b19` | Red Hat's minimal Python, for the lab's client pods and its external echo server (`lib/client.py`, `lib/ext_server.py`, standard library only). It pulls without a login, but the approved list has no Python yet. | Ask `stakater/hardened-images` for a `redhat` entry `python` with this digest (the entry is in [the plan](planning/DX5-pinned-images.md)); remove this row when it is on the list. | 2027-03-22 |
| `ghcr.io/mccutchen/go-httpbin:2.15.0@sha256:24528cf5229d0b70065ac27e6c9e4d96f5452a84a3ce4433e56573c18d96827a` | The API backends: the checks read its JSON echo (`/anything`) and its `/status/200`. There is no Red Hat or factory build. | Ask `stakater/hardened-images` for a factory build of go-httpbin 2.15.0, then use its digest. | 2027-03-22 |
| `envoyproxy/ratelimit:5ae0682e@sha256:b95206e32b1a5f824fb06062fbb85bbdfb7f5de54135e92afe8462f22c979681` | The rate limit service of `lab.sh up` (`manifests/50-ratelimit.yaml`), the same image as the chart's default. | Story G.39 moves the chart's default to the factory's `ratelimit`; the lab moves with it. | 2027-03-22 |
| `registry.k8s.io/metrics-server/metrics-server:v0.9.0@sha256:d9862115e7c7881280d3d75ca26bda8ffc0fc213315979575bf23ce9826205c0` | The resource metrics API for the gateway's autoscaler, in `lab.sh ops-test` only (story G.40, AC-OPS-1): Kubernetes' own metrics-server, standing in for the metrics that OpenShift's monitoring serves. The approved list has no metrics-server. | Ask `stakater/hardened-images` for a factory build of metrics-server v0.9.0, or move it to Platform images if the platform owners agree that it stands in for OpenShift's monitoring. | 2027-03-28 |
| `quay.io/keycloak/keycloak:26.4.7@sha256:9409c59bdfb65dbffa20b11e6f18b8abb9281d480c7ca402f51ed3d5977e6007` | The lab Keycloak of the opt-in `keys` check (G.27), in `start-dev` with its H2 database. The factory's approved `keycloak` is tested only in production mode with PostgreSQL, and the `keys` check is not in the live job, so the switch is not proven. | Run `hack/lab/lab.sh chart-test --only keys` with `ghcr.io/stakater/ubi/keycloak` at an approved digest, then switch. | 2027-03-22 |
