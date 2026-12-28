# The method — vision → story → plan → red → green → verify → validate → review

How this extension is built. It is the same customised, BMAD-derived method we
run in our other projects (kube-ward, kube-census, Hestia, and the Vault
Community extension), adapted to a Helm extension whose security is only proven
on a live cluster with Service Mesh (a kind lab first, then OpenShift). It is **not
aspiration**: every practice below is enforced *somewhere concrete* — a CI
check, a `make` target, a code-owner review, an immutable doc — and the
"Enforced by" column says where. Where a practice is *not yet* enforced
mechanically, this document says so, and the gap is a story rather than a
footnote.

## The loop

```mermaid
flowchart LR
  V[Vision and value<br/>vision.md] --> S[Story<br/>roadmap.md]
  S -->|approval gate| P[Planning doc<br/>planning/ from TEMPLATE.md]
  P --> R[Red<br/>failing render test or acceptance check]
  R --> G[Green<br/>change the chart]
  G --> VER[Verify<br/>make verify, docs updated, PR]
  VER --> VAL[Validate<br/>acceptance scenarios on a live cluster]
  VAL --> REV[Review<br/>adversarial /code-review + code owner]
  REV -->|defects and findings become stories| S
  ADR[ADRs, immutable] -.->|constrain| P
  KB[gateway-baseline.md] -.->|facts| P
```

Two loops. The **inner loop** (story → plan → red → green → verify) ships one
story. The **outer loop** validates on a live cluster against `acceptance.md`
— the security contract is only proven with real tokens through a real
gateway, not by green render tests — and turns every finding into a story. A
fix is only done when a regression test pins the behaviour it fixed.

## Practices, and where each is enforced

| Practice | Lineage | Here | Enforced by |
|---|---|---|---|
| Spec first | spec-driven development | vision → story → planning doc **before** chart changes | `make method`: an 🔨 In progress or ✅ Done story fails without a planning doc that cites it |
| Story-driven | user stories | house format, lifecycle marker, **Done:** line, acceptance ids | `make method`: unknown status, wrong marker, duplicate code, or a missing Done line past Draft fails |
| One story at a time | WIP limit (kanban) | end to end, walking skeleton first | `make method`: more than one 🔨 In progress fails |
| Approval gate | human in the loop | 📝 Draft → 👍 Approved only by a human | `.github/CODEOWNERS` owns `docs/roadmap.md` and `docs/adr/`; branch protection requires a code owner's review |
| PRs trace to a story | traceability | every PR cites its story code | PR workflow: `check_method.py pr-body` fails without a known code or `No story: <reason>` |
| Every scenario has a test | traceability | each scenario in `acceptance.md` is named by a test, or has a dated row in [`test-exemptions.md`](test-exemptions.md) | `make method`: a scenario id that no render check, render case, lab check or OpenShift check names, and that has no row, fails; so does a row past its date or more than 90 days ahead, a row with an unknown story or id, and a row whose scenario a test now names. The check reads today's date, so an expired row turns CI red on its own |
| Immutable decisions | ADRs (Nygard) | `docs/adr/`, superseded never edited | PR workflow: `check_method.py adr-diff` fails if an Accepted ADR changes beyond `Superseded by ADR-NNNN`; `make method` checks status values and the index |
| Test first | TDD (Beck) | a failing render test (golden, schema, security-baseline check) or acceptance check before the change | `make charts` in `make verify` (on the code branch, from G.1): the render harness (golden, emission, listener, CRD validation, …) with its guards mutation-tested; review for test-first order |
| Green before done | Definition of Done | `make verify` green, output seen | `make verify` locally; the same target in CI on every PR |
| Docs move with the code | docs as source of truth | a change that leaves `docs/` stale is unfinished | `make lint` (markdownlint) and `make links` (every relative link resolves); review |
| Facts before design | evidence over inference | product behaviour cited to `gateway-baseline.md` rows; unknowns marked VERIFY | review; G.0 |
| Live validation | acceptance testing | acceptance scenarios with real tokens through a real gateway | validation report per phase; on OpenShift, the `openshift` workflow runs `test/openshift/` (`make openshift`) nightly and on each release tag (G.38) |
| Upgrades prove themselves | upgrade testing | the chart of a pull request's base, upgraded to the branch's and rolled back under a caller; no tenant object changes or is replaced, then the live suite | the `upgrade` job of the `live` workflow, on each pull request (`make live-upgrade`, G.10) |
| Adversarial review | multi-agent verification | `/code-review`: independent finders → cross-verified findings | the review flow; a code owner's approval |
| The checks check | mutation testing | every guard in `hack/check_method.py` has a test that fails without it | `make test`, in CI |
| Public repo hygiene | — | no customer name, host, cluster or realm in any file | review; `CLAUDE.md` rule |
| Tests run only approved images | supply-chain hygiene | every image the lab and the tests name is on Stakater's approved list by digest, on the platform list, or has a dated row in [`test-images.md`](test-images.md) | `make method`: `check_images.py` fails on any other image, on a row past its date or more than 90 days ahead, on a row no file needs, and on a scan that finds no image; the approved list is read at the commit `hack/hardened-images.env` pins |
| Honesty | — | "not verified" beats a confident guess | review |

### Known enforcement gaps (tracked, not hidden)

| Gap | Until it closes | Story |
|---|---|---|
| The `verify` check is not yet a required status check, so a red PR can still be merged | reviewers don't merge red | DX.1 |
| Nothing runs on each local edit (kube-ward has a PostToolUse hook) | `make verify` before pushing; CI is the backstop | DX.2 |

## Story lifecycle

**📝 Draft** — written down so it isn't lost; explicitly *not* agreed. May be
re-scoped or killed; killing a weak Draft is the method working. →
**👍 Approved** — a human said build it. The gate exists because
comply-by-default is the failure mode: an unapproved story never starts. →
**🔨 In progress** — one at a time, end to end, with its planning doc
committed. → **✅ Done** — the Done line met, `make verify` green, the planning
doc linked from the story.

## The planning doc is a context capsule

`planning/TEMPLATE.md` is the contract: a cold session, with no memory of this
conversation, must be able to execute the story from the planning doc alone —
the why, the governing ADRs and baseline rows, the exact files, the tests (red
first), and what is out of scope. If a planning doc needs its author present to
be actionable, it isn't done. Its first line after the title is
``Story: `docs/roadmap.md` <code>``; `make method` fails without it.

## Relationship to BMAD

This is BMAD (the spec-driven, multi-agent framework) with the same deliberate
customisations as our other projects:

- BMAD's brief and PRD ↔ `vision.md`, `concepts.md` and `roadmap.md`.
- BMAD's architect phase ↔ **immutable** ADRs (BMAD's architecture doc is
  mutable; ours are append-only and superseded, never edited) plus `design.md`.
- BMAD's story files ↔ our **story + planning-doc** pair, with the
  context-capsule discipline and an explicit Draft → Approved gate.
- BMAD's QA gate ↔ `make verify` in CI, live validation against
  `acceptance.md`, and a multi-angle `/code-review`.

What we keep our own: **persistent memory and human gates instead of persona
handoffs** (one agent, multi-agent only where fan-out pays — review);
**immutable ADRs**; and an **outer loop** driven by live validation and
regression tests rather than personas signing off.

## Invariants of the method itself

1. **No chart change without a red test or acceptance check that demanded it.**
1. **No implementation without a committed plan; no plan without a story; no
   story built without approval.**
1. **Honesty over completeness** — "couldn't verify / not assessed" beats a
   confident guess, in status reports and docs alike. A claimed fix with no
   regression test is a Draft claim.
1. **Docs are the source of truth and move with the code** — a change that
   leaves `docs/` or an ADR stale is unfinished.
1. **Decisions are immutable once accepted** — change your mind by superseding
   an ADR, not editing it.

## Running the checks

```sh
make verify   # lint + links + method + test (+ charts on the code branch, from G.1): the Definition of Done gate
make method   # roadmap, planning docs, ADRs, and a test or exemption per scenario
python3 hack/check_method.py adr-diff --base origin/main   # what CI runs on a PR
python3 hack/check_images.py   # the images the tests name (test-images.md); make method runs it too
```

## When a product changes

Service Mesh (Istio), Gateway API or Template Operator:

1. Update `gateway-baseline.md` (version, changed rows, new VERIFY items).
1. Re-run the acceptance suite on the new version (a Service Mesh minor:
   the upgrade suite of G.40).
1. Supersede any ADR whose context changed.
