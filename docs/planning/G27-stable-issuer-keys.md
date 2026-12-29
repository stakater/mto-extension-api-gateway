# G.27 — Stable issuer keys

Story: `docs/roadmap.md` G.27 (📝 Draft: the status changes only when the
user approves it). Acceptance: AC-AUTH-1 (a valid token passes), with the
live check of this story: a realm import and a key rotation refuse no token.

## Why (one paragraph)

Each tenant gateway checks tokens with the keys that Istio's control plane
last read from the issuer (M19). A Keycloak realm imported again without its
own key gets new signing keys, and every caller of every API that trusts the
realm gets `401` until the next key reload, up to 3 minutes. Today's per-API
gateways restart their pods after a realm import (`realmRevision`, parity.md);
the tenant gateway does not restart. So the platform needs a signing key that
stays the same across imports, and a way to change it with no refused call,
proven on the lab before the first realm move.

## Governing constraints

- ADR-0004: the gateway trusts the issuers the platform registers; their keys
  come from `jwksUri` (or `jwks`); a key change refuses tokens until the
  reload.
- M19: istiod fetches each `jwksUri` and reloads it every
  `PILOT_JWT_PUB_KEY_REFRESH_INTERVAL`; the platform sets 3 minutes.
- ADR-0001: no chart change is needed; the chart already renders `jwksUri`.
- Keycloak 26.4.7 (measured on the kind lab with `keycloak.py proof`; the
  sources are in `docs/issuer-keys.md`): a realm that brings a key provider gets no generated keys on
  import; the `kid` is the SHA-256 thumbprint of the public key; the key set
  lists enabled keys only; the active key signs, a passive key never; no
  active RS256 key makes Keycloak create a fallback key.

## Design

No chart change. The deliverables are a runbook and live checks:

- `docs/issuer-keys.md`: the pinned key in the realm import (one `rsa` key
  provider), and the rotation by overlap in three steps with their waits.
- `hack/lab/keycloak/keycloak.yaml`: a lab Keycloak (start-dev, the image
  pinned by digest) in the namespace `default`, with the issuer
  `https://idp-k.lab/realms/apis` fixed by its hostname setting.
- `hack/lab/lib/keycloak.py`: imports the realm `apis` with a pinned key or
  with Keycloak's own keys, mints client-credentials tokens, adds, activates
  and removes keys, and `proof` checks the Keycloak side alone.
- `hack/lab/lib/chart_checks.py` `check_keys`: registers the realm as issuer
  `k` (its `jwksUri` in the cluster) for team-y, and runs the phases below
  while a caller calls `orders` every second with a token renewed every
  20 seconds.

## Tests (red first)

The control is the red test: an import without a pinned key must refuse
calls, or the other phases prove nothing.

| Phase | Want |
|---|---|
| the realm deleted and imported again, key 1 pinned | every call `200` |
| key 2 published, passive, for more than the key reload | every call `200` |
| key 2 signs, key 1 still published, for more than the token life | every call `200` |
| key 1 removed | every call `200`; the caller's tokens moved from key 1 to key 2 |
| control: the realm imported with Keycloak's own keys | some calls `401` (else the check fails) |

## Out of scope

- The Red Hat build of Keycloak and its operator's realm import: same realm
  format, not run on the lab.
- A Keycloak with several pods and a shared database.
- Making the key reload shorter, or Envoy's own key fetch
  (`PILOT_JWT_ENABLE_REMOTE_JWKS`): mesh settings, not this chart's.
- The realm chart's own pinned-key option: the runbook gives the realm JSON;
  the chart is the customer's.

## Done means

The roadmap's Done line for G.27, plus: `make verify` green; no chart change,
so no golden change and no Chart.yaml bump; docs updated
(`docs/issuer-keys.md`, ADR-0004, design §12, migration.md, parity.md);
`hack/lab/lab.sh chart-test --only keys` passes on the kind lab, with the
control refusing calls.

Found after the first lab runs: in 2 of 4 runs, one call got `503` (not
`401`) after key 2 was published, and the row "key 2 published" failed. The
key change did not cause it. It is a race between the gateway's kept
connection and the lab backend's 5 s idle timeout, and it comes with no key
change (`docs/validation/drop-4.md`, The keep-alive race). The fix is story
G.41 (template version `1.5.0`). On team-y's `1.0.0`, this row can fail.
