# G.37 — The platform sets a default access log

Story: `docs/roadmap.md` G.37 (📝 Draft: the status changes only when a
human approves it). Acceptance: AC-KNOB-4. Drop 7, with G.34, which shares
template version `1.4.0`.

## Why (one paragraph)

Today each per-API gateway chart writes an access log to one common
provider when the API's values set nothing. On the tenant gateway, a team
gets an access log only when its gateway request names a provider
(`accessLog`, ADR-0012): an API that moves (G.9) loses its log unless its
team sets one. One platform value, `telemetry.defaultAccessLog`, gives
every gateway the same default as today, and a team can still choose
another provider of the list, or turn the log off.

## Governing constraints

- ADR-0012 (Proposed; this story edits it in place): `accessLog` is a team
  setting, validated against `telemetry.accessLogProviders`. The default is
  a provider of that list, so the install fails when it is not. A refused
  setting keeps its default; from `1.4.0` that default is the platform's.
  The access log is not a security setting: a team may turn it off.
- ADR-0015: a new behaviour is a new template version, `1.4.0` (shared with
  G.34). Below `1.4.0` nothing changes. With the value empty, `1.4.0`
  renders as `1.3.0`, but the version label.
- ADR-0013, CLAUDE.md invariant 3: the tenant's child renders the
  `Telemetry`, from the settings the parent checked.
- Istio: a `Telemetry` with `accessLogging` names an extension provider of
  the mesh configuration (Istio's built-in `envoy` writes to the proxy's
  standard output). The mesh itself logs nothing by default (measured on
  the kind lab, `check_settings`), so with no `Telemetry` the gateway logs
  nothing.

## Design

Chart `charts/mto-extension-api-gateway-bootstrap`:

- `values.yaml`, `values.schema.json`: `telemetry.defaultAccessLog`
  (string, default `""`, a provider name or empty).
- `templates/_helpers.tpl`: the install fails when the value is set and is
  not one of `telemetry.accessLogProviders`, and names both.
- `templates/30-parent-template.yaml`: `teamSettings.defaultLog` is the
  value.
- `files/settings-check.tpl`, the contract `settingsCheck`: a new input
  `.defaultLog`. For `accessLog`, from `1.4.0` (`.version`, G.34): absent
  or `""` gives `.defaultLog`; `off` gives none; a provider of the list
  gives it; a refused value (not in the list, or read with `valueFrom`)
  gives `.defaultLog`. Below `1.4.0`, as before: none for each of them. A
  new output field `accessLogDefault`: `true` when `accessLog` is the
  platform's default.
- `files/parent-gotemplate.tpl`: gives `settingsCheck` the default. The
  team Template `api-gateway` declares `accessLog` with an empty default
  (it was `off`, which was not true once the platform has a default), with
  a comment that says what empty means.
- `files/policy-gotemplate.tpl`: the `Telemetry` as before, from
  `accessLog`; the status line is `accessLog: envoy (platform default)`
  when it is the default:

  ```yaml
  apiVersion: telemetry.istio.io/v1
  kind: Telemetry
  metadata:
    name: mto-api-gateway-telemetry
  spec:
    selector:
      matchLabels:
        gateway.networking.k8s.io/gateway-name: mto-api-gateway
    accessLogging:
      - providers:
          - name: "envoy"
  ```

Not changing: the `Telemetry`'s shape and trace tags; every object of a
tenant below `1.4.0`; a tenant whose request names a provider or `off`.

Changing, on purpose: tracing for a `1.4.0` gateway with no settings. The
default log renders its `Telemetry`, so with `telemetry.tracing.enabled`
that `Telemetry` also sets `telemetry.tracing.samplingPercentage`, and
`accessLog: "off"` removes both (unless `traceHeaders` keep the
`Telemetry`). This is today's per-API charts' behaviour: one telemetry
switch for the access log and the tracing.

## Tests (red first)

Render (`hack/chart-render-tests.sh`), written before the change:

- Check 13: the install fails for a default not in the list, and for a
  default with an empty list. A value that is not a provider name is not
  in the list, whose entries the schema checks, so the default needs no
  pattern of its own.
- `hack/render-fixtures/settings-cases.yaml` (check 22): no `accessLog`
  with a default (the default, `accessLogDefault` true); the same on
  `1.3.0` (none); `off` (none); another provider of the list, and the
  default's own name set by the team (the team's choice); a refused value
  (the default, and the refusal); the same on `1.3.0` (none); a value read
  with `valueFrom` whose text is `off` (the default).
- Check 35 `defaultlog`, with `telemetry.defaultAccessLog: envoy`, `team-a`
  on `1.4.0` with `json-default`, `team-b` on `1.4.0` with `off`, `team` on
  `1.4.0` with nothing, `1234` on `1.3.0` with nothing: what the parent
  gives each child (with the default and without it); the `Telemetry` of
  each gateway namespace; the status lines; the children of `1234`,
  `team-a` and `team-b` and every team and API render as with no default;
  `team`'s child differs only by its `Telemetry` and its status line; the
  `Telemetry` validates against the CRDs; with the platform's tracing on,
  `team`'s `Telemetry` also sets the sampling rate, and with tracing off it
  has the access log only.
- Mutations that must fail the check: the version gate opened on `1.3.0`;
  `off` taken as no value; the parent that gives the check no default; a
  refused value that gets none; a status line with no "(platform default)";
  no sampling for the platform's default; sampling with tracing off.

Live (`hack/lab/lib/chart_checks.py`, `check_default_log`, run by the
lead): the lab's values set `telemetry.defaultAccessLog: envoy`; team-y on
`1.4.0` with no `accessLog` gets a `Telemetry` with `envoy`, and a call is
a line in the gateway pod's log; with `accessLog: "off"`, no
`accessLogging`, and a call is not in the log.

## Out of scope

- A default per tenant: one value for the platform, as today's charts have
  one common provider.
- Log formats and providers: the mesh configuration's, not the
  extension's.
- G.34, the caller headers, in the same drop and the same version.

## Done means

The roadmap Done line of G.37; `make verify` green (check 35 and its
mutations, the new settings and schema cases); the golden regenerated for
the intended change only, and the frozen `golden-1.0.0.yaml` unchanged;
the docs updated: ADR-0012 (in place, Proposed), the design, parameters,
team guide, migration, acceptance (AC-KNOB-4), parity, `charts/README.md`
and the `values.yaml` comment; the lab check written. The chart version in
`Chart.yaml` is not bumped: nothing is released yet.
