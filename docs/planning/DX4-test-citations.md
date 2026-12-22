# DX.4 — Every acceptance scenario names its test

Story: `docs/roadmap.md` DX.4 (status must be 👍 Approved before this
doc is implemented; the user approved the start on 2026-12-22, and the
marker stays as a code owner sets it). Acceptance: none new. The story
checks the ids that `docs/acceptance.md` already defines.

## Why (one paragraph)

`docs/acceptance.md` is the security contract: 68 scenarios, each with an id
such as `AC-ISO-5`. A test says which scenario it proves by naming the id:
the lab checks pass it to `expect(...)`, the render checks name it in the
check's comment. Nothing checks that every scenario has such a test, so a
scenario can stay untested with nobody noticing (`docs/method.md`, "Known
enforcement gaps"). A quick survey found 12 scenarios with no live test;
the computed list (below) is 20, because 8 more have a render or lab check
that does not name the id. After this story, `make method` fails when a
scenario has no test and no dated exemption.

## Governing constraints

- `docs/method.md`, "The checks check": every guard in
  `hack/check_method.py` has a test that fails without it.
- `hack/chart-render-tests.sh`, rule 1: a check that can pass on its own
  failure is worse than no check. Here: if no scenario is found in
  `acceptance.md`, the check fails; it never passes on an empty list.
- `hack/check_method.py` is deterministic and stdlib only. No new tool, no
  new dependency, no new command: the rule joins `check_method.py repo`, so
  `make method` and CI run it with no change to the Makefile or workflow.
- CLAUDE.md "Public repository": the exemption file names fixture ids and
  story codes only.
- Method invariant 3, honesty: an exemption says why there is no test. Where
  a check for the area exists but does not name the id, the row says "may
  cover", not "covers": nobody has yet read that check against the scenario.

## Design

### What is a scenario

A line of `docs/acceptance.md` that starts with two asterisks, the id, a
space and an em dash, for example
`**AC-ISO-5 — The backend answers only its tenant gateway, ...**`.
An id that is only mentioned in prose (`... as AC-ISO-6 says`) is not a
definition. Today the 68 defined ids and the 68 mentioned ids are the same
set, but the rule must not depend on that.

### What is a citation

**The id, as a whole word, appears in a test file.** `AC-ISO-1` inside
`AC-ISO-15` is not a citation of `AC-ISO-1`. The test files are one list in
`check_method.py`:

| Glob | What it is |
|---|---|
| `hack/chart-render-tests.sh` | the render checks |
| `hack/render-fixtures/*.yaml` | the render cases: each case is an expected result |
| `hack/lab/lib/*checks.py` | the kind lab checks: `checks.py`, `chart_checks.py`, `to_checks.py` |
| `test/openshift/*.bats` | the OpenShift checks of story G.38; no file yet, so the glob matches nothing today |

Left out, on purpose:

- `hack/lab/lab.sh`: the runner. It names AC-OPS-4 where it saves
  objects before an upgrade; it asserts nothing.
- `hack/lab/chart/fixture.yaml`: fixture data. It names AC-LIFE-3 to say
  which check uses a tenant; it asserts nothing.
- The chart (`charts/`): it is the product, not a test. A template that
  names AC-ISO-6 in a comment proves nothing.
- `docs/`: a planning doc or a validation report is a record of one run,
  not a test that runs again.
- `hack/test-cluster/smoke-test.sh` and the Go tests under `hack/`: they
  name no scenario id today. G.38 replaces the smoke test with
  `test/openshift/*.bats`. A Go test that starts to name ids gets a glob
  then.

Today the two setup files name only ids that a test also names, so leaving
them out changes no result.

**What this rule misses.** It can't tell an assertion from a comment. An id
in a comment above a check that tests something else counts, and so does an
id left behind when a check is deleted. The render checks today name their
ids only in comments (`8. listener — AC-R-5`), so a stricter rule, such as
"only the first argument of `expect`", would drop every render citation and
need the render harness changed first. **Good enough for now**: the goal is
that a scenario with no test can't be forgotten. A false citation needs a
person to write the id into a test file, and review sees that. If review
finds false citations, a stricter rule is a new story.

It also doesn't check that the test runs or passes: the lab checks run by
hand until DX.3, and the OpenShift checks don't exist until G.38.

A test that names an id which is not a scenario (today: AC-EXT-3 in
`chart_checks.py`) is not this story's rule; see Out of scope.

### The exemption file

`docs/test-exemptions.md`: a short intro, then one table row per scenario
that has no test:

```markdown
| Scenario | Story | Expires | Why |
|---|---|---|---|
| AC-OPS-3 | G.10 | 2027-03-19 | No run of the suite before and after a Service Mesh minor upgrade. |
```

- **Story**: a story code in `docs/roadmap.md`, the one that will add the
  test. The rule: the open story whose Done line names the scenario; when
  only a Done story names it (G.1 for AC-ISO-1, AC-ISO-9, AC-LIFE-5), G.38,
  the story that runs the acceptance suite live, and the row says so.
- **Expires**: an ISO date. The row is valid up to and including that date.
- **Why**: one line. When a render or lab check for the area exists but
  does not name the id, the row names that check with "may cover".

`make method` fails, with a message that names the id and what to do, when:

1. a scenario is named by no test file and has no row;
1. a row's date is in the past (expired);
1. a row's date is more than 90 days after today;
1. a row names a story code that is not in `docs/roadmap.md`;
1. a row names an id that is not a scenario in `acceptance.md`;
1. a row names a scenario that a test now names (a stale row: delete it);
1. a row that starts `| AC-` is not in the form above, or its date is not a
   real date;
1. a scenario has two rows;
1. `acceptance.md` defines no scenario at all.

Rules 7 to 9 stop a typo from turning the check off silently.

**The check reads today's date.** So a row turns `make method` red, in CI
and on every laptop, on the first day after its date, with no commit. That
is intended: the date is the promise, and a broken promise must be loud.
The fix is the test, or a new row with a new date and a reason, which a
reviewer sees in a pull request. The 90-day limit stops a row from being a
"never". CI runs in UTC, so the first list uses 2027-03-19, a few days
inside the limit, and no time zone can see it as 91 days ahead.

### Files

- `hack/check_method.py`: `TEST_FILES` (the globs above), `ACCEPTANCE`,
  `EXEMPTIONS`; `scenario_ids(text)`, `citations(root)` (id → the test
  files that name it), `exemption_rows(text)`, and
  `check_scenarios(root, codes, today)`, called from `check_repo(root,
  today=None)`, where `None` means `date.today()`. Tests pass a fixed date.
- `hack/test_check_method.py`: the cases below; `base_files` gains a small
  `acceptance.md` and a lab check file, so every existing case still runs
  against a clean base.
- `docs/test-exemptions.md`: new, with the computed list.
- `docs/method.md`: a row in "Practices, and where each is enforced" that
  says how the rule works; the DX.4 row leaves "Known enforcement gaps";
  the `make method` comment in "Running the checks".
- `docs/acceptance.md`: one sentence in the intro: each scenario is named by
  a test, or listed in `test-exemptions.md`, and `make method` checks it.
- `docs/roadmap.md`: the DX.4 story gets its "Planning:" line, and its first
  list is corrected to the computed one. Its status marker does not change.
- `Makefile`: the `method` target's help text.

What is NOT changing: the checks themselves, the chart, the render harness,
CI, `CLAUDE.md`.

### The first list, computed

The tool's list on 2026-12-22, 20 scenarios: AC-AUTH-12, AC-ISO-1,
AC-ISO-3, AC-ISO-4, AC-ISO-8, AC-ISO-9, AC-ISO-14, AC-LIFE-1, AC-LIFE-5,
AC-MIG-2, AC-MIG-3, AC-MIG-4, AC-OPS-1, AC-OPS-3, AC-OPS-8, AC-R-1, AC-R-2,
AC-R-3, AC-R-4, AC-R-6. That is the story's 12, plus AC-LIFE-1, AC-LIFE-5,
AC-OPS-8, AC-R-1, AC-R-2, AC-R-3, AC-R-4 and AC-R-6. The survey looked for
live tests; the rule also counts render checks, and these 8 have a render
or lab check for the area that names a story code or nothing, not the id.

## Tests (red first)

Table cases in `hack/test_check_method.py`, `RepoChecks`, run with a fixed
today (2026-12-22). Written first and seen to fail.

| Case | Want |
|---|---|
| a scenario no test names | error naming the id and `test-exemptions.md` |
| the id named in each of the four globs (four cases) | clean |
| the id named only in `hack/lab/lab.sh` | error: not a test file |
| a test names `AC-X-12`, not `AC-X-1` | error for `AC-X-1` |
| an id only mentioned in prose in `acceptance.md` | clean: not a scenario |
| `acceptance.md` defines no scenario | error |
| an exempted scenario, 30 days ahead | clean |
| a row valid today, its last day | clean |
| a row expired yesterday | error: expired |
| a row 90 days ahead | clean |
| a row 91 days ahead | error: more than 90 days |
| a row with an unknown story | error naming the story |
| a row for an id that is not a scenario | error |
| a row for a scenario a test names | error: stale, delete the row |
| a row not in the form | error |
| a row with a date that does not exist (2027-02-30) | error |
| a scenario with two rows | error |

Each guard has a case that fails without it ("The checks check").

On the real repo, in a scratch copy: delete one row of
`test-exemptions.md`, and `make method` fails with a message that names the
id and says what to do. That output goes into the pull request.

## Out of scope

- A test that names an id which is not a scenario: today AC-EXT-3, a lab
  check in `chart_checks.py` with no scenario in `acceptance.md`. A reverse
  rule (every id a test names is a scenario) is a small follow-up; it needs
  AC-EXT-3 written into `acceptance.md` or renamed first.
- Reading the "may cover" checks against their scenarios and adding the ids:
  each row's story, or one small pull request that empties the render rows.
- A stricter citation rule (assertions only, not comments): a new story if
  review finds a false citation.
- Running the cited checks in CI: DX.3 (kind lab) and G.38 (OpenShift).

## Done means

The roadmap Done line, plus: `make verify` green; the red test run seen,
then green; on a scratch copy of the repo, a deleted row seen to fail
`make method` with the id and what to do; `docs/method.md`,
`docs/acceptance.md` and `docs/test-exemptions.md` updated; the DX.4 story
links this doc. No chart change, so no golden and no version bump.
