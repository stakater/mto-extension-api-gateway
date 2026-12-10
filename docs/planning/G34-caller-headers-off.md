# G.34 — A team can turn the caller headers off

Story: `docs/roadmap.md` G.34 (📝 Draft: the status changes only when a
human approves it). Acceptance: AC-AUTH-4 and AC-KNOB-3, amended for the
headers off. Drop 7, with G.37, which shares template version `1.4.0`.

## Why (one paragraph)

The tenant gateway sets two headers from the token on every call: the
caller (`auth.headers.caller`, `x-sub`, from `azp`) and the roles
(`auth.headers.roles`, `x-roles`, from `allowed_apis`). Today each API's
per-API gateway chart chooses them: some backends get them, some don't. An
API that moves to its tenant gateway (G.9) must give its backend the same
headers as today (AC-MIG-3), so the choice belongs to the team, on its
gateway request, as its other settings (ADR-0012). It is not a platform
value: on one cluster, both kinds of backend exist.

## Governing constraints

- ADR-0012 (Proposed; this story edits it in place): a team tunes its
  gateway with validated settings, never with security settings. Turning
  the two headers off removes information from the backend, not a check:
  the token check, the API rule and the header filter stay. The names stay
  reserved, so a claim header can't take them.
- ADR-0015: a new behaviour is a new template version, `1.4.0`. `1.0.0`
  to `1.3.0` render as before; `1.4.0` without the setting renders as
  `1.3.0`, but the version label.
- ADR-0003, ADR-0004, CLAUDE.md invariant 1: the strip filter is one of the
  three platform `EnvoyFilter`s; it removes the caller's copies of both
  names, in both spellings, before the token check, also with the headers
  off, so a backend that later trusts one never gets a forged copy.
- ADR-0005, ADR-0006: the API rule requires the caller claim (`azp`) and
  reads the roles from the token, not from a header.
- Design §3.3: the rate limit reads the roles from the token's metadata
  (`jwt_authn`), not from `x-roles`.
- CLAUDE.md invariant 7: the `api-gateway` Template's open parameters are
  `version` and the team settings; the render test `params` holds it, and
  the requests admission policy lists the same names.

## Design

Chart `charts/mto-extension-api-gateway-bootstrap`:

- `templates/_helpers.tpl`: `shippedVersions` is
  `["1.0.0","1.1.0","1.2.0","1.3.0","1.4.0"]`.
- `files/settings-check.tpl`, the contract `settingsCheck` (single pass,
  one block per setting, `refused` maps a name to its reason, a refused
  setting keeps its default): a new input `.version` (the owner request's
  version), and the setting `callerHeaders`. Absent, `""` or `on`: on.
  `off`: off from `1.4.0`; on an older version refused with "off needs
  version 1.4.0 or later of the gateway; it uses 1.3.0, so the gateway
  still sets the caller and roles headers", and the headers stay on. Any
  other value: refused, `"%q is not on or off"`. Read with `valueFrom`:
  refused, as the other settings. A new output field `callerHeaders`
  (`true` or `false`).
- `files/parent-gotemplate.tpl`: the parent reads `callerHeaders` from the
  requests with the other settings, and gives `settingsCheck` the owner's
  version. The child's `settings` parameter (JSON) gains `callerHeaders`.
  The team Template `api-gateway` declares `callerHeaders` (default `on`).
- `files/policy-gotemplate.tpl`: with `callerHeaders` false, the
  `RequestAuthentication`'s rules have no `outputClaimToHeaders` entry for
  the two names; with no claim header left, no such key:

  ```yaml
  jwtRules:
    - issuer: "https://sso.example.com/realms/apis"
      fromHeaders:
        - name: Authorization
          prefix: "Bearer "
      outputClaimToHeaders:        # only the team's claim headers
        - header: "x-client"
          claim: "client_id"
  ```

  The status `ConfigMap` `mto-api-gateway-apis` adds the settings line
  `callerHeaders: off`.
- `templates/20-admission.yaml`: the requests policy lets a gateway request
  set `callerHeaders`; its value is checked by `settingsCheck`, as
  `correlationId`'s is.

Not changing: the strip filter (`$strip` keeps both names, in both
spellings), the reserved names in `settingsCheck`, the API rules, the rate
limit, the correlation ID, every object of a tenant below `1.4.0`, and the
names of every object.

## Tests (red first)

Render (`hack/chart-render-tests.sh`), written before the change:

- `hack/render-fixtures/settings-cases.yaml` (check 22): `off`, `on`,
  `off` on `1.3.0` (refused, with both versions), `OFF` and `no` (refused),
  `valueFrom` (refused), and a claim header to `x-sub` or `x-roles` with
  the headers off (still refused).
- Check 34 `callerheaders`, on the main fixture with `team-a` (claim
  headers) and `team-b` (none valid) on `1.4.0` with `off`, `team` on
  `1.3.0` with `off`, `1234` on `1.0.0`: the `callerHeaders` the parent
  gives each child; each child's token headers (team-a: only `x-client`
  and `x-subject`; team-b: no `outputClaimToHeaders` key; team and 1234:
  both names); the strip filter of team-a and team-b still has `x-sub`,
  `x_sub`, `x-roles`, `x_roles`; every other object as with the headers on
  (the rules, the rate limit, the Telemetry, the status but its settings
  line); the API rules closed; the rate limit filter reads `jwt_authn`
  metadata and names no `x-roles`; the status lines; the refusal on
  `1.3.0`; the children validate against the CRDs; `1.4.0` without the
  setting renders the entry fixture's team-b as `1.3.0`, but the version.
- Mutations that must fail the check: the headers always set; a filter that
  drops both names with the headers off; the key kept with no entry; no
  status line; the version gate opened on `1.3.0`; any value but `on` taken
  as off; a parent that gives the check another version than the owner's.
- For the shipped `1.4.0`: checks 1 (the child Template), 2 (the open
  parameters), 6 (the versions in a refusal), 21 (the pinned versions, and
  the admission case with the five settings), 29 and 30 (the version
  lists).

Live (`hack/lab/lib/chart_checks.py`, `check_caller_headers`, run by the
lead): team-y on `1.4.0` with `callerHeaders: "off"` and a claim header; a
caller with a valid token that also sends `x-sub` and `x-roles` gets
`200`, the echo backend reports neither, and the claim header is set from
the token; with `on`, both come from the token.

## Out of scope

- A platform value that turns the headers off for every tenant: the
  choice is per team (decided 2026-12-10).
- Other header names for the two headers: `auth.headers` is a platform
  value already.
- G.37, the default access log, in the same drop and the same version.

## Done means

The roadmap Done line of G.34; `make verify` green (check 34 and its
mutations, the new settings cases); the golden regenerated for the
intended change only, and the frozen `golden-1.0.0.yaml` unchanged; the
docs updated: ADR-0012 and ADR-0015 (in place, both Proposed), the design,
parameters, team guide, migration, acceptance (AC-AUTH-4, AC-KNOB-3),
parity, `charts/README.md`; the lab check written. The chart version in
`Chart.yaml` is not bumped: nothing is released yet.
