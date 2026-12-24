# CLAUDE.md

Guidance for working in this repository.

## What this is

**The API Gateway extension for the Multi-Tenant Operator.** It lets every
Multi-Tenant Operator `Tenant` ask for its own API gateway on OpenShift, with
one `TemplateInstance` in the namespace where the gateway should
run (ADR-0002): a Gateway API
`Gateway` on OpenShift Service Mesh 3, with the platform's security baseline
built in as Istio policies plus three platform-owned `EnvoyFilter`s — token
check, allowed-API rule, caller headers set from the token, rate limit tiers —
and a mesh lock
that makes the gateway the only way to the backend. An API team publishes an
API with a `TemplateInstance` of `api`, which renders its `HTTPRoute`.

It reuses the shape of `stakater/mto-extension-vault-enterprise`: a bootstrap
chart, Template Operator v2 objects, the parent fan-out of one child per
`Tenant` (ADR-0001, ADR-0013).

## Status: drop 1 for a pilot, render-tested and lab-tested

Drop 1 is built on the code branch `feat/drop1-test-release` (from the design
branch `design/review-gaps-and-versions` and the G.1 chart): the bootstrap
chart (`charts/mto-extension-api-gateway-bootstrap`) publishes the
`api-gateway` and `api` Templates, makes one policy child per tenant (token
check, header strip filter, one ALLOW per API, optional passthrough Routes),
and renders the root-namespace token floor and default deny and the request
admission policies. The drops are in `docs/roadmap.md`. It passes
`make verify` and the kind lab (`hack/lab/lab.sh chart-test`).
**G.0, the OpenShift spike, is not done**: `docs/test-cluster.md` tries
drop 1 on an OpenShift test cluster, and `test/openshift/` (`make openshift`,
story G.38) runs the public tutorial's flow there as bats tests.
Nothing is released.

`make verify` gates every PR: markdownlint, relative links, the method checks
in `hack/check_method.py` and their tests. On the code branch, from G.1, it
also runs `make charts` (`hack/chart-render-tests.sh`: render checks, the
golden, and CRD validation against `hack/crds` through `hack/crd-validate`),
which needs helm, yq and Go. CI runs it, plus the ADR-immutability and
story-citation checks. Regenerate the golden only after an intended change:
`make golden` (code branch).

## Invariants — never violate these

1. **Only the three allowlisted platform `EnvoyFilter`s, and no `WasmPlugin`
   or `TrafficExtension`, in any rendered output** (ADR-0003): header removal,
   rate limit, correlation ID. Each selects one tenant gateway, matches only
   `jwt_authn`, `router` or no name, and has no Lua.
1. **The token floor and the default deny live once in the Istio root
   namespace** (ADR-0004): a `DENY` on `notRequestPrincipals` listing every
   issuer the platform trusts, and an `ALLOW` with no rules, both selecting the gateway
   label. Never move them next to a gateway; never give that `ALLOW` a rule.
1. **Gateway policy is rendered by the tenant's child, never by the team's
   request** (ADR-0013): `RequestAuthentication`, filters, `Telemetry`, the
   per-API `ALLOW`s and the backend locks. Tenants can't write gateway policy
   or act as the gateway (ADR-0008). The token check, the API rule and the
   header replacement have no switch. A team has two switches per API, on
   its `api` instance: `rateLimit: "off"` (ADR-0004) and `backendLock: "off"`
   (ADR-0007); the platform can lock either per tenant
   (`rateLimit.lockedTenants`, `backendLock.lockedTenants`), and can exempt a
   whole tenant or one API from the rate limit. The tenant's issuers are a
   per-tenant platform value. An issuer run by one tenant is never trusted for
   another.
1. **An API is an `api` `TemplateInstance`, and its rule checks the host and
   the path** (ADR-0005): the team never writes a route; the template checks
   the parameters, and admission refuses `valueFrom`. The per-API `ALLOW`
   names the route's host and its path (`<path>`, `<path>/*`) or exact
   operations, requires `azp` (other mapped claims are optional), and accepts only the
   API's issuers. APIs on one host whose paths overlap fail closed.
1. **Gateway settings are four validated parameters, never security settings**
   (ADR-0012): `claimHeaders`, `correlationId`, `accessLog`, `traceHeaders`;
   the child validates each value and lists refused ones; a claim header never replaces
   `x-sub` or `x-roles`, and never maps to a name in `headers.refusedTargets`;
   the header filter never removes `authorization` or `host`.
1. **The allowed-API rule is derived and closed** (ADR-0006):
   `api.<tenant>.<api>`, exact or followed by `.`; never a typed pattern,
   never a wildcard. During migration the platform may map an API to its old
   role name; the rule then also takes `<old>-<tier>` as exact values. The
   tier is the caller's role for the API, matched by exact text (ADR-0003),
   never by a pattern and never with Lua.
1. **A team's request decides only where its gateway runs** (ADR-0002); the
   gateway is always `mto-api-gateway`. The `api-gateway` Template's only team
   parameters are `version` and the four settings; every other one is
   `disableOverride`; the tenant comes from the parent's
   `tenantOf`, keyed by the request's namespace, never from the request's
   labels; one request per tenant owns the gateway; the Template syncs
   `strict`. The render tests' `trust` and `params` checks hold this.
1. **A team request renders only into its own namespace**; the parent only
   into the platform namespace.
1. **A listener takes only its tenant** (ADR-0002, ADR-0009):
   `from: Selector` on `stakater.com/tenant`, a hostname under the tenant's
   name; never `from: All`. The only listener without a hostname is `entry`,
   for the shared-host prefixes and internal hosts the platform grants
   (ADR-0009).
1. **Every API backend is locked to its tenant gateway, unless its team turns
   the lock off** (ADR-0007): a waypoint per backend namespace and a `DENY` on
   the backend Service, never an `ALLOW`; only the platform's exact open paths
   stay open. **Fail closed:** with the lock on, a backend that can't be locked
   gets no allowed-API rule, so its route serves nothing. Calls to a pod's IP
   bypass the waypoint, as today: a documented limit; the platform can add
   STRICT mTLS per tenant (`backendLock.strictMtlsTenants`). A backend outside the
   cluster (`externalHost`, ADR-0014) has no lock, as today; only the
   extension's own `ExternalName` Service is accepted.
1. **The gateway class is `istio`**, from the ambient mesh's own control
   plane, never `openshift-default` (K1).
1. **Tenants create only `TemplateInstance`s** (ADR-0005, ADR-0008):
   admission refuses their `HTTPRoute`s.
1. **Templates never use sync mode `off`** (T3): an upgrade must reach every
   tenant. **A published version never changes**: every Template
   change goes into a new semantic version, the platform allows versions with
   `versions.allowed`,
   the team chooses its version on its gateway request and the platform never
   moves a team, and object names stay the same across versions (ADR-0015).
1. **The extension never takes over a live object** (ADR-0001, issue #11):
   every object rendered outside `mto-api-gateways` has a name that starts
   with `mto-api-` or `api.` and the label `api-gateway.stakater.com/managed`;
   the admission policy `mto-api-gateway-no-adoption` refuses an update that
   adds the label; the preflight names a reserved name taken by another
   owner.
1. **Templates survive empty lists and missing keys** (T6, T7): a LIST
   parameter's JSONPath is always `.items`, never a `[*]` path, which fails on
   an empty list; an optional key is read with `index` and `default ""`, since
   `index` prints `<no value>` and a field path fails the render.
1. **The bootstrap chart renders the same under Helm and Argo CD** (design
   §9): no `lookup`; required APIs checked with `.Capabilities`; live checks
   only in the preflight hook `Job`, never in a Template. A rate limit
   configuration change creates a new `ConfigMap` and rolls the pods, as
   today (S1).

## Public repository

This repo is public. **No customer name, host, cluster, realm, team name or
token in any file**, including spike findings and fixtures. Use the fixture
names of `docs/acceptance.md` (`team-a`, `orders`, `shop`) and
`*.apis.example.com`. Grep before every push.

## Documentation map

| Doc | What it is |
|---|---|
| `docs/vision.md` | **Read first.** Why this exists, for whom, the value, non-goals. |
| `docs/concepts.md` | Terms, the running example, before and after. |
| `docs/method.md` | How this is built — and where each rule is enforced: story → plan → red → green → verify → validate → review. |
| `docs/roadmap.md` | Phases and user stories with lifecycle status. |
| `docs/acceptance.md` | The security contract as testable scenarios. |
| `docs/design.md` | What is rendered, the baseline and its render check, the allowed-API rule, names, status, limits. |
| `docs/raci.md` | Who owns what — the copy-the-chart world today vs this extension; platform team vs API team. |
| `docs/gateway-baseline.md` | What Service Mesh, Istio, Gateway API, Kuadrant (the alternative) and Template Operator give, with sources; open questions. |
| `docs/diagrams.md` | C4 and sequence diagrams. |
| `docs/adr/` | Architecture Decision Records. |
| `docs/planning/` | One planning doc per story, from `TEMPLATE.md`. |
| `hack/lab/` | The kind lab (G.19): `make lab-up lab-test` checks the platform behaviours the design depends on. |

**ADRs are immutable once accepted.** Supersede, don't edit.

## Workflow for any change (in order)

1. **Story** in `docs/roadmap.md`, 📝 Draft until a human approves.
1. **Planning doc** from `docs/planning/TEMPLATE.md`, committed first.
1. **Red first.** A failing render check or acceptance assertion, then the
   change.
1. **Verify.** `make verify` green, output seen; docs updated in the same
   change, story marked ✅ with the planning doc linked.
1. **Review.** An adversarial `/code-review` before merge, plus a code owner's
   approval (`.github/CODEOWNERS`). Defects found become stories.

The full method, and where each rule is enforced, is `docs/method.md`.

## Conventions inherited from mto-extension-vault-enterprise

Read its `CLAUDE.md` and `charts/README.md`; every rule there applies once the
charts land — the render harness rules (no check that can pass on its own
failure, mutation-test every guard), the live-test rules (assert as the
caller, a denial needs a matching allow), quoted tenant-derived values,
`tenantValues` as the only path to a tenant chart value, version bumps,
vendored CRDs, the skipped-tenants ConfigMap.

## Related extensions

The Multi-Tenant Operator's Service Mesh extension (in design) owns mesh
membership, east-west rules between tenants and the shared platform ingress.
It refuses tenant-created `Gateway`s and filters. This extension must agree
with it on one list of refused kinds (story G.23); neither duplicates the other.

## Boundaries

- Baseline: Service Mesh 3.4, Gateway API v1.5.1,
  Template Operator v2 ≥ 0.0.5. When one changes, update
  `docs/gateway-baseline.md` first, then the design.
- Secrets by reference only. No token, client secret or private key in any
  file.
- Feature branches only; PRs cite the story code (CI fails otherwise) or say
  `No story: <reason>`.
- Write "Multi-Tenant Operator" in full.
