# The images the tests run

Story DX.5. Every image that the kind lab (`hack/lab/`) and the OpenShift
tests (`hack/test-cluster/`, and `test/` when it exists) name is an image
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

The lint reads every file in those folders but Markdown and
`hack/lab/.state/`. It finds a YAML `image:`, a JSON or Python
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
