# G.7 — Lifecycle

Story: `docs/roadmap.md` G.7 (📝 Draft: the status changes only when the
user approves it). Acceptance: AC-LIFE-2, AC-LIFE-3, AC-LIFE-4, AC-LIFE-6.

## Why (one paragraph)

Drops 1 and 2 showed that a new API is served and a deleted one stops
(`check_lifecycle`), and that the gateway goes with its request
(`check_gateway_lifecycle`). They did not show that nothing is left behind
(the backend lock), that nothing else changes, or what happens when a whole
tenant goes. A platform team can only trust the extension in production when
each delete is complete and touches nothing else, and when a hand edit can't
weaken a gateway: admission refuses it, or Template Operator reverts it.

## Governing constraints

- ADR-0001: Template Operator renders and removes every object; the
  extension adds no controller, so the lifecycle is Template Operator's.
- ADR-0008: sync `strict`; a team or an admin can't change or remove a
  rendered object: admission refuses the change, or Template Operator
  reverts it.
- ADR-0013: the per-tenant child goes with the tenant's last gateway request.
- ADR-0015: the platform's list of tenants and versions,
  `mto-api-gateway-versions`, follows the tenants.

## Design

No chart change. G.7 is a set of live checks on the behaviour that drops 1
to 3 built, and one fix of the lab: tenant `team-z`, which the checks use,
is now in `hack/lab/chart/fixture.yaml` (it was made by hand).

## Tests

Lab `check_lifecycle_g7` (`hack/lab/lib/chart_checks.py`):

- AC-LIFE-2: an `api` instance on a Service of its own (`g7svc`) gets its
  route, its API rule and its backend lock, and serves on its default host;
  deleting it removes all three, and no other object of the tenant changes
  (compared object by object, before and after), except the tenant's API
  list, `mto-api-gateway-apis`.
- AC-LIFE-4: an admin removes the audience from the tenant's
  `RequestAuthentication`: refused at admission (the G.8 policies) or
  reverted; a token for another audience is still refused, a good one
  passes.
- AC-LIFE-6: as `alice`, deleting the `Gateway`, editing its settings
  ConfigMap and deleting an API rule are refused at admission. The delete of
  the request is in `check_gateway_lifecycle`.
- AC-LIFE-3: `team-z` asks for its gateway, which is programmed, with its
  child; deleting the tenant removes the gateway, the child, and its line in
  `mto-api-gateway-versions`. The parent reads the Tenant objects, so the
  gateway goes whether the Multi-Tenant Operator deletes the tenant's
  namespaces or keeps them (it keeps them unless the Tenant sets
  `namespaces.onDeletePurgeNamespaces`); nothing of `team-y` changes and
  its `orders` API serves. The check makes `team-z` again from its saved
  spec.

## Out of scope

- Removing the extension itself (the bootstrap chart): G.10.

## Done means

The roadmap Done line; `make verify` green; the lab's `check_lifecycle_g7`
passes next to the drop 1 and 2 lifecycle checks.
