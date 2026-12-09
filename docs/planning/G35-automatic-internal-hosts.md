# G.35 — An API gets its internal host without a grant

Story: `docs/roadmap.md` G.35 (📝 Draft: the status changes only when a
human approves it). Acceptance: AC-ISO-13, amended for the automatic host.

## Why (one paragraph)

Since G.18, an API answers on an internal host only when the platform
grants the host to its tenant in `gateway.internalHosts`. Today's per-API
gateway charts give every API the host `<name>-<namespace>.<router domain>`
with no platform change. On a cluster with many teams, a grant per team and
per API is work for the platform team, and it is a step that a new team can
wait for. With one platform switch, each API of a served tenant on version
`1.3.0` gets the internal host `<api>-<namespace>.<gateway.internalDomain>`
by itself, with a reencrypt `Route`, as a granted internal host gets. The
platform team then does nothing per team or per API.

## Governing constraints

- ADR-0009 (Proposed; this story edits it in place): a tenant serves only
  the hosts the platform grants. The switch is the platform's grant of one
  host per API, in one fixed form. The checks of a granted internal host
  apply: one DNS label under `internalDomain`, no overlap with a granted
  internal host, a shared host or an extra host name. The `entry` listener,
  the reencrypt `Route` and the `api` checks are G.18's.
- ADR-0015: a new feature is a new template version, `1.3.0`. `1.0.0`,
  `1.1.0` and `1.2.0` render as before. `1.3.0` with the switch off renders
  as `1.2.0`, but the version label.
- ADR-0005: APIs on one host whose paths overlap fail closed; an automatic
  host is a host of one API, so no other API is on it.
- ADR-0008 and CLAUDE.md invariant 12: tenants create only
  `TemplateInstance`s; admission refuses their `Route`s and `Ingress`es for
  the extension's hosts.
- ADR-0013 and invariant 3: the tenant's child renders the API rule and the
  rate limit entry from the hosts the parent checked.
- CLAUDE.md invariant 14: the parent renders only into the platform
  namespace; the new `ConfigMap` is there.
- CLAUDE.md invariant 16 and design §9: no `lookup`. The automatic hosts come
  from the teams' requests, so Helm can't list them: the admission policy
  reads them at run time from a parameter `ConfigMap`.
- T6, T7: templates survive empty lists and missing keys.
- R2, R5 (measured on the kind lab): the router gives a host to its oldest
  `Route`; when that `Route` is deleted, the router admits the next one.
- The limit of OCPBUGS-61056, OCPBUGS-65848 and OCPBUGS-66920 (design §12):
  admission policies may not apply to `Route`s on some OpenShift versions.

## Design

Chart `charts/mto-extension-api-gateway-bootstrap`:

- `values.yaml`, `values.schema.json`: `gateway.automaticInternalHosts`
  (boolean, default `false`).
- `templates/_helpers.tpl`: `shippedVersions` is
  `["1.0.0","1.1.0","1.2.0","1.3.0"]`. The install fails when the switch is
  on and `gateway.internalDomain` is empty, or is `gateway.baseDomain` or a
  domain under it (the base domain is for `<tenant>.<baseDomain>` names, as
  for a granted internal host). The switch also needs the `Route` API.
- `templates/30-parent-template.yaml`: the parent's parameter
  `automaticInternalHosts` (`"true"` or `"false"`, `disableOverride`).
- `files/parent-gotemplate.tpl`, before the API loop: with the switch on,
  one candidate per live `api` instance of a served tenant on `1.3.0` or
  later (the API loop's filter). Its id is `<namespace>/<name>`, its host
  `<name>-<namespace>.<internalDomain>`. The candidates are taken oldest
  first, by `metadata.creationTimestamp`, then by id, as the API loop takes
  API names. A candidate is refused when the label `<name>-<namespace>` is
  not a DNS label of at most 63 characters (the schema keeps
  `internalDomain` at 180, so the host is at most 244), when the host is a
  granted internal host or a shared host, when it overlaps an extra host
  name, and when an older candidate holds the host. Each candidate with a
  valid label holds its host when no older one does, refused or not, and a
  refused request is a candidate too: so a host never moves between APIs
  while the request that holds it lives. The result:

  ```yaml
  $autoOf:                            # id -> one of two shapes
    team-b-dev/shop: {host: shop-team-b-dev.apps.cluster.example.com}
    b-dev/shop-team: {why: "shop-team-b-dev.apps.cluster.example.com: another, older API already has this automatic internal host"}
  $autoHosts:                         # host -> the id that holds it
    shop-team-b-dev.apps.cluster.example.com: team-b-dev/shop
  ```

  `why` goes to the API's own status, so it names nothing of another
  tenant: "the platform has given this host to another use" (a granted
  internal host, a shared host, an extra host name), "another, older API
  already has this automatic internal host", or the label's length. The
  line with the names (the API that holds the host, the tenant it is granted
  to, the extra host name) goes to the skipped-tenants `ConfigMap` under
  `<tenant>.internalHosts`. With the switch on, a served tenant below
  `1.3.0` that has a live `api` request gets
  `<tenant>.automaticInternalHosts`, which names its version.
- `files/api-check.tpl`: two inputs, `.auto` (the accepted host, or empty)
  and `.autoWhy` (the reason, or empty). From `1.3.0`, the automatic host is
  the last of `hosts`, after a granted `internalHost`; `host: "-"` is valid
  with an automatic host alone. An API that the parent has not seen yet has
  no entry, so it has no automatic host until the parent renders again.
- The `api` Template: the parameter `autoHostsOf` (`$autoOf`,
  `disableOverride`). The API's hosts are, in order, its host (none with
  `host: "-"`), its `internalHost`, its automatic host. Its status gives
  `url` from the first, `internalUrl` from the second (as in `1.2.0`),
  `automaticUrl` from the automatic host (`1.3.0`), and `internalHostNote`
  when the automatic host is refused.
- The `api-gateway` Template: `internalHostsOf` is now each tenant's granted
  internal hosts, then the accepted automatic hosts of its kept APIs,
  sorted. The `api` Template keeps the granted list only: a team can't name
  another API's automatic host in `internalHost`. The `entry` listener, one
  `Route` `mto-api-entry-<hash>` per host, and the status line
  `internalHosts` follow from G.18's code.
- The parent, with the switch on, also renders the `ConfigMap`
  `mto-api-gateway-auto-hosts` in the platform namespace, even when it is
  empty: `data` is `$autoHosts`, `<host>: <namespace>/<api>` for the host of
  every candidate with a valid label, accepted or refused, kept or not. The
  `entry` `Route`s are made only for the accepted hosts of kept APIs.
- `templates/25-tenant-admission.yaml`, with the switch on: the policy
  `mto-api-gateway-auto-hosts` and its binding. `paramKind` is `v1`
  `ConfigMap`; the binding's `paramRef` names `mto-api-gateway-auto-hosts`
  in the release namespace, with `parameterNotFoundAction: Allow`, so a
  missing `ConfigMap` never blocks every `Route` of the cluster.
  `failurePolicy: Fail`. In every namespace, on `CREATE` and `UPDATE` of
  `Route`s and `Ingress`es, for every user but Template Operator: it
  refuses a claim (a host, an `Ingress` rule's host, or the generated
  `<label>.<internalDomain>` of a `Route` with no host) that is a key of
  `params.data`, and a wildcard on `internalDomain` while there is an
  automatic host. The `ours` rule, the `kept` rule and the escape for a
  user who may update admission policy bindings are those of
  `mto-api-gateway-tenant-routes`. That policy keeps its static list and has
  no `paramKind`.
- `hack/vap-eval`: models a `paramKind` policy whose one binding has a
  `paramRef` by name: the `-params` file holds the objects, a case's
  `noParams` removes them, and `parameterNotFoundAction` decides.
- `hack/test-cluster/smoke-test.sh`: every `Route` `mto-api-entry-*` in the
  gateway's namespace is admitted; if not, FAIL names the `Route`, its host
  and the router's reason (for example `HostAlreadyClaimed`). And no other
  `Route`, in any namespace, has the entry `Route`'s host on a path it covers
  (any path of an internal host; the prefix, or a path under it, of a shared
  host), but the gateway's own entry `Route`s: FAIL names each one's
  namespace, name and path. The router admits such a `Route` beside the
  entry `Route` in the same namespace, or with `InterNamespaceAllowed`.
  And no `Route` that the extension did not make (a name not
  `mto-api-entry-*`), in any namespace, holds a host of the `ConfigMap`
  `mto-api-gateway-auto-hosts`: FAIL names the host, each such `Route`'s
  namespace and name, and the API that has the host. A list or a
  `ConfigMap` that can't be read fails, never passes.

Not changing: `gateway.internalHosts` and its checks; the `Route`s, listener
and Secret of G.18; the static list of `mto-api-gateway-tenant-routes`;
every object of a tenant below `1.3.0`; the names of every existing object.

## Tests (red first)

Render (`hack/chart-render-tests.sh`), check 33 `autohosts`, written before
the change (values `hack/render-fixtures/autohosts-values.yaml`, requests
`autohosts-instances.yaml`, expected API statuses
`autohosts-api-instances.txt`, admission cases
`autohosts-admission-cases.yaml`). `team-b` and `team` are on `1.3.0`,
`team-a` on `1.2.0`, `1234` on `1.0.0`:

- the switch with no `internalDomain` fails the install, and names both
  (check 13), and so does a switch that is not a boolean, and an
  `internalDomain` that is `baseDomain` or under it; `x<baseDomain>`
  renders;
- the status of every request of the fixture
  (`autohosts-api-instances.txt`);
- each refusal under `<tenant>.internalHosts`: `shop-team` in `b-dev`,
  newer than `shop` in `team-b-dev` (another tenant), which keeps the host
  (by id alone, `b-dev/shop-team` would come first); a host equal to a
  granted internal host or to a shared host, one that overlaps an extra host
  name, a label of 64 characters; a label of 63 is accepted;
- `<tenant>.automaticInternalHosts` for `team-a` (`1.2.0`, with APIs);
  none for `1234` (`1.0.0`, no API), `team-b` and `team`;
- `team-b`'s gateway: the `entry` listener, one reencrypt `Route` per
  internal host (granted, then automatic), field by field, and no `Route`
  for a refused or a not kept API; the status line `internalHosts`;
- the APIs: the `HTTPRoute` host names, `url`, `internalUrl`,
  `automaticUrl` and `internalHostNote` of `auto1`, `autodash`
  (`host: "-"`, no `internalHost`, served only on its automatic host),
  `both` (a host, an `internalHost` and the automatic host), `dashboth`
  (`host: "-"`, an `internalHost` and the automatic host), `shop`, and of
  `granted`, `sharedhost`, `extrahost` and `shop-team`, ok with a note that
  names no other tenant; `team-a`'s API on `1.2.0` has no automatic host;
- the child: `auto1`'s and `autodash`'s ALLOW hosts, and `auto1`'s rate
  limit host match;
- the `ConfigMap` `mto-api-gateway-auto-hosts`, key by key: a refused
  API's host (`borrowed`), a host the platform uses (`granted`), the host of
  two APIs with the older one; not a label of 64; empty, but rendered, with
  no API on `1.3.0`; not rendered with the switch off;
- `team-a` (`1.2.0`) and `1234` (`1.0.0`): every object as with the switch
  off;
- `1.3.0` with the switch off renders every tenant object of the entry
  fixture as `1.2.0`, but the version;
- every case of `autohosts-admission-cases.yaml` passes with `hack/vap-eval`,
  on the new policy alone and on the whole chart: a `Route` or `Ingress` for
  an automatic host, with a path too, a `Route` for the host of a refused
  API, or of two APIs, a `Route` with no host that gets one, a wildcard on
  the internal domain: refused; another host, Template Operator's `Route`, an
  update that keeps the host, a platform admin with the binding right, and
  any `Route` while the `ConfigMap` is missing: allowed;
- every new object validates against the vendored CRDs.
- Mutations that must fail the check (it compares what it reads: the
  `ConfigMap`, `team-b`'s `Route`s, the skipped-tenants lines, and the
  status of the APIs whose host the parent decides): a pre-pass that skips
  the length check, the granted-host check, the shared-host check, the
  extra-host check, or the duplicate check; one that takes the candidates by
  id, not by age; a `ConfigMap` with only the hosts of served APIs (the
  first build), or only accepted hosts; a status reason with the names; a
  line for a tenant below `1.3.0` with no API; a version gate that opens on
  `1.2.0`; a team Template that gets only the granted hosts; an `api` check
  that drops the automatic host, or that needs `internalHost` for
  `host: "-"`; a status with no `automaticUrl`; a
  policy that never refuses an exact host, a wildcard or a generated host,
  refuses with a kept host, drops the `ours` rule, drops the escape for a
  user who may update bindings, or denies when the `ConfigMap` is
  missing.

Also, for the shipped `1.3.0`: check 1 (the `1.3.0` child Template), 6
(the versions in a refusal), 13 (the two schema cases), 21 and 29 (the
versions lists), 30 (the preflight's allowed versions). The harness takes
`NAMESPACES` for a render with more namespaces than the fixture.

Live (not in this story's build): on the kind lab and on OpenShift, as
AC-ISO-13 with an automatic host, and the smoke test's entry `Route` line
(`HostAlreadyClaimed`) while an old `Route` holds the host, and the line
that names another `Route` on the host. The smoke test's new checks ran here
only against a fake `oc`.

## Out of scope

- The other host form, one host per tenant (`<tenant>-<suffix>`) with the
  APIs split by path: open for review in the roadmap.
- Live checks on the kind lab and on OpenShift (the lab is not available
  for this change).
- Which `Route` the router admits when an old `Route` holds the host: the
  router decides (R2); the smoke test names it, and the migration runbook
  deletes the old `Route` (G.9).
- DNS and the router's certificate for `internalDomain`: the platform's.
- Story G.36, known limits of this story. The parent reserves an automatic
  host without reading the cluster's `Route`s, so it reserves a host that a
  `Route` of another owner already holds (the API `console-openshift` in
  `console` gets the OpenShift console's host). The router keeps that
  `Route`; when it is deleted, only a cluster admin can make it again, and
  the entry `Route` takes the host. The smoke test names such a `Route`. And the age
  order counts only the requests of served tenants on `1.3.0` or later
  with a gateway, so a host can move to an older request whose tenant
  moves to `1.3.0` or makes its gateway later (with two names that give
  the same host, as `zz-team-b` in `dev` and `zz` in `team-b-dev`).

## Done means

The roadmap Done line of G.35; `make verify` green (check 33 and its
mutations); the golden regenerated after the intended change and the frozen
`golden-1.0.0.yaml` unchanged; the docs updated: ADR-0009 (in place, it is
Proposed), design (objects, admission), parameters, team guide (section
16), test-cluster, acceptance (AC-ISO-13), `charts/README.md` and the
`values.yaml` comments. The chart version in `Chart.yaml` is not bumped:
nothing is released yet.
