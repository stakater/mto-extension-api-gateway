# DX.5 — Tests run only pinned, hardened images

Story: `docs/roadmap.md` DX.5 (status must be 👍 Approved before this
doc is implemented). Acceptance: none new. The story changes which images the
lab and the OpenShift smoke test run, not what they check.

## Why (one paragraph)

The lab and the OpenShift smoke test pull their helper images by tag:
python, redis and busybox from Docker Hub with no registry named,
`alpine/k8s` from Docker Hub, go-httpbin from ghcr.io by tag, and `ubi9/ubi`
with no tag at all. Since DX.3 the lab runs on every pull request, so a pull
that Docker Hub refuses turns a pull request red for no fault of its own, and
a tag that moves changes the code a test runs without a commit here.
Stakater keeps one list of approved images, `approved/images.yaml` in
`stakater/hardened-images`, and `stakater-ab/catalog` already refuses any
chart image that is not on it. This story applies the same rule to what our
tests run, and a lint in `make verify` keeps it that way.

## Governing constraints

- Method invariant 1, red first: the lint's unit tests fail before the lint
  exists; then the lint, run on the tree before the image changes, lists
  today's images and exits 1.
- "The checks check" (method.md): every guard of the lint has a unit test
  that fails without it.
- **One rule, not two.** The rule is `scripts/approved.sh check` of
  `stakater/hardened-images` (its `why_not`): an image passes only when it is
  named with its registry and by digest (`repo:tag@sha256:…`), its tag is not
  `latest`, and the digest is in its entry's `dmap`. The lint gives the same
  reasons in the same words. It reads the list at a pinned commit, as
  `stakater-ab/catalog` does (`scripts/hardened-images.env`,
  `docs/approved-images-check.md`).
- The list's own rule (the header of `approved/images.yaml`): every layer
  that asks "may this image be used?" reads that file, "and none keeps its
  own copy".
- CLAUDE.md "Public repository": no customer name, host or token in any
  file. Images, digests and registry names are public.
- DX.3: the `live` workflow proves that a replaced image works. A replaced
  image that breaks a live check is a finding to fix; no check is weakened
  or skipped.
- DX.4 (pull request #25, not merged) changes `hack/check_method.py`, the
  `method:` comment line of the `Makefile`, two places in `docs/method.md`,
  and adds `docs/test-exemptions.md`. This story touches none of them: its
  own script, its own table, one added `Makefile` line, and `method.md`
  lines away from DX.4's.
- The testing rule that DX.4 also follows: an exemption names its follow-up
  and ends at most 90 days ahead; the check reads today's date, so an
  expired row turns CI red on its own.

## Design

### Scope of the lint (decision)

**Rule:** the lint checks every image that the lab and the tests name in
their own files: every file under `hack/lab/`, `hack/test-cluster/` and
`test/` (when it exists), except Markdown and `hack/lab/.state/`. A short
platform list is allowed by repository, each entry with its reason:

| Repository | Why it is allowed |
|---|---|
| `kindest/node` | The kind node: kind's own image is the cluster, and there is no hardened build of it. |
| `docker.io/istio` | Istio's hub (`ISTIO_HUB`). Upstream Istio stands in for OpenShift Service Mesh 3, the platform under test. Red Hat's Service Mesh images need a Red Hat login. |
| `quay.io/openshift/origin-haproxy-router` | The OpenShift router (OKD's build), for the opt-in `entry` and `scope` checks. It is the platform, not ours; Red Hat's build needs a login. |
| `local/template-operator-v2` | The Template Operator built on this machine from `TO_SRC` (`lab.sh up`): loaded into kind, never pulled. |

The lint does not see, on purpose, the images that the platform's own
releases name: the Multi-Tenant Operator's chart (its images and the
Template Operator it ships), the cert-manager and Gateway API manifests, and
the defaults of the chart under test (the rate limit service, story G.39;
the preflight's OpenShift CLI image). The lab installs them as a customer
does. Nor does it read `hack/render-fixtures/`: those objects go to the
admission evaluator offline, and no cluster pulls their images.

Why this rule and not the story's first text ("`hack/lab/` and `test/`, the
kind node image is the one exception"): `test/` does not exist, and the
OpenShift tests are in `hack/test-cluster/`. Istio's images and the
OpenShift router are the platform under test, as the kind node is: a
hardened copy would test something other than what customers run. The
story's Done line is corrected to this rule; its status stays 📝 Draft.

### Images, before and after

| Where | Before | After | Status |
|---|---|---|---|
| `manifests/50-ratelimit.yaml`: the store of the rate limit service | `redis:7.4.1-alpine` | `ghcr.io/stakater/ubi/valkey:9.2.2-2@sha256:6f25be6f…` | approved |
| `chart/values.yaml`: the preflight Job (needs `sh` and `kubectl`) | `docker.io/alpine/k8s:1.33.4@sha256:b0523f0a…` | `ghcr.io/stakater/ubi/kubectl:v1.37.3-9@sha256:a9cc1a8e…` | approved |
| `lib/chart_checks.py`: pods that admission refuses, dry runs, and pods that only have to exist | `busybox` | `registry.access.redhat.com/ubi9/ubi-micro:9.9-1794478307@sha256:dbd325b9…` | approved |
| `test-cluster/smoke-test.sh`: the curl pod of the backend lock check (`CURL_IMAGE`) | `registry.access.redhat.com/ubi9/ubi`, no tag | `registry.access.redhat.com/ubi9/ubi-minimal:9.9-1796160797@sha256:8f982321…` | approved |
| `manifests/80-clients.yaml`, `lib/chart_checks.py`: the client pods and the external echo server (Python, standard library only) | `python:3.12.7-alpine` | `registry.access.redhat.com/hi/python:3.12@sha256:8d57908d…` | exempt until 2027-03-22; entry proposed below |
| `manifests/30-backends.yaml`, `chart/backend.yaml`, `lib/chart_checks.py`: the API backends | `ghcr.io/mccutchen/go-httpbin:2.15.0` | the same, pinned: `@sha256:24528cf5…` | exempt until 2027-03-22; factory build proposed below |
| `manifests/50-ratelimit.yaml`: the rate limit service of `lab.sh up` | `envoyproxy/ratelimit:5ae0682e@sha256:b95206e3…` | unchanged | exempt until 2027-03-22; story G.39 |
| `keycloak/keycloak.yaml`: the opt-in `keys` check (G.27) | `quay.io/keycloak/keycloak:26.4.7@sha256:9409c59b…` | unchanged | exempt until 2027-03-22; see below |

Each digest above is the one the approved list (or, for an exemption, the
registry on 2026-12-22) gives; the full references are in
`docs/test-images.md` and in the files.

- **Python.** No approved image has Python. Red Hat's `hi/python` pulls
  without a login from `registry.access.redhat.com`, has `ssl`, runs as user
  65532, and has no shell and no `sleep`. Every check already runs
  `python3` directly in the pods (`kubectl exec … -- python3`), and the pods
  only read their ConfigMap and Secret mounts. The client pods now wait with
  `python3 -c "import threading; threading.Event().wait()"`, as
  `ext_server.py` does. This takes Docker Hub out of the path now; the
  exemption ends when the list has the entry.
- **go-httpbin.** No Red Hat or factory build. The checks read its JSON
  echo (headers as lists, `/anything`, `/status/200`), so a rewrite is not a
  like-for-like change. Pinned by digest; ghcr.io is not Docker Hub.
- **Valkey for Redis.** The factory image starts `valkey-server` with no
  configuration file, so protected mode would refuse the rate limit service
  in another pod. The lab passes `--protected-mode no` (as the Redis Docker
  image does), `--save ""` and `--appendonly no` (the lab's counters need not
  survive a restart), and mounts an `emptyDir` at `/data`, its working
  directory. The Deployment and Service keep the name `redis`, so the chart
  values and the checks do not change.
- **kubectl for the preflight.** It has bash as `/bin/sh`, `kubectl` and
  `printf`, and runs as user 1001, so the lab's `runAsUser: 65534` is no
  longer needed. kubectl 1.37 against the kind node's 1.33 is outside
  kubectl's version skew; the preflight only runs `kubectl get` with a
  go-template and a jsonpath, and the live job runs it on every install.
- **Keycloak** is approved as a factory build (26.6.9), but the factory
  tests it only in production mode with PostgreSQL, while the lab runs
  `start-dev` with its H2 database, and the `keys` check is not in the live
  job. So the switch can't be proven here. The exemption's follow-up: run
  `hack/lab/lab.sh chart-test --only keys` with the factory image, then
  switch.
- **busybox** stays nowhere: the pods that admission refuses get the
  approved `ubi-micro`. They never start; a pod that a check does create
  only has to exist, which neither image changes.
- The factory images are amd64 only. On Apple silicon, Valkey and the
  preflight's kubectl run emulated, as the Multi-Tenant Operator already
  does. The live job runs on amd64.

### The lint

`hack/check_images.py`, standard library only, as `hack/check_method.py`.
`make method` runs it: one added `Makefile` line, so `make verify` runs it
too. Its unit tests are `hack/test_check_images.py`, which `make test`
already finds.

1. **Find** every image reference in the scope. A reference is the value of
   a YAML `image:` key; of a JSON or Python `"image": "…"`; of a
   `--image=…` flag; of an assignment to a name that ends in `IMAGE` or
   `HUB` (`NODE_IMAGE=…`, `ECHO_IMAGE = "…"`), or the default of such a
   variable (`${CURL_IMAGE:-…}`); and any reference pinned by digest
   anywhere. A value that is a variable (`$X`) or a template (`{{ }}`,
   `{X}`) is not a reference; the assignment it comes from is.
1. **Judge** each reference: approved (the rule above), platform (its
   repository is in the platform table), exempt (the exact reference is in
   the exemption table), or refused.
1. **Fail** (exit 1) on a refused reference, one line each:
   `path:line: reference: reason`. Also on a broken table: a row past its
   date, more than 90 days ahead, with no follow-up, a reference that no
   file names any more, or an exempted reference that is now approved; a
   platform repository that no file names; and on a run that finds no
   reference at all, which means the scan is broken.
1. **Report** one summary line: how many references, approved, platform,
   exempt and refused, and the hardened-images commit.

The lint does not catch an image hidden in a form it does not know (for
example a container name and image joined into one string for
`kubectl set image`). The checks name such images through a constant
(`IDLE_IMAGE`), which it does catch.

### The approved list: fetched at a pinned commit (decision)

`hack/hardened-images.env` pins `HARDENED_IMAGES_COMMIT`, the same file name
and variable as the catalog. The lint fetches `approved/images.yaml` at that
commit from `raw.githubusercontent.com`, reads it with `yq` (`make verify`
already needs yq for `make charts`), and keeps the result in the system's
temporary directory under the commit's name, so the next run reads no
network. `APPROVED_LIST=<file>` (approved.sh's own variable) reads a local
file instead.

- Fetched, not vendored: the list's owners say no layer keeps its own copy.
  A copy here could be edited to approve an image, and the diff would not
  read as a change of the approved list. `make verify` already needs the
  network (markdownlint from npm, Go modules).
- Not `approved.sh` itself: it reads the list through a yq image from Docker
  Hub (`YQ_IMAGE=docker.io/mikefarah/yq` in its `tools.env`), the dependency
  this story removes, and `make verify` would need Docker. So the lint ports
  `why_not`, about 20 lines, with the same reasons; a unit test pins each
  reason.
- The pin moves in its own pull request, to a newer commit of
  hardened-images `main`. At first this was done by hand. Now Renovate does it
  (`renovate.json`, the `hardened-images` manager).

### A short GitHub error is tried again (decision)

Added after the lint shipped. `raw.githubusercontent.com` sometimes refuses a
request for a moment: one `verify` run failed with
`HTTP Error 503: Backend.max_conn reached`, and its rerun passed. So the
fetch tries again after an error that a later try can cure: an HTTP status
of 500 or more, a `429`, or a network error (a timeout, a reset
connection). It makes four tries in all, and waits 2, 4 and 8 seconds
between them. Any other HTTP error, such as a `404` for a commit that does
not exist, fails at once. After the last try, the lint names the URL and
the last error, and exits 2. It never passes without the list.

- One function, `fetch` in `hack/check_images.py`, holds the policy. Its
  wait is a parameter, so the tests do not sleep.
- Tests, red first, in `hack/test_check_images.py`: a `503` and then the
  list gives the list; a `429`, a timeout and a reset connection are each
  tried again; a `404` fails after one try, with no wait; a `503` on every
  try fails after four tries, with the URL and the `503`.
- Out of scope: the timeout of one try (60 seconds), and the other network
  calls of `make verify` (npm, Go modules).
- Review fix: a body cut short (`http.client.IncompleteRead`, which is not
  an `OSError`) is a network error too. It is tried again, and after the
  last try the lint exits 2, not 1 with a traceback. A test, red first.

### Exemptions and the platform list: `docs/test-images.md`

A new file, not DX.4's `docs/test-exemptions.md`, so the two branches do not
conflict. It says the rule, and holds two tables that the lint reads:
**Platform images** (repository, why) and **Exemptions** (exact reference,
why, follow-up, until `YYYY-MM-DD`). A new exemption needs a code owner's
review, like any file.

### Docs

- `hack/lab/README.md`: a section "Images": which images the lab runs, why,
  and the emulation note for Apple silicon.
- `docs/method.md`: a row in "Practices, and where each is enforced", and a
  line in "Running the checks".
- `docs/roadmap.md`: the "Planning:" line, and the corrected Done line.

What is NOT changing: what any check asserts, the chart, the chart values
other than the preflight image, the live workflow, and the images that the
platform's releases name.

## Tests (red first)

`hack/test_check_images.py`, `unittest`, offline (the approved list is a
fixture):

- The rule: each reason of `why_not` (no registry, tag `latest`, not pinned,
  not on the list, digest not approved) and the pass, with the reason words
  of `approved.sh`.
- The scan: each form above finds its reference with its file and line; a
  variable, a template and a `sed` pattern are not references; Markdown and
  `hack/lab/.state/` are not read; files outside the scope are not read.
- The judgement: a platform repository passes with any tag; an exempted
  reference passes only when exact; an unknown one is refused with its
  reason.
- The tables: a row past its date, more than 90 days ahead, with no
  follow-up, with a reference no file names, or with a reference now
  approved, each fails; a platform repository no file names fails.
- A tree with no reference fails.

Seen red: the tests run before `hack/check_images.py` exists and fail. Then
the lint, run on the tree before the image changes, lists every image of
the "Before" column and exits 1. After the change it passes; `make verify`
is green; the `live` workflow on the pull request is green.

## Proposed entries for `stakater/hardened-images`

Not requested by this story: for a person to ask for, under the list's own
process (a Red Hat image must also pass its scan gate, which was not run
here).

```yaml
  - name: python
    purpose: Python 3.12 with its standard library, for test clients and test servers (the API Gateway extension's kind lab).
    source: redhat
    repository: registry.access.redhat.com/hi/python
    dmap:
      "sha256:8d57908dc9803b7de941083cbad2383f897edead5e301d5918395ffd3fba9b19": ["3.12 (3.12.16, latest on 2026-12-22)"]
  - name: go-httpbin
    purpose: An HTTP echo server; the API backend in the API Gateway extension's kind lab, so a check sees what reached the backend.
    source: factory
    repository: ghcr.io/stakater/ubi/go-httpbin
    dmap: {}  # the digest of the first factory build of mccutchen/go-httpbin v2.15.0
```

Also worth asking: arm64 builds of the factory's `valkey` and `kubectl`, so
the lab runs nothing emulated on Apple silicon but the Multi-Tenant
Operator.

## Out of scope

- The chart's default rate limit image, and the lab's copy of it in
  `manifests/50-ratelimit.yaml`: story G.39.
- The images of the platform's releases (Istio, the Multi-Tenant Operator,
  the Template Operator, cert-manager, Gateway API) and of the chart's own
  defaults.
- Moving Istio's hub away from Docker Hub.
- Requests to `stakater/hardened-images` or any other repository.
- A check that the approved digests are still the newest: the list decides
  what is approved, not what is newest.

## Done means

The roadmap Done line, plus: `make verify` green with the lint in it; the
lint's red output on the tree before the image changes, and its unit tests
seen red, in the pull request; the `live` workflow green on the pull
request with the new images; `hack/lab/README.md`, `docs/method.md` and
`docs/test-images.md` updated. No chart change, so no golden and no version
bump.
