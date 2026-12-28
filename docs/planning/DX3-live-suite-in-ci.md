# DX.3 — The live suite runs on every pull request

Story: `docs/roadmap.md` DX.3 (status must be 👍 Approved before this
doc is implemented). Acceptance: none new. The story runs the existing live
checks of `hack/lab/lib/chart_checks.py`, which cite their own AC ids.

## Why (one paragraph)

`make verify` proves that the chart renders what we expect. It does not prove
that a gateway refuses a call: only a live cluster does (method.md, "two
loops"). Today the live checks run by hand, once per drop, on a laptop where
the Multi-Tenant Operator runs emulated and crashes now and then
(`hack/lab/README.md`). A pull request can break the backend lock or the
token check and still be green. The kind lab already has 30 default checks
that exit 1 on any failure; what is missing is a way to install the
Multi-Tenant Operator without a person, and a workflow that runs it all.

## Governing constraints

- Method invariant 1: no chart change without a red check. This story adds no
  chart change; its "red" is the job seen to fail on a deliberately broken
  commit (Done means).
- CLAUDE.md "Public repository": no token, registry credential or cluster
  name in any file. The job needs none: every chart and image it pulls is
  public.
- CLAUDE.md invariant 16: the chart renders the same under Helm and Argo CD.
  The job installs it with `helm`, as the lab does today; nothing here may add
  a `lookup` or a live check to a Template.
- Baseline (CLAUDE.md "Boundaries"): Service Mesh 3.4 (Istio 1.30.8),
  Gateway API v1.5.1, Template Operator v2 ≥ 0.0.5. The lab pins these
  (`hack/lab/lab.sh`).
- The Basic edition of the Multi-Tenant Operator manages two tenants. The
  fixture uses exactly two, `team-y` and `team-z`
  (`hack/lab/chart/fixture.yaml`).
- The Multi-Tenant Operator's chart is public:
  `oci://ghcr.io/stakater/public/charts/tenant-operator` (1.11.1 on
  2026-12-21), the install its Kubernetes guide documents. The docs
  repository `stakater/mto-docs` already installs it on kind in CI
  (`.github/workflows/doctest.yaml`); reuse its steps.

## Design

One entry point, the same on a laptop and in CI:

```sh
make live    # lab-up, mto, chart, chart-test, lab-down; exit 1 on any FAIL
```

Files:

- `Makefile`: target `live`, which runs `hack/lab/lab.sh up`,
  `hack/lab/lab.sh mto`, `hack/lab/lab.sh chart`, `hack/lab/lab.sh chart-test`
  and, always, `hack/lab/lab.sh down` (a `trap`), and keeps the exit code of
  `chart-test`.
- `hack/lab/lab.sh`: a new command `mto`, in a new file
  `hack/lab/mto.sh`. It installs the Multi-Tenant Operator, Basic edition (no
  license), from its public chart at a pinned version (`MTO_VERSION`,
  default `1.11.1`):

  ```sh
  helm upgrade --install tenant-operator oci://ghcr.io/stakater/public/charts/tenant-operator \
    --version "$MTO_VERSION" -n multi-tenant-operator --create-namespace \
    --set 'webhook.manager.env.bypassedGroups=system:masters' --wait
  ```

  Then it turns on Template Operator v2 in `Managed` mode in the
  `IntegrationConfig`, waits for its webhook and for the `Tenant` CRD, and
  applies the two fixture tenants.
- `TO_SRC` stays for a local run against a Template Operator source tree. In
  CI, the Template Operator is the one the Multi-Tenant Operator ships, so
  the job tests what a customer installs.
- `.github/workflows/live.yaml`: on `pull_request` and on `push` to `main`;
  one job on `ubuntu-latest` (amd64, so nothing is emulated); installs
  `kind`, `kubectl` and `helm` at pinned versions; runs `make live`; uploads
  `hack/lab/.state/results-*.md` as an artifact, also when the job fails,
  and writes the versions it ran (Multi-Tenant Operator, Template Operator,
  Istio) to the job summary. It needs no secret, so it runs the same for a
  pull request from a fork.
- `docs/method.md`: the row "The live checks run by hand" moves out of
  "Known enforcement gaps" when this story is done. `hack/lab/README.md`:
  a section "In CI".

The default `CHECKS` list runs. The `--only` checks stay out of the pull
request job: `scale` is a measurement, `keys` takes about 15 minutes,
`entry` and `scope` need the router from `hack/lab/router/setup.sh`. A
nightly run of `entry`, `scope` and `keys` is a follow-up, not this story.

What is NOT changing: the checks themselves, the chart, the values, the
render tests, `make verify`.

## Tests (red first)

- Seen to fail: on a throwaway branch, one commit removes the backend lock's
  `DENY` from the chart. The `live` job must fail, and the results artifact
  must name `check_backend_lock` with AC-ISO-5. The pull request for this
  story links that red run. Then the commit is dropped.
- Never passes silently: when a step before `chart-test` fails (the lab, the
  Multi-Tenant Operator, the chart), `make live` exits non-zero and says
  which step; a run with zero results is a failure, not a pass.
- The fixture: after `lab.sh mto`, `kubectl get tenants` lists `team-y` and
  `team-z`, and nothing else.

## Out of scope

- The upgrade test (an install from `main`, then this branch, with the same
  objects and traffic kept): story G.10, which reuses `make live`.
- Making `live` a required status check: story DX.1 covers `verify`; `live`
  joins the same list once it is stable for two weeks.
- The OpenShift run: story G.38.
- Hardened, pinned images in the lab: story DX.5.
- Moving the runner to pytest: not needed. The runner already exits 1 on a
  failure and writes one results file.
- The 23 fixed `time.sleep` calls in `chart_checks.py`: they stay. A check
  that turns out flaky in CI gets an `until` in its own pull request. The
  exception is a check that blocks this story's first green run: G.3 read the
  child's Ready status once, right after the rate limit check installs the
  chart again, and now waits for it (2026-12-21).

## Open questions (answer before 👍 Approved)

1. **Which Template Operator.** The lab's documented runs built it from
   source (`TO_SRC`). If a default check needs a Template Operator fix that
   the shipped version lacks, list the check and its fix here, and decide:
   wait for the release, or test against a published development image.
1. **Run time.** Not measured yet. If one run is over 30 minutes, split the
   checks into two parallel jobs, each on its own lab.

## Done means

The roadmap Done line, plus: `make verify` green; the red run on a broken
commit linked from the pull request; one green run on `main`; the results
artifact kept; `hack/lab/README.md` and `docs/method.md` updated; the
measured run time written into `hack/lab/README.md`. No chart change, so no
golden and no version bump.
