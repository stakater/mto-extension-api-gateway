#!/usr/bin/env bash
# Render tests for the mto-extension-api-gateway charts.
#
# There is no controller in this repo to catch a mistake downstream: these
# checks are the quality gate. Rules every check follows (as in
# mto-extension-vault-enterprise):
#   - A check that can pass on its own failure is worse than no check. Render on
#     its own line, check the status, then assert on the output.
#   - Every guard has a positive control, so a guard that rejects everything
#     cannot pass; the key guards are also mutation-tested here, on a render
#     broken on purpose.
#
# The chain is rendered as Template Operator renders it, from the real objects:
# the bootstrap chart (values: hack/render-fixtures/values.yaml) renders the
# parent Template and its TemplateInstance; hack/render (Template Operator's
# engine and parameter merge) renders the parent with the objects of
# parent-params.yaml; then each team request through the published api-gateway
# Template, each API request through the published api Template, and each
# tenant's child TemplateInstance (made by the parent) through the child
# Template of its version (api-gateway-policy-v1-0-0 or -v1-1-0).
#
#   1. structure   — the bootstrap renders the parent Template and instance, a
#                    child Template per version and the root policies; every gotemplate
#                    the chain carries equals its files/, byte for byte.
#   2. params      — AC-R-3: every parameter a gotemplate reads is declared; a
#                    team sets only version and the five team settings on
#                    api-gateway (none named for the rate limit or the backend
#                    lock) and only the API's own settings on api; the child
#                    takes only the tenant's data. Mutation-tested.
#   3. sync        — the parent syncs revert or strict; the three team-facing or
#                    tenant Templates sync strict.
#   4. golden      — the bootstrap's own objects (but RBAC and gotemplates) and
#                    the parent, team, api and child renders equal the golden.
#   5. emission    — the parent publishes api-gateway and api, open only to
#                    tenant namespaces, with the right maps; one owner request
#                    per tenant (oldest valid, ties by name; a version the
#                    release does not ship is refused); one child per tenant with a gateway; every
#                    skip listed; list mode limits the maps.
#   6. requests    — the owner request renders mto-api-gateway in its own
#                    namespace; every other request renders only its status.
#   7. trust       — AC-ISO-9 (with params): a request can't change its tenant
#                    (forged labels, another tenant's namespace), can't set a
#                    platform value (baseDomain, tenantOf), and must give a
#                    version.
#   8. listener    — AC-R-5: every listener takes routes only from its tenant's
#                    namespaces, kind HTTPRoute only. Mutation-tested.
#   9. extrahosts  — ADR-0009: granted host names get a listener; conflicts and
#                    invalid ones are refused for both sides and listed.
#  10. filters     — AC-R-1 (with allrenders): no WasmPlugin or
#                    TrafficExtension anywhere; the only
#                    EnvoyFilters are the child's header strip (the caller,
#                    roles and team claim headers and headers.removed, in both
#                    spellings, never authorization, host, the request id or the
#                    correlation header) and the correlation ID filter (adds
#                    the header only when absent). Mutation-tested.
#  11. namespace   — each render stays in its namespace: the parent in the
#                    platform namespace, a request in its own, a child in its
#                    tenant's gateway namespace.
#  12. certs       — with a cert-manager issuer, one Certificate per listener.
#  13. schema      — bad values fail the install, each with its own error.
#  14. rbaccover   — every kind the chain renders is writable where it goes;
#                    every source the parent lists is listable; tenant owners
#                    and editors may create TemplateInstances (T11).
#  15. crd         — every custom resource validates against the vendored CRDs
#                    (hack/crds), with an exact object count.
#  16. apis        — each API request renders its route or its refusal, as
#                    listed; the routes and the child's rules name the same APIs.
#  17. token       — ADR-0004: the child's RequestAuthentication reads the token
#                    only from Authorization, trusts the tenant's issuers only,
#                    and sets the caller and roles headers, then the team's
#                    valid claim headers. Mutation-tested.
#  18. rules       — ADR-0006, AC-R-4, AC-R-6: every API rule is a closed
#                    ALLOW: its route's hosts and paths (or operations), its
#                    API's issuers, exactly the API's rule values (and the
#                    legacy roles only of an API legacyRoles maps), azp
#                    required. Mutation-tested.
#  19. root        — AC-ISO-8 (render), AC-R-2 (with token, filters and
#                    baseline): the token floor denies a call without a token
#                    of a registered issuer, the default deny allows nothing,
#                    Helm keeps both on uninstall, and every gateway carries
#                    the label both select. Mutation-tested: an issuer gone,
#                    the floor narrowed, the default deny with rules: [{}],
#                    either policy removed.
#  20. routes      — with passthroughRoutes, one passthrough Route per API host;
#                    without, none.
#  21. admission   — the twelve admission policies (six for the extension's
#                    requests and names, six for tenant namespaces, G.8 and
#                    G.18)
#                    render only where the API server serves
#                    ValidatingAdmissionPolicy v1, pin the versions, check
#                    requests only when their spec changes, and name Template
#                    Operator's account as the chart binds it; every case of
#                    admission-cases.yaml passes. Mutation-tested.
#  22. settings    — ADR-0012: the team settings rules (settings-cases.yaml),
#                    and the fixtures through the parent: the owner request's
#                    valid settings reach the child, refused ones are listed,
#                    values read with valueFrom are never used. Mutation-tested.
#  23. external    — ADR-0014: an API's backend outside the cluster gets the
#                    extension's ExternalName Service and a Host rewrite; the
#                    ServiceEntry and DestinationRule only for the gateway's
#                    namespace, TLS as asked, never unchecked. Mutation-tested.
#  24. ratelimit   — story G.5: the rate limit service (only gateways may call
#                    it, its gRPC port only, pinned, in the mesh, a new
#                    ConfigMap per change of the limits), its tier
#                    configuration, and the child's entries: one per API with a
#                    limit, each with the API's own tier roles, highest first;
#                    each API's status says why it has no limit.
#                    Mutation-tested.
#  25. tenantroutes — story G.3: each child reads its tenant's routes and
#                    Services only; a route that no api instance made is
#                    listed, and holds back an API on whose host and path it
#                    is (by name, wildcard or no host names; prefix, exact or
#                    regular expression); an ExternalName backend the
#                    extension did not make holds its API back; a missing
#                    Service or port, a route the gateway did not accept, and
#                    a namespace outside the mesh are listed; the PodMonitor.
#                    Mutation-tested.
#  26. backendlock  — story G.4: a DENY on every backend Service of a request
#                    with the lock on (also a refused one), for every caller
#                    but the tenant gateway, on every path but the open ones;
#                    a waypoint per backend namespace, kept while a label
#                    names it; an API is held back when its namespace is not
#                    ambient or does not name the waypoint (or its
#                    existingWaypoints entry), or its Service has a waypoint
#                    label of its own; STRICT mTLS; the team's "off" and the
#                    platform's lockedTenants; story G.9's
#                    migration.oldGateways, only on the lock of the Service
#                    it names, on every version. Mutation-tested.
#  27. reserved     — story G.29: in a tenant namespace, only Template Operator
#                    makes an object with a name the extension renders
#                    (mto-api-*, api.<api>, api.<api>.external).
#                    Mutation-tested.
#  28. alerts       — ADR-0007: the optional waypoint alert, only when it is on
#                    and the cluster has the PrometheusRule API, on the
#                    waypoints the extension makes; its unit test with promtool
#                    when promtool is installed.
#  29. versions     — ADR-0015: 1.0.0's tenant objects equal the frozen
#                    golden-1.0.0.yaml; a tenant on 1.1.0 differs only by the
#                    version label; a narrowed versions.allowed keeps an
#                    owner's gateway; gateway.meshRevision per tenant.
#                    Mutation-tested.
#  30. preflight    — design §9: the hook Job, read-only, the allowed versions,
#                    off with preflight.enabled=false; no lookup, no hook on a
#                    Template; its script against a stub kubectl.
#  31. entry        — story G.18, ADR-0009: shared-host prefixes and internal
#                    hosts, each refused grant listed with its reason; on
#                    1.2.0 the listener "entry" (no host name, the service
#                    CA's certificate) and one reencrypt Route per grant; an
#                    API on a shared host only under its tenant's prefixes, on
#                    an internal host only through internalHost; each API rule
#                    and rate limit entry covers every host of its API; 1.0.0
#                    renders as before; 1.2.0 with no grant is 1.1.0 but the
#                    version; the Route policy refuses a tenant's own Route
#                    or Ingress on a shared or internal host
#                    (entry-admission-cases.yaml). Mutation-tested.
#  32. scope        — story G.32, AC-ISO-15: with tenants.mode list, the
#                    tenant admission policies leave the other tenants'
#                    own gateways, routes, filters, policies and workloads
#                    alone, and the Route policy refuses only the listed
#                    tenants' gateway hosts under the base domain; the
#                    reserved names, the granted hosts, the gateway's names
#                    and identity stay refused for every tenant, and what
#                    may reach a listed gateway for the tenants not listed
#                    too (scope-admission-cases.yaml, whose cases of
#                    tenants not listed that want allowed fail on the chart
#                    with tenants.mode all, but for the cases that pass in
#                    both modes; scope-two-, scope-wild- and
#                    scope-domain-admission-cases.yaml; the scope cases
#                    again with another tenantLabelKey). tenant-precheck.sh
#                    runs offline with a fake oc (render-fixtures/precheck),
#                    also with another TENANT_LABEL. Both are
#                    mutation-tested.
#  33. autohosts    — story G.35, ADR-0009: with
#                    gateway.automaticInternalHosts, each API of a tenant on
#                    1.3.0 gets <api>-<namespace>.<internalDomain> and a
#                    reencrypt Route; a label over 63 characters, a granted
#                    internal host, a shared host and an extra host name are
#                    refused, and of two APIs with one host the newer, with
#                    the reason; the API's status names no other tenant and
#                    gives url, internalUrl and automaticUrl; tenants below
#                    1.3.0 with an API get none and a line; the ConfigMap
#                    mto-api-gateway-auto-hosts (the host of every request,
#                    refused ones too) and the admission policy
#                    mto-api-gateway-auto-hosts that reads it
#                    (autohosts-admission-cases.yaml); 1.3.0 with the switch
#                    off is 1.2.0 but the version. Mutation-tested.
#  34. callerheaders — story G.34, ADR-0012: a team's callerHeaders "off"
#                    (1.4.0) takes the caller and roles headers out of the
#                    RequestAuthentication (and its outputClaimToHeaders key
#                    when no claim header is left); the header filter still
#                    removes the caller's copies of both, the rules, the rate
#                    limit and every other object stay as with the headers
#                    on; the status says it; off on 1.3.0 is refused and the
#                    headers stay, and the 1.3.0 child given off still sets
#                    them; 1.4.0 without the setting is 1.3.0 but the
#                    version. Mutation-tested.
#  35. defaultlog   — story G.37, ADR-0012: with telemetry.defaultAccessLog,
#                    a tenant on 1.4.0 with no accessLog gets that provider
#                    in its Telemetry, and its status says "(platform
#                    default)"; off is none; a provider of the list is the
#                    team's; below 1.4.0, and with no default, nothing
#                    changes. That Telemetry also sets the trace sampling
#                    when the platform has tracing, and has the access log
#                    only when it has none. Mutation-tested.
#  36. idle         — story G.41, AC-OPS-10: a tenant on 1.5.0 gets one
#                    DestinationRule per in-cluster backend Service of its
#                    APIs, in the gateway's namespace, for the gateway only,
#                    with gateway.backendIdleTimeout as its idle timeout,
#                    and its external backends' rules get the same; the
#                    value empty is 1.4.0 but the version; below 1.5.0 the
#                    value changes nothing; the schema refuses 0s and values
#                    that are not whole seconds. Mutation-tested.
#  37. baseline     — AC-R-2 (with root, token and filters): every namespace
#                    with a tenant Gateway gets the child's token check,
#                    header strip and rate limit filter, and only those
#                    namespaces do. Mutation-tested.
#  38. allrenders   — AC-R-1, AC-R-6: the filters and the API rules of every
#                    team, api and child render of the run, every case and
#                    every shipped version, held to the filters and rules
#                    checks. Mutation-tested.
#
# Regenerate the golden after an INTENTIONAL change: make golden
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BOOTSTRAP="$REPO_ROOT/charts/mto-extension-api-gateway-bootstrap"
FIXTURES="$REPO_ROOT/hack/render-fixtures"
CRDS="$REPO_ROOT/hack/crds"
HELM="${HELM:-helm}"
YQ="${YQ:-yq}"
GO="${GO:-go}"
RELEASE=mto-extension-api-gateway
NS=mto-api-gateways
BASE=apis.example.com
LABEL=stakater.com/tenant
GWLABEL=api-gateway.stakater.com/gateway
VAP=admissionregistration.k8s.io/v1/ValidatingAdmissionPolicy
PODMON=monitoring.coreos.com/v1/PodMonitor
CHILD=api-gateway-policy-v1-0-0
CHILD11=api-gateway-policy-v1-1-0  # ADR-0015: one child Template per shipped version
CHILD12=api-gateway-policy-v1-2-0
CHILD13=api-gateway-policy-v1-3-0
CHILD14=api-gateway-policy-v1-4-0
CHILD15=api-gateway-policy-v1-5-0
CHECK_TPL="$BOOTSTRAP/files/api-check.tpl"
SETTINGS_TPL="$BOOTSTRAP/files/settings-check.tpl"
PARENT_TPL="$BOOTSTRAP/files/parent-gotemplate.tpl"
TEAM_TPL="$BOOTSTRAP/files/team-gotemplate.tpl"
API_TPL="$BOOTSTRAP/files/api-gotemplate.tpl"
POLICY_TPL="$BOOTSTRAP/files/policy-gotemplate.tpl"
VALUES="$FIXTURES/values.yaml"
PARAMS="$FIXTURES/parent-params.yaml"

WORK="$(mktemp -d)"
trap 'if [ -n "${KEEP_WORK:-}" ]; then echo "work kept: $WORK"; else rm -rf "$WORK"; fi' EXIT # KEEP_WORK=1 keeps the renders
fails=0

check() { # check <name> <status> [message]
  if [ "$2" = 0 ]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: %s\n' "$1" "${3:-}"
    fails=$((fails + 1))
  fi
}
first() { head -n 1 "$1" 2>/dev/null || true; }
# per_doc <expr> <file...> — evaluate per document (yq e), one result per line,
# sorted. Use it for any expression with "as $var": in eval-all mode a variable
# binds across every document of the stream.
per_doc() { local expr="$1"; shift; "$YQ" e "$expr" "$@" | { grep -v '^---$' || true; } | sed '/^$/d' | LC_ALL=C sort; }
csv() { paste -sd, -; }
count() { "$YQ" ea "[$1] | length" "${@:2}"; }
sorted_docs() { # sorted_docs <file...> -> stable, key-sorted documents
  "$YQ" ea -P '[.] | map(select(.kind != null)) | sort_by(.apiVersion + "|" + .kind + "|" + (.metadata.namespace // "") + "|" + .metadata.name) | .[] | sort_keys(..) | (... comments = "") | splitDoc' "$@"
}
trim() { sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$1"; }
same() { # same <file> <file>, ignoring trailing blank lines; a diff that fails stops the run
  local rc=0
  diff -q <(trim "$1") <(trim "$2") > /dev/null || rc=$?
  [ "$rc" -le 1 ] || { echo "FAIL setup: diff failed ($rc) on $1 and $2"; exit 1; }
  return "$rc"
}

for tool in "$HELM" "$YQ" "$GO" jq python3; do
  command -v "$tool" > /dev/null || { echo "FAIL setup: $tool not found"; exit 1; }
done
for f in "$BOOTSTRAP/Chart.yaml" "$CHECK_TPL" "$SETTINGS_TPL" "$PARENT_TPL" "$TEAM_TPL" "$API_TPL" "$POLICY_TPL" "$VALUES" "$PARAMS" \
    "$FIXTURES/team-instances.txt" "$FIXTURES/api-instances.txt"; do
  [ -f "$f" ] || { echo "FAIL setup: missing $f"; exit 1; }
done
(cd "$REPO_ROOT" && "$GO" build -o "$WORK/render" ./hack/render) || { echo "FAIL setup: hack/render does not build"; exit 1; }
(cd "$REPO_ROOT" && "$GO" build -o "$WORK/vap-eval" ./hack/vap-eval) || { echo "FAIL setup: hack/vap-eval does not build"; exit 1; }
cat "$CHECK_TPL" "$SETTINGS_TPL" "$PARENT_TPL" > "$WORK/want-parent.tpl"
cat "$CHECK_TPL" "$API_TPL" > "$WORK/want-api.tpl"

# --- renders -----------------------------------------------------------------

bootstrap() { # bootstrap <out> [helm args...]
  local out="$1"; shift
  if ! "$HELM" template "$RELEASE" "$BOOTSTRAP" -n "$NS" -f "$VALUES" --api-versions "$PODMON" "$@" > "$out" 2> "$out.err"; then
    echo "FAIL setup: the bootstrap chart does not render ($*): $(first "$out.err")"
    exit 1
  fi
}
bootstrap "$WORK/bootstrap.yaml" --api-versions "$VAP"
bootstrap "$WORK/bootstrap-novap.yaml" --set admission.required=false
bootstrap "$WORK/bootstrap-certs.yaml" --api-versions "$VAP" --set gateway.tls.certManager.issuerRef.name=platform-ca
bootstrap "$WORK/bootstrap-list.yaml" --api-versions "$VAP" --set tenants.mode=list --set 'tenants.list={team-a}'
bootstrap "$WORK/bootstrap-routes.yaml" --api-versions "$VAP" --api-versions route.openshift.io/v1/Route --set entryPoint.passthroughRoutes=true

pick() { # pick <file> <kind> <name> -> the one object
  K="$2" N="$3" "$YQ" e 'select(.kind == strenv(K) and .metadata.name == strenv(N))' "$1"
}
fixture_ti() { # fixture_ti <namespace> <name> <template> -> a TemplateInstance of parent-params.yaml
  TNS="$1" TN="$2" TR="$3" "$YQ" e '.parameters.templateInstances[]
    | select(.metadata.namespace == strenv(TNS) and .metadata.name == strenv(TN) and .spec.templateRef.name == strenv(TR))
    | .apiVersion = "templates.v2.stakater.com/v2alpha1" | .kind = "TemplateInstance"' "$PARAMS"
}
gw_set() { # gw_set <params file> <namespace>/<name> <param>=<value>...: in place, that gateway request's parameters set ("<param>=" removes one)
  local f="$1" id="$2"; shift 2
  "$YQ" e -o=json "$f" | jq --arg id "$id" '
    ($ARGS.positional | map(capture("^(?<name>[^=]+)=(?<value>.*)$"))) as $set
    | def mine: .spec.templateRef.name == "api-gateway" and .metadata.namespace + "/" + .metadata.name == $id;
      if any(.parameters.templateInstances[]; mine) then . else error("no gateway request " + $id) end
    | .parameters.templateInstances |= map(if mine
        then .spec.parameters = ([.spec.parameters[] | select(.name as $n | any($set[]; .name == $n) | not)] + [$set[] | select(.value != "")])
        else . end)' --args "$@" > "$f.json" || { echo "FAIL setup: gw_set $f $id"; exit 1; }
  "$YQ" e -P '.' "$f.json" > "$f"
}
"$YQ" e '.parameters.tenantNamespaces' "$PARAMS" > "$WORK/namespaces.yaml"
render() { # render <Template file> <TemplateInstance file> <out> [-resolved file]
  local t="$1" i="$2" out="$3"; shift 3
  [ -s "$t" ] && [ -s "$i" ] || { echo "FAIL setup: nothing to render for $out (Template or instance missing)"; exit 1; }
  local objects=()
  [ -n "${OBJECTS:-}" ] && objects=(-objects "$OBJECTS")
  if ! "$WORK/render" -template "$t" -instance "$i" -namespaces "${NAMESPACES:-$WORK/namespaces.yaml}" ${objects[@]+"${objects[@]}"} "$@" > "$out" 2> "$out.err"; then
    echo "FAIL setup: $(basename "$out") does not render: $(first "$out.err")"
    exit 1
  fi
}
refuses() { # refuses <Template> <instance> <text>: Template Operator refuses the instance, with this text
  local rc=0
  "$WORK/render" -template "$1" -instance "$2" -namespaces "${NAMESPACES:-$WORK/namespaces.yaml}" > "$WORK/refuses.out" 2> "$WORK/refuses.err" || rc=$?
  [ "$rc" = 1 ] && [ ! -s "$WORK/refuses.out" ] && grep -qF -- "$3" "$WORK/refuses.err"
}
render_or_deny() { # render_or_deny <want> <Template> <instance> <out> [-resolved file]
  # want: ok or refused (it renders); notpermitted (it must not render at
  # all); "torefuses: <text>" (Template Operator refuses it with this text).
  case "$1" in
    torefuses:*)
      if ! refuses "$2" "$3" "${1#torefuses: }"; then
        echo "FAIL setup: $(basename "$4") should be refused by Template Operator with [${1#torefuses: }]: $(first "$WORK/refuses.err")"
        exit 1
      fi
      : > "$4"; return ;;
    notpermitted) ;;
    *) shift; render "$@"; return ;;
  esac
  local rc=0
  "$WORK/render" -template "$2" -instance "$3" -namespaces "${NAMESPACES:-$WORK/namespaces.yaml}" > "$4" 2> "$4.err" || rc=$?
  if [ "$rc" != 3 ] || [ -s "$4" ]; then
    echo "FAIL setup: $(basename "$4") should not be permitted (exit $rc, want 3): $(first "$4.err")"
    exit 1
  fi
}
render_parent() { # render_parent <bootstrap> <out>
  pick "$1" Template "$RELEASE-parent" > "$2.tpl"
  pick "$1" TemplateInstance "$RELEASE-parent" > "$2.ti"
  render "$2.tpl" "$2.ti" "$2" -resolved "$PARAMS"
}
render_parent "$WORK/bootstrap.yaml" "$WORK/parent.yaml"
render_parent "$WORK/bootstrap-certs.yaml" "$WORK/parent-certs.yaml"
render_parent "$WORK/bootstrap-list.yaml" "$WORK/parent-list.yaml"
pick "$WORK/bootstrap.yaml" Template "$CHILD" > "$WORK/child.tpl"
pick "$WORK/bootstrap-routes.yaml" Template "$CHILD" > "$WORK/child-routes.tpl"
pick "$WORK/bootstrap.yaml" Template "$CHILD11" > "$WORK/child-v11.tpl"
pick "$WORK/bootstrap-routes.yaml" Template "$CHILD11" > "$WORK/child-routes-v11.tpl"
pick "$WORK/bootstrap.yaml" Template "$CHILD12" > "$WORK/child-v12.tpl"
pick "$WORK/bootstrap-routes.yaml" Template "$CHILD12" > "$WORK/child-routes-v12.tpl"
pick "$WORK/bootstrap.yaml" Template "$CHILD13" > "$WORK/child-v13.tpl"
pick "$WORK/bootstrap-routes.yaml" Template "$CHILD13" > "$WORK/child-routes-v13.tpl"
pick "$WORK/bootstrap.yaml" Template "$CHILD14" > "$WORK/child-v14.tpl"
pick "$WORK/bootstrap-routes.yaml" Template "$CHILD14" > "$WORK/child-routes-v14.tpl"
pick "$WORK/bootstrap.yaml" Template "$CHILD15" > "$WORK/child-v15.tpl"
pick "$WORK/bootstrap-routes.yaml" Template "$CHILD15" > "$WORK/child-routes-v15.tpl"

# render_tenants <dir> <params> <parent> <parent-certs>: every tenant object of
# the fixture, as Template Operator renders it: each team and api request, then
# each child the parent makes (by its templateRef's version), with the routes
# and Services the children read. <dir>/<kind>/<ns>.<name>.yaml holds one
# render; <dir>/team.yaml, team-certs.yaml, api.yaml, child.yaml and
# child-routes.yaml hold them all.
render_tenants() {
  local d="$1" p="$2" parent="$3" certs="$4" ns name want c sfx
  local -a resolved
  mkdir -p "$d/team" "$d/team-certs" "$d/api" "$d/child" "$d/child-routes"
  pick "$parent" Template api-gateway > "$d/team.tpl"
  pick "$certs" Template api-gateway > "$d/team-certs.tpl"
  pick "$parent" Template api > "$d/api.tpl"
  : > "$d/team.yaml"; : > "$d/team-certs.yaml"; : > "$d/api.yaml"; : > "$d/child.yaml"; : > "$d/child-routes.yaml"
  OBJECTS=""
  while read -r ns name want; do
    case "$ns" in ''|'#'*) continue ;; esac
    PARAMS="$p" fixture_ti "$ns" "$name" api-gateway > "$d/team/$ns.$name.ti"
    resolved=()
    [ -f "$FIXTURES/resolved-$ns.$name.yaml" ] && resolved=(-resolved "$FIXTURES/resolved-$ns.$name.yaml")
    render_or_deny "$want" "$d/team.tpl" "$d/team/$ns.$name.ti" "$d/team/$ns.$name.yaml" ${resolved[@]+"${resolved[@]}"}
    render_or_deny "$want" "$d/team-certs.tpl" "$d/team/$ns.$name.ti" "$d/team-certs/$ns.$name.yaml" ${resolved[@]+"${resolved[@]}"}
    cat "$d/team/$ns.$name.yaml" >> "$d/team.yaml"
    cat "$d/team-certs/$ns.$name.yaml" >> "$d/team-certs.yaml"
  done < "${TEAM_LIST:-$FIXTURES/team-instances.txt}"
  while read -r ns name want; do
    case "$ns" in ''|'#'*) continue ;; esac
    PARAMS="$p" fixture_ti "$ns" "$name" api > "$d/api/$ns.$name.ti"
    resolved=()
    [ -f "$FIXTURES/resolved-$ns.$name.yaml" ] && resolved=(-resolved "$FIXTURES/resolved-$ns.$name.yaml")
    render_or_deny "$want" "$d/api.tpl" "$d/api/$ns.$name.ti" "$d/api/$ns.$name.yaml" ${resolved[@]+"${resolved[@]}"}
    cat "$d/api/$ns.$name.yaml" >> "$d/api.yaml"
  done < "${API_LIST:-$FIXTURES/api-instances.txt}"
  # The cluster's routes and Services, as each child's instance reads them by
  # the tenant label (story G.3): the api renders' own, and the fixture's.
  "$YQ" e 'select(.kind == "HTTPRoute" or .kind == "Service")' "$d/api.yaml" > "$d/objects.yaml"
  printf -- '---\n' >> "$d/objects.yaml"
  cat "$FIXTURES/cluster-objects.yaml" >> "$d/objects.yaml"
  OBJECTS="$d/objects.yaml"
  for c in $(per_doc 'select(.kind == "TemplateInstance") | .metadata.name' "$parent"); do
    pick "$parent" TemplateInstance "$c" > "$d/child/$c.ti"
    case "$("$YQ" e '.spec.templateRef.name' "$d/child/$c.ti")" in
      "$CHILD") sfx="" ;;
      "$CHILD11") sfx="-v11" ;;
      "$CHILD12") sfx="-v12" ;;
      "$CHILD13") sfx="-v13" ;;
      "$CHILD14") sfx="-v14" ;;
      "$CHILD15") sfx="-v15" ;;
      *) echo "FAIL setup: child $c is on no known version"; exit 1 ;;
    esac
    render "$WORK/child$sfx.tpl" "$d/child/$c.ti" "$d/child/$c.yaml"
    render "$WORK/child-routes$sfx.tpl" "$d/child/$c.ti" "$d/child-routes/$c.yaml"
    cat "$d/child/$c.yaml" >> "$d/child.yaml"
    cat "$d/child-routes/$c.yaml" >> "$d/child-routes.yaml"
  done
}
render_tenants "$WORK" "$PARAMS" "$WORK/parent.yaml" "$WORK/parent-certs.yaml"
children=$(per_doc 'select(.kind == "TemplateInstance") | .metadata.name' "$WORK/parent.yaml")
[ "$(C="$CHILD" count 'select(.kind == "TemplateInstance" and .spec.templateRef.name != strenv(C))' "$WORK/parent.yaml")" = 0 ] \
  || { echo "FAIL setup: a child is not on $CHILD (every fixture tenant is on 1.0.0)"; exit 1; }

# --- 1. structure -------------------------------------------------------------

boot_kinds=$(per_doc 'select(.kind == "Template" or .kind == "TemplateInstance" or .kind == "AuthorizationPolicy") | .kind + "/" + .metadata.name' "$WORK/bootstrap.yaml" | csv)
want_kinds="AuthorizationPolicy/mto-api-gateway-default-deny,AuthorizationPolicy/mto-api-gateway-token-floor,AuthorizationPolicy/ratelimit,Template/$CHILD,Template/$CHILD11,Template/$CHILD12,Template/$CHILD13,Template/$CHILD14,Template/$CHILD15,Template/$RELEASE-parent,TemplateInstance/$RELEASE-parent"
"$YQ" e '.spec.gotemplate' "$WORK/parent.yaml.tpl" > "$WORK/embedded-parent.tpl"
"$YQ" e '.spec.parameters[] | select(.name == "teamGotemplate") | .value' "$WORK/parent.yaml.tpl" > "$WORK/embedded-team.tpl"
"$YQ" e '.spec.parameters[] | select(.name == "apiGotemplate") | .value' "$WORK/parent.yaml.tpl" > "$WORK/embedded-api.tpl"
"$YQ" e '.spec.gotemplate' "$WORK/team.tpl" > "$WORK/published-team.tpl"
"$YQ" e '.spec.gotemplate' "$WORK/api.tpl" > "$WORK/published-api.tpl"
"$YQ" e '.spec.gotemplate' "$WORK/child.tpl" > "$WORK/embedded-child.tpl"
differ=""
for pair in embedded-parent:want-parent embedded-team:TEAM embedded-api:want-api published-team:TEAM published-api:want-api embedded-child:POLICY; do
  got="$WORK/${pair%%:*}.tpl"
  case "${pair#*:}" in TEAM) want="$TEAM_TPL" ;; POLICY) want="$POLICY_TPL" ;; *) want="$WORK/${pair#*:}.tpl" ;; esac
  same "$got" "$want" || differ="$differ ${pair%%:*}"
done
# The parent and the child Templates take instances only from the platform
# namespace: nothing else in targetNamespaces.
own_ns=$(for f in parent.yaml.tpl child.tpl; do "$YQ" e -o=json -I=0 '.spec.targetNamespaces' "$WORK/$f"; done | csv)
want_own="{\"explicit\":{\"allow\":{\"literal\":[\"$NS\"]}}},{\"explicit\":{\"allow\":{\"literal\":[\"$NS\"]}}}"
if [ "$boot_kinds" = "$want_kinds" ] && [ -z "$differ" ] && [ "$own_ns" = "$want_own" ]; then
  check structure 0
else
  check structure 1 "bootstrap objects [$boot_kinds] want [$want_kinds]; gotemplates that differ from files/:[$differ]; parent, child targetNamespaces [$own_ns]"
fi

# --- 2. params ----------------------------------------------------------------

declared() { "$YQ" e '.spec.parameters[].name' "$1" | LC_ALL=C sort -u; }
open_params() { "$YQ" e '.spec.parameters[] | select(.disableOverride != true) | .name' "$1" | LC_ALL=C sort | csv; }
reads() { # reads <gotemplate file> -> the parameters it reads ($p. counts where $p is .parameters)
  { grep -o '\.parameters\.[A-Za-z0-9]*' "$1" | sed 's/.*\.parameters\.//' || true
    if grep -q '\$p := \.parameters *}}' "$1"; then grep -o '\$p\.[A-Za-z0-9]*' "$1" | sed 's/^\$p\.//' || true; fi
  } | LC_ALL=C sort -u
}
params_msg=""
for pair in "$PARENT_TPL:$WORK/parent.yaml.tpl" "$TEAM_TPL:$WORK/team.tpl" "$API_TPL:$WORK/api.tpl" "$POLICY_TPL:$WORK/child.tpl"; do
  reads "${pair%%:*}" > "$WORK/used"
  declared "${pair#*:}" > "$WORK/decl"
  [ -s "$WORK/used" ] || params_msg="$params_msg $(basename "${pair%%:*}") reads nothing (the grep is broken);"
  u=$(comm -23 "$WORK/used" "$WORK/decl" | csv)
  [ -z "$u" ] || params_msg="$params_msg $(basename "${pair%%:*}") reads undeclared [$u];"
done
o_parent=$(open_params "$WORK/parent.yaml.tpl")
o_team=$(open_params "$WORK/team.tpl")
o_api=$(open_params "$WORK/api.tpl")
o_child=$(open_params "$WORK/child.tpl")
[ "$o_parent" = "templateInstances,tenantNamespaces,tenants" ] || params_msg="$params_msg parent open [$o_parent];"
[ "$o_team" = "accessLog,callerHeaders,claimHeaders,correlationId,traceHeaders,version" ] \
  || params_msg="$params_msg api-gateway open [$o_team] (want version and the five team settings);"
[ "$o_api" = "backendLock,externalHost,host,internalHost,issuers,operations,path,port,rateLimit,rewrite,service,tls,tlsSecret,tlsSni" ] \
  || params_msg="$params_msg api open [$o_api];"
[ "$o_child" = "apis,gatewayNamespace,issuerNames,issuers,lockOnly,meshLabels,namespaces,outsideMesh,refused,refusedSettings,routes,services,settings,tenant" ] || params_msg="$params_msg child open [$o_child];"
# The requests policy lists the parameters a team may set: the same lists.
adm_params() { # adm_params <template name> -> the names in the policy's "p.name in [...]" for it
  T="$1" "$YQ" e 'select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "mto-api-gateway-requests") | .spec.validations[].expression | select(test("templateRef.name != ." + strenv(T) + ". "))' "$WORK/bootstrap.yaml" \
    | grep -o "p.name in \[[^]]*\]" | grep -o "'[A-Za-z]*'" | tr -d "'" | LC_ALL=C sort | csv
}
[ "$(adm_params api-gateway)" = "$o_team" ] || params_msg="$params_msg the requests policy lets a gateway request set [$(adm_params api-gateway)], the Template opens [$o_team];"
[ "$(adm_params api)" = "$o_api" ] || params_msg="$params_msg the requests policy lets an api request set [$(adm_params api)], the Template opens [$o_api];"
# AC-R-3, AC-ISO-9: the team switches are an API's own; no api-gateway
# parameter, open or not, is named for the rate limit or the backend lock.
# A platform parameter opened to the team (disableOverride off) turns this red.
gw_switches=$(declared "$WORK/team.tpl" | grep -i -E 'ratelimit|backendlock' | csv || true)
[ -z "$gw_switches" ] || params_msg="$params_msg api-gateway declares [$gw_switches], the API's own switches;"
"$YQ" e '(.spec.parameters[] | select(.name == "tenantOf") | .disableOverride) = false' "$WORK/team.tpl" > "$WORK/mut-open.tpl"
[ "$(open_params "$WORK/mut-open.tpl")" != "$o_team" ] || params_msg="$params_msg tenantOf opened to the team passes (mutation not caught);"
check params "$([ -z "$params_msg" ] && echo 0 || echo 1)" "$params_msg"

# --- 3. sync ------------------------------------------------------------------

modes=$(for f in parent.yaml.tpl team.tpl api.tpl child.tpl; do "$YQ" e '.spec.sync.mode' "$WORK/$f"; done | csv)
case "$modes" in
  revert,strict,strict,strict|strict,strict,strict,strict) check sync 0 ;;
  *) check sync 1 "parent, api-gateway, api, child: [$modes] (want revert or strict, then strict)" ;;
esac

# --- 4. golden ----------------------------------------------------------------

# The bootstrap's own objects too, except RBAC (check 14) and the gotemplates
# (check 1 compares them with files/): the root policies, the admission
# policies, the parent instance, the Templates' targetNamespaces and
# platform values, and the rate limit service.
"$YQ" e 'select(.kind == "AuthorizationPolicy" or .kind == "ValidatingAdmissionPolicy" or .kind == "ValidatingAdmissionPolicyBinding"
    or .kind == "Template" or .kind == "TemplateInstance" or .metadata.labels["app.kubernetes.io/name"] == "ratelimit")
  | del(.spec.gotemplate)
  | (select(.kind == "Template") | .spec.parameters[] | select(.name == "teamGotemplate" or .name == "apiGotemplate") | .value) |= "(the file in files/)"' \
  "$WORK/bootstrap.yaml" > "$WORK/bootstrap-golden.yaml"
sorted_docs "$WORK/bootstrap-golden.yaml" "$WORK/parent.yaml" "$WORK/team.yaml" "$WORK/api.yaml" "$WORK/child.yaml" > "$WORK/all.sorted.yaml"
if [ "${UPDATE_GOLDEN:-}" = 1 ]; then
  cp "$WORK/all.sorted.yaml" "$FIXTURES/golden.yaml"
  echo "note golden regenerated: $FIXTURES/golden.yaml"
fi
if [ ! -f "$FIXTURES/golden.yaml" ]; then
  check golden 1 "no committed golden; run make golden after checking the render"
elif diff -u "$FIXTURES/golden.yaml" "$WORK/all.sorted.yaml" > "$WORK/golden.diff"; then
  check golden 0
else
  check golden 1 "the render differs from the golden: $(sed -n 3,6p "$WORK/golden.diff" | tr '\n' ' ')"
fi

# --- 5. emission --------------------------------------------------------------

tparam() { # tparam <Template file> <name> <yq expr on the value>
  "$YQ" e ".spec.parameters[] | select(.name == \"$2\") | .value | $3" "$1"
}
n_tpl=$(count "select(.kind == \"Template\" and .metadata.namespace == \"$NS\")" "$WORK/parent.yaml")
selectors=$(for f in team.tpl api.tpl; do "$YQ" e '.spec.targetNamespaces.selector.matchExpressions[] | .key + " " + .operator' "$WORK/$f"; done | csv)
tenant_of=$(tparam "$WORK/team.tpl" tenantOf 'to_entries | .[] | .key + "=" + .value' | LC_ALL=C sort | csv)
owners=$(tparam "$WORK/team.tpl" owner 'to_entries | .[] | .key + "=" + .value' | LC_ALL=C sort | csv)
granted=$(tparam "$WORK/team.tpl" extraHostnames 'to_entries | .[] | .key + "=" + (.value | join(";"))' | csv)
gateway_of=$(tparam "$WORK/api.tpl" gatewayOf 'to_entries | .[] | .key + "=" + .value' | LC_ALL=C sort | csv)
refused_apis=$(tparam "$WORK/api.tpl" refusedApis 'keys | .[]' | LC_ALL=C sort | csv)
skipped=$("$YQ" e "select(.metadata.name == \"$RELEASE-skipped-tenants\") | .data | keys | .[]" "$WORK/parent.yaml" | LC_ALL=C sort | csv)
child_refs=$(per_doc 'select(.kind == "TemplateInstance") | .metadata.name + "=" + .spec.templateRef.name' "$WORK/parent.yaml" | csv)
child_text=$(count 'select(.kind == "TemplateInstance") | .spec.parameters[] | select(.name != "routes" and .name != "services") | select((.value | type) != "!!str")' "$WORK/parent.yaml")
# Each child reads only its own tenant's routes and Services (story G.3): a
# LIST with a namespaceSelector on exactly its tenant label, the JSONPath
# .items, never a name or a namespace; nothing else is read with valueFrom.
child_reads=$(LABEL="$LABEL" per_doc 'select(.kind == "TemplateInstance") | . as $ti | .spec.parameters[] | select(has("valueFrom"))
  | $ti.metadata.labels[strenv(LABEL)] + ":" + .name + "=" + .valueFrom.objectFieldRef.apiVersion + "/" + .valueFrom.objectFieldRef.kind
    + " " + (.valueFrom.objectFieldRef.namespaceSelector.matchLabels | to_entries | map(.key + "=" + .value) | join(";"))
    + " " + .valueFrom.objectFieldRef.jsonPath + " " + ((.valueFrom.objectFieldRef.name // "") + (.valueFrom.objectFieldRef.namespace // "") + ((.valueFrom.objectFieldRef.namespaceSelector.matchExpressions // []) | length | tostring))
    + " " + ((.valueFrom | keys) | join(";"))' "$WORK/parent.yaml" | LC_ALL=C sort | csv)
want_reads=""
for t in 1234 team team-a team-b; do
  want_reads="$want_reads,$t:routes=gateway.networking.k8s.io/v1/HTTPRoute $LABEL=$t .items 0 objectFieldRef,$t:services=v1/Service $LABEL=$t .items 0 objectFieldRef"
done
want_reads=$(printf '%s\n' "${want_reads#,}" | tr ',' '\n' | LC_ALL=C sort | csv)
[ "$child_reads" = "$want_reads" ] || emi_msg_reads="child reads [$child_reads] want [$want_reads];"
list_owner=$(tparam "$(pick "$WORK/parent-list.yaml" Template api-gateway > "$WORK/team-list.tpl"; echo "$WORK/team-list.tpl")" owner 'keys | .[]' | csv)
list_tenant_of=$(tparam "$WORK/team-list.tpl" tenantOf 'keys | .[]' | LC_ALL=C sort | csv)
list_children=$(per_doc 'select(.kind == "TemplateInstance") | .metadata.name' "$WORK/parent-list.yaml" | csv)
want_tenant_of="idle-dev=idle,n1234=1234,team-a-dev=team-a,team-a-test=team-a,team-b-dev=team-b,team-core=team"
want_owners="1234=n1234/a,team-a=team-a-test/edge,team-b=team-b-dev/api-gateway,team=team-core/gw"
want_gateway_of="1234=n1234,team-a=team-a-test,team-b=team-b-dev,team=team-core"
want_children="api-gateway-policy-1234=$CHILD,api-gateway-policy-team-a=$CHILD,api-gateway-policy-team-b=$CHILD,api-gateway-policy-team=$CHILD"
want_skipped=$(printf '%s\n' Upper has.dot request.has-dot-ns.api-gateway request.n1234.b request.n1234.c request.team-a-dev.api-gateway \
  request.team-b-dev.bad.name request.team-core.extraparam request.unlabelled.api-gateway request.1b6deea695c7 team-a.hostnames team-b.hostnames team.hostnames \
  tenant-name-of-sixty-four-characters-which-is-one-over-the-cap-x | LC_ALL=C sort | csv)
# Why: a gateway request with a parameter the Template does not offer is
# refused only as a second request; a key over 253 characters is
# hashed and its line names the request; an api instance that Template
# Operator refuses (an unknown parameter, an empty value) gets no rule.
skip_why() { K="$1" "$YQ" e "select(.metadata.name == \"$RELEASE-skipped-tenants\") | .data[strenv(K)]" "$WORK/parent.yaml"; }
child_refused() { "$YQ" e '.spec.parameters[] | select(.name == "refused") | .value' "$WORK/child/api-gateway-policy-team-b.ti" | "$YQ" -p=json e ".[\"$1\"]" -; }
why_extra=$(skip_why request.team-core.extraparam)
why_long=$(skip_why request.1b6deea695c7)
why_unknown=$(child_refused team-b-dev/unknownparam)
why_empty=$(child_refused team-b-dev/emptyvalue)
why_valuefrom=$(child_refused team-b-dev/readsvalue)
api_valuefrom=$("$YQ" e 'select(.kind == "ConfigMap") | .data.reason' "$WORK/api/team-b-dev.readsvalue.yaml")
emi_msg="${emi_msg_reads:-}"
[ "$why_extra" = 'tenant team already has its API gateway, from TemplateInstance team-core/gw; a tenant has one' ] || emi_msg="$emi_msg extraparam [$why_extra];"
case "$why_long" in "team-core/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx.xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx.xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx.xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx.y: the TemplateInstance name must be a DNS label"*) ;; *) emi_msg="$emi_msg long key [$why_long];" ;; esac
case "$why_unknown" in 'parameter "tenantOf" is not one an api request sets ('*) ;; *) emi_msg="$emi_msg unknownparam [$why_unknown];" ;; esac
[ "$why_empty" = "parameter rewrite has no value: leave it out instead of setting it empty" ] || emi_msg="$emi_msg emptyvalue [$why_empty];"
want_vf='parameter "host" is read with valueFrom: a request sets every parameter with value'
[ "$why_valuefrom" = "$want_vf" ] && [ "$api_valuefrom" = "$want_vf" ] || emi_msg="$emi_msg readsvalue child [$why_valuefrom] api [$api_valuefrom];"
! grep -rqi "secret-text-from-another-namespace" "$WORK/api" "$WORK/child" "$WORK/parent.yaml" || emi_msg="$emi_msg a value read with valueFrom shows in a render;"
long_keys=$("$YQ" e "select(.metadata.name == \"$RELEASE-skipped-tenants\") | .data | keys | .[] | select(length > 253)" "$WORK/parent.yaml" | csv)
[ -z "$long_keys" ] || emi_msg="$emi_msg keys over 253 characters [$long_keys];"
if [ "$n_tpl" = 2 ] && [ "$selectors" = "$LABEL Exists,$LABEL Exists" ] && [ "$tenant_of" = "$want_tenant_of" ] \
    && [ "$owners" = "$want_owners" ] && [ "$granted" = "team-a=;api.team-a.example.org" ] \
    && [ "$gateway_of" = "$want_gateway_of" ] && [ "$refused_apis" = "team-a-dev/clash1,team-a-dev/clash2,team-a-dev/extclash1,team-a-dev/extclash2,team-a-test/orders,team-b-dev/readsvalue" ] \
    && [ "$skipped" = "$want_skipped" ] && [ "$child_refs" = "$want_children" ] && [ "$child_text" = 0 ] \
    && [ "$list_owner" = "team-a" ] && [ "$list_tenant_of" = "team-a-dev,team-a-test" ] && [ "$list_children" = "api-gateway-policy-team-a" ] \
    && [ -z "$emi_msg" ]; then
  check emission 0
else
  check emission 1 "$emi_msg templates=$n_tpl selectors=[$selectors]; tenantOf=[$tenant_of]; owner=[$owners]; granted=[$granted]; gatewayOf=[$gateway_of]; refusedApis=[$refused_apis]; skipped=[$skipped] want [$want_skipped]; children=[$child_refs]; child values not text=$child_text; list owner=[$list_owner] tenantOf=[$list_tenant_of] children=[$list_children]"
fi

# --- 6. requests --------------------------------------------------------------

req_ok=0; req_msg=""; n_ok=0
while read -r ns name want; do
  case "$ns" in ''|'#'*) continue ;; esac
  f="$WORK/team/$ns.$name.yaml"
  cm="mto-api-gateway-status.$name"
  status=$("$YQ" e "select(.kind == \"ConfigMap\" and .metadata.name == \"$cm\") | .data.status" "$f")
  gws=$(per_doc 'select(.kind == "Gateway") | .metadata.namespace + "/" + .metadata.name' "$f" | csv)
  others=$(per_doc "select(.kind != null and .metadata.name != \"$cm\") | .kind" "$f" | csv)
  if [ "$want" = notpermitted ] || [ "${want%%:*}" = torefuses ]; then
    continue # render_or_deny checked that it renders nothing
  elif [ "$want" = ok ]; then
    n_ok=$((n_ok + 1))
    [ "$status" = ok ] && [ "$gws" = "$ns/mto-api-gateway" ] || { req_ok=1; req_msg="$req_msg $ns/$name: status=$status gateways=[$gws];"; }
  else
    reason=$("$YQ" e "select(.metadata.name == \"$cm\") | .data.reason" "$f")
    [ "$status" = refused ] && [ -z "$others" ] && [ -n "$reason" ] || { req_ok=1; req_msg="$req_msg $ns/$name: status=$status others=[$others] reason=[$reason];"; }
  fi
done < "$FIXTURES/team-instances.txt"
total_gw=$(count 'select(.kind == "Gateway")' "$WORK/team.yaml")
[ "$total_gw" = "$n_ok" ] && [ "$n_ok" -gt 0 ] || { req_ok=1; req_msg="$req_msg gateways=$total_gw want $n_ok;"; }
grep -q 'the version is not one this release ships (1.0.0, 1.1.0, 1.2.0, 1.3.0, 1.4.0, 1.5.0)' "$WORK/team/n1234.c.yaml" || { req_ok=1; req_msg="$req_msg n1234/c not refused for its version;"; }
# No tenant gets a load balancer (M13): the annotation is on the Gateway itself.
not_cip=$(per_doc 'select(.kind == "Gateway" and .metadata.annotations["networking.istio.io/service-type"] != "ClusterIP") | .metadata.namespace' "$WORK/team.yaml" "$WORK/team-certs.yaml" | csv)
[ -z "$not_cip" ] || { req_ok=1; req_msg="$req_msg gateways without service-type ClusterIP: [$not_cip];"; }
check requests "$req_ok" "$req_msg"

# --- 7. trust -----------------------------------------------------------------

"$YQ" e '.metadata.labels["stakater.com/tenant"] = "team-b"' "$WORK/team/team-a-test.edge.ti" > "$WORK/forged-labels.ti"
render "$WORK/team.tpl" "$WORK/forged-labels.ti" "$WORK/forged-labels.yaml"
"$YQ" e '.metadata.namespace = "team-b-dev"' "$WORK/team/team-a-test.edge.ti" > "$WORK/forged-ns.ti"
render "$WORK/team.tpl" "$WORK/forged-ns.ti" "$WORK/forged-ns.yaml"
forged_sel=$(per_doc "select(.kind == \"Gateway\") | .spec.listeners[] | .allowedRoutes.namespaces.selector.matchLabels[\"$LABEL\"] + \" \" + .hostname" "$WORK/forged-labels.yaml" | csv)
forged_ns=$("$YQ" e 'select(.metadata.name == "mto-api-gateway-status.edge") | .data.status' "$WORK/forged-ns.yaml")
forged_gw=$(count 'select(.kind == "Gateway")' "$WORK/forged-ns.yaml")
"$YQ" e '.spec.parameters += [{"name": "baseDomain", "value": "evil.example.com"}]' "$WORK/team/team-a-test.edge.ti" > "$WORK/override.ti"
"$YQ" e '.spec.parameters += [{"name": "tenantOf", "value": "{\"team-a-test\": \"team-b\"}"}]' "$WORK/team/team-a-test.edge.ti" > "$WORK/override-tenant.ti"
"$YQ" e '.spec.parameters = []' "$WORK/team/team-a-test.edge.ti" > "$WORK/noversion.ti"
"$YQ" e '.spec.parameters += [{"name": "refusedApis", "value": "{}"}]' "$WORK/api/team-a-test.orders.ti" > "$WORK/api-override.ti"
trust_msg=""
refuses "$WORK/team.tpl" "$WORK/override.ti" "parameter baseDomain: disableOverride" || trust_msg="$trust_msg a request set baseDomain [$(first "$WORK/refuses.err")];"
refuses "$WORK/team.tpl" "$WORK/override-tenant.ti" "parameter tenantOf: disableOverride" || trust_msg="$trust_msg a request set tenantOf [$(first "$WORK/refuses.err")];"
refuses "$WORK/team.tpl" "$WORK/noversion.ti" "parameter version: required" || trust_msg="$trust_msg a request without version [$(first "$WORK/refuses.err")];"
refuses "$WORK/api.tpl" "$WORK/api-override.ti" "parameter refusedApis: disableOverride" || trust_msg="$trust_msg an api request set refusedApis [$(first "$WORK/refuses.err")];"
[ "$forged_sel" = "team-a *.team-a.$BASE,team-a api.team-a.example.org" ] || trust_msg="$trust_msg forged labels gave listeners [$forged_sel];"
[ "$forged_ns" = refused ] && [ "$forged_gw" = 0 ] || trust_msg="$trust_msg team-b-dev/edge status=$forged_ns gateways=$forged_gw;"
check trust "$([ -z "$trust_msg" ] && echo 0 || echo 1)" "$trust_msg"

# --- 8. listener (mutation-tested) --------------------------------------------

listener_violations() { # listener_violations <render> -> one line per bad listener
  per_doc "select(.kind == \"Gateway\") | .metadata.labels[\"$LABEL\"] as \$t | .metadata.namespace as \$g | .spec.listeners[]
    | select((\$t // \"\") == \"\"
        or .allowedRoutes.namespaces.from != \"Selector\"
        or .allowedRoutes.namespaces.selector.matchLabels[\"$LABEL\"] != \$t
        or (.allowedRoutes.namespaces.selector.matchExpressions // [] | length) != 0
        or (.allowedRoutes.kinds | length) != 1
        or .allowedRoutes.kinds[0].kind != \"HTTPRoute\"
        or ((.hostname // \"\") == \"\" and .name != \"entry\")
        or (.name == \"entry\" and (.hostname // \"\") != \"\")
        or (.name == \"tenant\" and .hostname != \"*.\" + \$t + \".$BASE\"))
    | \$g + \"/\" + .name" "$1"
}
bad=$(listener_violations "$WORK/team.yaml" | csv)
n_listeners=$(count 'select(.kind == "Gateway") | .spec.listeners[]' "$WORK/team.yaml")
n_tenant=$(count 'select(.kind == "Gateway") | .spec.listeners[] | select(.name == "tenant")' "$WORK/team.yaml")
sed 's/from: Selector/from: All/' "$WORK/team.yaml" > "$WORK/mut-listener.yaml"
mut=$(listener_violations "$WORK/mut-listener.yaml")
if [ -z "$bad" ] && [ "$n_tenant" = "$n_ok" ] && [ "$n_listeners" -gt "$n_tenant" ] && [ -n "$mut" ]; then
  check listener 0
else
  check listener 1 "violations=[$bad]; tenant listeners=$n_tenant (want $n_ok); listeners=$n_listeners; mutation caught=[${mut:+yes}]"
fi

# --- 9. extrahosts ------------------------------------------------------------

extras=$(per_doc 'select(.kind == "Gateway") | .metadata.namespace as $g | .spec.listeners[] | select(.name != "tenant") | $g + "/" + .name + "=" + .hostname' "$WORK/team.yaml" | csv)
reasons=$("$YQ" e "select(.metadata.name == \"$RELEASE-skipped-tenants\") | .data" "$WORK/parent.yaml")
ok=0
[ "$extras" = "team-a-test/extra-2=api.team-a.example.org" ] || ok=1
for want in "Bad_Host.example.org" "shared.example.org" '\*.wild.example.org' "x.wild.example.org" "orders.apis.example.com"; do
  echo "$reasons" | grep "$want" > /dev/null || { ok=1; extras="$extras; '$want' not listed"; }
done
for t in team-b team; do
  line=$("$YQ" e "select(.metadata.name == \"$RELEASE-skipped-tenants\") | .data[\"$t.hostnames\"]" "$WORK/parent.yaml")
  echo "$line" | grep "shared.example.org" > /dev/null || { ok=1; extras="$extras; shared.example.org not refused for $t"; }
done
check extrahosts "$ok" "extra listeners=[$extras]"

# --- 10. filters (mutation-tested) --------------------------------------------

# filter_violations <file...> -> every Envoy extension that is not the child's
# header strip, and every strip that touches more than the two headers.
# The only EnvoyFilters: the header strip filter (base headers, the team's
# claim headers and headers.removed, each with its underscore variant; never
# authorization, host, the request id or the correlation header) and the
# correlation ID filter (one header added from the request id, when absent),
# and the rate limit filter (story G.5).
CORR=$("$YQ" ea '. as $v ireduce ({}; . * $v) | .correlationId.header' "$BOOTSTRAP/values.yaml" "$VALUES")
RLCLUSTER="outbound|8081||ratelimit.$NS.svc.$("$YQ" ea '. as $v ireduce ({}; . * $v) | .api.clusterDomain' "$BOOTSTRAP/values.yaml" "$VALUES")"
export CORR RLCLUSTER LABEL
filter_violations() {
  per_doc 'select(.kind == "WasmPlugin" or .kind == "TrafficExtension") | .kind + "/" + .metadata.name' "$@"
  per_doc 'select(.kind == "EnvoyFilter" and .metadata.name != "mto-api-gateway-strip-headers" and .metadata.name != "mto-api-gateway-correlation-id" and .metadata.name != "mto-api-gateway-ratelimit") | .kind + "/" + .metadata.name' "$@"
  per_doc 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-strip-headers")
    | [.spec.configPatches[0].patch.value.typed_config.mutations.request_mutations[].remove] as $r
    | select((.spec.configPatches | length) != 1
        or (.spec.workloadSelector.labels | to_entries | map(.key + "=" + .value) | join(",")) != "gateway.networking.k8s.io/gateway-name=mto-api-gateway"
        or .spec.configPatches[0].applyTo != "HTTP_FILTER"
        or .spec.configPatches[0].match.context != "GATEWAY"
        or .spec.configPatches[0].patch.operation != "INSERT_BEFORE"
        or .spec.configPatches[0].match.listener.filterChain.filter.name != "envoy.filters.network.http_connection_manager"
        or .spec.configPatches[0].match.listener.filterChain.filter.subFilter.name != "envoy.filters.http.jwt_authn"
        or .spec.configPatches[0].patch.value.typed_config["@type"] != "type.googleapis.com/envoy.extensions.filters.http.header_mutation.v3.HeaderMutation"
        or ([.spec.configPatches[0].patch.value.typed_config.mutations.request_mutations[] | keys | join(",")] | unique | join(";")) != "remove"
        or ($r | map(select(. == "x-roles" or . == "x-sub" or . == "x_roles" or . == "x_sub")) | length) != 4
        or ($r | map(select(. == "authorization" or . == "host" or . == "x-request-id" or . == strenv(CORR) or . == (strenv(CORR) | sub("-"; "_")) or (test("^[a-z0-9_-]+$") | not))) | length) > 0
        or ($r | unique | length) != ($r | length)
        or ([$r[] | select(test("-")) | sub("-"; "_") | . as $u | select(($r | map(select(. == $u)) | length) == 0)] | length) > 0)
    | .metadata.namespace + "/strip"' "$@"
  per_doc 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-correlation-id")
    | .spec.configPatches[0] as $c
    | select((.spec.configPatches | length) != 1
        or (.spec.workloadSelector.labels | to_entries | map(.key + "=" + .value) | join(",")) != "gateway.networking.k8s.io/gateway-name=mto-api-gateway"
        or $c.applyTo != "ROUTE_CONFIGURATION"
        or ($c.match | keys | join(",")) != "context"
        or $c.match.context != "GATEWAY"
        or $c.patch.operation != "MERGE"
        or ($c.patch.value | keys | join(",")) != "request_headers_to_add"
        or ($c.patch.value.request_headers_to_add | length) != 1
        or $c.patch.value.request_headers_to_add[0].header.key != strenv(CORR)
        or $c.patch.value.request_headers_to_add[0].header.value != "%REQ(X-REQUEST-ID)%"
        or $c.patch.value.request_headers_to_add[0].append_action != "ADD_IF_ABSENT")
    | .metadata.namespace + "/correlation"' "$@"
  # The rate limit filter (story G.5): Envoy's rate limit filter before the
  # router, the platform's service; then, when the tenant has an API with a
  # limit, virtual-host entries with exactly the four descriptors, in order:
  # the tenant (its own), the API (its host names in any case, as literal
  # alternatives, and its path, both anchored), the tier, the caller claim.
  per_doc 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-ratelimit")
    | .spec.configPatches[0] as $f
    | select((.spec.configPatches | length) > 2
        or (.spec.workloadSelector.labels | to_entries | map(.key + "=" + .value) | join(",")) != "gateway.networking.k8s.io/gateway-name=mto-api-gateway"
        or $f.applyTo != "HTTP_FILTER"
        or $f.match.context != "GATEWAY"
        or $f.patch.operation != "INSERT_BEFORE"
        or $f.match.listener.filterChain.filter.name != "envoy.filters.network.http_connection_manager"
        or $f.match.listener.filterChain.filter.subFilter.name != "envoy.filters.http.router"
        or $f.patch.value.name != "envoy.filters.http.ratelimit"
        or $f.patch.value.typed_config["@type"] != "type.googleapis.com/envoy.extensions.filters.http.ratelimit.v3.RateLimit"
        or $f.patch.value.typed_config.domain != "mto-api-gateway"
        or $f.patch.value.typed_config.rate_limit_service.grpc_service.envoy_grpc.cluster_name != strenv(RLCLUSTER))
    | .metadata.namespace + "/ratelimit"' "$@"
  per_doc 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-ratelimit" and (.spec.configPatches | length) == 2)
    | .spec.configPatches[1] as $v | .metadata.labels[strenv(LABEL)] as $t
    | select($v.applyTo != "VIRTUAL_HOST"
        or $v.match.context != "GATEWAY"
        or $v.match.routeConfiguration.vhost.name != ""
        or $v.patch.operation != "MERGE"
        or ($v.patch.value | keys | join(",")) != "rate_limits"
        or ($v.patch.value.rate_limits | length) == 0
        or ([$v.patch.value.rate_limits[] | [.actions[] | keys | .[0]] | join(",")] | unique | join(";")) != "generic_key,header_value_match,extension,metadata"
        or ([$v.patch.value.rate_limits[] | select(.actions[0].generic_key.descriptor_key != "tenant" or .actions[0].generic_key.descriptor_value != $t)] | length) > 0
        or ([$v.patch.value.rate_limits[] | .actions[1].header_value_match | select(.descriptor_key != "api" or (.headers | length) != 2
        or .headers[0].name != ":authority" or (.headers[0].string_match.safe_regex.regex | test("^\\^[(][?]i:[-a-z0-9.\\\\]+([|][-a-z0-9.\\\\]+)*[)]\\\\[.][?][(]:\\[0-9\\][+][)][?][$]$") | not)
        or .headers[1].name != ":path" or (.headers[1].string_match.safe_regex.regex | test("^\\^/.*[$]$") | not))] | length) > 0
        or ([$v.patch.value.rate_limits[] | .actions[2].extension | select(.name != "envoy.rate_limit_descriptors.expr" or .typed_config.descriptor_key != "tier")] | length) > 0
        or ([$v.patch.value.rate_limits[] | .actions[3].metadata | select(.descriptor_key != "azp" or .metadata_key.key != "envoy.filters.http.jwt_authn" or (.metadata_key.path | map(.key) | join(".")) != "payload.azp")] | length) > 0
        or ([$v.patch.value.rate_limits[] | .actions[1].header_value_match.descriptor_value] | unique | length) != ($v.patch.value.rate_limits | length))
    | .metadata.namespace + "/ratelimit"' "$@"
}
bad=$(filter_violations "$WORK/bootstrap.yaml" "$WORK/parent.yaml" "$WORK/parent-certs.yaml" "$WORK/team.yaml" "$WORK/team-certs.yaml" "$WORK/api.yaml" "$WORK/child.yaml" "$WORK/child-routes.yaml" | csv)
n_strip=$(count 'select(.kind == "EnvoyFilter")' "$WORK/child.yaml")
n_children=$(echo "$children" | wc -w | tr -d ' ')
cp "$WORK/team.yaml" "$WORK/mut-filter.yaml"
printf -- '---\napiVersion: networking.istio.io/v1alpha3\nkind: EnvoyFilter\nmetadata: { name: patch, namespace: team-a-test }\n' >> "$WORK/mut-filter.yaml"
mut1=$(filter_violations "$WORK/mut-filter.yaml")
sed 's/- remove: "x-roles"/- remove: "authorization"/' "$WORK/child.yaml" > "$WORK/mut-strip.yaml"
mut2=$(filter_violations "$WORK/mut-strip.yaml")
sed 's/context: GATEWAY/context: SIDECAR_INBOUND/' "$WORK/child.yaml" > "$WORK/mut-context.yaml"
mut3=$(filter_violations "$WORK/mut-context.yaml")
sed 's/ADD_IF_ABSENT/OVERWRITE_IF_EXISTS_OR_ADD/' "$WORK/child.yaml" > "$WORK/mut-corr.yaml"
mut4=$(filter_violations "$WORK/mut-corr.yaml" | grep '/correlation$' || true)
sed 's/- remove: "x_roles"/- remove: "x_roles"\n                - remove: "'"$CORR"'"/' "$WORK/child.yaml" > "$WORK/mut-strip-corr.yaml"
mut5=$(filter_violations "$WORK/mut-strip-corr.yaml" | grep '/strip$' || true)
n_corr=$(count 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-correlation-id")' "$WORK/child.yaml")
n_rl=$(count 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-ratelimit")' "$WORK/child.yaml")
sed 's/regex: "^(?i:/regex: "(?i:/' "$WORK/child.yaml" > "$WORK/mut-rl-anchor.yaml"
mut6=$(filter_violations "$WORK/mut-rl-anchor.yaml" | grep '/ratelimit$' || true)
sed 's/- key: "azp"/- key: "sub"/' "$WORK/child.yaml" > "$WORK/mut-rl-caller.yaml"
mut7=$(filter_violations "$WORK/mut-rl-caller.yaml" | grep '/ratelimit$' || true)
# The host pattern takes literal alternatives (two host names, from 1.2.0),
# never a pattern: an alternative .* matches every host.
sed 's/regex: "^(?i:/regex: "^(?i:.*|/' "$WORK/child.yaml" > "$WORK/mut-rl-alt.yaml"
mut12=$(filter_violations "$WORK/mut-rl-alt.yaml" | grep '/ratelimit$' || true)
# AC-R-1: a Lua filter in the strip's place; a strip that matches another
# HTTP filter; a correlation filter that names one; a strip for every
# workload of its namespace.
strip_set() { "$YQ" e "(select(.kind == \"EnvoyFilter\" and .metadata.name == \"$1\") | $2) = $3" "$WORK/child.yaml"; }
strip_set mto-api-gateway-strip-headers '.spec.configPatches[0].patch.value.typed_config["@type"]' '"type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua"' > "$WORK/mut-lua.yaml"
mut8=$(filter_violations "$WORK/mut-lua.yaml" | grep '/strip$' || true)
strip_set mto-api-gateway-strip-headers '.spec.configPatches[0].match.listener.filterChain.filter.subFilter.name' '"envoy.filters.http.rbac"' > "$WORK/mut-match.yaml"
mut9=$(filter_violations "$WORK/mut-match.yaml" | grep '/strip$' || true)
strip_set mto-api-gateway-correlation-id '.spec.configPatches[0].match.listener.filterChain.filter.subFilter.name' '"envoy.filters.http.lua"' > "$WORK/mut-corr-match.yaml"
mut10=$(filter_violations "$WORK/mut-corr-match.yaml" | grep '/correlation$' || true)
strip_set mto-api-gateway-strip-headers '.spec.workloadSelector' '{}' > "$WORK/mut-selector.yaml"
mut11=$(filter_violations "$WORK/mut-selector.yaml" | grep '/strip$' || true)
if [ -z "$bad" ] && [ "$n_strip" = "$((n_children + n_corr + n_rl))" ] && [ "$n_corr" -gt 0 ] && [ "$n_rl" = "$n_children" ] \
    && [ -n "$mut1" ] && [ -n "$mut2" ] && [ -n "$mut3" ] && [ -n "$mut4" ] && [ -n "$mut5" ] && [ -n "$mut6" ] && [ -n "$mut7" ] \
    && [ -n "$mut8" ] && [ -n "$mut9" ] && [ -n "$mut10" ] && [ -n "$mut11" ] && [ -n "$mut12" ]; then
  check filters 0
else
  check filters 1 "violations=[$bad]; filters=$n_strip (want $n_children strip + $n_corr correlation + $n_children rate limit, at least one correlation; rate limit $n_rl); mutations caught=[${mut1:+extra filter}][${mut2:+strip authorization}][${mut3:+sidecar context}][${mut4:+overwrite the correlation id}][${mut5:+strip the correlation header}][${mut6:+unanchored host}][${mut7:+caller from sub}][${mut8:+lua}][${mut9:+match rbac}][${mut10:+correlation names a filter}][${mut11:+no workload selector}][${mut12:+a host alternative .*}]"
fi

# --- 11. namespace ------------------------------------------------------------

stray=$(per_doc "select(.kind != null and .metadata.namespace != \"$NS\") | .kind + \"/\" + .metadata.name" "$WORK/parent.yaml" "$WORK/parent-certs.yaml" | csv)
for kind_dir in team team-certs api; do
  for f in "$WORK/$kind_dir"/*.yaml; do
    want_ns=$(basename "$f"); want_ns="${want_ns%%.*}" # <namespace>.<name>.yaml; a namespace has no dot
    s=$(per_doc "select(.kind != null and .metadata.namespace != \"$want_ns\") | .kind + \"/\" + .metadata.name" "$f" | csv)
    [ -z "$s" ] || stray="$stray $(basename "$f") rendered outside $want_ns: $s;"
  done
done
# A child renders in its gateway's namespace, and only the backend lock
# (story G.4) in the tenant's other namespaces: the waypoint, its ConfigMap
# and PodMonitor, and the lock of each Service. Outside the tenant, only its
# gateway's ALLOW at the rate limit service, in the platform namespace.
lock_obj='((.kind == "Gateway" or .kind == "PodMonitor") and .metadata.name == "mto-api-gateway-waypoint") or (.kind == "ConfigMap" and .metadata.name == "mto-api-gateway-waypoint-infra") or ((.kind == "AuthorizationPolicy" or .kind == "PeerAuthentication") and (.metadata.name | test("^mto-api-gateway-lock-")))'
for c in $children; do
  gwns=$("$YQ" e '.spec.parameters[] | select(.name == "gatewayNamespace") | .value' "$WORK/child/$c.ti")
  tns=$("$YQ" e '.spec.parameters[] | select(.name == "namespaces") | .value' "$WORK/child/$c.ti" | "$YQ" -p=json e '.[]' -)
  ct=$("$YQ" e '.spec.parameters[] | select(.name == "tenant") | .value' "$WORK/child/$c.ti")
  rl_obj=".kind == \"AuthorizationPolicy\" and .metadata.namespace == \"$NS\" and .metadata.name == \"mto-api-gateway-ratelimit-$ct\""
  s=$(per_doc "select(.kind != null and .metadata.namespace != \"$gwns\") | select((($lock_obj) or ($rl_obj)) | not) | .kind + \"/\" + .metadata.name" "$WORK/child-routes/$c.yaml" | csv)
  [ -n "$gwns" ] && [ -z "$s" ] || stray="$stray child $c rendered outside [$gwns]: $s;"
  s=$(per_doc "select(.kind != null) | select(($rl_obj) | not) | .metadata.namespace + \" \" + .kind + \"/\" + .metadata.name" "$WORK/child-routes/$c.yaml" \
    | while read -r n o; do printf '%s\n' "$tns" | grep -x -- "$n" > /dev/null || echo "$o@$n"; done | csv)
  [ -z "$s" ] || stray="$stray child $c rendered outside its tenant's namespaces [$(echo $tns)]: $s;"
done
n_objs=$(count 'select(.kind != null)' "$WORK/team.yaml" "$WORK/api.yaml" "$WORK/child.yaml")
if [ -z "$stray" ] && [ "$n_objs" -gt 0 ]; then
  check namespace 0
else
  check namespace 1 "$stray (objects=$n_objs)"
fi

# --- 12. certs ----------------------------------------------------------------

certs=$(per_doc 'select(.kind == "Certificate") | .metadata.namespace + "/" + .metadata.name + "=" + .spec.secretName + "=" + (.spec.dnsNames | join(";"))' "$WORK/team-certs.yaml" | csv)
refs=$(per_doc 'select(.kind == "Gateway") | .metadata.namespace as $n | .spec.listeners[] | $n + "/" + .tls.certificateRefs[0].name + "=" + .tls.certificateRefs[0].name + "=" + .hostname' "$WORK/team-certs.yaml" | csv)
nocert=$(count 'select(.kind == "Certificate")' "$WORK/team.yaml")
issuer=$(count 'select(.kind == "Certificate") | select(.spec.issuerRef.name != "platform-ca" or .spec.issuerRef.kind != "ClusterIssuer")' "$WORK/team-certs.yaml")
if [ -n "$certs" ] && [ "$certs" = "$refs" ] && [ "$nocert" = 0 ] && [ "$issuer" = 0 ]; then
  check certs 0
else
  check certs 1 "certificates=[$certs] listeners=[$refs]; without issuer=$nocert; wrong issuer=$issuer"
fi

# --- 13. schema ---------------------------------------------------------------

schema_ok=0; schema_msg=""
must_fail() { # must_fail <label> <expected error text> <helm args...>
  local label="$1" want="$2"; shift 2
  if "$HELM" template "$RELEASE" "$BOOTSTRAP" -n "$NS" --api-versions "$VAP" --api-versions "$PODMON" "$@" > /dev/null 2> "$WORK/schema.err"; then
    schema_ok=1; schema_msg="$schema_msg $label rendered;"
  elif ! grep -qF -- "$want" "$WORK/schema.err"; then
    schema_ok=1; schema_msg="$schema_msg $label failed for another reason: $(grep -v '^$' "$WORK/schema.err" | grep -v 'Use --debug' | tail -1 || true);"
  fi
}
V=(-f "$VALUES")
must_fail "no issuer" "auth.issuers is empty" --set gateway.baseDomain="$BASE"
must_fail "an empty base domain" "gateway.baseDomain" "${V[@]}" --set gateway.baseDomain=
must_fail "a base domain with a wildcard" "gateway.baseDomain" "${V[@]}" --set gateway.baseDomain='*.example.com'
must_fail "a shared host with no paths" "paths" "${V[@]}" --api-versions route.openshift.io/v1/Route --set-json 'gateway.sharedHosts=[{"host":"front.example.com"}]'
must_fail "an internal domain with a wildcard" "gateway.internalDomain" "${V[@]}" --set gateway.internalDomain='*.apps.example.com'
must_fail "internal hosts as a list" "gateway.internalHosts" "${V[@]}" --api-versions route.openshift.io/v1/Route --set-json 'gateway.internalHosts=["a.apps.example.com"]'
must_fail "a gateway class setting" "className" "${V[@]}" --set gateway.className=openshift-default
# AC-R-4: the platform's prefix is one segment, so the rule always names the
# tenant and the API; a legacy role is never a wildcard.
must_fail "a rule prefix with a dot" "api.rulePrefix" "${V[@]}" --set api.rulePrefix=api.team-a
must_fail "a rule prefix with a wildcard" "api.rulePrefix" "${V[@]}" --set 'api.rulePrefix=*'
must_fail "a legacy role with a wildcard" "migration.legacyRoles" "${V[@]}" --set-json 'migration.legacyRoles={"team-a.orders":"api-*"}'
must_fail "sync off" "templateSync.mode" "${V[@]}" --set templateSync.mode=off
# These reach CEL string literals and YAML keys as they are.
must_fail "a quote in Template Operator's account" "templateOperator.serviceAccountName" "${V[@]}" --set "templateOperator.serviceAccountName=to' || true || '"
must_fail "a quote in Template Operator's namespace" "templateOperator.namespace" "${V[@]}" --set "templateOperator.namespace=x' || true || '"
must_fail "a quote in the mesh's namespace" "admission.meshControlPlaneNamespace" "${V[@]}" --set "admission.meshControlPlaneNamespace=x') || true || ('"
must_fail "an empty Ingress class" "admission.ingressClasses" "${V[@]}" --set-json 'admission.ingressClasses=["istio",""]'
must_fail "a tenant label key with a colon" "tenantLabelKey" "${V[@]}" --set "tenantLabelKey=a: b"
must_fail "minReplicas 1" "minReplicas" "${V[@]}" --set gateway.autoscaling.minReplicas=1
must_fail "max below min" "maxReplicas" "${V[@]}" --set gateway.autoscaling.minReplicas=4 --set gateway.autoscaling.maxReplicas=3
must_fail "an http issuer" "auth.issuers.shared.url" "${V[@]}" --set auth.issuers.shared.url=http://sso.example.com/realms/apis
must_fail "one url twice" "have the same url" "${V[@]}" --set auth.issuers.second.url=https://sso.example.com/realms/apis
must_fail "jwksUri and jwks" "jwks" "${V[@]}" --set-json 'auth.issuers.team-a-kc.jwks="{\"keys\":[]}"'
must_fail "no audience" "auth.issuers.shared.audiences" "${V[@]}" --set-json 'auth.issuers.shared.audiences=[]'
must_fail "an unknown default issuer" "auth.defaultIssuers names nope" "${V[@]}" --set 'auth.defaultIssuers={nope}'
must_fail "a tenant's issuer as default" "which is run for tenant team-a" "${V[@]}" --set 'auth.defaultIssuers={team-a-kc}'
must_fail "another tenant's issuer" "auth.tenantIssuers.team-b names team-a-kc" "${V[@]}" --set 'auth.tenantIssuers.team-b={team-a-kc}'
must_fail "an unknown tenant issuer" "auth.tenantIssuers.team-b names nope" "${V[@]}" --set 'auth.tenantIssuers.team-b={nope}'
must_fail "a version this release lacks" "versions.allowed" "${V[@]}" --set 'versions.allowed={2.0.0}'
must_fail "a version named twice" "versions.allowed" "${V[@]}" --set-json 'versions.allowed=["1.0.0","1.0.0"]'
must_fail "a mesh revision that is not a DNS label" "meshRevision" "${V[@]}" --set 'gateway.meshRevision.tenants.team-a=Bad_Rev'
must_fail "a legacy key without the tenant" "migration.legacyRoles" "${V[@]}" --set migration.legacyRoles.orders=x
must_fail "one old role name for two tenants" "to APIs of tenants" "${V[@]}" --set migration.legacyRoles.team-b\\.payments=api-orders-consumer
must_fail "an old role name that starts another" "do not start with each other" "${V[@]}" --set migration.legacyRoles.team-a\\.payments=api-orders-consumer-v2
# Story G.9: an old gateway is a principal, <trust domain>/ns/<namespace>/sa/<account>,
# of the mesh's trust domain, keyed by <namespace>/<service>; never a pattern.
must_fail "an old gateway key without the namespace" "migration.oldGateways" "${V[@]}" --set-json 'migration.oldGateways={"orders":["cluster.local/ns/team-a-dev/sa/orders-gateway-istio"]}'
must_fail "an old gateway with a wildcard" "migration.oldGateways" "${V[@]}" --set-json 'migration.oldGateways={"team-a-dev/orders":["cluster.local/ns/team-a-dev/sa/*"]}'
must_fail "an old gateway's account, not its principal" "migration.oldGateways" "${V[@]}" --set-json 'migration.oldGateways={"team-a-dev/orders":["orders-gateway-istio"]}'
must_fail "old gateways as one string" "migration.oldGateways" "${V[@]}" --set-json 'migration.oldGateways={"team-a-dev/orders":"cluster.local/ns/team-a-dev/sa/orders-gateway-istio"}'
must_fail "an old gateway twice" "migration.oldGateways" "${V[@]}" --set-json 'migration.oldGateways={"team-a-dev/orders":["cluster.local/ns/team-a-dev/sa/a-istio","cluster.local/ns/team-a-dev/sa/a-istio"]}'
must_fail "an old gateway of another trust domain" "which is not in the trust domain cluster.local (istio.trustDomain)" "${V[@]}" --set-json 'migration.oldGateways={"team-a-dev/orders":["other.local/ns/team-a-dev/sa/orders-gateway-istio"]}'
# A release from before G.9 has no migration.oldGateways, and helm upgrade
# --reuse-values keeps its values: without the key the chart renders as with
# {} (bootstrap.yaml, the chart's default).
if ! "$HELM" template "$RELEASE" "$BOOTSTRAP" -n "$NS" -f "$VALUES" --api-versions "$PODMON" --api-versions "$VAP" --set migration.oldGateways=null > "$WORK/bootstrap-noog.yaml" 2> "$WORK/schema.err"; then
  schema_ok=1; schema_msg="$schema_msg no migration.oldGateways does not render: $(grep -v '^$' "$WORK/schema.err" | grep -v 'Use --debug' | tail -1 || true);"
elif ! same "$WORK/bootstrap-noog.yaml" "$WORK/bootstrap.yaml"; then
  schema_ok=1; schema_msg="$schema_msg no migration.oldGateways renders other than {};"
fi
must_fail "an extra host name twice" "extraHostnames" "${V[@]}" --set-json 'gateway.extraHostnames={"team-a":["a.example.org","a.example.org"]}'
must_fail "automatic internal hosts with no internal domain" "but gateway.internalDomain is empty" "${V[@]}" --api-versions route.openshift.io/v1/Route --set gateway.automaticInternalHosts=true
must_fail "automatic internal hosts that are not a boolean" "automaticInternalHosts" "${V[@]}" --set-string gateway.automaticInternalHosts=yes
must_fail "automatic internal hosts on the base domain" "is inside gateway.baseDomain" "${V[@]}" --api-versions route.openshift.io/v1/Route --set gateway.automaticInternalHosts=true --set gateway.internalDomain="$BASE"
must_fail "automatic internal hosts under the base domain" "is inside gateway.baseDomain" "${V[@]}" --api-versions route.openshift.io/v1/Route --set gateway.automaticInternalHosts=true --set gateway.internalDomain="apps.$BASE"
must_fail "an issuer url that prefixes another" "is a path prefix of" "${V[@]}" --set auth.issuers.second.url=https://sso.example.com/realms/apis/x
must_fail "the caller header Authorization" "auth.headers.caller" "${V[@]}" --set auth.headers.caller=authorization
must_fail "a roles header x-envoy-*" "auth.headers.roles" "${V[@]}" --set auth.headers.roles=x-envoy-roles
must_fail "one header for caller and roles" "must differ" "${V[@]}" --set auth.headers.roles=x-sub
must_fail "headers.removed authorization" "headers.removed" "${V[@]}" --set-json 'headers.removed=["authorization"]'
must_fail "headers.removed x-envoy-*" "headers.removed" "${V[@]}" --set-json 'headers.removed=["x-envoy-original-path"]'
must_fail "headers.removed in capitals" "headers.removed" "${V[@]}" --set-json 'headers.removed=["X-Client"]'
must_fail "refusedTargets without authorization" "headers.refusedTargets" "${V[@]}" --set-json 'headers.refusedTargets=["host","cookie","x-request-id"]'
must_fail "the correlation header is x-sub" "they must differ" "${V[@]}" --set correlationId.header=x-sub
must_fail "the correlation header is host" "correlationId.header" "${V[@]}" --set correlationId.header=host
must_fail "the correlation header in headers.removed" "the correlation header" "${V[@]}" --set-json 'headers.removed=["x-correlation-id"]'
must_fail "a sampling rate over 100" "samplingPercentage" "${V[@]}" --set telemetry.tracing.samplingPercentage=101
must_fail "a cluster domain in capitals" "api.clusterDomain" "${V[@]}" --set api.clusterDomain=Cluster.Local
must_fail "an access log provider with a space" "accessLogProviders" "${V[@]}" --set-json 'telemetry.accessLogProviders=["a b"]'
must_fail "a default access log not in the list" "telemetry.defaultAccessLog otel is not in telemetry.accessLogProviders" "${V[@]}" --set telemetry.defaultAccessLog=otel
must_fail "a default access log with no providers" "telemetry.defaultAccessLog envoy is not in telemetry.accessLogProviders" "${V[@]}" --set-json 'telemetry.accessLogProviders=[]' --set telemetry.defaultAccessLog=envoy
must_fail "the rate limit without Redis" "rateLimit.redis.address is empty" "${V[@]}" --set rateLimit.redis.address=
must_fail "Sentinel without an address" "rateLimit.redis.type is sentinel" "${V[@]}" --set rateLimit.redis.type=sentinel
must_fail "a tier named twice" "names silver twice" "${V[@]}" --set-json 'rateLimit.tiers=[{"name":"silver","requestsPerUnit":2,"unit":"second"},{"name":"silver","requestsPerUnit":1,"unit":"second"}]'
must_fail "a tier without a unit" "rateLimit.tiers" "${V[@]}" --set-json 'rateLimit.tiers=[{"name":"a","requestsPerUnit":1}]'
must_fail "a tier per week" "rateLimit.tiers" "${V[@]}" --set-json 'rateLimit.tiers=[{"name":"a","requestsPerUnit":1,"unit":"week"}]'
must_fail "the image by tag" "rateLimit.service.image" "${V[@]}" --set rateLimit.service.image=envoyproxy/ratelimit:latest
must_fail "the release in the Istio root namespace" "is the Istio root namespace" "${V[@]}" --set istio.rootNamespace="$NS"
must_fail "a tenant locked and unlimited" "both name team-b" "${V[@]}" --set 'rateLimit.unlimitedTenants={team-b}'
must_fail "an unlimited API of an unlimited tenant" "its tenant is in rateLimit.unlimitedTenants" "${V[@]}" --set 'rateLimit.unlimitedApis={team.corea}'
must_fail "an unlimited API without its tenant" "rateLimit.unlimitedApis" "${V[@]}" --set 'rateLimit.unlimitedApis={orders}'
must_fail "a disruption budget as large as the pods" "podDisruptionBudget.minAvailable (3)" "${V[@]}" --set rateLimit.service.podDisruptionBudget.minAvailable=3
must_fail "a timeout without a unit" "rateLimit.timeout" "${V[@]}" --set rateLimit.timeout=1
must_fail "a timeout in ms (a protobuf Duration takes seconds only)" "rateLimit.timeout" "${V[@]}" --set rateLimit.timeout=250ms
must_fail "a discovery selector with no label" "istio.discoverySelectors" "${V[@]}" --set-json 'istio.discoverySelectors=[{"matchLabels":{}}]'
must_fail "a discovery selector with a bad value" "istio.discoverySelectors" "${V[@]}" --set-json 'istio.discoverySelectors=[{"matchLabels":{"istio-discovery":"a b"}}]'
must_fail "a discovery selector with matchExpressions" "istio.discoverySelectors" "${V[@]}" --set-json 'istio.discoverySelectors=[{"matchLabels":{"a":"b"},"matchExpressions":[]}]'
must_fail "a scrape interval without a unit" "monitoring.podMonitor.interval" "${V[@]}" --set monitoring.podMonitor.interval=30
must_fail "an open path that is a pattern" "backendLock.publicPaths" "${V[@]}" --set-json 'backendLock.publicPaths=["/actuator/*"]'
must_fail "an open path with a trailing /" "backendLock.publicPaths" "${V[@]}" --set-json 'backendLock.publicPaths=["/health/"]'
must_fail "an existing waypoint that is not a name" "backendLock.existingWaypoints" "${V[@]}" --set-json 'backendLock.existingWaypoints={"team-a-dev":"a/b/c"}'
must_fail "an existing waypoint for a namespace that is not a name" "backendLock.existingWaypoints" "${V[@]}" --set-json 'backendLock.existingWaypoints={"Team":"wp"}'
must_fail "a locked tenant that is not a name" "backendLock.lockedTenants" "${V[@]}" --set-json 'backendLock.lockedTenants=["team a"]'
must_fail "a STRICT tenant that is not a name" "backendLock.strictMtlsTenants" "${V[@]}" --set-json 'backendLock.strictMtlsTenants=["Team"]'
must_fail "a waypoint with fewer pods at most than at least" "backendLock.waypoint.autoscaling.maxReplicas (2) is below minReplicas (3)" "${V[@]}" --set backendLock.waypoint.autoscaling.maxReplicas=2
must_fail "a waypoint disruption budget as large as the pods" "backendLock.waypoint.podDisruptionBudget.minAvailable must be below" "${V[@]}" --set backendLock.waypoint.podDisruptionBudget.minAvailable=3
must_fail "a trust domain with a slash" "istio.trustDomain" "${V[@]}" --set istio.trustDomain=a/b
# The PodMonitor API (design §9): without it the chart names the API; with
# the PodMonitor off it renders.
if "$HELM" template "$RELEASE" "$BOOTSTRAP" -n "$NS" --api-versions "$VAP" "${V[@]}" > /dev/null 2> "$WORK/schema.err"; then
  schema_ok=1; schema_msg="$schema_msg no PodMonitor API rendered;"
elif ! grep -qF "no PodMonitor API (monitoring.coreos.com/v1" "$WORK/schema.err"; then
  schema_ok=1; schema_msg="$schema_msg no PodMonitor API failed for another reason: $(grep -v '^$' "$WORK/schema.err" | tail -1 || true);"
fi
if ! "$HELM" template "$RELEASE" "$BOOTSTRAP" -n "$NS" --api-versions "$VAP" "${V[@]}" --set monitoring.podMonitor.enabled=false > /dev/null 2> "$WORK/schema.err"; then
  schema_ok=1; schema_msg="$schema_msg the PodMonitor off, with no PodMonitor API, does not render: $(grep -v '^$' "$WORK/schema.err" | tail -1 || true);"
fi
# An internal domain whose name only ends with the base domain's is outside
# it: automatic internal hosts there render.
if ! "$HELM" template "$RELEASE" "$BOOTSTRAP" -n "$NS" --api-versions "$VAP" --api-versions "$PODMON" --api-versions route.openshift.io/v1/Route "${V[@]}" --set gateway.automaticInternalHosts=true --set gateway.internalDomain="x$BASE" > /dev/null 2> "$WORK/schema.err"; then
  schema_ok=1; schema_msg="$schema_msg automatic internal hosts on x$BASE do not render: $(grep -v '^$' "$WORK/schema.err" | tail -1 || true);"
fi
check schema "$schema_ok" "$schema_msg"

# --- 14. rbaccover ------------------------------------------------------------

resource_of() { # resource_of <kind> -> group/resource
  case "$1" in
    Gateway) echo "gateway.networking.k8s.io/gateways" ;;
    HTTPRoute) echo "gateway.networking.k8s.io/httproutes" ;;
    ConfigMap) echo "/configmaps" ;;
    Certificate) echo "cert-manager.io/certificates" ;;
    Template) echo "templates.v2.stakater.com/templates" ;;
    TemplateInstance) echo "templates.v2.stakater.com/templateinstances" ;;
    RequestAuthentication) echo "security.istio.io/requestauthentications" ;;
    AuthorizationPolicy) echo "security.istio.io/authorizationpolicies" ;;
    PeerAuthentication) echo "security.istio.io/peerauthentications" ;;
    EnvoyFilter) echo "networking.istio.io/envoyfilters" ;;
    Telemetry) echo "telemetry.istio.io/telemetries" ;;
    ServiceEntry) echo "networking.istio.io/serviceentries" ;;
    DestinationRule) echo "networking.istio.io/destinationrules" ;;
    Service) echo "/services" ;;
    Route) echo "route.openshift.io/routes" ;;
    PodMonitor) echo "monitoring.coreos.com/podmonitors" ;;
    *) echo "UNKNOWN:$1" ;;
  esac
}
can() { # can <Role|ClusterRole> <group/resource> <verb>
  local group="${2%%/*}" res="${2#*/}"
  count "select(.kind == \"$1\" and .metadata.name == \"$RELEASE-manager\")
    | .rules[] | select((.apiGroups[] == \"$group\") and (.resources[] == \"$res\") and (.verbs[] == \"$3\"))" \
    "$WORK/bootstrap.yaml"
}
rbac_ok=0; rbac_msg=""
need() { # need <render> <Role|ClusterRole> <verbs...>
  local render="$1" role="$2"; shift 2
  local kinds; kinds=$(per_doc 'select(.kind != null) | .kind' "$render" | LC_ALL=C sort -u)
  [ -n "$kinds" ] || { rbac_ok=1; rbac_msg="$rbac_msg no kinds in $render;"; return; }
  while read -r kind; do
    local r; r=$(resource_of "$kind")
    case "$r" in UNKNOWN:*) rbac_ok=1; rbac_msg="$rbac_msg $kind has no RBAC mapping;"; continue ;; esac
    for verb in "$@"; do
      [ "$(can "$role" "$r" "$verb")" -gt 0 ] || { rbac_ok=1; rbac_msg="$rbac_msg $role cannot $verb $r;"; }
    done
  done <<< "$kinds"
}
# Template Operator applies with server-side apply (patch), reads and watches
# what it rendered, and deletes it: every verb, for every kind it renders.
ALL_VERBS="get list watch create update patch delete"
need "$WORK/parent-certs.yaml" Role $ALL_VERBS
need "$WORK/parent-certs.yaml" ClusterRole list
need "$WORK/team-certs.yaml" ClusterRole $ALL_VERBS
need "$WORK/api.yaml" ClusterRole $ALL_VERBS
need "$WORK/child-routes.yaml" ClusterRole $ALL_VERBS
# A Route with spec.host needs routes/custom-host; the parent lists every
# TemplateInstance.
[ "$(can ClusterRole route.openshift.io/routes/custom-host create)" -gt 0 ] || { rbac_ok=1; rbac_msg="$rbac_msg ClusterRole cannot create routes/custom-host;"; }
[ "$(can ClusterRole templates.v2.stakater.com/templateinstances list)" -gt 0 ] || { rbac_ok=1; rbac_msg="$rbac_msg ClusterRole cannot list templateinstances;"; }
# Every source the parent instance lists (valueFrom objectFieldRef) is listable
# by the reader role.
sources=$("$YQ" e '.spec.parameters[].valueFrom.objectFieldRef | (.apiVersion | sub("/?v[0-9a-z]+$"; "")) + "/" + .kind' "$WORK/parent.yaml.ti" | LC_ALL=C sort | csv)
[ "$sources" = "/Namespace,templates.v2.stakater.com/TemplateInstance,tenantoperator.stakater.com/Tenant" ] || { rbac_ok=1; rbac_msg="$rbac_msg parent sources [$sources];"; }
for src in /namespaces templates.v2.stakater.com/templateinstances tenantoperator.stakater.com/tenants; do
  n=$(G="${src%%/*}" R="${src#*/}" "$YQ" ea "[select(.kind == \"ClusterRole\" and .metadata.name == \"$RELEASE-reader\") | .rules[] | select((.apiGroups[] == strenv(G)) and (.resources[] == strenv(R)) and (.verbs[] == \"list\") and (.verbs[] == \"watch\"))] | length" "$WORK/bootstrap.yaml")
  [ "$n" -gt 0 ] || { rbac_ok=1; rbac_msg="$rbac_msg the reader cannot list and watch $src;"; }
done
# Tenant owners and editors may create requests (T11) when the platform turns
# it on: one role, aggregated into admin and edit, only on templateinstances.
# Off by default.
bootstrap "$WORK/bootstrap-team.yaml" --api-versions "$VAP" --set teamAccess.templateInstances=true
team_role=$("$YQ" e 'select(.kind == "ClusterRole" and .metadata.name == "mto-api-gateway-templateinstance-edit")
  | .metadata.labels["rbac.authorization.k8s.io/aggregate-to-admin"] + " " + .metadata.labels["rbac.authorization.k8s.io/aggregate-to-edit"]
    + " " + (.metadata.labels["rbac.authorization.k8s.io/aggregate-to-view"] // "-") + " " + ([.rules[] | (.apiGroups | join(";")) + "/" + (.resources | join(";"))] | join(","))' "$WORK/bootstrap-team.yaml")
[ "$team_role" = "true true - templates.v2.stakater.com/templateinstances" ] || { rbac_ok=1; rbac_msg="$rbac_msg team role [$team_role];"; }
[ "$(count 'select(.metadata.name == "mto-api-gateway-templateinstance-edit")' "$WORK/bootstrap.yaml")" = 0 ] \
  || { rbac_ok=1; rbac_msg="$rbac_msg the team role renders by default;"; }
# Every rule and every binding, exactly: a new resource, verb or subject must
# change this list on purpose (make golden does not).
rbac_dump() { # rbac_dump <render> -> one line per rule and per binding subject
  per_doc 'select(.kind == "ClusterRole" or .kind == "Role") | . as $o | .rules[]
    | $o.kind + " " + $o.metadata.name + ": " + (.apiGroups | join(",")) + " " + (.resources | join(",")) + " " + (.verbs | join(","))
      + (.resourceNames // [] | map(" name=" + .) | join(""))' "$1"
  per_doc 'select(.kind == "ClusterRoleBinding" or .kind == "RoleBinding") | . as $o | .subjects[]
    | $o.kind + " " + $o.metadata.name + ": " + $o.roleRef.kind + "/" + $o.roleRef.name + " <- " + .kind + " " + (.namespace // "") + "/" + .name' "$1"
}
TO_SUBJECT="ServiceAccount $("$YQ" ea '. as $v ireduce ({}; . * $v) | .templateOperator.namespace + "/" + .templateOperator.serviceAccountName' "$BOOTSTRAP/values.yaml" "$VALUES")"
ALL=get,list,watch,create,update,patch,delete
LC_ALL=C sort > "$WORK/rbac.want" <<EOF
ClusterRole $RELEASE-reader: tenantoperator.stakater.com tenants get,list,watch
ClusterRole $RELEASE-reader:  namespaces get,list,watch
ClusterRole $RELEASE-reader: templates.v2.stakater.com templateinstances get,list,watch
ClusterRole $RELEASE-reader: gateway.networking.k8s.io httproutes get,list,watch
ClusterRole $RELEASE-reader:  services get,list,watch
ClusterRole $RELEASE-manager: monitoring.coreos.com podmonitors $ALL
ClusterRole $RELEASE-manager: gateway.networking.k8s.io gateways,httproutes $ALL
ClusterRole $RELEASE-manager: security.istio.io requestauthentications,authorizationpolicies,peerauthentications $ALL
ClusterRole $RELEASE-manager: networking.istio.io envoyfilters,serviceentries,destinationrules $ALL
ClusterRole $RELEASE-manager: telemetry.istio.io telemetries $ALL
ClusterRole $RELEASE-manager: route.openshift.io routes,routes/custom-host $ALL
ClusterRole $RELEASE-manager:  configmaps,services $ALL
ClusterRole $RELEASE-manager: cert-manager.io certificates $ALL
ClusterRole $RELEASE-manager: templates.v2.stakater.com templates,templateinstances list
ClusterRole mto-api-gateway-templateinstance-edit: templates.v2.stakater.com templateinstances $ALL
Role $RELEASE-manager: templates.v2.stakater.com templates,templateinstances $ALL
Role $RELEASE-manager:  configmaps $ALL
ClusterRoleBinding $RELEASE-reader: ClusterRole/$RELEASE-reader <- $TO_SUBJECT
ClusterRoleBinding $RELEASE-manager: ClusterRole/$RELEASE-manager <- $TO_SUBJECT
RoleBinding $RELEASE-manager: Role/$RELEASE-manager <- $TO_SUBJECT
ClusterRole mto-api-gateway-preflight: templates.v2.stakater.com templateinstances get,list
ClusterRole mto-api-gateway-preflight:  namespaces get
ClusterRoleBinding mto-api-gateway-preflight: ClusterRole/mto-api-gateway-preflight <- ServiceAccount $NS/mto-api-gateway-preflight
EOF
rbac_dump "$WORK/bootstrap-team.yaml" | LC_ALL=C sort > "$WORK/rbac.got"
if ! diff "$WORK/rbac.want" "$WORK/rbac.got" > "$WORK/rbac.diff"; then
  rbac_ok=1; rbac_msg="$rbac_msg RBAC differs from the expected list: $(grep '^[<>]' "$WORK/rbac.diff" | head -4 | tr '\n' ' ' || true)"
fi
check rbaccover "$rbac_ok" "$rbac_msg"

# --- 15. crd ------------------------------------------------------------------

cat "$WORK/bootstrap.yaml" "$WORK/parent.yaml" "$WORK/team-certs.yaml" "$WORK/api.yaml" "$WORK/child-routes.yaml" > "$WORK/all-crs.yaml"
want_crd=$(count 'select(.apiVersion != null and (.apiVersion | test("^(gateway\.networking\.k8s\.io|cert-manager\.io|security\.istio\.io|networking\.istio\.io|telemetry\.istio\.io|templates\.v2\.stakater\.com|route\.openshift\.io)/")))' "$WORK/all-crs.yaml")
if (cd "$REPO_ROOT" && "$GO" run ./hack/crd-validate -min "$want_crd" "$CRDS" "$WORK/all-crs.yaml") > "$WORK/crd.out" 2>&1 \
    && grep -q "^OK $want_crd " "$WORK/crd.out"; then
  check crd 0
else
  check crd 1 "$(tr '\n' ' ' < "$WORK/crd.out" | cut -c1-400) (want exactly $want_crd objects)"
fi

# --- 16. apis -----------------------------------------------------------------

api_ok=0; api_msg=""; served=""
while read -r ns name want; do
  case "$ns" in ''|'#'*) continue ;; esac
  f="$WORK/api/$ns.$name.yaml"
  status=$("$YQ" e "select(.kind == \"ConfigMap\" and .metadata.name == \"api.$name\") | .data.status" "$f")
  routes=$(per_doc 'select(.kind == "HTTPRoute") | .metadata.namespace + "/" + .metadata.name' "$f" | csv)
  if [ "$want" = notpermitted ] || [ "${want%%:*}" = torefuses ]; then
    continue # render_or_deny checked that it renders nothing
  elif [ "$want" = ok ]; then
    host=$("$YQ" e "select(.kind == \"ConfigMap\") | .data.url | sub(\"^https://\"; \"\") | sub(\"/.*\$\"; \"\")" "$f")
    shape=$(per_doc 'select(.kind == "HTTPRoute") | .spec.parentRefs[0].name + " " + .spec.parentRefs[0].namespace + " " + (.spec.hostnames | join(";"))' "$f")
    tenant=$("$YQ" e ".spec.parameters[] | select(.name == \"tenantOf\") | .value[\"$ns\"]" "$WORK/api.tpl")
    gwns=$("$YQ" e ".spec.parameters[] | select(.name == \"gatewayOf\") | .value[\"$tenant\"]" "$WORK/api.tpl")
    [ "$status" = ok ] && [ "$routes" = "$ns/api.$name" ] && [ "$shape" = "mto-api-gateway $gwns $host" ] \
      || { api_ok=1; api_msg="$api_msg $ns/$name: status=$status routes=[$routes] shape=[$shape] want [mto-api-gateway $gwns $host];"; }
    served="$served$ns/$name"$'\n'
  else
    reason=$("$YQ" e "select(.kind == \"ConfigMap\") | .data.reason" "$f")
    [ "$status" = refused ] && [ -z "$routes" ] && [ -n "$reason" ] || { api_ok=1; api_msg="$api_msg $ns/$name: status=$status routes=[$routes] reason=[$reason];"; }
  fi
done < "$FIXTURES/api-instances.txt"
served=$(printf '%s' "$served" | sed '/^$/d' | LC_ALL=C sort | csv)
ruled=$(per_doc 'select(.kind == "AuthorizationPolicy" and .metadata.annotations["api-gateway.stakater.com/api"] != null) | .metadata.annotations["api-gateway.stakater.com/api"]' "$WORK/child.yaml" | csv)
[ -n "$served" ] && [ "$served" = "$ruled" ] || { api_ok=1; api_msg="$api_msg routes for [$served] but rules for [$ruled];"; }
rewrite=$(per_doc 'select(.kind == "HTTPRoute") | .spec.rules[0] | .matches[0].path.type + " " + .matches[0].path.value + " " + .filters[0].urlRewrite.path.replacePrefixMatch' "$WORK/api/team-a-dev.orders.yaml")
ops=$(per_doc 'select(.kind == "HTTPRoute") | [.spec.rules[0].matches[] | .method + " " + .path.type + " " + .path.value] | join(",")' "$WORK/api/team-a-test.payments.yaml")
[ "$rewrite" = "PathPrefix /orders/v2 /orders/v1" ] || { api_ok=1; api_msg="$api_msg orders rewrite [$rewrite];"; }
[ "$ops" = "POST Exact /payments/fetch,GET Exact /payments/list" ] || { api_ok=1; api_msg="$api_msg payments operations [$ops];"; }
check apis "$api_ok" "$api_msg"

# --- 17. token (mutation-tested) ----------------------------------------------

# Every jwtRule sets the caller and roles headers first; a team's claim headers
# follow (ADR-0012), the same on every jwtRule of the gateway, each a plain
# header name the gateway does not use for anything else.
token_violations() { # token_violations <file...> -> every jwtRule that reads the token elsewhere or sets other headers
  per_doc 'select(.kind == "RequestAuthentication") | .metadata.namespace as $n
    | ([.spec.jwtRules[] | [.outputClaimToHeaders[] | .header + "=" + .claim] | join(",")] | unique | length) as $variants
    | .spec.jwtRules[]
    | [.outputClaimToHeaders[] | .header] as $h
    | select((.fromParams // [] | length) != 0
        or (.fromCookies // [] | length) != 0
        or ([.fromHeaders[] | .name + "|" + .prefix] | join(",")) != "Authorization|Bearer "
        or ([.outputClaimToHeaders[0,1] | .header + "=" + .claim] | join(",")) != "x-sub=azp,x-roles=allowed_apis"
        or ($h | length) > 7
        or ($h | unique | length) != ($h | length)
        or ([$h[] | select(. == "authorization" or . == "host" or . == "cookie" or . == "x-request-id" or . == strenv(CORR) or (test("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$") | not))] | length) != 0
        or $variants != 1
        or (.audiences // [] | length) == 0
        or (.jwksUri != null and .jwks != null))
    | $n + "/" + .issuer' "$@"
}
bad=$(token_violations "$WORK/child.yaml" | csv)
targets=$(per_doc 'select(.kind == "RequestAuthentication") | .metadata.name + " " + (.spec.targetRefs | length | tostring) + " " + .spec.targetRefs[0].kind + "/" + .spec.targetRefs[0].name + " " + (.spec.selector == null | tostring)' "$WORK/child.yaml" | LC_ALL=C sort -u | csv)
trusted=$(per_doc 'select(.kind == "RequestAuthentication") | .metadata.namespace + "=" + ([.spec.jwtRules[].issuer] | join(";"))' "$WORK/child.yaml" | csv)
want_trusted="n1234=https://sso.example.com/realms/apis,team-a-test=https://sso.example.com/realms/apis;https://kc.team-a.example.com/realms/apis,team-b-dev=https://sso.example.com/realms/second,team-core=https://sso.example.com/realms/apis"
sed 's/^\(  *\)fromHeaders:$/\1fromParams: [access_token]\n\1fromHeaders:/' "$WORK/child.yaml" > "$WORK/mut-token.yaml"
mut=$(token_violations "$WORK/mut-token.yaml")
sed 's/header: "x-client"/header: "authorization"/' "$WORK/child.yaml" > "$WORK/mut-claim.yaml"
mut2=$(token_violations "$WORK/mut-claim.yaml")
extras=$(per_doc 'select(.kind == "RequestAuthentication") | .metadata.namespace + "=" + ([.spec.jwtRules[0].outputClaimToHeaders[] | .header + ":" + .claim] | .[2:] | join(";"))' "$WORK/child.yaml" | csv)
want_extras="n1234=,team-a-test=x-client:client_id;x-subject:sub,team-b-dev=,team-core="
if [ -z "$bad" ] && [ "$targets" = "mto-api-gateway-jwt 1 Gateway/mto-api-gateway true" ] && [ "$trusted" = "$want_trusted" ] \
    && [ "$extras" = "$want_extras" ] && [ -n "$mut" ] && [ -n "$mut2" ]; then
  check token 0
else
  check token 1 "violations=[$bad]; targets=[$targets]; trusted=[$trusted] want [$want_trusted]; claim headers=[$extras] want [$want_extras]; mutations caught=[${mut:+access_token}][${mut2:+claim to authorization}]"
fi

# --- 18. rules (mutation-tested) ----------------------------------------------

# api_scope_violations <api render> <child render...> -> each API rule whose
# hosts, paths or operations are not its route's, whose issuers are not its
# API's (the api render's status names them; auth.issuers has the URLs), or
# whose values are not exactly api.<tenant>.<api> and api.<tenant>.<api>.*,
# then <old>-<tier> for each tier, in order, only for an API that
# migration.legacyRoles maps (AC-R-4).
ISSUER_URLS=$("$YQ" e -o=json -I=0 '.auth.issuers | with_entries(.value = .value.url)' "$VALUES")
LEGACY=$("$YQ" e -o=json -I=0 '.migration.legacyRoles // {}' "$VALUES")
TIERS=$("$YQ" e -o=json -I=0 '.spec.parameters[] | select(.name == "tiers") | .value' "$WORK/child.tpl")
SCOPE_JQ=$(cat <<'JQ'
[.[] | select(. != null and .kind != null)] as $d
| ($d | map(select(.kind == "HTTPRoute" and .metadata.annotations["api-gateway.stakater.com/api"] != null))
     | map({key: (.metadata.namespace + "/" + .metadata.annotations["api-gateway.stakater.com/api"]), value: .}) | from_entries) as $routes
| ($d | map(select(.kind == "ConfigMap" and (.metadata.name | startswith("api.")) and .data.issuers != null))
     | map({key: (.metadata.namespace + "/" + (.metadata.name | ltrimstr("api."))), value: .data.issuers}) | from_entries) as $iss
| $d[] | select(.kind == "AuthorizationPolicy" and .metadata.annotations["api-gateway.stakater.com/api"] != null)
| .metadata.annotations["api-gateway.stakater.com/api"] as $api
| (.metadata.namespace + "/" + .metadata.name) as $where
| $routes[$api] as $r
| if $r == null then "\($where): no route for \($api)" else
  ([$r.spec.hostnames[] | ., . + ":*"] | sort) as $hosts
  | ([$r.spec.rules[].matches[]
      | if .path.type == "PathPrefix" and .method == null then {m: [], p: (if .path.value == "/" then ["/*"] else [.path.value, .path.value + "/*"] end)}
        elif .path.type == "Exact" then {m: (if .method then [.method] else [] end), p: [.path.value]}
        else {m: ["?"], p: ["?"]} end] | sort) as $ops
  | ([($iss[$api] // "") | split(", ")[] | select(. != "") | ($urls[.] // ("unknown issuer " + .)) + "/*"] | sort) as $principals
  | (.spec.rules[0] // {}) as $rule
  | .metadata.labels["stakater.com/tenant"] as $t | (.metadata.name | ltrimstr("api.")) as $name
  | (["api.\($t).\($name)", "api.\($t).\($name).*"] + (($legacy["\($t).\($name)"] // null) as $old | if $old then [$tiers[] | "\($old)-\(.)"] else [] end)) as $values
  | ([($rule.to // [])[] | ((.operation.hosts // []) | sort) == $hosts] | all) as $h_ok
  | ([($rule.to // [])[] | .operation | {m: (.methods // []), p: (.paths // [])}] | sort) as $got_ops
  | (($rule.from[0].source.requestPrincipals? // []) | sort) as $got_p
  | [ (if (($rule.to // []) | length) == 0 or ($h_ok | not) then "hosts \([$rule.to[]?.operation.hosts] | tostring) want \($hosts | tostring)" else empty end),
      (if $got_ops != $ops then "operations \($got_ops | tostring) want \($ops | tostring)" else empty end),
      (if $got_p != $principals or ($principals | length) == 0 then "issuers \($got_p | tostring) want \($principals | tostring)" else empty end),
      (if ($rule.when[0].values? // []) != $values then "values \($rule.when[0].values? // [] | tostring) want \($values | tostring)" else empty end) ]
  | select(length > 0) | "\($where) (\($api)): " + join("; ")
  end
JQ
)
api_scope_violations() {
  "$YQ" ea -o=json -I=0 '[.]' "$@" | jq -r --argjson urls "$ISSUER_URLS" --argjson legacy "$LEGACY" --argjson tiers "$TIERS" "$SCOPE_JQ" | LC_ALL=C sort
}

rule_violations() { # rule_violations <file...> -> every API rule that is not closed
  per_doc 'select(.kind == "AuthorizationPolicy" and .metadata.annotations["api-gateway.stakater.com/api"] != null) | .metadata.labels["stakater.com/tenant"] as $t
    | (.metadata.name | sub("^api\."; "")) as $api
    | select(.spec.action != "ALLOW"
        or .spec.selector != null
        or (.spec.targetRefs | length) != 1 or .spec.targetRefs[0].kind != "Gateway" or .spec.targetRefs[0].name != "mto-api-gateway"
        or (.spec.rules | length) != 1
        or (.spec.rules[0].from | length) != 1
        or (.spec.rules[0].from[0].source.requestPrincipals // [] | length) == 0
        or ([.spec.rules[0].from[0].source.requestPrincipals[] | select(test("^https://[^*]+/\*$") | not)] | length) != 0
        or (.spec.rules[0].to // [] | length) == 0
        or ([.spec.rules[0].to[].operation | select((.hosts // [] | length) == 0 or (.paths // [] | length) == 0 or ([.hosts[] | select(test("^\*"))] | length) != 0
              or ([.hosts[] | select(test(":\\*$") | not)] | length) * 2 != (.hosts | length)
              or ([.hosts[] | select(test(":\\*$") | not) | . + ":*"] - .hosts | length) != 0)] | length) != 0
        or (.spec.rules[0].when | length) != 2
        or .spec.rules[0].when[0].key != "request.auth.claims[allowed_apis]"
        or ([.spec.rules[0].when[0].values[] | select(. != "api." + $t + "." + $api and . != "api." + $t + "." + $api + ".*" and (test("^api-[a-z0-9-]+-(gold|silver|bronze)$") | not))] | length) != 0
        or (.spec.rules[0].when[1].key != "request.auth.claims[azp]")
        or (.spec.rules[0].when[1].values | join(",")) != "*")
    | .metadata.namespace + "/" + .metadata.name' "$@"
}
bad=$(rule_violations "$WORK/child.yaml" | csv)
legacy=$("$YQ" e 'select(.kind == "AuthorizationPolicy" and .metadata.name == "api.orders") | .spec.rules[0].when[0].values | join(",")' "$WORK/child/api-gateway-policy-team-a.yaml")
pay=$("$YQ" e 'select(.kind == "AuthorizationPolicy" and .metadata.name == "api.payments") | (.spec.rules[0].from[0].source.requestPrincipals | join(",")) + " " + ([.spec.rules[0].to[].operation | (.methods | join(";")) + (.paths | join(";"))] | join(","))' "$WORK/child/api-gateway-policy-team-a.yaml")
root=$("$YQ" e 'select(.kind == "AuthorizationPolicy" and .metadata.name == "api.catalog") | .spec.rules[0].to[0].operation.paths | join(",")' "$WORK/child/api-gateway-policy-team-b.yaml")
segs=$("$YQ" e 'select(.kind == "AuthorizationPolicy" and .metadata.name == "api.xv2") | .spec.rules[0].to[0].operation.paths | join(",")' "$WORK/child/api-gateway-policy-team-a.yaml")
sed 's/^\(  *\)- "api\.team-a\.orders"$/\1- "*"/' "$WORK/child.yaml" > "$WORK/mut-rule.yaml"
mut=$(rule_violations "$WORK/mut-rule.yaml")
# AC-R-4: a legacy role on an API that legacyRoles does not map; one tier
# missing from a mapped one.
rule_set() { "$YQ" e "(select(.kind == \"AuthorizationPolicy\" and .metadata.name == \"$1\" and .metadata.namespace == \"team-a-test\") | .spec.rules[0]) |= $2" "$WORK/child.yaml"; }
rule_set api.payments '.when[0].values += ["api-payments-consumer-gold"]' > "$WORK/mut-rule-legacy.yaml"
[ -n "$(api_scope_violations "$WORK/api.yaml" "$WORK/mut-rule-legacy.yaml")" ] || mut=""
rule_set api.orders 'del(.when[0].values[4])' > "$WORK/mut-rule-tier.yaml"
[ -n "$(api_scope_violations "$WORK/api.yaml" "$WORK/mut-rule-tier.yaml")" ] || mut=""
# AC-R-6: each API rule names its route's hosts and paths (or operations)
# and its API's issuers, from the api render (api_scope_violations, jq).
scope_bad=$(api_scope_violations "$WORK/api.yaml" "$WORK/child.yaml" | csv)
n_scoped=$(count 'select(.kind == "AuthorizationPolicy" and .metadata.annotations["api-gateway.stakater.com/api"] != null)' "$WORK/child.yaml")
scope_mut=""
for m in 'del(.to[0].operation.hosts)' 'del(.to[0].operation.paths)' '.to[0].operation.hosts = ["x.team-a.apis.example.com", "x.team-a.apis.example.com:*"]' \
    '.to[0].operation.paths = ["/orders", "/orders/*"]' '.from[0].source.requestPrincipals += ["https://kc.team-a.example.com/realms/apis/*"]'; do
  rule_set api.orders "$m" > "$WORK/mut-scope.yaml"
  [ -n "$(api_scope_violations "$WORK/api.yaml" "$WORK/mut-scope.yaml")" ] || scope_mut="$scope_mut [$m]"
done
for m in 'del(.to[0].operation.hosts)' 'del(.to[0].operation.paths)' 'del(.when[1])'; do
  rule_set api.orders "$m" > "$WORK/mut-scope.yaml"
  [ -n "$(rule_violations "$WORK/mut-scope.yaml")" ] || scope_mut="$scope_mut [rules: $m]"
done
want_legacy="api.team-a.orders,api.team-a.orders.*,api-orders-consumer-gold,api-orders-consumer-silver,api-orders-consumer-bronze"
want_pay="https://sso.example.com/realms/apis/*,https://kc.team-a.example.com/realms/apis/* POST/payments/fetch,GET/payments/list"
if [ -z "$bad" ] && [ "$legacy" = "$want_legacy" ] && [ "$pay" = "$want_pay" ] && [ "$root" = "/*" ] && [ "$segs" = "/x-v2,/x-v2/*" ] && [ -n "$mut" ] \
    && [ -z "$scope_bad" ] && [ "$n_scoped" -gt 5 ] && [ -z "$scope_mut" ]; then
  check rules 0
else
  check rules 1 "violations=[$bad]; orders values=[$legacy]; payments=[$pay]; catalog paths=[$root]; xv2 paths=[$segs]; mutation caught=[${mut:+yes}]; scope=[$scope_bad] on $n_scoped rules; scope mutations not caught=[$scope_mut]"
fi

# --- 19. root (mutation-tested) -----------------------------------------------

want_floor=$("$YQ" e '.auth.issuers[].url + "/*"' "$VALUES" | LC_ALL=C sort | csv)
root_violations() { # root_violations <file> -> what is wrong with the two root policies
  local floor deny
  floor=$("$YQ" e "select(.kind == \"AuthorizationPolicy\" and .metadata.name == \"mto-api-gateway-token-floor\")
    | .metadata.namespace + \" \" + .metadata.annotations[\"helm.sh/resource-policy\"] + \" \" + .spec.action + \" \" + .spec.selector.matchLabels[\"$GWLABEL\"] + \" \" + (.spec.rules | length | tostring)
      + \" \" + (.spec.rules[0].from[0].source.notRequestPrincipals | sort | join(\",\"))" "$1")
  deny=$("$YQ" e "select(.kind == \"AuthorizationPolicy\" and .metadata.name == \"mto-api-gateway-default-deny\")
    | .metadata.namespace + \" \" + .metadata.annotations[\"helm.sh/resource-policy\"] + \" \" + (.spec.action // \"ALLOW\") + \" \" + .spec.selector.matchLabels[\"$GWLABEL\"] + \" \" + (.spec.rules // [] | length | tostring)" "$1")
  [ "$floor" = "istio-system keep DENY true 1 $want_floor" ] || echo "floor [$floor]"
  [ "$deny" = "istio-system keep ALLOW true 0" ] || echo "default deny [$deny]"
  # The whole spec, so no extra field (a source namespace, a to, a when) can
  # narrow the floor or open the default deny.
  local floor_spec deny_spec
  floor_spec=$("$YQ" e 'select(.kind == "AuthorizationPolicy" and .metadata.name == "mto-api-gateway-token-floor") | .spec | del(.rules[0].from[0].source.notRequestPrincipals) | to_json(0)' "$1")
  deny_spec=$("$YQ" e 'select(.kind == "AuthorizationPolicy" and .metadata.name == "mto-api-gateway-default-deny") | .spec | to_json(0)' "$1")
  [ "$floor_spec" = "{\"selector\":{\"matchLabels\":{\"$GWLABEL\":\"true\"}},\"action\":\"DENY\",\"rules\":[{\"from\":[{\"source\":{}}]}]}" ] || echo "floor spec [$floor_spec]"
  [ "$deny_spec" = "{\"selector\":{\"matchLabels\":{\"$GWLABEL\":\"true\"}},\"action\":\"ALLOW\"}" ] || echo "default deny spec [$deny_spec]"
}
bad=$(root_violations "$WORK/bootstrap.yaml" | csv)
unlabelled=$(per_doc "select(.kind == \"Gateway\" and .spec.infrastructure.labels[\"$GWLABEL\"] != \"true\") | .metadata.namespace" "$WORK/team.yaml" | csv)
"$YQ" e 'select(.metadata.name == "mto-api-gateway-token-floor") |= del(.spec.rules[0].from[0].source.notRequestPrincipals[0])' "$WORK/bootstrap.yaml" > "$WORK/mut-root.yaml"
mut=$(root_violations "$WORK/mut-root.yaml")
"$YQ" e 'select(.metadata.name == "mto-api-gateway-token-floor") |= .spec.rules[0].from[0].source.namespaces = ["nobody"]' "$WORK/bootstrap.yaml" > "$WORK/mut-root2.yaml"
[ -n "$(root_violations "$WORK/mut-root2.yaml")" ] || mut=""
# AC-ISO-8: the default deny given an empty rule allows every request.
"$YQ" e 'select(.metadata.name == "mto-api-gateway-default-deny") |= .spec.rules = [{}]' "$WORK/bootstrap.yaml" > "$WORK/mut-root3.yaml"
[ -n "$(root_violations "$WORK/mut-root3.yaml")" ] || mut=""
# AC-R-2: either root policy removed.
for p in mto-api-gateway-token-floor mto-api-gateway-default-deny; do
  P="$p" "$YQ" e 'select(.metadata.name != strenv(P))' "$WORK/bootstrap.yaml" > "$WORK/mut-root-gone.yaml"
  [ -n "$(root_violations "$WORK/mut-root-gone.yaml")" ] || mut=""
done
if [ -z "$bad" ] && [ -z "$unlabelled" ] && [ -n "$want_floor" ] && [ -n "$mut" ]; then
  check root 0
else
  check root 1 "[$bad] want floor [$want_floor]; gateways without $GWLABEL=true: [$unlabelled]; mutation caught=[${mut:+yes}]"
fi

# --- 20. routes ---------------------------------------------------------------

no_routes=$(count 'select(.kind == "Route")' "$WORK/child.yaml")
routes=$(per_doc 'select(.kind == "Route") | .metadata.namespace + "=" + .spec.host + "=" + .spec.tls.termination + "=" + .spec.to.name + "=" + (.spec.port.targetPort | tostring)' "$WORK/child-routes.yaml" | csv)
want_routes=$(per_doc 'select(.kind == "AuthorizationPolicy" and .metadata.annotations["api-gateway.stakater.com/api"] != null) | .metadata.namespace + "=" + .spec.rules[0].to[0].operation.hosts[0] + "=passthrough=mto-api-gateway-istio=443"' "$WORK/child.yaml" | LC_ALL=C sort -u | csv)
if [ "$no_routes" = 0 ] && [ -n "$routes" ] && [ "$routes" = "$want_routes" ]; then
  check routes 0
else
  check routes 1 "without passthroughRoutes: $no_routes Routes; with: [$routes] want [$want_routes]"
fi

# --- 21. admission ------------------------------------------------------------

adm=$(per_doc 'select(.kind == "ValidatingAdmissionPolicy" or .kind == "ValidatingAdmissionPolicyBinding") | .kind + "/" + .metadata.name' "$WORK/bootstrap.yaml" | csv)
adm_none=$(count 'select(.kind == "ValidatingAdmissionPolicy" or .kind == "ValidatingAdmissionPolicyBinding")' "$WORK/bootstrap-novap.yaml")
deny=$(per_doc 'select(.kind == "ValidatingAdmissionPolicyBinding") | .spec.policyName + "=" + (.spec.validationActions | join(";"))' "$WORK/bootstrap.yaml" | csv)
pinned=$("$YQ" e 'select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "mto-api-gateway-requests") | .spec.validations[].expression' "$WORK/bootstrap.yaml" | grep -c '\["1.0.0","1.1.0","1.2.0","1.3.0","1.4.0","1.5.0"\]' || true)
pols="no-adoption not-root rendered-only request-finalizer requests reserved-names tenant-exec tenant-kinds tenant-policies tenant-routes tenant-tokens tenant-workloads"
want_adm=$(for k in ValidatingAdmissionPolicy ValidatingAdmissionPolicyBinding; do for p in $pols; do echo "$k/mto-api-gateway-$p"; done; done | csv)
want_deny=$(for p in $pols; do echo "mto-api-gateway-$p=Deny"; done | csv)
# Template Operator's identity, as the chart binds its role.
to_sa=$(per_doc 'select((.kind == "ClusterRoleBinding" or .kind == "RoleBinding") and .metadata.name != "mto-api-gateway-preflight") | .subjects[] | "system:serviceaccount:" + .namespace + ":" + .name' "$WORK/bootstrap.yaml" | LC_ALL=C sort -u)
vap() { N="$1" "$YQ" e "select(.kind == \"ValidatingAdmissionPolicy\" and .metadata.name == strenv(N)) | $2" "$WORK/bootstrap.yaml"; }
ro=$(vap mto-api-gateway-rendered-only '(.spec.matchConstraints.resourceRules[0].operations | join(",")) + " " + (.spec.matchConstraints.resourceRules[0].resources | contains(["services"]) | tostring) + " " + .spec.validations[0].expression')
nr=$(vap mto-api-gateway-not-root '.spec.matchConstraints.namespaceSelector.matchLabels["kubernetes.io/metadata.name"]')
# reserved-names: tenant namespaces only, the same kinds as rendered-only.
rn=$(vap mto-api-gateway-reserved-names '(.spec.matchConstraints.namespaceSelector.matchExpressions[0] | .key + " " + .operator) + " " + (.spec.matchConstraints.resourceRules[0].resources | join(","))')
ro_kinds=$(vap mto-api-gateway-rendered-only '.spec.matchConstraints.resourceRules[0].resources | join(",")')
sc=$(vap mto-api-gateway-requests '.spec.matchConditions[] | select(.name == "spec-changes") | .expression')
adm_msg=""
[ "$adm" = "$want_adm" ] && [ "$adm_none" = 0 ] && [ "$deny" = "$want_deny" ] || adm_msg="with the capability [$adm]; without it $adm_none objects; actions [$deny];"
[ "$pinned" -ge 1 ] || adm_msg="$adm_msg no expression pins [\"1.0.0\",\"1.1.0\",\"1.2.0\",\"1.3.0\",\"1.4.0\",\"1.5.0\"] (every shipped version, versions.allowed empty);"
[ "$(printf '%s\n' "$to_sa" | grep -c .)" = 1 ] || adm_msg="$adm_msg Template Operator bound as [$to_sa], want one;"
[ "$ro" = "CREATE false request.userInfo.username == '$to_sa'" ] || adm_msg="$adm_msg rendered-only [$ro];"
[ "$nr" = "istio-system" ] || adm_msg="$adm_msg not-root namespace [$nr];"
[ "$rn" = "stakater.com/tenant Exists $ro_kinds" ] || adm_msg="$adm_msg reserved-names [$rn];"
[ "$sc" = "request.operation == 'CREATE' || object.spec != oldObject.spec" ] || adm_msg="$adm_msg requests checked on [$sc];"
# Without the admission API the chart refuses to render, unless told to.
if "$HELM" template "$RELEASE" "$BOOTSTRAP" -n "$NS" -f "$VALUES" > /dev/null 2> "$WORK/novap.err"; then
  adm_msg="$adm_msg renders without the admission API;"
elif ! grep -q "has no ValidatingAdmissionPolicy API" "$WORK/novap.err"; then
  adm_msg="$adm_msg without the admission API it fails for another reason: $(grep -v '^$' "$WORK/novap.err" | tail -1 || true);"
fi
# What the policies do: every case of admission-cases.yaml, run with the API
# server's CEL code (hack/vap-eval). Then a broken policy must fail a case.
if ! "$WORK/vap-eval" -policies "$WORK/bootstrap.yaml" -cases "$FIXTURES/admission-cases.yaml" -to "$to_sa" > "$WORK/vap-eval.out" 2>&1; then
  adm_msg="$adm_msg cases: $(grep -v '^PASS' "$WORK/vap-eval.out" | head -3 | tr '\n' ' ' || true)"
fi
n_cases=$(grep -c '^PASS' "$WORK/vap-eval.out" || true)
want_cases=$("$YQ" e '.cases | length' "$FIXTURES/admission-cases.yaml")
[ "$want_cases" -gt 0 ] && [ "$n_cases" = "$want_cases" ] || adm_msg="$adm_msg $n_cases of $want_cases cases passed;"
sed 's/object.spec.parameters.all(p, !has(p.valueFrom))/true/' "$WORK/bootstrap.yaml" > "$WORK/bootstrap-mut-vap.yaml"
if "$WORK/vap-eval" -policies "$WORK/bootstrap-mut-vap.yaml" -cases "$FIXTURES/admission-cases.yaml" -to "$to_sa" > /dev/null 2>&1; then
  adm_msg="$adm_msg a policy that allows valueFrom passes every case (mutation not caught);"
fi
# G.8: a tenant policy that lets a namespace-wide ALLOW reach the gateway, or
# a team change the gateway's pod template, must fail a case too.
for mut in "s/(size(variables.targets) == 0 \&\& variables.selector.all(/(false \&\& variables.selector.all(/" \
           "s/variables.podSpec == variables.oldPodSpec \&\& variables.labels == variables.oldLabels \&\&/true \&\&/" \
           "s/object.spec.hosts.map(h, h.lowerAscii()).all(h, !h.contains('mto-api-') \&\&/object.spec.hosts.all(h, !h.contains('mto-api-') \&\&/"; do
  sed "$mut" "$WORK/bootstrap.yaml" > "$WORK/bootstrap-mut-vap.yaml"
  if cmp -s "$WORK/bootstrap.yaml" "$WORK/bootstrap-mut-vap.yaml"; then
    adm_msg="$adm_msg the G.8 mutation matched nothing: $mut;"
  elif "$WORK/vap-eval" -policies "$WORK/bootstrap-mut-vap.yaml" -cases "$FIXTURES/admission-cases.yaml" -to "$to_sa" > /dev/null 2>&1; then
    adm_msg="$adm_msg a broken G.8 policy passes every case ($mut);"
  fi
done
# G.18: a Route policy that misses a granted host, a wildcard Route or a Route
# with no host (also one whose generated label has a dot), or lets
# any update through (of the extension's Routes, of an Ingress's rules, of a
# Route's host, subdomain or wildcard), must fail a case too.
for mut in "s/|| h in variables.exact ||/|| false ||/" \
           "s/|| h.substring(2) in variables.parents ||/|| false ||/" \
           "s/variables.genLabel == '' ? \[\] :/true ? [] :/" \
           "s/request.operation == 'UPDATE' \&\& (object.kind == 'Ingress' ?/(object.kind == 'Ingress' ?/" \
           "s/^\\( *\\)oldObject.metadata.name.startsWith('mto-api-'))\$/\\1false)/" \
           "s/((has(oldObject.metadata.labels) \&\& 'api-gateway.stakater.com\/managed' in oldObject.metadata.labels) ||/(false ||/" \
           "s/(!variables.ours || object.spec == oldObject.spec) \&\&/true \&\&/" \
           "s/has(object.spec.rules) == has(oldObject.spec.rules) \&\& (!has(object.spec.rules) || object.spec.rules == oldObject.spec.rules) :/true :/" \
           "s/\[has(object.spec.host) ? object.spec.host : ''/[has(oldObject.spec.host) ? oldObject.spec.host : ''/" \
           "s/has(object.spec.wildcardPolicy) ? object.spec.wildcardPolicy : ''\]/has(oldObject.spec.wildcardPolicy) ? oldObject.spec.wildcardPolicy : '']/" \
           "s/|| variables.wild.exists(w, h.substring(1).endsWith(w))) :/|| false) :/" \
           "s/ \&\& variables.genBad == '')/)/" \
           "s/variables.genLabel.contains('.') ?/false ?/" \
           "s/^\\( *\\)has(object.spec.wildcardPolicy) \&\& object.spec.wildcardPolicy == 'Subdomain' ?\$/\\1false ?/" \
           "s/has(object.spec.subdomain) ? object.spec.subdomain : ''/has(oldObject.spec.subdomain) ? oldObject.spec.subdomain : ''/"; do
  sed "$mut" "$WORK/bootstrap.yaml" > "$WORK/bootstrap-mut-vap.yaml"
  if cmp -s "$WORK/bootstrap.yaml" "$WORK/bootstrap-mut-vap.yaml"; then
    adm_msg="$adm_msg the G.18 mutation matched nothing: $mut;"
  elif "$WORK/vap-eval" -policies "$WORK/bootstrap-mut-vap.yaml" -cases "$FIXTURES/admission-cases.yaml" -to "$to_sa" > /dev/null 2>&1; then
    adm_msg="$adm_msg a broken G.18 policy passes every case ($mut);"
  fi
done
# Each rule that reads a name mto-api-* reads only its start: a team's own
# name may hold mto-api- inside it (orders-mto-api-v2).
for mut in "s/t.kind == 'Service' \&\& has(t.name) \&\& t.name.startsWith('mto-api-'))/t.kind == 'Service' \&\& has(t.name) \&\& t.name.contains('mto-api-'))/" \
           "s/object.kind != 'Service' || !object.metadata.name.startsWith('mto-api-') ||/object.kind != 'Service' || !object.metadata.name.contains('mto-api-') ||/" \
           "s/object.kind != 'Deployment' || variables.update || !object.metadata.name.startsWith('mto-api-')/object.kind != 'Deployment' || variables.update || !object.metadata.name.contains('mto-api-')/" \
           "s/!(object.kind in \['Deployment', 'Service'\]) || !object.metadata.name.startsWith('mto-api-') ||/!(object.kind in ['Deployment', 'Service']) || !object.metadata.name.contains('mto-api-') ||/" \
           "s/expression: \"request.name.startsWith('mto-api-')\"/expression: \"request.name.contains('mto-api-')\"/" \
           "s/request.subResource == 'token' ? request.name.startsWith('mto-api-') :/request.subResource == 'token' ? request.name.contains('mto-api-') :/" \
           "s/\[?'kubernetes.io\/service-account.name'\].orValue('').startsWith('mto-api-')/[?'kubernetes.io\/service-account.name'].orValue('').contains('mto-api-')/" \
           "s/^\\( *\\)oldObject.metadata.name.startsWith('mto-api-'))\$/\\1oldObject.metadata.name.contains('mto-api-'))/" \
           "s/!(variables.serviceAccount.startsWith('mto-api-') || variables.oldServiceAccount.startsWith('mto-api-'))/!(variables.serviceAccount.contains('mto-api-') || variables.oldServiceAccount.contains('mto-api-'))/"; do
  sed "$mut" "$WORK/bootstrap.yaml" > "$WORK/bootstrap-mut-vap.yaml"
  if cmp -s "$WORK/bootstrap.yaml" "$WORK/bootstrap-mut-vap.yaml"; then
    adm_msg="$adm_msg the name prefix mutation matched nothing: $mut;"
  elif "$WORK/vap-eval" -policies "$WORK/bootstrap-mut-vap.yaml" -cases "$FIXTURES/admission-cases.yaml" -to "$to_sa" > /dev/null 2>&1; then
    adm_msg="$adm_msg a policy that reads mto-api- anywhere in a name passes every case ($mut);"
  fi
done
# A CEL function a Kubernetes 1.30 API server refuses in a new policy (isIP
# came in 1.30; a 1.30 server compiles new expressions as 1.29) must stop
# vap-eval at load, before any case runs, in a variable or in a message.
for mut in "s/|| object.spec.gateways.all(g,/|| isIP('1.2.3.4') \&\& object.spec.gateways.all(g,/" \
           "s/' may not create the Deployment ' + object.metadata.name/' may not create the Deployment ' + (isIP('1.2.3.4') ? object.metadata.name : '')/"; do
  sed "$mut" "$WORK/bootstrap.yaml" > "$WORK/bootstrap-mut-vap.yaml"
  if cmp -s "$WORK/bootstrap.yaml" "$WORK/bootstrap-mut-vap.yaml"; then
    adm_msg="$adm_msg the CEL version mutation matched nothing: $mut;"
  elif "$WORK/vap-eval" -policies "$WORK/bootstrap-mut-vap.yaml" -cases "$FIXTURES/admission-cases.yaml" -to "$to_sa" > "$WORK/vap-eval-mut.out" 2>&1 \
      || ! grep -q "does not compile" "$WORK/vap-eval-mut.out"; then
    adm_msg="$adm_msg a function newer than Kubernetes 1.29 CEL is not refused at load ($mut);"
  fi
done
check admission "$([ -z "$adm_msg" ] && echo 0 || echo 1)" "$adm_msg"

# --- 22. settings (ADR-0012) --------------------------------------------------

set_msg=""
# The rules: every case of settings-cases.yaml through files/settings-check.tpl,
# with the chart's default refused headers. Then a broken rule must fail a case.
settings_cases() { # settings_cases <settings-check.tpl> <out>
  SC="$1" DR="$FIXTURES/settings-driver.tpl" "$YQ" e -n '.apiVersion = "templates.v2.stakater.com/v2alpha1" | .kind = "Template"
    | .metadata = {"name": "settings-cases", "namespace": "'"$NS"'"}
    | .spec.parameters = [{"name": "platform"}, {"name": "cases"}]
    | .spec.gotemplate = load_str(strenv(SC)) + load_str(strenv(DR))' > "$WORK/settings-cases.tpl"
  PLATFORM=$("$YQ" ea -o=json -I=0 '. as $v ireduce ({}; . * $v) | {"refused": .headers.refusedTargets, "reserved": [.auth.headers.caller, .auth.headers.roles], "correlation": .correlationId.header, "providers": .platform.providers, "tracing": .platform.tracing, "version": .platform.version, "defaultLog": .platform.defaultLog}' \
      "$BOOTSTRAP/values.yaml" "$FIXTURES/settings-cases.yaml") \
  CASES=$("$YQ" e -o=json -I=0 '.cases' "$FIXTURES/settings-cases.yaml") \
  "$YQ" e -n '.apiVersion = "templates.v2.stakater.com/v2alpha1" | .kind = "TemplateInstance"
    | .metadata = {"name": "settings-cases", "namespace": "'"$NS"'"}
    | .spec.templateRef = {"name": "settings-cases", "namespace": "'"$NS"'"}
    | .spec.parameters = [{"name": "platform", "value": strenv(PLATFORM)}, {"name": "cases", "value": strenv(CASES)}]' > "$WORK/settings-cases.ti"
  "$WORK/render" -template "$WORK/settings-cases.tpl" -instance "$WORK/settings-cases.ti" -namespaces "$WORK/namespaces.yaml" > "$2" 2> "$2.err" || echo "RENDER $(first "$2.err")" > "$2"
}
settings_cases "$SETTINGS_TPL" "$WORK/settings-cases.yaml"
n_want=$("$YQ" e '.cases | length' "$FIXTURES/settings-cases.yaml")
n_pass=$(per_doc 'select(.kind == "ConfigMap" and .data.result == "PASS") | .metadata.name' "$WORK/settings-cases.yaml" | wc -l | tr -d ' ')
if [ "$n_pass" != "$n_want" ]; then
  set_msg="$set_msg cases: $n_pass of $n_want pass: $( { grep '^RENDER' "$WORK/settings-cases.yaml" || true; per_doc 'select(.kind == "ConfigMap" and .data.result != "PASS") | .data.name + ": " + .data.result' "$WORK/settings-cases.yaml"; } | head -3 | tr '\n' ' ' || true)"
fi
sed 's/(gt (len $items) 5)/(gt (len $items) 6)/' "$SETTINGS_TPL" > "$WORK/settings-mut.tpl"
settings_cases "$WORK/settings-mut.tpl" "$WORK/settings-mut.yaml"
n_mut=$(per_doc 'select(.kind == "ConfigMap" and .data.result == "PASS") | .metadata.name' "$WORK/settings-mut.yaml" | wc -l | tr -d ' ')
[ "$n_mut" -lt "$n_want" ] || set_msg="$set_msg a check that allows 6 claim headers passes every case (mutation not caught);"
# The fixtures through the parent: team-a's owner request sets every setting,
# team-b's are all refused (its claimHeaders header X_Team_B is still
# stripped), n1234 reads claimHeaders with valueFrom, and team-a-dev's second
# request (not the owner) sets one that must not count.
A="$WORK/child/api-gateway-policy-team-a.yaml"; B="$WORK/child/api-gateway-policy-team-b.yaml"; N="$WORK/child/api-gateway-policy-1234.yaml"
strip_of() { per_doc 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-strip-headers") | [.spec.configPatches[0].patch.value.typed_config.mutations.request_mutations[].remove] | join(",")' "$1"; }
got=$(strip_of "$A"); want="x-sub,x_sub,x-roles,x_roles,x-client,x_client,x-subject,x_subject,x-old-client,x_old_client"
[ "$got" = "$want" ] || set_msg="$set_msg team-a strip [$got] want [$want];"
got=$(strip_of "$B"); want="x-sub,x_sub,x-roles,x_roles,x-team-b,x_team_b,x-old-client,x_old_client"
[ "$got" = "$want" ] || set_msg="$set_msg team-b strip [$got] want [$want] (a refused claimHeaders must still strip its headers);"
for f in "$N" "$WORK/child/api-gateway-policy-team.yaml"; do
  got=$(strip_of "$f"); want="x-sub,x_sub,x-roles,x_roles,x-old-client,x_old_client"
  [ "$got" = "$want" ] || set_msg="$set_msg $(basename "$f" .yaml) strip [$got] want [$want];"
done
got=$(per_doc 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-correlation-id") | .metadata.namespace' "$WORK/child.yaml" | csv)
[ "$got" = "team-a-test" ] || set_msg="$set_msg correlation filters in [$got], want only team-a-test;"
got=$(per_doc 'select(.kind == "Telemetry") | .metadata.namespace + " " + .metadata.name + " " + (.spec.selector.matchLabels | to_entries | map(.key + "=" + .value) | join(","))
    + " log=" + ([.spec.accessLogging[].providers[].name] | join(",")) + " sampling=" + (.spec.tracing[0].randomSamplingPercentage | tostring)
    + " tags=" + (.spec.tracing[0].customTags | keys | join(",")) + " " + ([.spec.tracing[0].customTags | to_entries[] | select(.value.header.name != .key)] | length | tostring)
    + " " + ((.spec.tracing[0].providers // []) | length | tostring) + " " + ((.spec.accessLogging | length) | tostring) + " " + ((.spec.tracing | length) | tostring)' "$WORK/child.yaml" | csv)
want="team-a-test mto-api-gateway-telemetry gateway.networking.k8s.io/gateway-name=mto-api-gateway log=json-default sampling=50 tags=x-correlation-id,x-client,x-subject,x-trace-a 0 0 1 1"
[ "$got" = "$want" ] || set_msg="$set_msg Telemetry [$got] want [$want];"
got=$(per_doc 'select(.kind == "TemplateInstance") | .metadata.name + "=" + (.spec.parameters[] | select(.name == "refusedSettings") | .value | from_json | keys | join(";"))' "$WORK/parent.yaml" | csv)
want="api-gateway-policy-1234=claimHeaders,api-gateway-policy-team-a=,api-gateway-policy-team-b=accessLog;claimHeaders;correlationId;traceHeaders,api-gateway-policy-team="
[ "$got" = "$want" ] || set_msg="$set_msg refused settings [$got] want [$want];"
got=$(per_doc 'select(.kind == "ConfigMap" and .metadata.name == "mto-api-gateway-apis") | .metadata.namespace + "=" + (.data.refusedSettings | split("\n") | map(sub(":.*"; "")) | join(";"))' "$WORK/child.yaml" | csv)
want="n1234=claimHeaders,team-a-test=,team-b-dev=accessLog;claimHeaders;correlationId;traceHeaders,team-core="
[ "$got" = "$want" ] || set_msg="$set_msg status refusedSettings [$got] want [$want];"
grep -q 'read with valueFrom' "$N" || set_msg="$set_msg n1234's status does not say claimHeaders is read with valueFrom;"
leak=$(cat "$WORK/parent.yaml" "$WORK/team.yaml" "$WORK/child.yaml" | grep -il 'secret-text\|x-leak\|x-ignored' || true)
[ -z "$leak" ] || set_msg="$set_msg a value that must not be used is in a render (secret-text, x-leak or x-ignored);"
check settings "$([ -z "$set_msg" ] && echo 0 || echo 1)" "$set_msg"

# --- 23. external (ADR-0014) --------------------------------------------------

ext_msg=""
# The shapes: an ExternalName Service only under the extension's own name; the
# ServiceEntry and DestinationRule only for the gateway's namespace, the host
# outside the cluster, TLS as the API asked; a Host rewrite only to an
# external host.
external_violations() { # external_violations <file...>
  per_doc 'select(.kind == "Service") | select(.spec.type != "ExternalName"
        or .metadata.name != "mto-api-" + .metadata.annotations["api-gateway.stakater.com/api"] + "-external"
        or (.spec.ports | length) != 1 or .spec.selector != null or .spec.externalIPs != null)
    | "svc " + .metadata.namespace + "/" + .metadata.name' "$@"
  per_doc 'select(.kind == "ServiceEntry") | select((.spec.exportTo | join(",")) != "."
        or .spec.location != "MESH_EXTERNAL" or .spec.resolution != "DNS" or (.spec.hosts | length) != 1
        or (.spec.hosts[0] | test("^([a-z0-9]([-a-z0-9]*[a-z0-9])?\\.)+[a-z]([-a-z0-9]*[a-z0-9])?$") | not)
        or (.spec.hosts[0] | test("(\\.svc$|\\.svc\\.|cluster\\.local$)"))
        or .spec.endpoints != null or .spec.addresses != null or .spec.workloadSelector != null or (.spec.ports | length) != 1)
    | "se " + .metadata.namespace + "/" + .metadata.name' "$@"
  per_doc 'select(.kind == "DestinationRule") | .spec.trafficPolicy.tls as $t | select((.spec.exportTo | join(",")) != "."
        or (.spec.trafficPolicy | keys | join(",")) != "tls" or .spec.subsets != null or .spec.workloadSelector != null
        or ($t.mode != "SIMPLE" and $t.mode != "MUTUAL" and $t.mode != "DISABLE")
        or ($t.mode != "DISABLE" and $t.sni == null)
        or ($t.mode == "MUTUAL" and $t.credentialName == null)
        or ($t.mode == "DISABLE" and ($t | keys | join(",")) != "mode")
        or $t.insecureSkipVerify == true)
    | "dr " + .metadata.namespace + "/" + .metadata.name' "$@"
  per_doc 'select(.kind == "HTTPRoute") | select([.spec.rules[].backendRefs[].name | select(test("-external$"))] | length == 0)
    | select([.spec.rules[].filters[]? | select(.urlRewrite.hostname != null)] | length > 0)
    | "route " + .metadata.namespace + "/" + .metadata.name + " rewrites Host to a Service in the cluster"' "$@"
}
bad=$(external_violations "$WORK/api.yaml" "$WORK/child.yaml" | csv)
[ -z "$bad" ] || ext_msg="$ext_msg violations [$bad];"
got=$(per_doc 'select(.kind == "Service" and .spec.type == "ExternalName") | .metadata.annotations["api-gateway.stakater.com/api"] + "=" + .spec.externalName + ":" + (.spec.ports[0].port | tostring)' "$WORK/api.yaml" | csv)
want="corea=shared.example.net:443,coreb=shared.example.net:443,mtls=mtls.example.net:8443,partner=partner.example.net:443,plain=plain.example.net:80"
[ "$got" = "$want" ] || ext_msg="$ext_msg ExternalName Services [$got] want [$want];"
got=$(per_doc 'select(.kind == "ServiceEntry") | (.metadata.name | sub("^api\\."; "") | sub("\\.external$"; "")) + "=" + .spec.hosts[0] + ":" + (.spec.ports[0].number | tostring)' "$WORK/child.yaml" | csv)
[ "$got" = "$want" ] || ext_msg="$ext_msg ServiceEntries [$got] want the same as the ExternalName Services [$want];"
got=$(per_doc 'select(.kind == "DestinationRule") | .metadata.namespace + "/" + (.metadata.name | sub("^api\\."; "") | sub("\\.external$"; "")) + "=" + .spec.host + " " + .spec.trafficPolicy.tls.mode + " " + (.spec.trafficPolicy.tls.sni // "-") + " " + (.spec.trafficPolicy.tls.credentialName // "-")' "$WORK/child.yaml" | csv)
want="team-a-test/partner=partner.example.net SIMPLE partner.example.net -,team-b-dev/mtls=mtls.example.net MUTUAL sni.example.net partner-client,team-b-dev/plain=plain.example.net DISABLE - -,team-core/corea=shared.example.net SIMPLE shared.example.net -,team-core/coreb=shared.example.net SIMPLE shared.example.net -"
[ "$got" = "$want" ] || ext_msg="$ext_msg DestinationRules [$got] want [$want];"
got=$(per_doc 'select(.kind == "HTTPRoute") | select([.spec.rules[].backendRefs[].name | select(test("-external$"))] | length > 0)
  | .metadata.namespace + "/" + .metadata.name + "=" + ([.spec.rules[] | .filters[] | select(.type == "URLRewrite") | .urlRewrite.hostname] | unique | join(";"))' "$WORK/api.yaml" | csv)
want="team-a-dev/api.partner=partner.example.net,team-b-dev/api.mtls=mtls.example.net,team-b-dev/api.plain=plain.example.net,team-core/api.corea=shared.example.net,team-core/api.coreb=shared.example.net"
[ "$got" = "$want" ] || ext_msg="$ext_msg routes to an external host [$got] want [$want];"
sed 's/^  exportTo: \["\."\]$/  exportTo: ["*"]/' "$WORK/child.yaml" > "$WORK/mut-export.yaml"
[ -n "$(external_violations "$WORK/mut-export.yaml")" ] || ext_msg="$ext_msg a ServiceEntry for every namespace passes (mutation not caught);"
sed 's/^      mode: SIMPLE$/      mode: SIMPLE\n      insecureSkipVerify: true/' "$WORK/child.yaml" > "$WORK/mut-verify.yaml"
[ -n "$(external_violations "$WORK/mut-verify.yaml")" ] || ext_msg="$ext_msg a DestinationRule that skips the certificate check passes (mutation not caught);"
check external "$([ -z "$ext_msg" ] && echo 0 || echo 1)" "$ext_msg"

# --- 24. ratelimit (story G.5) -----------------------------------------------

rl_msg=""
# The service's own objects: what calls it, what it listens on, how it runs.
rl_service() { # rl_service <bootstrap render> -> one line per object, in a fixed form
  per_doc 'select(.kind == "Service" and .metadata.name == "ratelimit")
    | .kind + " " + ([.spec.ports[] | .name + ":" + (.port | tostring) + ":" + (.targetPort | tostring) + ":" + (.appProtocol // "-")] | join(","))' "$1"
  per_doc 'select(.kind == "AuthorizationPolicy" and .metadata.name == "ratelimit") | (.spec.rules // []) as $r
    | .kind + " " + .spec.action + " " + (.spec.selector.matchLabels | to_entries | map(.key + "=" + .value) | join(";")) + " rules=" + ($r | length | tostring)
      + " " + ([$r[].from[].source.principals[]] | join(";")) + " ports=" + ([$r[].to[].operation.ports[]] | join(";"))
      + " other=" + ([$r[] | keys[] | select(. != "from" and . != "to")] | length | tostring)' "$1"
  per_doc 'select(.kind == "Deployment" and .metadata.name == "ratelimit") | .spec.template.spec as $s | $s.containers[0] as $c
    | .kind + " selector=" + (.spec.selector.matchLabels | to_entries | map(.key + "=" + .value) | join(";"))
      + " replicas=" + (.spec.replicas // "-" | tostring) + " unavailable=" + (.spec.strategy.rollingUpdate.maxUnavailable | tostring)
      + " sa=" + $s.serviceAccountName + " token=" + ($s.automountServiceAccountToken | tostring) + " nonroot=" + ($s.securityContext.runAsNonRoot | tostring)
      + " mesh=" + .spec.template.metadata.labels["istio.io/dataplane-mode"]
      + " digest=" + ($c.image | test("@sha256:[0-9a-f]{64}$") | tostring)
      + " probes=" + ([$c.startupProbe, $c.readinessProbe, $c.livenessProbe] | map(.httpGet.port as $pn | .httpGet.path + "@" + $pn + ":" + ([$c.ports[] | select(.name == $pn) | .containerPort | tostring] | join(","))) | join(";"))
      + " prestop=" + ($c.lifecycle.preStop.sleep.seconds // "-" | tostring) + "/" + ($s.terminationGracePeriodSeconds // "-" | tostring)
      + " env=" + ([$c.env[] | select(.name == "REDIS_TYPE" or .name == "REDIS_URL" or .name == "REDIS_HEALTH_CHECK_ACTIVE_CONNECTION" or .name == "RUNTIME_WATCH_ROOT" or .name == "PORT") | .name + "=" + .value] | join(";"))
      + " auth=" + ([$c.env[] | select(.name == "REDIS_AUTH") | .valueFrom.secretKeyRef.name + "/" + .valueFrom.secretKeyRef.key] | join(";"))
      + " revision=" + (.spec.template.metadata.annotations["api-gateway.stakater.com/redis-password-revision"] // "-")
      + " config=" + ($s.volumes[] | select(.name == "config") | .configMap.name)' "$1"
  per_doc 'select(.kind == "ConfigMap" and (.metadata.name | test("^ratelimit-config-"))) | .kind + " " + .metadata.name + " immutable=" + (.immutable | tostring)' "$1"
  per_doc 'select(.kind == "HorizontalPodAutoscaler" and .metadata.name == "ratelimit") | .kind + " " + (.spec.minReplicas | tostring) + "-" + (.spec.maxReplicas | tostring)' "$1"
  per_doc 'select(.kind == "PodDisruptionBudget" and .metadata.name == "ratelimit") | .kind + " " + (.spec.minAvailable | tostring)' "$1"
  per_doc 'select(.kind == "ServiceAccount" and .metadata.name == "ratelimit") | .kind + " token=" + (.automountServiceAccountToken | tostring)' "$1"
}
rl_objects() { rl_service "$1" | LC_ALL=C sort | csv; } # one line per object, sorted
rl_config() { # rl_config <bootstrap render> -> the tier configuration, one line per counter
  "$YQ" e 'select(.kind == "ConfigMap" and (.metadata.name | test("^ratelimit-config-"))) | .data["config.yaml"]' "$1" > "$WORK/rl-config.yaml"
  per_doc '.domain as $d | .descriptors[] as $t | $t.descriptors[] as $a | $a.descriptors[] as $r | $r.descriptors[] as $z
    | $d + " " + $t.key + "=" + ($t.value // "*") + " " + $a.key + "=" + ($a.value // "*") + " " + $r.key + "=" + ($r.value // "*") + " " + $z.key
      + " " + (($z.rate_limit.unlimited // false) | tostring) + " " + (($z.rate_limit.requests_per_unit // 0) | tostring) + "/" + ($z.rate_limit.unit // "-")' "$WORK/rl-config.yaml" | csv
}
rl_hash() { "$YQ" e 'select(.kind == "ConfigMap" and (.metadata.name | test("^ratelimit-config-"))) | .data["config.yaml"]' "$1" | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' | { printf 'ratelimit-config-'; perl -0pe 's/\n\z//' | shasum -a 256 | cut -c1-10; }; }
SEL="app.kubernetes.io/instance=$RELEASE;app.kubernetes.io/name=ratelimit"
got=$(rl_objects "$WORK/bootstrap.yaml")
cm=$(rl_hash "$WORK/bootstrap.yaml")
want="AuthorizationPolicy ALLOW $SEL rules=0  ports= other=0,ConfigMap $cm immutable=true,Deployment selector=$SEL replicas=- unavailable=0 sa=ratelimit token=false nonroot=true mesh=ambient digest=true probes=/healthcheck@http:8080;/healthcheck@http:8080;/healthcheck@http:8080 prestop=10/40 env=REDIS_TYPE=SINGLE;REDIS_URL=redis.platform.svc:6379;REDIS_HEALTH_CHECK_ACTIVE_CONNECTION=true;RUNTIME_WATCH_ROOT=false;PORT=8080 auth=redis-auth/redis-password revision=1 config=$cm,HorizontalPodAutoscaler 3-8,PodDisruptionBudget 2,Service grpc:8081:grpc:grpc,ServiceAccount token=false"
[ "$got" = "$want" ] || rl_msg="$rl_msg service objects [$got] want [$want];"
got=$(rl_config "$WORK/bootstrap.yaml")
want="mto-api-gateway tenant=* api=* tier=* azp false 10/second,mto-api-gateway tenant=* api=* tier=gold azp false 100/second,mto-api-gateway tenant=* api=* tier=silver azp false 50/second,mto-api-gateway tenant=team api=* tier=* azp true 0/-,mto-api-gateway tenant=team-a api=* tier=* azp false 10/second,mto-api-gateway tenant=team-a api=* tier=gold azp false 100/second,mto-api-gateway tenant=team-a api=* tier=silver azp false 50/second,mto-api-gateway tenant=team-a api=xv2 tier=* azp true 0/-"
[ "$got" = "$want" ] || rl_msg="$rl_msg tier configuration [$got] want [$want];"
# Variants: one pod (no autoscaler, no disruption budget); Sentinel; a changed
# rate (a new ConfigMap, and the pods follow it); the drop-1 tier form.
bootstrap "$WORK/rl-one.yaml" --api-versions "$VAP" --set rateLimit.service.autoscaling.enabled=false --set rateLimit.service.replicas=1
got=$(rl_service "$WORK/rl-one.yaml" | grep -E '^(Deployment|HorizontalPodAutoscaler|PodDisruptionBudget) ' | sed -E 's/^(Deployment).* (replicas=[^ ]+).*/\1 \2/' | csv)
[ "$got" = "Deployment replicas=1" ] || rl_msg="$rl_msg one pod: [$got] want [Deployment replicas=1] and no autoscaler or disruption budget;"
bootstrap "$WORK/rl-sentinel.yaml" --api-versions "$VAP" --set rateLimit.redis.type=sentinel --set rateLimit.redis.sentinel.masterSet=mymaster --set-json 'rateLimit.redis.sentinel.addresses=["s1.example:26379","s2.example:26379"]'
got=$(rl_service "$WORK/rl-sentinel.yaml" | grep '^Deployment ' | grep -oE 'env=[^ ]+')
[ "$got" = "env=REDIS_TYPE=SENTINEL;REDIS_URL=mymaster,s1.example:26379,s2.example:26379;REDIS_HEALTH_CHECK_ACTIVE_CONNECTION=true;RUNTIME_WATCH_ROOT=false;PORT=8080" ] || rl_msg="$rl_msg Sentinel: [$got];"
bootstrap "$WORK/rl-rate.yaml" --api-versions "$VAP" --set-json 'rateLimit.tiers=[{"name":"gold","requestsPerUnit":100,"unit":"second"},{"name":"silver","requestsPerUnit":51,"unit":"second"},{"name":"bronze","requestsPerUnit":10,"unit":"second"}]'
cm2=$(rl_hash "$WORK/rl-rate.yaml")
used2=$(rl_service "$WORK/rl-rate.yaml" | grep '^Deployment ' | grep -oE 'config=[^ ]+')
[ "$cm2" != "$cm" ] && [ "$used2" = "config=$cm2" ] || rl_msg="$rl_msg a changed rate: ConfigMap [$cm2] (was [$cm]), the pods use [$used2];"
# Off (the default): no service, no filter, and each API says why.
bootstrap "$WORK/rl-off.yaml" --api-versions "$VAP" --set rateLimit.enabled=false
got=$(per_doc 'select(.metadata.labels["app.kubernetes.io/name"] == "ratelimit") | .kind' "$WORK/rl-off.yaml" | csv)
[ -z "$got" ] || rl_msg="$rl_msg rate limit off: the service renders [$got];"
render_parent "$WORK/rl-off.yaml" "$WORK/rl-off-parent.yaml"
pick "$WORK/rl-off-parent.yaml" Template api > "$WORK/rl-off-api.tpl"
render "$WORK/rl-off-api.tpl" "$WORK/api/team-a-dev.orders.ti" "$WORK/rl-off-orders.yaml"
pick "$WORK/rl-off.yaml" Template "$CHILD" > "$WORK/rl-off-child.tpl"
pick "$WORK/rl-off-parent.yaml" TemplateInstance api-gateway-policy-team-a > "$WORK/rl-off-child.ti"
render "$WORK/rl-off-child.tpl" "$WORK/rl-off-child.ti" "$WORK/rl-off-child.yaml"
got=$("$YQ" e 'select(.kind == "ConfigMap") | .data.rateLimit' "$WORK/rl-off-orders.yaml")
[ "$got" = "off: the platform has not turned on the rate limit on this cluster" ] || rl_msg="$rl_msg rate limit off: orders' status [$got];"
[ "$(count 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-ratelimit")' "$WORK/rl-off-child.yaml")" = 0 ] || rl_msg="$rl_msg rate limit off: the child renders the filter;"
[ "$(count 'select(.kind == "AuthorizationPolicy" and (.metadata.name | test("^mto-api-gateway-ratelimit-")))' "$WORK/rl-off-child.yaml")" = 0 ] || rl_msg="$rl_msg rate limit off: the child renders a caller ALLOW;"
# The chart's default is the limit off, and the other checks render it on: the
# rest of the security baseline (token, API rules, header strip, locks) must be
# the same either way.
baseline_of() { # baseline_of <child render> <out>: its Istio policy, but the rate limit's
  "$YQ" e 'select((.kind == "EnvoyFilter" or .kind == "RequestAuthentication" or .kind == "AuthorizationPolicy" or .kind == "PeerAuthentication") and (.metadata.name | test("ratelimit") | not))' "$1" > "$2.in"
  sorted_docs "$2.in" > "$2"
}
baseline_of "$WORK/child/api-gateway-policy-team-a.yaml" "$WORK/rl-on-baseline.yaml"
baseline_of "$WORK/rl-off-child.yaml" "$WORK/rl-off-baseline.yaml"
[ "$(count 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-strip-headers")' "$WORK/rl-off-baseline.yaml")" = 1 ] || rl_msg="$rl_msg rate limit off: no header strip filter;"
same "$WORK/rl-on-baseline.yaml" "$WORK/rl-off-baseline.yaml" || rl_msg="$rl_msg rate limit off: the child's other policy differs: $(diff "$WORK/rl-on-baseline.yaml" "$WORK/rl-off-baseline.yaml" | grep '^[<>]' | head -2 | tr '\n' ' ' || true);"
# Who may call the service: the bootstrap's ALLOW matches nothing; each
# tenant's child adds one ALLOW, in the service's namespace, for its own
# gateway's identity only. A wildcard namespace would let a pod that runs as a
# service account of the gateway's name in any namespace use up the counters.
TD=$("$YQ" ea '. as $v ireduce ({}; . * $v) | .istio.trustDomain' "$BOOTSTRAP/values.yaml" "$VALUES")
rl_callers() { # rl_callers <child render> -> <namespace>/<name> <action> <selector> <principals> <ports> other=<n>, one per ALLOW
  per_doc 'select(.kind == "AuthorizationPolicy" and (.metadata.name | test("^mto-api-gateway-ratelimit")))
    | .metadata.namespace + "/" + .metadata.name + " " + .spec.action + " " + (.spec.selector.matchLabels | to_entries | map(.key + "=" + .value) | sort | join(";"))
      + " " + ([.spec.rules[].from[].source | keys[]] | unique | join(";")) + ":" + ([.spec.rules[].from[].source.principals[]] | join(";"))
      + " " + ([.spec.rules[].to[].operation.ports[]] | join(";")) + " other=" + ([.spec.rules[] | keys[] | select(. != "from" and . != "to")] | length | tostring)
      + " rules=" + (.spec.rules | length | tostring)' "$@"
}
want=""
for ti in "$WORK"/child/*.ti; do
  t=$("$YQ" e '.spec.parameters[] | select(.name == "tenant") | .value' "$ti")
  g=$("$YQ" e '.spec.parameters[] | select(.name == "gatewayNamespace") | .value' "$ti")
  want="$want$NS/mto-api-gateway-ratelimit-$t ALLOW $SEL principals:$TD/ns/$g/sa/mto-api-gateway-istio 8081 other=0 rules=1"$'\n'
done
want=$(printf '%s' "$want" | LC_ALL=C sort | csv)
got=$(rl_callers "$WORK/child.yaml" | LC_ALL=C sort | csv)
[ -n "$want" ] && [ "$got" = "$want" ] || rl_msg="$rl_msg caller ALLOWs [$got] want [$want];"
sed 's|{{ printf "%s/ns/%s/sa/mto-api-gateway-istio" $bl.trustDomain $gwNs \| quote }}|{{ printf "%s/ns/*/sa/mto-api-gateway-istio" $bl.trustDomain \| quote }}|' "$WORK/child.tpl" > "$WORK/mut-rl-callers.tpl"
if cmp -s "$WORK/mut-rl-callers.tpl" "$WORK/child.tpl"; then rl_msg="$rl_msg mutation caller ALLOW: the pattern no longer matches;"
else
  render "$WORK/mut-rl-callers.tpl" "$WORK/child/api-gateway-policy-team-a.ti" "$WORK/mut-rl-callers.yaml"
  [ "$(rl_callers "$WORK/mut-rl-callers.yaml")" != "$(rl_callers "$WORK/child/api-gateway-policy-team-a.yaml")" ] || rl_msg="$rl_msg a caller ALLOW for any namespace passes (mutation not caught);"
fi
# The entries: one per API with a limit, none for an API the team turned off
# (where it may) or the platform exempts; the filter on every gateway.
rl_entries() { per_doc 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-ratelimit") | .metadata.namespace as $n | .spec.configPatches[1].patch.value.rate_limits[]? | $n + "/" + .actions[1].header_value_match.descriptor_value' "$@" | csv; }
got=$(rl_entries "$WORK/child.yaml")
want="team-a-test/extra,team-a-test/orders,team-a-test/partner,team-a-test/payments,team-b-dev/catalog,team-b-dev/mtls,team-b-dev/plain,team-b-dev/rllocked"
[ "$got" = "$want" ] || rl_msg="$rl_msg entries [$got] want [$want];"
got=$(per_doc 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-ratelimit") | .metadata.namespace + "=" + (.spec.configPatches | length | tostring)' "$WORK/child.yaml" | csv)
[ "$got" = "n1234=1,team-a-test=2,team-b-dev=2,team-core=1" ] || rl_msg="$rl_msg filters per gateway [$got];"
# The tier: the API's own tier roles (and its old role names), highest first,
# then the lowest tier for everything else.
tiers=$("$YQ" ea '. as $v ireduce ({}; . * $v) | [.rateLimit.tiers[].name] | join(",")' "$BOOTSTRAP/values.yaml" "$VALUES")
lowest=${tiers##*,}
tier_violations() { # tier_violations <file...> -> each entry whose tier expression is not the API's
  per_doc 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-ratelimit") | .metadata.labels[strenv(LABEL)] as $t
    | .spec.configPatches[1].patch.value.rate_limits[]? | $t + "|" + .actions[1].header_value_match.descriptor_value + "|" + .actions[2].extension.typed_config.text' "$@" \
  | while IFS='|' read -r t a text; do
      legacy=$(K="$t.$a" "$YQ" e '.migration.legacyRoles[strenv(K)] // ""' "$VALUES")
      want_roles=""; want_out=""
      for tier in $(echo "${tiers%,*}" | tr ',' ' '); do
        want_roles="$want_roles,api.$t.$a.$tier"; [ -n "$legacy" ] && want_roles="$want_roles,$legacy-$tier"
        want_out="$want_out,$tier"
      done
      roles=$(grep -oE "'[^']+' in \(\(" <<< "$text" | sed -E "s/^'//; s/' in \(\($//" | csv)
      outs=$(grep -oE "\? '[a-z0-9-]+' :" <<< "$text" | sed -E "s/^\? '//; s/' :$//" | csv)
      case "$text" in *": '$lowest'))") end=ok ;; *) end=bad ;; esac
      [ "$roles" = "${want_roles#,}" ] && [ "$outs" = "${want_out#,}" ] && [ "$end" = ok ] || echo "$t/$a roles [$roles] tiers [$outs] end $end"
    done
}
bad=$(tier_violations "$WORK/child.yaml" | csv)
[ -z "$bad" ] || rl_msg="$rl_msg tier expressions [$bad];"
# Each API's status: on, off with the reason, or on with the team's refused off.
got=$(per_doc 'select(.kind == "ConfigMap" and .data.status == "ok") | .metadata.namespace + "/" + (.metadata.name | sub("^api\\."; "")) + "=" + .data.rateLimit' "$WORK/api.yaml" | csv)
want="team-a-dev/extra=on,team-a-dev/orders=on,team-a-dev/partner=on,team-a-dev/rloff=off: the team turned it off (rateLimit: off),team-a-dev/xv2=off: the platform exempts this API from the rate limit,team-a-test/payments=on,team-b-dev/catalog=on,team-b-dev/mtls=on,team-b-dev/plain=on,team-b-dev/rllocked=on: rateLimit off is refused: the platform keeps the rate limit on for tenant team-b,team-core/corea=off: the platform exempts tenant team from the rate limit,team-core/coreb=off: the platform exempts tenant team from the rate limit"
[ "$got" = "$want" ] || rl_msg="$rl_msg API statuses [$got] want [$want];"
got=$("$YQ" e 'select(.kind == "ConfigMap") | .data.status + ": " + .data.reason' "$WORK/api/team-a-dev.rlbad.yaml")
[ "$got" = "refused: rateLimit must be on or off" ] || rl_msg="$rl_msg rlbad [$got];"
# Mutations: a child that limits every API; a tier checked out of order; a
# policy that lets any caller in; the debug port on the Service.
sed 's/{{ if eq (toString $a.rateLimit) "on" }}{{ $limited = append $limited $a }}{{ end }}/{{ $limited = append $limited $a }}/' "$WORK/child.tpl" > "$WORK/mut-rl-child.tpl"
render "$WORK/mut-rl-child.tpl" "$WORK/child/api-gateway-policy-team-a.ti" "$WORK/mut-rl-child.yaml"
[ "$(rl_entries "$WORK/mut-rl-child.yaml")" != "$(rl_entries "$WORK/child/api-gateway-policy-team-a.yaml")" ] || rl_msg="$rl_msg a child that limits every API passes (mutation not caught);"
sed "s/? 'gold' :/? 'silver' :/" "$WORK/child.yaml" > "$WORK/mut-rl-tier.yaml"
[ -n "$(tier_violations "$WORK/mut-rl-tier.yaml")" ] || rl_msg="$rl_msg a tier out of order passes (mutation not caught);"
"$YQ" e '(select(.kind == "AuthorizationPolicy" and .metadata.name == "ratelimit") | .spec.rules) = [{}]' "$WORK/bootstrap.yaml" > "$WORK/mut-rl-policy.yaml"
[ "$(rl_objects "$WORK/mut-rl-policy.yaml")" != "$(rl_objects "$WORK/bootstrap.yaml")" ] || rl_msg="$rl_msg a policy for any caller passes (mutation not caught);"
check ratelimit "$([ -z "$rl_msg" ] && echo 0 || echo 1)" "$rl_msg"

# --- 25. tenantroutes ----------------------------------------------------------------
rt_msg=""
apis_cm() { # apis_cm <child render> <key>
  K="$2" "$YQ" e 'select(.kind == "ConfigMap" and .metadata.name == "mto-api-gateway-apis") | .data[strenv(K)]' "$1"
}
allows() { per_doc 'select(.kind == "AuthorizationPolicy" and .metadata.annotations["api-gateway.stakater.com/api"] != null) | .metadata.name' "$1" | LC_ALL=C sort | csv; }
# The cases: the fixture's routes and the ExternalName Service; Service e
# gone; catalog on another port; two API routes with a False condition, one
# message with a newline.
"$YQ" e 'select((.kind == "Service" and .metadata.namespace == "team-a-dev" and (.metadata.name == "e" or .metadata.name == "rl")) | not)
  | (select(.kind == "Service" and .metadata.namespace == "team-b-dev" and .metadata.name == "catalog") | .spec.ports) = [{"name": "http", "port": 9090}]
  | (select(.kind == "HTTPRoute" and .metadata.namespace == "team-b-dev" and .metadata.name == "api.catalog") | .status) = {"parents": [{"parentRef": {"group": "gateway.networking.k8s.io", "kind": "Gateway", "name": "mto-api-gateway", "namespace": "team-b-dev"}, "controllerName": "istio.io/gateway-controller", "conditions": [{"type": "Accepted", "status": "False", "reason": "NotAllowedByListeners", "message": "line one\nline two"}, {"type": "ResolvedRefs", "status": "True", "reason": "ResolvedRefs", "message": ""}]}]}
  | (select(.kind == "HTTPRoute" and .metadata.namespace == "team-a-dev" and .metadata.name == "api.partner") | .status) = {"parents": [{"parentRef": {"name": "mto-api-gateway", "namespace": "team-a-test"}, "conditions": [{"type": "Accepted", "status": "True", "reason": "Accepted", "message": "ok"}, {"type": "ResolvedRefs", "status": "False", "reason": "BackendNotFound", "message": "backend not found"}]}, {"parentRef": {"name": "another-gateway", "namespace": "team-a-test"}, "conditions": [{"type": "Accepted", "status": "False", "reason": "NoMatchingParent", "message": "not ours"}]}]}' "$WORK/objects.yaml" > "$WORK/objects-g3.yaml"
printf -- '---\n' >> "$WORK/objects-g3.yaml"
cat "$FIXTURES/routes-cases.yaml" >> "$WORK/objects-g3.yaml"
OBJECTS="$WORK/objects-g3.yaml" render "$WORK/child.tpl" "$WORK/child/api-gateway-policy-team-a.ti" "$WORK/g3-team-a.yaml"
OBJECTS="$WORK/objects-g3.yaml" render "$WORK/child.tpl" "$WORK/child/api-gateway-policy-team-b.ti" "$WORK/g3-team-b.yaml"
base_a="$WORK/child/api-gateway-policy-team-a.yaml"
NA=": no api instance made it, so no API rule allows it and it serves nothing"
want="team-a-dev/catchall: hosts the listener's host names, paths /orders (prefix)$NA
team-a-dev/free: hosts free.team-a.apis.example.com, paths a regular expression$NA
team-a-dev/shadow: hosts x.team-a.apis.example.com, paths /x-v2/admin (prefix)$NA
team-a-test/exactop: hosts orders.team-a.apis.example.com, paths /payments/list (exact)$NA"
got=$(apis_cm "$WORK/g3-team-a.yaml" notApis)
[ "$got" = "$want" ] || rt_msg="$rt_msg team-a notApis [$got];"
HB="so it may get the API's calls: the API is not served until that route goes or moves (ADR-0005)"
want_new="team-a-dev/orders: the route team-a-dev/catchall, which no api instance made, is on this API's host orders.team-a.apis.example.com and path, $HB
team-a-dev/rloff: the backend, Service rl, is an ExternalName Service, which the extension did not make: the API is not served; publish a backend outside the cluster with externalHost (ADR-0014)
team-a-dev/xv2: the route team-a-dev/shadow, which no api instance made, is on this API's host x.team-a.apis.example.com and path, $HB
team-a-test/payments: the route team-a-test/exactop, which no api instance made, is on this API's host orders.team-a.apis.example.com and path, $HB"
got=$(diff <(apis_cm "$base_a" refused) <(apis_cm "$WORK/g3-team-a.yaml" refused) | sed -n 's/^> //p' || true)
[ "$got" = "$want_new" ] || rt_msg="$rt_msg team-a refused, new lines [$got];"
got=$(diff <(apis_cm "$base_a" refused) <(apis_cm "$WORK/g3-team-a.yaml" refused) | grep -c '^<' || true)
[ "$got" = 0 ] || rt_msg="$rt_msg team-a refused lost $got lines;"
got=$(apis_cm "$WORK/g3-team-a.yaml" apis | sed 's/:.*//' | csv)
[ "$got" = "team-a-dev/extra,team-a-dev/partner" ] || rt_msg="$rt_msg team-a apis [$got];"
got=$(allows "$WORK/g3-team-a.yaml")
want=$(allows "$base_a" | tr ',' '\n' | grep -vxE 'api\.(orders|xv2|payments|rloff)' | csv)
[ "$got" = "$want" ] && [ "$got" != "$(allows "$base_a")" ] || rt_msg="$rt_msg team-a ALLOWs [$got] want [$want];"
got=$(apis_cm "$WORK/g3-team-a.yaml" invalid)
[ "$got" = "team-a-dev/extra: the Service e does not exist in namespace team-a-dev: the API's calls fail until it does" ] || rt_msg="$rt_msg team-a invalid [$got];"
got=$(apis_cm "$WORK/g3-team-a.yaml" unattached)
[ "$got" = "team-a-dev/partner: ResolvedRefs is False (BackendNotFound): backend not found" ] || rt_msg="$rt_msg team-a unattached [$got];"
got=$(apis_cm "$WORK/g3-team-b.yaml" invalid)
[ "$got" = "team-b-dev/catalog: the Service catalog has no port 8080 (it has 9090): the API's calls fail until it does" ] || rt_msg="$rt_msg team-b invalid [$got];"
got=$(apis_cm "$WORK/g3-team-b.yaml" unattached)
[ "$got" = "team-b-dev/catalog: Accepted is False (NotAllowedByListeners): line one line two" ] || rt_msg="$rt_msg team-b unattached [$got];"
# With no route and no Service at all, a child renders, every API listed as
# missing its Service; the gateway's own objects stay.
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: { name: unrelated, namespace: team-a-dev }\n' > "$WORK/objects-none.yaml"
OBJECTS="$WORK/objects-none.yaml" render "$WORK/child.tpl" "$WORK/child/api-gateway-policy-team-a.ti" "$WORK/g3-none.yaml"
got=$(apis_cm "$WORK/g3-none.yaml" invalid | sed 's/:.*//' | csv)
got=$(echo "$got" | tr "," "\n" | LC_ALL=C sort | csv)
[ "$got" = "team-a-dev/extra,team-a-dev/orders,team-a-dev/rloff,team-a-dev/xv2,team-a-test/payments" ] || rt_msg="$rt_msg no objects: invalid [$got];"
[ "$(allows "$WORK/g3-none.yaml")" = "$(allows "$base_a")" ] || rt_msg="$rt_msg no objects: the ALLOWs changed;"
# Template Operator ignoring the selector (every route and Service of the
# cluster): the child keeps to its tenant's namespaces.
"$YQ" ea -o=json -I=0 '[.] | {"parameters": {"routes": map(select(.kind == "HTTPRoute")), "services": map(select(.kind == "Service"))}}' "$WORK/objects-g3.yaml" > "$WORK/g3-all.json"
render "$WORK/child.tpl" "$WORK/child/api-gateway-policy-team-a.ti" "$WORK/g3-all.yaml" -resolved "$WORK/g3-all.json"
[ "$(grep -c 'lookalike' "$WORK/g3-all.json")" -gt 0 ] || rt_msg="$rt_msg the unfiltered list lacks the look-alike route (setup);"
diff -q "$WORK/g3-all.yaml" "$WORK/g3-team-a.yaml" > /dev/null || rt_msg="$rt_msg every route of the cluster changes team-a's render: $(diff "$WORK/g3-team-a.yaml" "$WORK/g3-all.yaml" | grep '^>' | head -2 | tr '\n' ' ' || true);"
# A namespace outside the mesh: only team-a's namespaces match the selector.
bootstrap "$WORK/bootstrap-mesh.yaml" --api-versions "$VAP" --set-json 'istio.discoverySelectors=[{"matchLabels":{"stakater.com/tenant":"team-a"}}]'
render_parent "$WORK/bootstrap-mesh.yaml" "$WORK/parent-mesh.yaml"
pick "$WORK/parent-mesh.yaml" TemplateInstance api-gateway-policy-team-b > "$WORK/mesh-team-b.ti"
pick "$WORK/parent-mesh.yaml" TemplateInstance api-gateway-policy-team-a > "$WORK/mesh-team-a.ti"
render "$WORK/child.tpl" "$WORK/mesh-team-b.ti" "$WORK/mesh-team-b.yaml"
render "$WORK/child.tpl" "$WORK/mesh-team-a.ti" "$WORK/mesh-team-a.yaml"
got=$(apis_cm "$WORK/mesh-team-b.yaml" outsideMesh | sed 's/:.*//' | csv)
[ "$got" = "the gateway's namespace team-b-dev is outside the mesh (istio.discoverySelectors),team-b-dev/mtls,team-b-dev/plain,team-b-dev/catalog,team-b-dev/rllocked" ] || rt_msg="$rt_msg team-b outsideMesh [$got];"
[ -z "$(apis_cm "$WORK/mesh-team-a.yaml" outsideMesh)" ] || rt_msg="$rt_msg team-a outsideMesh [$(apis_cm "$WORK/mesh-team-a.yaml" outsideMesh)];"
# The PodMonitor: one per gateway and per waypoint (story G.4), its pods
# only, the metrics port.
got=$(per_doc 'select(.kind == "PodMonitor") | .metadata.namespace + ":" + .metadata.name + ":" + (.spec.selector.matchLabels | to_entries | map(.key + "=" + .value) | join(";")) + ":" + ([.spec.podMetricsEndpoints[] | .port + .path + "@" + .interval] | join(";"))' "$WORK/child.yaml" | LC_ALL=C sort | csv)
want=$( { for ns in n1234 team-a-test team-b-dev team-core; do echo "$ns:mto-api-gateway:gateway.networking.k8s.io/gateway-name=mto-api-gateway:metrics/stats/prometheus@30s"; done
  for ns in n1234 team-a-dev team-a-test team-b-dev team-core; do echo "$ns:mto-api-gateway-waypoint:gateway.networking.k8s.io/gateway-name=mto-api-gateway-waypoint:metrics/stats/prometheus@30s"; done; } | LC_ALL=C sort | csv)
[ "$got" = "$want" ] || rt_msg="$rt_msg PodMonitors [$got];"
bootstrap "$WORK/bootstrap-nomon.yaml" --api-versions "$VAP" --set monitoring.podMonitor.enabled=false
pick "$WORK/bootstrap-nomon.yaml" Template "$CHILD" > "$WORK/child-nomon.tpl"
render "$WORK/child-nomon.tpl" "$WORK/child/api-gateway-policy-team-a.ti" "$WORK/child-nomon.yaml"
[ "$(count 'select(.kind == "PodMonitor")' "$WORK/child-nomon.yaml")" = 0 ] || rt_msg="$rt_msg a PodMonitor with monitoring off;"
# Mutations: a route with no host names never on an API's host; no namespace
# filter in the child; an ExternalName backend served; a parent with no
# namespace taken as the gateway's (ownns); the route of an api
# instance the parent has not checked yet (api.pending, the extension's
# label) taken as a hand route.
mut_rt() { # mut_rt <label> <sed expression> <render args...>: the mutated child must render team-a differently
  local label="$1" expr="$2"; shift 2
  sed "$expr" "$WORK/child.tpl" > "$WORK/mut-rt.tpl"
  if cmp -s "$WORK/mut-rt.tpl" "$WORK/child.tpl"; then rt_msg="$rt_msg mutation $label: the pattern no longer matches;"; return; fi
  render "$WORK/mut-rt.tpl" "$WORK/child/api-gateway-policy-team-a.ti" "$WORK/mut-rt.yaml" "$@"
  ! diff -q "$WORK/mut-rt.yaml" "$WORK/g3-team-a.yaml" > /dev/null || rt_msg="$rt_msg mutation $label not caught;"
}
OBJECTS="$WORK/objects-g3.yaml" mut_rt "hostless" 's/{{- $hostHit := not $hosts }}/{{- $hostHit := false }}/'
mut_rt "no namespace filter" 's/{{- if and $r (has (toString (dig "metadata" "namespace" "" $r)) $namespaces) }}/{{- if $r }}/' -resolved "$WORK/g3-all.json"
OBJECTS="$WORK/objects-g3.yaml" mut_rt "ExternalName served" 's/{{- else if eq (toString (dig "spec" "type" "" $svc)) "ExternalName" }}/{{- else if false }}/'
OBJECTS="$WORK/objects-g3.yaml" mut_rt "a parent with no namespace taken as the gateway's" 's/(dig "namespace" $rns $ref)) $gwNs)/(dig "namespace" $gwNs $ref)) $gwNs)/'
OBJECTS="$WORK/objects-g3.yaml" mut_rt "an api instance's route taken as a hand route" 's/{{- else if and $attached (not (hasKey (dig "metadata" "labels" dict $r) "api-gateway.stakater.com\/managed")) }}/{{- else if $attached }}/'
# A route with an API's own name but not the extension's label (made before
# admission reserved the name): not the API's route, but one that no api
# instance made, so it holds the API back.
"$YQ" e '(select(.kind == "HTTPRoute" and .metadata.namespace == "team-a-dev" and .metadata.name == "api.partner") | .metadata.labels) |= with_entries(select(.key != "api-gateway.stakater.com/managed"))' "$WORK/objects.yaml" > "$WORK/objects-imp.yaml"
OBJECTS="$WORK/objects-imp.yaml" render "$WORK/child.tpl" "$WORK/child/api-gateway-policy-team-a.ti" "$WORK/g3-imp.yaml"
[ "$(apis_cm "$WORK/g3-imp.yaml" notApis | grep -c '^team-a-dev/api.partner: ')" = 1 ] || rt_msg="$rt_msg unlabelled api.partner: notApis [$(apis_cm "$WORK/g3-imp.yaml" notApis)];"
apis_cm "$WORK/g3-imp.yaml" refused | grep '^team-a-dev/partner: the route team-a-dev/api.partner, which no api instance made' > /dev/null || rt_msg="$rt_msg unlabelled api.partner: partner not held back;"
case ",$(allows "$WORK/g3-imp.yaml")," in *,api.partner,*) rt_msg="$rt_msg unlabelled api.partner: partner still has its ALLOW;" ;; esac
sed 's/{{- if eq (toString (dig "metadata" "labels" "api-gateway.stakater.com\/managed" "" $r)) "true" }}{{ $apiOf = get $apiRoutes $rid }}{{ end }}/{{- $apiOf = get $apiRoutes $rid }}/' "$WORK/child.tpl" > "$WORK/mut-imp.tpl"
if cmp -s "$WORK/mut-imp.tpl" "$WORK/child.tpl"; then rt_msg="$rt_msg mutation name-only: the pattern no longer matches;"
else
  OBJECTS="$WORK/objects-imp.yaml" render "$WORK/mut-imp.tpl" "$WORK/child/api-gateway-policy-team-a.ti" "$WORK/mut-imp.yaml"
  ! diff -q "$WORK/mut-imp.yaml" "$WORK/g3-imp.yaml" > /dev/null || rt_msg="$rt_msg mutation name-only (a route taken as the API's by its name alone) not caught;"
fi
check tenantroutes "$([ -z "$rt_msg" ] && echo 0 || echo 1)" "$rt_msg"

# --- 26. backendlock ------------------------------------------------------------------
# Story G.4, ADR-0007: a DENY on every backend Service of a request with the
# lock on (also a refused one), the waypoints, the cases where the lock can't
# work, STRICT mTLS, the team's "off" and the platform's lockedTenants.
bl_msg=""
ti_a="$WORK/child/api-gateway-policy-team-a.ti"
base_a="$WORK/child/api-gateway-policy-team-a.yaml"
locks() { per_doc 'select(.kind == "AuthorizationPolicy" and (.metadata.name | test("^mto-api-gateway-lock-"))) | .metadata.namespace + "/" + .spec.targetRefs[0].name + "=" + .metadata.annotations["api-gateway.stakater.com/apis"]' "$@" | csv; }
waypoints() { per_doc 'select(.kind == "Gateway" and .metadata.name == "mto-api-gateway-waypoint") | .metadata.namespace' "$@" | csv; }
set_param() { # set_param <instance> <name> <value> <out>
  N="$2" V="$3" "$YQ" e '(.spec.parameters[] | select(.name == strenv(N)) | .value) = strenv(V)' "$1" > "$4"
}
param_of() { N="$2" "$YQ" e '.spec.parameters[] | select(.name == strenv(N)) | .value' "$1"; }
LABELS_OK='{"dataplaneMode":"ambient","useWaypoint":"mto-api-gateway-waypoint","useWaypointNamespace":""}'
# The locks: one per Service, with every request that names it; never for a
# backend outside the cluster or a parameter read with valueFrom; a refused
# request with both service and externalHost keeps its Service locked (extboth).
got=$(locks "$WORK/child.yaml")
want="team-a-dev/e=extra,team-a-dev/orders=orders,team-a-dev/rb=rlbad,team-a-dev/rl=rloff,team-a-dev/s=extboth,team-a-dev/t=tlsapi,team-a-dev/x=clash1, clash2, inject, stolen, xv2,team-a-test/orders=orders,team-a-test/payments=payments,team-b-dev/b=borrowed, dotdot,team-b-dev/catalog=catalog,team-b-dev/e=emptyvalue,team-b-dev/m=madeup,team-b-dev/rl=rllocked,team-b-dev/u=unknownparam"
[ "$got" = "$want" ] || bl_msg="$bl_msg locks [$got];"
got=$(per_doc 'select(.kind == "AuthorizationPolicy" and (.metadata.name | test("^mto-api-gateway-lock-"))) | .metadata.labels["stakater.com/tenant"] + " " + (.spec | del(.targetRefs) | to_json(0))' "$WORK/child.yaml" | LC_ALL=C sort -u)
want='team-a {"action":"DENY","rules":[{"from":[{"source":{"notPrincipals":["cluster.local/ns/team-a-test/sa/mto-api-gateway-istio"]}}],"to":[{"operation":{"notPaths":["/metrics","/health","/health/live","/health/ready","/healthz"]}}]}]}
team-b {"action":"DENY","rules":[{"from":[{"source":{"notPrincipals":["cluster.local/ns/team-b-dev/sa/mto-api-gateway-istio"]}}],"to":[{"operation":{"notPaths":["/metrics","/health","/health/live","/health/ready","/healthz"]}}]}]}'
[ "$got" = "$want" ] || bl_msg="$bl_msg lock spec [$got];"
got=$(per_doc 'select(.kind == "AuthorizationPolicy" and (.metadata.name | test("^mto-api-gateway-lock-"))) | (.spec.targetRefs | length | tostring) + .spec.targetRefs[0].group + .spec.targetRefs[0].kind + "=" + .metadata.name' "$WORK/child.yaml" | sed 's/=mto-api-gateway-lock-.*//' | LC_ALL=C sort -u | csv)
[ "$got" = "1Service" ] || bl_msg="$bl_msg lock targets [$got];"
# The waypoints: where a locked Service is, and where a label names one (idle).
got=$(waypoints "$WORK/child.yaml")
[ "$got" = "n1234,team-a-dev,team-a-test,team-b-dev,team-core" ] || bl_msg="$bl_msg waypoints [$got];"
# infrastructure.labels: Istio copies them, not the Gateway's labels, onto
# what it makes; without them it copies Template Operator's instance labels,
# and Template Operator's webhook then refuses the Deployment's every change
# (the waypoint can't scale or go). Only the tenant label, with the Gateway's
# value, and the managed label.
got=$(per_doc 'select(.kind == "Gateway" and .metadata.name == "mto-api-gateway-waypoint") | .metadata.labels["istio.io/waypoint-for"] + " " + ((.spec.infrastructure.labels["stakater.com/tenant"] == .metadata.labels["stakater.com/tenant"] and .metadata.labels["stakater.com/tenant"] != null) | tostring) + " " + (.spec | del(.infrastructure.labels["stakater.com/tenant"]) | to_json(0))' "$WORK/child.yaml" | LC_ALL=C sort -u)
[ "$got" = 'service true {"gatewayClassName":"istio-waypoint","infrastructure":{"labels":{"api-gateway.stakater.com/managed":"true"},"parametersRef":{"group":"","kind":"ConfigMap","name":"mto-api-gateway-waypoint-infra"}},"listeners":[{"name":"mesh","port":15008,"protocol":"HBONE"}]}' ] || bl_msg="$bl_msg waypoint spec [$got];"
got=$(per_doc 'select(.kind == "ConfigMap" and .metadata.name == "mto-api-gateway-waypoint-infra") | .metadata.namespace + " " + (.data.horizontalPodAutoscaler | from_yaml | .spec.minReplicas + "-" + .spec.maxReplicas + "@" + .spec.metrics[0].resource.target.averageUtilization | tostring) + " pdb " + (.data.podDisruptionBudget | from_yaml | .spec.minAvailable | tostring)' "$WORK/child.yaml" | csv)
[ "$got" = "n1234 3-5@80 pdb 1,team-a-dev 3-5@80 pdb 1,team-a-test 3-5@80 pdb 1,team-b-dev 3-5@80 pdb 1,team-core 3-5@80 pdb 1" ] || bl_msg="$bl_msg waypoint scaling [$got];"
got=$(apis_cm "$WORK/child/api-gateway-policy-team.yaml" idleWaypoints)
[ "$got" = "team-core: its label istio.io/use-waypoint names mto-api-gateway-waypoint, but no API with the backend lock is left there: the waypoint stays until the platform moves the label (ADR-0007)" ] || bl_msg="$bl_msg team idleWaypoints [$got];"
for k in unlocked lockBypass idleWaypoints; do [ -z "$(apis_cm "$base_a" $k)" ] || bl_msg="$bl_msg team-a $k [$(apis_cm "$base_a" $k)];"; done
# The idle rule reads the label's namespace too: a label that names the
# waypoint of another namespace keeps none here; one that names its own
# namespace keeps it.
for c in "mesh:" "team-core:team-core"; do
  set_param "$WORK/child/api-gateway-policy-team.ti" meshLabels "{\"team-core\":{\"dataplaneMode\":\"ambient\",\"useWaypoint\":\"mto-api-gateway-waypoint\",\"useWaypointNamespace\":\"${c%%:*}\"}}" "$WORK/bl-idle-${c%%:*}.ti"
  render "$WORK/child.tpl" "$WORK/bl-idle-${c%%:*}.ti" "$WORK/bl-idle-${c%%:*}.yaml"
  got="$(waypoints "$WORK/bl-idle-${c%%:*}.yaml")|$(apis_cm "$WORK/bl-idle-${c%%:*}.yaml" idleWaypoints | cut -d: -f1)"
  [ "$got" = "${c#*:}|${c#*:}" ] || bl_msg="$bl_msg idle, label namespace ${c%%:*}: [$got];"
done
# The lock can't work: team-a-dev without the waypoint label, or not in the
# ambient mesh; team-a-test naming another waypoint, or one in another
# namespace. The APIs there are held back and listed; their locks and the
# waypoint stay.
CANT="the backend lock can't work"
FIX="; the platform sets the namespace's labels through the Tenant, or the team turns the lock off (backendLock: off) (ADR-0007)"
bl_case() { # bl_case <label> <meshLabels JSON> <expected refused lines, new> <expected ALLOWs>
  local label="$1"
  set_param "$ti_a" meshLabels "$2" "$WORK/bl-$label.ti"
  render "$WORK/child.tpl" "$WORK/bl-$label.ti" "$WORK/bl-$label.yaml"
  local got
  got=$(diff <(apis_cm "$base_a" refused) <(apis_cm "$WORK/bl-$label.yaml" refused) | sed -n 's/^> //p' || true)
  [ "$got" = "$3" ] || bl_msg="$bl_msg $label: refused, new lines [$got];"
  got=$(allows "$WORK/bl-$label.yaml")
  [ "$got" = "$4" ] || bl_msg="$bl_msg $label: ALLOWs [$got];"
  [ "$(locks "$WORK/bl-$label.yaml")" = "$(locks "$base_a")" ] || bl_msg="$bl_msg $label: the locks changed;"
}
C="namespace team-a-dev has no label istio.io/use-waypoint, so no waypoint sees the calls to its Services"
bl_case nolabel "{\"team-a-dev\":{\"dataplaneMode\":\"ambient\",\"useWaypoint\":\"\",\"useWaypointNamespace\":\"\"},\"team-a-test\":$LABELS_OK}" \
"team-a-dev/extra: $CANT: $C$FIX
team-a-dev/orders: $CANT: $C$FIX
team-a-dev/rloff: $CANT: $C$FIX
team-a-dev/xv2: $CANT: $C$FIX" "api.partner,api.payments"
got=$(apis_cm "$WORK/bl-nolabel.yaml" outsideMesh)
want="team-a-dev/extra: $C: $CANT, so the API is not served
team-a-dev/orders: $C: $CANT, so the API is not served
team-a-dev/xv2: $C: $CANT, so the API is not served
team-a-dev/rloff: $C: $CANT, so the API is not served"
[ "$got" = "$want" ] || bl_msg="$bl_msg nolabel: outsideMesh [$got];"
[ "$(waypoints "$WORK/bl-nolabel.yaml")" = "team-a-dev,team-a-test" ] || bl_msg="$bl_msg nolabel: waypoints [$(waypoints "$WORK/bl-nolabel.yaml")];"
C="namespace team-a-dev is not in the ambient mesh (its label istio.io/dataplane-mode is not ambient)"
bl_case noambient "{\"team-a-dev\":{\"dataplaneMode\":\"\",\"useWaypoint\":\"mto-api-gateway-waypoint\",\"useWaypointNamespace\":\"\"},\"team-a-test\":$LABELS_OK}" \
"team-a-dev/extra: $CANT: $C$FIX
team-a-dev/orders: $CANT: $C$FIX
team-a-dev/rloff: $CANT: $C$FIX
team-a-dev/xv2: $CANT: $C$FIX" "api.partner,api.payments"
bl_case otherwp "{\"team-a-dev\":$LABELS_OK,\"team-a-test\":{\"dataplaneMode\":\"ambient\",\"useWaypoint\":\"other\",\"useWaypointNamespace\":\"\"}}" \
"team-a-test/payments: $CANT: the labels of namespace team-a-test name the waypoint team-a-test/other, not team-a-test/mto-api-gateway-waypoint$FIX" \
"api.extra,api.orders,api.partner,api.rloff,api.xv2"
bl_case otherns "{\"team-a-dev\":$LABELS_OK,\"team-a-test\":{\"dataplaneMode\":\"ambient\",\"useWaypoint\":\"mto-api-gateway-waypoint\",\"useWaypointNamespace\":\"mesh\"}}" \
"team-a-test/payments: $CANT: the labels of namespace team-a-test name the waypoint mesh/mto-api-gateway-waypoint, not team-a-test/mto-api-gateway-waypoint$FIX" \
"api.extra,api.orders,api.partner,api.rloff,api.xv2"
# A namespace with a waypoint of its own (backendLock.existingWaypoints), in
# the same namespace or another: no waypoint of the extension there, and the
# label must name that one.
bootstrap "$WORK/bootstrap-ew.yaml" --api-versions "$VAP" --set-json 'backendLock.existingWaypoints={"team-a-test":"shared","team-a-dev":"mesh/wp"}'
pick "$WORK/bootstrap-ew.yaml" Template "$CHILD" > "$WORK/child-ew.tpl"
set_param "$ti_a" meshLabels '{"team-a-dev":{"dataplaneMode":"ambient","useWaypoint":"wp","useWaypointNamespace":"mesh"},"team-a-test":{"dataplaneMode":"ambient","useWaypoint":"shared","useWaypointNamespace":""}}' "$WORK/bl-ew.ti"
render "$WORK/child-ew.tpl" "$WORK/bl-ew.ti" "$WORK/bl-ew.yaml"
[ "$(allows "$WORK/bl-ew.yaml")" = "$(allows "$base_a")" ] || bl_msg="$bl_msg existing: ALLOWs [$(allows "$WORK/bl-ew.yaml")];"
[ -z "$(waypoints "$WORK/bl-ew.yaml")" ] || bl_msg="$bl_msg existing: waypoints [$(waypoints "$WORK/bl-ew.yaml")];"
[ "$(locks "$WORK/bl-ew.yaml")" = "$(locks "$base_a")" ] || bl_msg="$bl_msg existing: the locks changed;"
render "$WORK/child-ew.tpl" "$ti_a" "$WORK/bl-ew-ours.yaml"
got=$(apis_cm "$WORK/bl-ew-ours.yaml" refused | grep -c "name the waypoint team-a-dev/mto-api-gateway-waypoint, not mesh/wp\|name the waypoint team-a-test/mto-api-gateway-waypoint, not team-a-test/shared" || true)
[ "$got" = 5 ] || bl_msg="$bl_msg existing, labels naming ours: $got APIs held back, want 5;"
# A backend Service with a waypoint label of its own: listed, held back.
"$YQ" e '(select(.kind == "Service" and .metadata.namespace == "team-a-dev" and .metadata.name == "orders") | .metadata.labels) = {"istio.io/use-waypoint": "none"}' "$WORK/objects.yaml" > "$WORK/objects-bypass.yaml"
OBJECTS="$WORK/objects-bypass.yaml" render "$WORK/child.tpl" "$ti_a" "$WORK/bl-bypass.yaml"
[ "$(apis_cm "$WORK/bl-bypass.yaml" lockBypass)" = "team-a-dev/orders: the Service orders carries istio.io/use-waypoint=none, so its calls may skip the waypoint" ] || bl_msg="$bl_msg bypass: lockBypass [$(apis_cm "$WORK/bl-bypass.yaml" lockBypass)];"
got=$(diff <(apis_cm "$base_a" refused) <(apis_cm "$WORK/bl-bypass.yaml" refused) | sed -n 's/^> //p' || true)
[ "$got" = "team-a-dev/orders: the Service orders carries a waypoint label of its own, so its calls may skip the backend lock: the API is not served until the label goes (ADR-0007)" ] || bl_msg="$bl_msg bypass: refused [$got];"
# The label gateway.istio.io/managed: Istio sends no call to such a Service
# through a waypoint. Listed, held back, as above.
"$YQ" e '(select(.kind == "Service" and .metadata.namespace == "team-a-dev" and .metadata.name == "orders") | .metadata.labels) = {"gateway.istio.io/managed": "istio.io-mesh-controller"}' "$WORK/objects.yaml" > "$WORK/objects-managed.yaml"
OBJECTS="$WORK/objects-managed.yaml" render "$WORK/child.tpl" "$ti_a" "$WORK/bl-managed.yaml"
[ "$(apis_cm "$WORK/bl-managed.yaml" lockBypass)" = "team-a-dev/orders: the Service orders carries gateway.istio.io/managed=istio.io-mesh-controller, so its calls may skip the waypoint" ] || bl_msg="$bl_msg managed: lockBypass [$(apis_cm "$WORK/bl-managed.yaml" lockBypass)];"
got=$(diff <(apis_cm "$base_a" refused) <(apis_cm "$WORK/bl-managed.yaml" refused) | sed -n 's/^> //p' || true)
[ "$got" = "team-a-dev/orders: the Service orders carries a waypoint label of its own, so its calls may skip the backend lock: the API is not served until the label goes (ADR-0007)" ] || bl_msg="$bl_msg managed: refused [$got];"
# A headless backend Service: calls go to the pods' addresses and skip the
# waypoint (measured on the kind lab, 2026-12-05): listed, held back.
"$YQ" e '(select(.kind == "Service" and .metadata.namespace == "team-a-dev" and .metadata.name == "orders") | .spec.clusterIP) = "None"' "$WORK/objects.yaml" > "$WORK/objects-headless.yaml"
OBJECTS="$WORK/objects-headless.yaml" render "$WORK/child.tpl" "$ti_a" "$WORK/bl-headless.yaml"
[ "$(apis_cm "$WORK/bl-headless.yaml" lockBypass)" = "team-a-dev/orders: the Service orders is headless (clusterIP: None), so its calls go to the pods' addresses and skip the waypoint" ] || bl_msg="$bl_msg headless: lockBypass [$(apis_cm "$WORK/bl-headless.yaml" lockBypass)];"
got=$(diff <(apis_cm "$base_a" refused) <(apis_cm "$WORK/bl-headless.yaml" refused) | sed -n 's/^> //p' || true)
[ "$got" = "team-a-dev/orders: the Service orders is headless (clusterIP: None): calls to it go straight to its pods and skip the backend lock, so the API is not served; give the API a Service with a cluster IP, or turn the lock off (backendLock: off) (ADR-0007)" ] || bl_msg="$bl_msg headless: refused [$got];"
# A locked Service that Istio has not bound to its waypoint (the waypoint
# starts, or has no ready pod): listed in lockNotReady, never held back.
# Bound, or with no condition: not listed.
wb() { # wb <status> -> objects.yaml with that WaypointBound condition on team-a-dev/orders
  S="$1" "$YQ" e '(select(.kind == "Service" and .metadata.namespace == "team-a-dev" and .metadata.name == "orders") | .status.conditions) = [{"type": "istio.io/WaypointBound", "status": strenv(S), "reason": "WaypointIsNotReady"}]' "$WORK/objects.yaml"
}
wb False > "$WORK/objects-wpnr.yaml"
OBJECTS="$WORK/objects-wpnr.yaml" render "$WORK/child.tpl" "$ti_a" "$WORK/bl-wpnr.yaml"
[ "$(apis_cm "$WORK/bl-wpnr.yaml" lockNotReady)" = "team-a-dev/orders (orders): Istio has not bound the Service to its waypoint (WaypointIsNotReady), so calls to it skip the backend lock until it does" ] || bl_msg="$bl_msg not ready: lockNotReady [$(apis_cm "$WORK/bl-wpnr.yaml" lockNotReady)];"
[ "$(apis_cm "$WORK/bl-wpnr.yaml" refused)" = "$(apis_cm "$base_a" refused)" ] || bl_msg="$bl_msg not ready: an API was held back;"
wb True > "$WORK/objects-wpok.yaml"
OBJECTS="$WORK/objects-wpok.yaml" render "$WORK/child.tpl" "$ti_a" "$WORK/bl-wpok.yaml"
[ -z "$(apis_cm "$WORK/bl-wpok.yaml" lockNotReady)" ] && [ -z "$(apis_cm "$base_a" lockNotReady)" ] || bl_msg="$bl_msg bound or no condition: lockNotReady not empty;"
# STRICT mTLS for team-a: a PeerAuthentication on the pods of each locked
# Service that exists, with its selector; a Service with no selector holds
# its API back.
bootstrap "$WORK/bootstrap-strict.yaml" --api-versions "$VAP" --set-json 'backendLock.strictMtlsTenants=["team-a"]'
pick "$WORK/bootstrap-strict.yaml" Template "$CHILD" > "$WORK/child-strict.tpl"
render "$WORK/child-strict.tpl" "$ti_a" "$WORK/bl-strict.yaml"
render "$WORK/child-strict.tpl" "$WORK/child/api-gateway-policy-team-b.ti" "$WORK/bl-strict-b.yaml"
got=$(per_doc 'select(.kind == "PeerAuthentication") | .metadata.namespace + "/" + .metadata.name + " " + (.spec | to_json(0))' "$WORK/bl-strict.yaml" "$WORK/bl-strict-b.yaml" | csv)
want=""
for x in team-a-dev/e:e team-a-dev/orders:orders team-a-dev/rl:rl team-a-dev/x:x team-a-test/payments:payments; do
  want="$want,${x%%:*} {\"selector\":{\"matchLabels\":{\"app\":\"${x##*:}\"}},\"mtls\":{\"mode\":\"STRICT\"}}"
done
want=$(echo "${want#,}" | sed 's|team-a-dev/\([a-z]*\) |team-a-dev/mto-api-gateway-lock-\1 |g; s|team-a-test/\([a-z]*\) |team-a-test/mto-api-gateway-lock-\1 |g')
[ "$got" = "$want" ] || bl_msg="$bl_msg strict: PeerAuthentications [$got];"
"$YQ" e 'del(select(.kind == "Service" and .metadata.namespace == "team-a-dev" and .metadata.name == "orders") | .spec.selector)' "$WORK/objects.yaml" > "$WORK/objects-nosel.yaml"
OBJECTS="$WORK/objects-nosel.yaml" render "$WORK/child-strict.tpl" "$ti_a" "$WORK/bl-nosel.yaml"
[ "$(apis_cm "$WORK/bl-nosel.yaml" invalid)" = "team-a-dev/orders: the Service orders has no selector, so STRICT mTLS (backendLock.strictMtlsTenants) can't select its pods" ] || bl_msg="$bl_msg strict, no selector: invalid [$(apis_cm "$WORK/bl-nosel.yaml" invalid)];"
apis_cm "$WORK/bl-nosel.yaml" refused | grep -x "team-a-dev/orders: the Service orders has no selector, so STRICT mTLS can't select its pods: the API is not served (ADR-0007)" > /dev/null || bl_msg="$bl_msg strict, no selector: not held back;"
cat "$WORK/bl-strict.yaml" "$WORK/bl-strict-b.yaml" > "$WORK/bl-crs.yaml"
want_crd=$(count 'select(.apiVersion != null and (.apiVersion | test("^(gateway\.networking\.k8s\.io|security\.istio\.io|networking\.istio\.io|telemetry\.istio\.io)/")))' "$WORK/bl-crs.yaml")
{ (cd "$REPO_ROOT" && "$GO" run ./hack/crd-validate -min "$want_crd" "$CRDS" "$WORK/bl-crs.yaml") > "$WORK/bl-crd.out" 2>&1 && grep -q "^OK $want_crd " "$WORK/bl-crd.out"; } \
  || bl_msg="$bl_msg the STRICT renders fail the CRDs: $(tr '\n' ' ' < "$WORK/bl-crd.out" | cut -c1-300 || true);"
# The team's "off": no lock for a Service only its API names; a Service
# another request locks stays locked.
apis_off=$(param_of "$ti_a" apis | "$YQ" -p=json -o=json -I=0 '(.[] | select(.name == "rloff" or .name == "xv2") | .backendLock) = "off"')
set_param "$ti_a" apis "$apis_off" "$WORK/bl-off.ti"
render "$WORK/child.tpl" "$WORK/bl-off.ti" "$WORK/bl-off.yaml"
got=$(locks "$WORK/bl-off.yaml")
want="team-a-dev/e=extra,team-a-dev/orders=orders,team-a-dev/rb=rlbad,team-a-dev/s=extboth,team-a-dev/t=tlsapi,team-a-dev/x=clash1, clash2, inject, stolen,team-a-test/orders=orders,team-a-test/payments=payments"
[ "$got" = "$want" ] || bl_msg="$bl_msg off: locks [$got] want [$want];"
got=$(apis_cm "$WORK/bl-off.yaml" unlocked)
want="team-a-dev/xv2: the team turned the backend lock off (backendLock: off), but the Service x stays locked for clash1, clash2, inject, stolen
team-a-dev/rloff: the team turned the backend lock off (backendLock: off): any caller in the cluster can call the Service rl directly, so the backend must check the caller itself"
[ "$got" = "$want" ] || bl_msg="$bl_msg off: unlocked [$got];"
[ "$(allows "$WORK/bl-off.yaml")" = "$(allows "$base_a")" ] || bl_msg="$bl_msg off: the ALLOWs changed;"
# The platform locks team-a: an api request's "off" is refused, its lock
# stays, and both its status and the tenant's say why.
"$YQ" e '(.parameters.templateInstances[] | select(.metadata.namespace == "team-a-dev" and .metadata.name == "orders") | .spec.parameters) += [{"name": "backendLock", "value": "off"}]
  | (.parameters.templateInstances[].spec.parameters[] | select(.name == "backendLock") | .value) style="double"' "$PARAMS" > "$WORK/params-off.yaml"
grep -q 'name: backendLock' "$WORK/params-off.yaml" || bl_msg="$bl_msg setup: no backendLock off in the parameters;"
for v in open locked; do
  if [ "$v" = locked ]; then bootstrap "$WORK/bootstrap-$v.yaml" --api-versions "$VAP" --set-json 'backendLock.lockedTenants=["team-a"]'; else cp "$WORK/bootstrap.yaml" "$WORK/bootstrap-$v.yaml"; fi
  pick "$WORK/bootstrap-$v.yaml" Template "$RELEASE-parent" > "$WORK/parent-$v.tpl"
  pick "$WORK/bootstrap-$v.yaml" TemplateInstance "$RELEASE-parent" > "$WORK/parent-$v.ti"
  render "$WORK/parent-$v.tpl" "$WORK/parent-$v.ti" "$WORK/parent-$v.yaml" -resolved "$WORK/params-off.yaml"
  pick "$WORK/parent-$v.yaml" Template api > "$WORK/api-$v.tpl"
  TNS=team-a-dev TN=orders "$YQ" e '.parameters.templateInstances[] | select(.metadata.namespace == strenv(TNS) and .metadata.name == strenv(TN)) | .apiVersion = "templates.v2.stakater.com/v2alpha1" | .kind = "TemplateInstance"' "$WORK/params-off.yaml" > "$WORK/api-$v.ti"
  render "$WORK/api-$v.tpl" "$WORK/api-$v.ti" "$WORK/api-$v.yaml"
  pick "$WORK/parent-$v.yaml" TemplateInstance api-gateway-policy-team-a > "$WORK/child-$v.ti"
  render "$WORK/child.tpl" "$WORK/child-$v.ti" "$WORK/child-$v.yaml"
done
got=$("$YQ" e 'select(.kind == "ConfigMap" and .metadata.name == "api.orders") | .data.backendLock' "$WORK/api-open.yaml")
[ "$got" = "off: the team turned it off (backendLock: off)" ] || bl_msg="$bl_msg open: api.orders backendLock [$got];"
locks "$WORK/child-open.yaml" | tr ',' '\n' | grep '^team-a-dev/orders=' > /dev/null && bl_msg="$bl_msg open: orders still locked;"
got=$("$YQ" e 'select(.kind == "ConfigMap" and .metadata.name == "api.orders") | .data.backendLock' "$WORK/api-locked.yaml")
[ "$got" = "on: backendLock off is refused: the platform keeps the backend lock on for tenant team-a" ] || bl_msg="$bl_msg locked: api.orders backendLock [$got];"
locks "$WORK/child-locked.yaml" | tr ',' '\n' | grep -x 'team-a-dev/orders=orders' > /dev/null || bl_msg="$bl_msg locked: orders not locked;"
apis_cm "$WORK/child-locked.yaml" unlocked | grep -x "team-a-dev/orders: backendLock off is refused: the platform keeps the backend lock on for tenant team-a" > /dev/null || bl_msg="$bl_msg locked: unlocked [$(apis_cm "$WORK/child-locked.yaml" unlocked)];"
# Mutations: each must change the render of its case.
mut_bl() { # mut_bl <label> <sed expression> <instance> <unmutated render> [render args]; TPL=<file> mutates that child Template
  local label="$1" expr="$2" ti="$3" want="$4" tpl="${TPL:-$WORK/child.tpl}"; shift 4
  sed "$expr" "$tpl" > "$WORK/mut-bl.tpl"
  if cmp -s "$WORK/mut-bl.tpl" "$tpl"; then bl_msg="$bl_msg mutation $label: the pattern no longer matches;"; return; fi
  render "$WORK/mut-bl.tpl" "$ti" "$WORK/mut-bl.yaml" "$@"
  ! diff -q "$WORK/mut-bl.yaml" "$want" > /dev/null || bl_msg="$bl_msg mutation $label not caught;"
}
mut_bl "ALLOW for DENY" 's/^\( *\)action: DENY$/\1action: ALLOW/' "$ti_a" "$base_a"
mut_bl "paths for notPaths" 's/notPaths: {{ $bl.publicPaths/paths: {{ $bl.publicPaths/' "$ti_a" "$base_a"
mut_bl "the tenant for the gateway namespace" 's|"%s/ns/%s/sa/mto-api-gateway-istio" $bl.trustDomain $gwNs|"%s/ns/%s/sa/mto-api-gateway-istio" $bl.trustDomain $tenant|' "$ti_a" "$base_a"
mut_bl "refused requests unlocked" 's/{{- range $a := concat $apis (mustFromJson $p.lockOnly) }}/{{- range $a := $apis }}/' "$ti_a" "$base_a"
mut_bl "idle ignores the label's namespace" 's/ (has (toString (dig "useWaypointNamespace" "" $ml)) (list "" $ns))//' "$WORK/bl-idle-mesh.ti" "$WORK/bl-idle-mesh.yaml"
mut_bl "no idle waypoint" 's/{{- if and (eq (toString (dig "useWaypoint" "" $ml)) $ourWp)/{{- if and false/' "$WORK/child/api-gateway-policy-team.ti" "$WORK/child/api-gateway-policy-team.yaml"
mut_bl "the waypoint's name unchecked" 's/{{- else if ne $have $want }}/{{- else if false }}/' "$WORK/bl-otherwp.ti" "$WORK/bl-otherwp.yaml"
mut_bl "the ambient label unchecked" 's/{{- else if ne (toString (dig "dataplaneMode" "" $ml)) "ambient" }}/{{- else if false }}/' "$WORK/bl-noambient.ti" "$WORK/bl-noambient.yaml"
OBJECTS="$WORK/objects-bypass.yaml" mut_bl "a Service's own waypoint label ignored" 's/{{- if $bypass }}/{{- if false }}/' "$ti_a" "$WORK/bl-bypass.yaml"
OBJECTS="$WORK/objects-wpnr.yaml" mut_bl "an unbound Service not reported" 's/(ne (toString (dig "status" "" $cond)) "True")/false/' "$ti_a" "$WORK/bl-wpnr.yaml"
mut_bl "the team's off ignored" 's/{{- if and (not $a.external) (ne (toString $a.backendLock) "off") }}/{{- if not $a.external }}/' "$WORK/bl-off.ti" "$WORK/bl-off.yaml"
# Story G.9, AC-MIG-1: migration.oldGateways. The lock of a Service the map
# names lets the tenant gateway pass, then each old gateway listed for it, in
# that order. Every other object stays as it was: the lock of team-a-test's
# Service of the same name, and nothing for team-a-dev/nolock, which no API
# locks. The same on every shipped version (ADR-0015: the value is the
# platform's, and {} changes no version's render).
GA=cluster.local/ns/team-a-test/sa/mto-api-gateway-istio
GB=cluster.local/ns/team-b-dev/sa/mto-api-gateway-istio
OA=cluster.local/ns/team-a-dev/sa/orders-gateway-istio
OP=cluster.local/ns/team-a-dev/sa/payments-gateway-istio
OC=cluster.local/ns/team-b-dev/sa/catalog-gateway-istio
bootstrap "$WORK/bootstrap-og.yaml" --api-versions "$VAP" --set-json "migration.oldGateways={\"team-a-dev/orders\":[\"$OA\",\"$OP\"],\"team-a-dev/nolock\":[\"cluster.local/ns/team-a-dev/sa/nolock-istio\"],\"team-b-dev/catalog\":[\"$OC\"]}"
pick "$WORK/bootstrap-og.yaml" Template "$CHILD" > "$WORK/child-og.tpl"
render "$WORK/child-og.tpl" "$ti_a" "$WORK/bl-og.yaml"
render "$WORK/child-og.tpl" "$WORK/child/api-gateway-policy-team-b.ti" "$WORK/bl-og-b.yaml"
og_of() { NS="$2" N="$3" "$YQ" e 'select(.kind == "AuthorizationPolicy" and .metadata.namespace == strenv(NS) and .metadata.name == strenv(N)) | .spec.rules[0].from[0].source.notPrincipals | join(",")' "$1"; }
og_base() { # og_base <render> <namespace> <lock> -> the render, that lock with the tenant gateway only, key-sorted
  NS="$2" N="$3" "$YQ" e '(select(.kind == "AuthorizationPolicy" and .metadata.namespace == strenv(NS) and .metadata.name == strenv(N)) | .spec.rules[0].from[0].source.notPrincipals) |= [.[0]]' "$1" | sorted_docs -
}
got=$(og_of "$WORK/bl-og.yaml" team-a-dev mto-api-gateway-lock-orders)
[ "$got" = "$GA,$OA,$OP" ] || bl_msg="$bl_msg oldGateways: the lock of team-a-dev/orders lets [$got] pass, want [$GA,$OA,$OP];"
got=$(og_of "$WORK/bl-og-b.yaml" team-b-dev mto-api-gateway-lock-catalog)
[ "$got" = "$GB,$OC" ] || bl_msg="$bl_msg oldGateways: the lock of team-b-dev/catalog lets [$got] pass, want [$GB,$OC];"
og_base "$base_a" team-a-dev mto-api-gateway-lock-orders > "$WORK/og-a0.yaml"
og_base "$WORK/child/api-gateway-policy-team-b.yaml" team-b-dev mto-api-gateway-lock-catalog > "$WORK/og-b0.yaml"
[ "$(grep -c '^kind: AuthorizationPolicy$' "$WORK/og-a0.yaml")" -gt 5 ] && [ "$(grep -c '^kind: AuthorizationPolicy$' "$WORK/og-b0.yaml")" -gt 5 ] \
  || bl_msg="$bl_msg oldGateways: setup: the renders to compare have too few policies;"
same <(og_base "$WORK/bl-og.yaml" team-a-dev mto-api-gateway-lock-orders) "$WORK/og-a0.yaml" \
  || bl_msg="$bl_msg oldGateways: team-a's render changed beyond the old gateways of team-a-dev/orders;"
same <(og_base "$WORK/bl-og-b.yaml" team-b-dev mto-api-gateway-lock-catalog) "$WORK/og-b0.yaml" \
  || bl_msg="$bl_msg oldGateways: team-b's render changed beyond the old gateway of team-b-dev/catalog;"
for v in "$CHILD11" "$CHILD12" "$CHILD13" "$CHILD14" "$CHILD15"; do
  pick "$WORK/bootstrap-og.yaml" Template "$v" > "$WORK/child-og-$v.tpl"
  render "$WORK/child-og-$v.tpl" "$ti_a" "$WORK/bl-og-$v.yaml"
  got=$(og_of "$WORK/bl-og-$v.yaml" team-a-dev mto-api-gateway-lock-orders)
  [ "$got" = "$GA,$OA,$OP" ] || bl_msg="$bl_msg oldGateways on $v: the lock of team-a-dev/orders lets [$got] pass;"
done
cat "$WORK/bl-og.yaml" "$WORK/bl-og-b.yaml" > "$WORK/bl-og-crs.yaml"
want_crd=$(count 'select(.apiVersion != null and (.apiVersion | test("^(gateway\.networking\.k8s\.io|security\.istio\.io|networking\.istio\.io|telemetry\.istio\.io)/")))' "$WORK/bl-og-crs.yaml")
{ (cd "$REPO_ROOT" && "$GO" run ./hack/crd-validate -min "$want_crd" "$CRDS" "$WORK/bl-og-crs.yaml") > "$WORK/bl-og-crd.out" 2>&1 && grep -q "^OK $want_crd " "$WORK/bl-og-crd.out"; } \
  || bl_msg="$bl_msg the oldGateways renders fail the CRDs: $(tr '\n' ' ' < "$WORK/bl-og-crd.out" | cut -c1-300 || true);"
TPL="$WORK/child-og.tpl" mut_bl "the old gateways left out" 's/{{ range $op := get $oldGateways $sk | default list }}, {{ $op | quote }}{{ end }}//' "$ti_a" "$WORK/bl-og.yaml"
# The comparison above must catch old gateways on every lock of the tenant.
sed 's|get $oldGateways $sk|get $oldGateways "team-a-dev/orders"|' "$WORK/child-og.tpl" > "$WORK/mut-og.tpl"
render "$WORK/mut-og.tpl" "$ti_a" "$WORK/mut-og.yaml"
! same <(og_base "$WORK/mut-og.yaml" team-a-dev mto-api-gateway-lock-orders) "$WORK/og-a0.yaml" || bl_msg="$bl_msg mutation the old gateways on every lock not caught;"
check backendlock "$([ -z "$bl_msg" ] && echo 0 || echo 1)" "$bl_msg"

# --- 27. reserved (mutation-tested) -------------------------------------------
# Every object the team's Templates and the child render in a tenant namespace
# is guarded by the admission policies: it has the label
# api-gateway.stakater.com/managed=true (no-adoption), its kind is one the
# policies match, and, for a kind reserved-names matches, its name is a
# reserved name, so a team can't create it first.
rs_msg=""
root_ns=$("$YQ" e '.istio.rootNamespace' "$BOOTSTRAP/values.yaml")
na_kinds=$(vap mto-api-gateway-no-adoption '.spec.matchConstraints.resourceRules[0].resources[]')
rn_kinds=$(vap mto-api-gateway-reserved-names '.spec.matchConstraints.resourceRules[0].resources[]')
reserved_violations() { # reserved_violations <file...> -> one line per object a policy does not guard
  per_doc "select(.kind != null and .metadata.namespace != \"$NS\" and .metadata.namespace != \"$root_ns\") | .kind + \" \" + .metadata.namespace + \"/\" + .metadata.name + \" \" + (.metadata.labels[\"api-gateway.stakater.com/managed\"] // \"-\")" "$@" \
    | while read -r kind obj managed; do
        k=$(printf '%s' "$kind" | tr '[:upper:]' '[:lower:]')
        if [ "${#k}" -gt 1 ] && [ "${k%y}" != "$k" ] && ! grep -q '[aeiou]' <<< "${k: -2:1}"; then plural="${k%y}ies"; else plural="${k}s"; fi
        name="${obj#*/}"
        [ "$managed" = "true" ] || echo "$kind $obj has no label api-gateway.stakater.com/managed=true"
        grep -qx "$plural" <<< "$na_kinds" || echo "$kind $obj: the admission policies do not match $plural"
        if grep -qx "$plural" <<< "$rn_kinds"; then
          case "$kind" in ConfigMap|HTTPRoute|AuthorizationPolicy|ServiceEntry|DestinationRule) api_name='^api\.[a-z0-9-]+(\.external)?$' ;; *) api_name='^$' ;; esac
          grep -Eq "^mto-api-|$api_name" <<< "$name" || echo "$kind $obj: the name is not reserved"
        fi
      done
}
rendered="$WORK/team.yaml $WORK/team-certs.yaml $WORK/api.yaml $WORK/child.yaml"
# shellcheck disable=SC2086 # the list of files splits on spaces
n_rs=$(count "select(.kind != null and .metadata.namespace != \"$NS\" and .metadata.namespace != \"$root_ns\")" $rendered)
[ "$n_rs" -gt 0 ] || rs_msg="$rs_msg no object rendered in a tenant namespace;"
[ -n "$na_kinds" ] && [ -n "$rn_kinds" ] || rs_msg="$rs_msg the admission kinds are empty;"
# shellcheck disable=SC2086
v=$(reserved_violations $rendered | awk 'NR <= 5' | csv)
[ -z "$v" ] || rs_msg="$rs_msg $v;"
# Mutations: a route with a team-style name; an object without the label.
"$YQ" e '(select(.kind == "HTTPRoute") | .metadata.name) |= sub("^api\\.", "")' "$WORK/api.yaml" > "$WORK/mut-rs-name.yaml"
[ -n "$(reserved_violations "$WORK/mut-rs-name.yaml")" ] || rs_msg="$rs_msg a route named without api. passes (mutation not caught);"
"$YQ" e 'del(select(.kind == "Gateway") | .metadata.labels["api-gateway.stakater.com/managed"])' "$WORK/team.yaml" > "$WORK/mut-rs-label.yaml"
[ -n "$(reserved_violations "$WORK/mut-rs-label.yaml")" ] || rs_msg="$rs_msg a Gateway without the label passes (mutation not caught);"
check reserved "$([ -z "$rs_msg" ] && echo 0 || echo 1)" "$rs_msg (objects=$n_rs)"

# --- 28. alerts (the waypoint alert, ADR-0007) --------------------------------
# Off by default. On: one PrometheusRule, for the Deployment of the waypoint
# Gateway the child renders. Without the API: refused. Its logic runs in
# promtool (hack/render-fixtures/waypoint-alert-test.yaml) when installed.
al_msg=""
PROMRULE="monitoring.coreos.com/v1/PrometheusRule"
[ "$(count 'select(.kind == "PrometheusRule")' "$WORK/bootstrap.yaml")" = 0 ] || al_msg="$al_msg a PrometheusRule by default;"
bootstrap "$WORK/bootstrap-alert.yaml" --api-versions "$VAP" --api-versions "$PROMRULE" --set monitoring.waypointAlert.enabled=true --set monitoring.waypointAlert.labels.role=alerts
got=$(per_doc 'select(.kind == "PrometheusRule") | .metadata.namespace + "/" + .metadata.name + " " + .metadata.labels.role + " " + (.spec.groups[0].rules[0] | .alert + " " + .for + " " + .labels.severity)' "$WORK/bootstrap-alert.yaml" | csv)
[ "$got" = "$NS/mto-api-gateway-waypoints alerts MtoApiGatewayWaypointDown 5m warning" ] || al_msg="$al_msg rule [$got];"
wp=$(per_doc 'select(.kind == "Gateway" and .spec.gatewayClassName == "istio-waypoint") | .metadata.name' "$WORK/child.yaml" | LC_ALL=C sort -u | csv)
expr=$("$YQ" e 'select(.kind == "PrometheusRule") | .spec.groups[0].rules[0].expr' "$WORK/bootstrap-alert.yaml")
[ -n "$wp" ] && [ "$wp" = "$(printf '%s' "$expr" | sed -n 's/.*deployment="\([^"]*\)".*/\1/p')" ] || al_msg="$al_msg the rule watches [$expr], the waypoints are [$wp];"
if "$HELM" template "$RELEASE" "$BOOTSTRAP" -n "$NS" -f "$VALUES" --api-versions "$PODMON" --api-versions "$VAP" --set monitoring.waypointAlert.enabled=true > /dev/null 2> "$WORK/alert.err"; then
  al_msg="$al_msg renders without the PrometheusRule API;"
elif ! grep -q "has no PrometheusRule API" "$WORK/alert.err"; then
  al_msg="$al_msg without the API it fails for another reason: $(first "$WORK/alert.err");"
fi
if command -v promtool > /dev/null; then
  "$YQ" e 'select(.kind == "PrometheusRule") | .spec' "$WORK/bootstrap-alert.yaml" > "$WORK/rules.yaml"
  cp "$FIXTURES/waypoint-alert-test.yaml" "$WORK/"
  (cd "$WORK" && promtool test rules waypoint-alert-test.yaml) > "$WORK/promtool.out" 2>&1 || al_msg="$al_msg promtool: $(grep -m1 -A3 FAILED "$WORK/promtool.out" | tr '\n' ' ' || true);"
else
  echo "note alerts: promtool is not installed, so the alert's logic did not run"
fi
check alerts "$([ -z "$al_msg" ] && echo 0 || echo 1)" "$al_msg"

# --- 29. versions (story G.28, ADR-0015) --------------------------------------

# Every fixture tenant is on 1.0.0. A version's templates never change once
# shipped: each tenant object in golden-1.0.0.yaml (frozen; make golden does
# not touch it) must render the same. Then team-b moves to 1.1.0: only its
# objects change, and only by the label api-gateway.stakater.com/version (and
# its status lists the allowed versions). Then the platform narrows
# versions.allowed to 1.1.0: team-a stays on 1.0.0 and keeps its gateway,
# with a notice. And gateway.meshRevision puts istio.io/rev on one tenant's
# Gateway.
ver_msg=""
VLABEL='api-gateway.stakater.com/version'
sorted_docs "$WORK/team.yaml" "$WORK/team-certs.yaml" "$WORK/api.yaml" "$WORK/child.yaml" "$WORK/child-routes.yaml" > "$WORK/tenants-1.0.0.yaml"
# The status of a request on a version this release does not ship is no 1.0.0
# render: it lists the shipped versions, which the next release changes.
"$YQ" e 'select((.data.reason // "") | test("is not one this release ships") | not)' "$WORK/tenants-1.0.0.yaml" > "$WORK/tenants-1.0.0-frozen.yaml"
# FREEZE_1_0_0=1 makes the frozen golden, or adds the objects of a new fixture
# to it; it refuses when a frozen object changed.
if [ -n "${FREEZE_1_0_0:-}" ] && [ ! -f "$FIXTURES/golden-1.0.0.yaml" ]; then
  cp "$WORK/tenants-1.0.0-frozen.yaml" "$FIXTURES/golden-1.0.0.yaml"
  echo "note froze $FIXTURES/golden-1.0.0.yaml"
fi
if [ ! -f "$FIXTURES/golden-1.0.0.yaml" ]; then
  ver_msg="$ver_msg no frozen golden-1.0.0.yaml;"
else
  # Each frozen object, by kind/namespace/name, must be in today's render as it is.
  key='[.kind, .metadata.namespace // "", .metadata.name] | join("/")'
  "$YQ" e -o=json -I=0 "select(. != null) | {\"k\": ($key), \"v\": .}" "$FIXTURES/golden-1.0.0.yaml" | LC_ALL=C sort > "$WORK/frozen.jsonl"
  "$YQ" e -o=json -I=0 "select(. != null) | {\"k\": ($key), \"v\": .}" "$WORK/tenants-1.0.0-frozen.yaml" | LC_ALL=C sort > "$WORK/now.jsonl"
  changed=$(LC_ALL=C comm -23 "$WORK/frozen.jsonl" "$WORK/now.jsonl" | sed -n 's/^{"k":"\([^"]*\)".*/\1/p' | head -5 | csv || true)
  [ -z "$changed" ] || ver_msg="$ver_msg 1.0.0 objects changed: [$changed];"
  keys_of() { sed -n 's/^{"k":"\([^"]*\)".*/\1/p' "$1" | LC_ALL=C sort -u; }
  added=$(LC_ALL=C comm -13 <(keys_of "$WORK/frozen.jsonl") <(keys_of "$WORK/now.jsonl") | head -5 | csv || true)
  if [ -n "${FREEZE_1_0_0:-}" ] && [ -z "$changed" ] && [ -n "$added" ]; then
    cp "$WORK/tenants-1.0.0-frozen.yaml" "$FIXTURES/golden-1.0.0.yaml"
    echo "note added to $FIXTURES/golden-1.0.0.yaml: $added"
    cp "$WORK/now.jsonl" "$WORK/frozen.jsonl"; added=""
  fi
  [ -z "$added" ] || ver_msg="$ver_msg new objects on 1.0.0 (FREEZE_1_0_0=1 adds them): [$added];"
  # The same objects, each once: an object rendered twice is a change too.
  cmp -s "$WORK/frozen.jsonl" "$WORK/now.jsonl" || [ -n "$changed$added" ] || ver_msg="$ver_msg the 1.0.0 objects differ from the frozen golden (an object rendered twice);"
  [ "$(grep -c . "$WORK/frozen.jsonl")" -gt 20 ] || ver_msg="$ver_msg the frozen golden has too few objects;"
fi
[ "$(grep -c "$VLABEL" "$WORK/tenants-1.0.0.yaml" || true)" = 0 ] || ver_msg="$ver_msg a 1.0.0 object carries $VLABEL;"
# team-b on 1.1.0.
"$YQ" e '(.parameters.templateInstances[] | select(.metadata.namespace == "team-b-dev" and .metadata.name == "api-gateway") | .spec.parameters[] | select(.name == "version") | .value) = "1.1.0"' "$PARAMS" > "$WORK/params-v11.yaml"
render "$WORK/parent.yaml.tpl" "$WORK/parent.yaml.ti" "$WORK/parent-v11.yaml" -resolved "$WORK/params-v11.yaml"
got=$(per_doc 'select(.kind == "TemplateInstance") | .metadata.name + "=" + .spec.templateRef.name' "$WORK/parent-v11.yaml" | csv)
[ "$got" = "api-gateway-policy-1234=$CHILD,api-gateway-policy-team-a=$CHILD,api-gateway-policy-team-b=$CHILD11,api-gateway-policy-team=$CHILD" ] || ver_msg="$ver_msg children [$got];"
got=$("$YQ" e 'select(.kind == "ConfigMap" and .metadata.name == "mto-api-gateway-versions") | .data | to_entries | map(.key + "=" + .value) | join(",")' "$WORK/parent-v11.yaml")
[ "$got" = "1234=1.0.0,team=1.0.0,team-a=1.0.0,team-b=1.1.0" ] || ver_msg="$ver_msg mto-api-gateway-versions [$got];"
# Every tenant object again, with team-b on 1.1.0, then with every tenant on
# 1.1.0. Only the moved tenants' renders change; each object in a changed
# render carries the label 1.1.0, and its status the version 1.1.0 and the
# allowed versions. Without these, every object is as on 1.0.0.
moved_renders() { # moved_renders <dir> <label>: the renders in <dir> that differ from 1.0.0's
  local f rel n v
  for f in "$1"/{team,team-certs,api,child,child-routes}/*.yaml; do
    rel=${f#"$1/"}
    same "$f" "$WORK/$rel" && continue
    echo "$rel"
    n=$(count 'select(.metadata.labels["api-gateway.stakater.com/managed"] == "true")' "$f"); v=$(count "select(.metadata.labels[\"$VLABEL\"] == \"1.1.0\")" "$f")
    [ "$n" -gt 0 ] && [ "$n" = "$v" ] || echo "! $2: $rel: $v of $n objects carry $VLABEL=1.1.0"
  done
}
moved_as_before() { # moved_as_before <dir> <label>: without the version, the objects are 1.0.0's
  local got
  local -a docs
  docs=("$1"/{team,team-certs,api,child,child-routes}.yaml)
  got=$(per_doc "select(.kind == \"ConfigMap\" and .metadata.labels[\"$VLABEL\"] == \"1.1.0\" and .data.version) | .data.version" "${docs[@]}" | sort -u | csv)
  [ "$got" = "1.1.0" ] || echo "! $2: the moved statuses name the versions [$got]"
  "$YQ" e "del(.metadata.labels[\"$VLABEL\"]) | del(.data.versionsAllowed) | (select(.kind == \"ConfigMap\" and .data.version == \"1.1.0\") | .data.version) = \"1.0.0\"" "${docs[@]}" > "$1/strip.yaml"
  sorted_docs "$1/strip.yaml" > "$1/sorted.yaml"
  same "$1/sorted.yaml" "$WORK/tenants-1.0.0.yaml" || echo "! $2: the objects differ from 1.0.0 by more than the version: $(diff "$WORK/tenants-1.0.0.yaml" "$1/sorted.yaml" | grep '^[<>]' | head -2 | tr '\n' ' ' || true)"
}
render "$WORK/parent-certs.yaml.tpl" "$WORK/parent-certs.yaml.ti" "$WORK/parent-certs-v11.yaml" -resolved "$WORK/params-v11.yaml"
render_tenants "$WORK/v11" "$WORK/params-v11.yaml" "$WORK/parent-v11.yaml" "$WORK/parent-certs-v11.yaml"
moved=$(moved_renders "$WORK/v11" team-b); moved="$moved
$(moved_as_before "$WORK/v11" team-b)"
for rel in $(printf '%s\n' "$moved" | grep -v '^!' || true); do
  case "$rel" in */team-b-dev.*|*/api-gateway-policy-team-b.yaml) ;; *) ver_msg="$ver_msg $rel changed when team-b moved;" ;; esac
done
# Every team-b render that has an object moves.
nb=0
for f in "$WORK"/{team,team-certs}/team-b-dev.api-gateway.yaml "$WORK"/api/team-b-dev.*.yaml "$WORK"/{child,child-routes}/api-gateway-policy-team-b.yaml; do
  [ "$(count 'select(. != null)' "$f")" -gt 0 ] || continue
  nb=$((nb + 1)); want=${f#"$WORK/"}
  printf '%s\n' "$moved" | grep -qxF "$want" || ver_msg="$ver_msg $want did not move to 1.1.0;"
done
[ "$nb" -ge 8 ] || ver_msg="$ver_msg only $nb team-b renders;"
got=$(per_doc 'select(.kind == "ConfigMap" and .data.versionsAllowed) | .metadata.namespace + "=" + .data.versionsAllowed' "$WORK"/v11/{team,team-certs,api,child,child-routes}.yaml | sort -u | csv)
[ "$got" = "team-b-dev=1.0.0,1.1.0,1.2.0,1.3.0,1.4.0,1.5.0" ] || ver_msg="$ver_msg the statuses that list the allowed versions [$got];"
# Every tenant on 1.1.0: every object carries the label, but the statuses of
# the two requests that name no tenant's gateway; and so do the kinds the
# fixture renders only for some tenants (certificates, Routes, Telemetry).
"$YQ" e '(.parameters.templateInstances[] | select(.spec.templateRef.name == "api-gateway") | .spec.parameters[] | select(.name == "version" and .value == "1.0.0") | .value) = "1.1.0"' "$PARAMS" > "$WORK/params-all11.yaml"
render "$WORK/parent.yaml.tpl" "$WORK/parent.yaml.ti" "$WORK/parent-all11.yaml" -resolved "$WORK/params-all11.yaml"
render "$WORK/parent-certs.yaml.tpl" "$WORK/parent-certs.yaml.ti" "$WORK/parent-certs-all11.yaml" -resolved "$WORK/params-all11.yaml"
render_tenants "$WORK/all11" "$WORK/params-all11.yaml" "$WORK/parent-all11.yaml" "$WORK/parent-certs-all11.yaml"
OBJECTS="$WORK/objects.yaml"
moved="$moved
$(moved_renders "$WORK/all11" all) 
$(moved_as_before "$WORK/all11" all)"
got=$(per_doc "select(.metadata.labels[\"$VLABEL\"] != \"1.1.0\") | .kind + \"/\" + .metadata.namespace + \"/\" + .metadata.name" "$WORK"/all11/{team,team-certs,api,child,child-routes}.yaml | sort -u | csv)
[ "$got" = "ConfigMap/idle-dev/api.nogw,ConfigMap/n1234/mto-api-gateway-status.c" ] || ver_msg="$ver_msg every tenant on 1.1.0: objects without $VLABEL=1.1.0 [$got];"
got=$(per_doc "select(.metadata.labels[\"$VLABEL\"] == \"1.1.0\") | .kind" "$WORK"/all11/{team,team-certs,api,child,child-routes}.yaml | sort -u | csv)
for k in Certificate Gateway HTTPRoute Route Telemetry; do
  case ",$got," in *",$k,"*) ;; *) ver_msg="$ver_msg every tenant on 1.1.0: no $k carries the label (kinds [$got]);" ;; esac
done
bad=$(printf '%s\n' "$moved" | sed -n 's/^! //p' | head -3 | paste -sd';' - || true)
[ -z "$bad" ] || ver_msg="$ver_msg $bad;"
# The platform allows only 1.1.0: team-a (on 1.0.0) keeps its gateway, with a notice.
bootstrap "$WORK/bootstrap-narrow.yaml" --api-versions "$VAP" --set-json 'versions.allowed=["1.1.0"]'
render_parent "$WORK/bootstrap-narrow.yaml" "$WORK/parent-narrow.yaml"
got=$(per_doc 'select(.kind == "TemplateInstance") | .metadata.name + "=" + .spec.templateRef.name' "$WORK/parent-narrow.yaml" | csv)
[ "$got" = "api-gateway-policy-1234=$CHILD,api-gateway-policy-team-a=$CHILD,api-gateway-policy-team-b=$CHILD,api-gateway-policy-team=$CHILD" ] || ver_msg="$ver_msg narrowed: children [$got];"
got=$("$YQ" e 'select(.kind == "ConfigMap" and .metadata.name == "mto-api-gateway-versions") | .data["team-a"]' "$WORK/parent-narrow.yaml")
[ "$got" = "1.0.0 (no longer allowed: move to one of 1.1.0)" ] || ver_msg="$ver_msg narrowed: team-a's version [$got];"
pick "$WORK/parent-narrow.yaml" Template api-gateway > "$WORK/team-narrow.tpl"
render "$WORK/team-narrow.tpl" "$WORK/team/team-a-test.edge.ti" "$WORK/team-a-narrow.yaml"
got=$(per_doc 'select(.kind == "Gateway" or (.kind == "ConfigMap" and .data.status)) | .kind + " " + (.data.status // "") + " " + (.data.notice // "")' "$WORK/team-a-narrow.yaml" | csv)
[ "$got" = "ConfigMap ok version 1.0.0 is no longer allowed by the platform: move to one of 1.1.0,Gateway  " ] || ver_msg="$ver_msg narrowed: team-a renders [$got];"
# team-b on 1.1.0 under the narrowed list: its status lists the allowed
# versions (1.1.0), not the shipped ones, and has no notice.
render "$WORK/parent-narrow.yaml.tpl" "$WORK/parent-narrow.yaml.ti" "$WORK/parent-narrow-v11.yaml" -resolved "$WORK/params-v11.yaml"
pick "$WORK/parent-narrow-v11.yaml" Template api-gateway > "$WORK/team-narrow-v11.tpl"
render "$WORK/team-narrow-v11.tpl" "$WORK/v11/team/team-b-dev.api-gateway.ti" "$WORK/team-b-narrow-v11.yaml"
got=$(per_doc 'select(.kind == "ConfigMap" and .data.status) | .data.status + " " + (.data.versionsAllowed // "") + " " + (.data.notice // "none")' "$WORK/team-b-narrow-v11.yaml" | csv)
[ "$got" = "ok 1.1.0 none" ] || ver_msg="$ver_msg narrowed: team-b on 1.1.0 renders [$got];"
pinned=$("$YQ" e 'select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "mto-api-gateway-requests") | .spec.validations[].expression' "$WORK/bootstrap-narrow.yaml" | grep -c '\["1.1.0"\]' || true)
[ "$pinned" -ge 1 ] || ver_msg="$ver_msg narrowed: admission does not pin [\"1.1.0\"];"
# A default mesh revision, and one tenant on another.
bootstrap "$WORK/bootstrap-rev.yaml" --api-versions "$VAP" --set gateway.meshRevision.default=stable --set gateway.meshRevision.tenants.team-b=canary
render_parent "$WORK/bootstrap-rev.yaml" "$WORK/parent-rev.yaml"
pick "$WORK/parent-rev.yaml" Template api-gateway > "$WORK/team-rev.tpl"
got=$(for r in team-b-dev.api-gateway team-a-test.edge; do render "$WORK/team-rev.tpl" "$WORK/team/$r.ti" "$WORK/rev-$r.yaml"; "$YQ" e 'select(.kind == "Gateway") | .metadata.namespace + "=" + (.metadata.labels["istio.io/rev"] // "none")' "$WORK/rev-$r.yaml"; done | csv)
[ "$got" = "team-b-dev=canary,team-a-test=stable" ] || ver_msg="$ver_msg mesh revisions [$got];"
# Without versions.allowed every shipped version is allowed; a narrowed list keeps every child Template.
[ "$(count 'select(.kind == "Template" and (.metadata.name | test("^api-gateway-policy-v")))' "$WORK/bootstrap-narrow.yaml")" = 6 ] || ver_msg="$ver_msg a narrowed list drops a child Template;"
# Mutations: a version gate that also opens on 1.0.0 must change team-a's
# child; an owner election on the allowed list (not the shipped one) must drop
# team-a's child when the list is narrowed.
sed 's/semverCompare ">=1.1.0"/semverCompare ">=1.0.0"/' "$WORK/child.tpl" > "$WORK/mut-ver-gate.tpl"
if cmp -s "$WORK/mut-ver-gate.tpl" "$WORK/child.tpl"; then ver_msg="$ver_msg mutation gate: the pattern no longer matches;"
else
  pick "$WORK/parent.yaml" TemplateInstance api-gateway-policy-team-a > "$WORK/mut-ver-gate.ti"
  render "$WORK/mut-ver-gate.tpl" "$WORK/mut-ver-gate.ti" "$WORK/mut-ver-gate.yaml"
  ! same "$WORK/mut-ver-gate.yaml" "$WORK/child/api-gateway-policy-team-a.yaml" || ver_msg="$ver_msg a gate that labels 1.0.0 passes (mutation not caught);"
fi
pick "$WORK/bootstrap-narrow.yaml" Template "$RELEASE-parent" | sed 's/(has $r.version $.parameters.versionsShipped)/(has $r.version $.parameters.versionsAllowed)/' > "$WORK/mut-ver-owner.yaml.tpl"
if cmp -s "$WORK/mut-ver-owner.yaml.tpl" "$WORK/parent-narrow.yaml.tpl"; then ver_msg="$ver_msg mutation owner: the pattern no longer matches;"
else
  render "$WORK/mut-ver-owner.yaml.tpl" "$WORK/parent-narrow.yaml.ti" "$WORK/mut-ver-owner.yaml" -resolved "$PARAMS"
  [ "$(count 'select(.kind == "TemplateInstance" and .metadata.name == "api-gateway-policy-team-a")' "$WORK/mut-ver-owner.yaml")" = 0 ] || ver_msg="$ver_msg an owner election on the allowed list passes (mutation not caught);"
fi
check versions "$([ -z "$ver_msg" ] && echo 0 || echo 1)" "$ver_msg"

# --- 30. preflight (design §9, ADR-0015, AC-OPS-7) -----------------------------

# The live preflight is a Helm hook (an Argo CD PreSync hook) with read-only
# rights; it checks the versions this install allows. The chart uses no
# lookup, and no Template carries a hook (Template Operator runs none).
pf_msg=""
got=$(per_doc 'select(.metadata.name == "mto-api-gateway-preflight") | .kind + " " + .metadata.annotations["helm.sh/hook"] + " " + .metadata.annotations["helm.sh/hook-weight"] + " " + .metadata.annotations["helm.sh/hook-delete-policy"]' "$WORK/bootstrap.yaml" | csv)
want="ClusterRole pre-install,pre-upgrade,pre-rollback -10 before-hook-creation,hook-succeeded,ClusterRoleBinding pre-install,pre-upgrade,pre-rollback -10 before-hook-creation,hook-succeeded,Job pre-install,pre-upgrade,pre-rollback 0 before-hook-creation,hook-succeeded,ServiceAccount pre-install,pre-upgrade,pre-rollback -10 before-hook-creation,hook-succeeded"
[ "$got" = "$want" ] || pf_msg="$pf_msg hooks [$got];"
allowed_env() { "$YQ" e 'select(.kind == "Job" and .metadata.name == "mto-api-gateway-preflight") | .spec.template.spec.containers[0].env[] | select(.name == "ALLOWED") | .value' "$1"; }
[ "$(allowed_env "$WORK/bootstrap.yaml")" = "1.0.0 1.1.0 1.2.0 1.3.0 1.4.0 1.5.0" ] || pf_msg="$pf_msg default ALLOWED [$(allowed_env "$WORK/bootstrap.yaml")];"
[ "$(allowed_env "$WORK/bootstrap-narrow.yaml")" = "1.1.0" ] || pf_msg="$pf_msg narrowed ALLOWED [$(allowed_env "$WORK/bootstrap-narrow.yaml")];"
bootstrap "$WORK/bootstrap-nopf.yaml" --api-versions "$VAP" --set preflight.enabled=false
[ "$(count 'select(.metadata.name == "mto-api-gateway-preflight")' "$WORK/bootstrap-nopf.yaml")" = 0 ] || pf_msg="$pf_msg renders with preflight.enabled=false;"
[ "$(count 'select(.kind == "Template" and .metadata.annotations["helm.sh/hook"])' "$WORK/bootstrap.yaml")" = 0 ] || pf_msg="$pf_msg a Template carries a Helm hook;"
if grep -rnE '(^|[^[:alnum:]_])lookup[[:space:]]+["$(.`]' "$BOOTSTRAP/templates" "$BOOTSTRAP/files" > "$WORK/lookup.out"; then
  pf_msg="$pf_msg the chart uses lookup: $(head -1 "$WORK/lookup.out");"
fi
# The query: run as kubectl runs it (hack/gotpl) on crafted requests, it keeps
# each gateway request of this release that is not being deleted, one per line.
job_env() { "$YQ" e "select(.kind == \"Job\" and .metadata.name == \"mto-api-gateway-preflight\") | .spec.template.spec.containers[0].env[] | select(.name == \"$2\") | .value" "$1"; }
(cd "$REPO_ROOT" && "$GO" build -o "$WORK/gotpl" ./hack/gotpl) || pf_msg="$pf_msg hack/gotpl does not build;"
ti() { # ti <namespace> <name> <templateRef name> <templateRef namespace> <version or -> [deleting]
  local params='[]'; [ "$5" = - ] || params="[{\"name\":\"version\",\"value\":\"$5\"}]"
  printf '{"metadata":{"namespace":"%s","name":"%s"%s},"spec":{"templateRef":{"name":"%s","namespace":"%s"},"parameters":%s}}' \
    "$1" "$2" "$([ -z "${6:-}" ] || echo ',"deletionTimestamp":"2026-12-05T10:00:00Z"')" "$3" "$4" "$params"
}
printf '{"kind":"List","items":[%s,%s,%s,%s,%s,%s]}' \
  "$(ti team-a-dev api-gateway api-gateway "$NS" 1.0.0)" "$(ti team-c-dev api-gateway api-gateway "$NS" 1.1.0)" \
  "$(ti team-d-dev api-gateway api-gateway "$NS" 0.9.0 deleting)" "$(ti team-e-dev other api-gateway elsewhere 0.1.0)" \
  "$(ti team-f-dev db 'db|x' "$NS" 9.9.9)" "$(ti team-g-dev second api-gateway "$NS" -)" > "$WORK/pf-list.json"
QUERY_JOB=$(job_env "$WORK/bootstrap.yaml" QUERY)
"$WORK/gotpl" -template "$QUERY_JOB" < "$WORK/pf-list.json" > "$WORK/pf-rows.txt" 2>&1 || pf_msg="$pf_msg the query does not run: $(head -1 "$WORK/pf-rows.txt");"
got=$(csv < "$WORK/pf-rows.txt")
[ "$got" = "team-a-dev|api-gateway|1.0.0,team-c-dev|api-gateway|1.1.0,team-g-dev|second|" ] || pf_msg="$pf_msg the query keeps [$got];"
# The script itself, with the Job's env, against a stub kubectl that answers
# only the calls the script must make: it names the tenant of each request on
# a version the install does not allow, passes when every version is allowed,
# and fails when kubectl fails.
"$YQ" e 'select(.kind == "Job" and .metadata.name == "mto-api-gateway-preflight") | .spec.template.spec.containers[0].args[0]' "$WORK/bootstrap.yaml" > "$WORK/preflight.sh"
mkdir -p "$WORK/stub"
cat > "$WORK/stub/kubectl" <<'STUB'
#!/bin/sh
case "$*" in
  "get templateinstances.templates.v2.stakater.com -A -o go-template=$STUB_QUERY")
    [ -z "${STUB_FAIL:-}" ] || exit 1
    cat "$STUB_ROWS" ;;
  "get namespace team-a-dev -o jsonpath={.metadata.labels.stakater\.com/tenant}") echo team-a ;;
  "get namespace team-g-dev -o jsonpath={.metadata.labels.stakater\.com/tenant}") ;;
  *) echo "stub: unexpected kubectl $*" >&2; exit 3 ;;
esac
STUB
chmod +x "$WORK/stub/kubectl"
pf_run() { # pf_run <render> [fail]
  env -i PATH="$WORK/stub:/usr/bin:/bin" ALLOWED="$(job_env "$1" ALLOWED)" QUERY="$(job_env "$1" QUERY)" TENANT_LABEL="$(job_env "$1" TENANT_LABEL)" \
    STUB_QUERY="$QUERY_JOB" STUB_ROWS="$WORK/pf-rows.txt" STUB_FAIL="${2:-}" sh "$WORK/preflight.sh" 2>&1
}
out=$(pf_run "$WORK/bootstrap-narrow.yaml") && rc=0 || rc=$?
got=$(printf '%s\n' "$out" | grep '^tenant ' | csv || true)
[ "$rc" = 1 ] && [ "$got" = "tenant team-a: the gateway request team-a-dev/api-gateway names version 1.0.0,tenant (none): the gateway request team-g-dev/second names version (none)" ] \
  || pf_msg="$pf_msg the script with only 1.1.0 allowed gave exit $rc: [$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-240 || true)];"
printf '%s\n' 'team-a-dev|api-gateway|1.0.0' 'team-c-dev|api-gateway|1.1.0' > "$WORK/pf-rows-ok.txt"
out=$(env -i PATH="$WORK/stub:/usr/bin:/bin" ALLOWED="$(job_env "$WORK/bootstrap.yaml" ALLOWED)" QUERY="$QUERY_JOB" TENANT_LABEL="$(job_env "$WORK/bootstrap.yaml" TENANT_LABEL)" \
  STUB_QUERY="$QUERY_JOB" STUB_ROWS="$WORK/pf-rows-ok.txt" sh "$WORK/preflight.sh" 2>&1) && rc=0 || rc=$?
[ "$rc" = 0 ] || pf_msg="$pf_msg the script with every version allowed gave exit $rc: [$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200 || true)];"
# No gateway request at all (a first install): it passes.
: > "$WORK/pf-rows-none.txt"
out=$(env -i PATH="$WORK/stub:/usr/bin:/bin" ALLOWED="$(job_env "$WORK/bootstrap.yaml" ALLOWED)" QUERY="$QUERY_JOB" TENANT_LABEL="$(job_env "$WORK/bootstrap.yaml" TENANT_LABEL)" \
  STUB_QUERY="$QUERY_JOB" STUB_ROWS="$WORK/pf-rows-none.txt" sh "$WORK/preflight.sh" 2>&1) && rc=0 || rc=$?
[ "$rc" = 0 ] && printf '%s\n' "$out" | grep -q '^preflight passed' || pf_msg="$pf_msg the script with no request gave exit $rc: [$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200 || true)];"
out=$(pf_run "$WORK/bootstrap.yaml" fail) && rc=0 || rc=$?
[ "$rc" != 0 ] || pf_msg="$pf_msg the script passes when kubectl fails;"
sc=$("$YQ" e 'select(.kind == "Job" and .metadata.name == "mto-api-gateway-preflight") | .spec.template.spec | (.securityContext.runAsNonRoot | tostring) + " " + (.containers[0].securityContext.readOnlyRootFilesystem | tostring) + " " + (.containers[0].securityContext.allowPrivilegeEscalation | tostring)' "$WORK/bootstrap.yaml")
[ "$sc" = "true true false" ] || pf_msg="$pf_msg security context [$sc];"
check preflight "$([ -z "$pf_msg" ] && echo 0 || echo 1)" "$pf_msg"

# --- 31. entry (story G.18, ADR-0009; mutation-tested) ------------------------

# The platform grants shared-host prefixes and internal hosts
# (entry-values.yaml) and team-b moves to 1.2.0: its gateway gets the listener
# "entry" (no host name, the service CA's certificate) and one reencrypt Route
# per granted prefix and internal host; its APIs may use them. team-a, on
# 1.0.0, renders as before, and the parent says why it gets no Route. Every
# refused grant is listed. And 1.2.0 with no grant renders as 1.1.0 does, but
# the version.
en_msg=""
ROUTEAPI=route.openshift.io/v1/Route
if "$HELM" template "$RELEASE" "$BOOTSTRAP" -n "$NS" --api-versions "$VAP" --api-versions "$PODMON" -f "$VALUES" -f "$FIXTURES/entry-values.yaml" > /dev/null 2> "$WORK/entry-noroute.err"; then
  en_msg="$en_msg the grants render on a cluster with no Route API;"
elif ! grep -qF "but the cluster has no Route API" "$WORK/entry-noroute.err"; then
  en_msg="$en_msg no Route API: another error [$(grep -v '^$' "$WORK/entry-noroute.err" | tail -1 || true)];"
fi
bootstrap "$WORK/bootstrap-entry.yaml" --api-versions "$VAP" --api-versions "$ROUTEAPI" -f "$FIXTURES/entry-values.yaml"
bootstrap "$WORK/bootstrap-entry-certs.yaml" --api-versions "$VAP" --api-versions "$ROUTEAPI" -f "$FIXTURES/entry-values.yaml" --set gateway.tls.certManager.issuerRef.name=platform-ca
ENTRY_TI="$FIXTURES/entry-instances.yaml" "$YQ" e '(.parameters.templateInstances[] | select(.metadata.namespace == "team-b-dev" and .metadata.name == "api-gateway") | .spec.parameters[] | select(.name == "version") | .value) = "1.2.0"
  | .parameters.templateInstances += load(strenv(ENTRY_TI))' "$PARAMS" > "$WORK/params-entry.yaml"
PARAMS="$WORK/params-entry.yaml" render_parent "$WORK/bootstrap-entry.yaml" "$WORK/parent-entry.yaml"
PARAMS="$WORK/params-entry.yaml" render_parent "$WORK/bootstrap-entry-certs.yaml" "$WORK/parent-entry-certs.yaml"
API_LIST="$FIXTURES/entry-api-instances.txt" render_tenants "$WORK/entry" "$WORK/params-entry.yaml" "$WORK/parent-entry.yaml" "$WORK/parent-entry-certs.yaml"
OBJECTS="$WORK/objects.yaml"
E="$WORK/entry"
# The parent: the refused grants, each with its reason, and team-a's version.
en_skip() { K="$1" "$YQ" e "select(.metadata.name == \"$RELEASE-skipped-tenants\") | .data[strenv(K)] // \"\"" "$WORK/parent-entry.yaml"; }
for want in 'team-a.paths|conflict.example.com /c: overlaps the prefix /c/admin of tenant team-b' \
            'team-b.paths|conflict.example.com /c/admin: overlaps the prefix /c of tenant team-a' \
            'team-b.paths|dup.example.com /d: the shared host is listed more than once' \
            'team.paths|dup.example.com /e: the shared host is listed more than once' \
            'team-b.paths|front.example.com "/bad/": not a path prefix' \
            'team-b.paths|x.team-a.apis.example.com /x: the shared host is inside the base domain' \
            'team-b.paths|y.wild.example.org /y: the shared host overlaps the extra host name *.wild.example.org of tenant team-b' \
            'team-b.internalHosts|a.b.apps.cluster.example.com: not one DNS label under the internal domain' \
            'team-b.internalHosts|outside.example.com: not one DNS label under the internal domain' \
            'team-b.internalHosts|shared-x.apps.cluster.example.com: granted to more than one tenant (team, team-b)' \
            'team.internalHosts|shared-x.apps.cluster.example.com: granted to more than one tenant (team, team-b)' \
            'team-b.paths|Bad_Host.example.net /z: the shared host is not a host name' \
            'team-b.paths|both-team-b.apps.cluster.example.com /both: the shared host is also an internal host, granted to team-b' \
            'team-b.internalHosts|both-team-b.apps.cluster.example.com: also a shared host in gateway.sharedHosts' \
            'team-b.internalHosts|xi.apps.cluster.example.com: overlaps the extra host name xi.apps.cluster.example.com of tenant team' \
            'team.hostnames|overlaps the internal host xi.apps.cluster.example.com, granted to team-b' \
            'team-a.paths|xs.example.net /xs: the shared host overlaps the extra host name xs.example.net of tenant team' \
            'team.hostnames|overlaps the shared host xs.example.net' \
            'team-a.paths|root.example.com /: overlaps the prefix /r of tenant team-b' \
            'team-b.paths|root.example.com /r: overlaps the prefix / of tenant team-a' \
            'team-b.paths|front.example.com "/x/../y": not a path prefix' \
            'team-b.paths|long.example.com "/aaaaaaaaaa' \
            'team-b.paths|apis.example.com /q: the shared host is inside the base domain' \
            'team-b.paths|ccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc.ccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc.ccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc.ccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc.example.com /m: the shared host is not a host name' \
            "team-b.paths|bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.example.net /l: the shared host is not a host name" \
            'team-a.paths|same.example.com /s: overlaps the prefix /s of tenant team-b' \
            'team-b.paths|same.example.com /s: overlaps the prefix /s of tenant team-a' \
            'team-b.paths|p.tw.example.net /p: the shared host overlaps the extra host name *.tw.example.net of tenant team' \
            'team.hostnames|overlaps the shared host p.tw.example.net' \
            'team-a.entry|need version 1.2.0 or later of its gateway; it uses 1.0.0'; do
  grep -qF -- "${want#*|}" <<< "$(en_skip "${want%%|*}")" || en_msg="$en_msg $want not listed;"
done
# An internal host with no internalDomain, and one inside the base domain.
bootstrap "$WORK/bootstrap-entry-noidom.yaml" --api-versions "$VAP" --api-versions "$ROUTEAPI" -f "$FIXTURES/entry-values.yaml" --set gateway.internalDomain=
PARAMS="$WORK/params-entry.yaml" render_parent "$WORK/bootstrap-entry-noidom.yaml" "$WORK/parent-entry-noidom.yaml"
got=$(K=team-a.internalHosts "$YQ" e "select(.metadata.name == \"$RELEASE-skipped-tenants\") | .data[strenv(K)] // \"\"" "$WORK/parent-entry-noidom.yaml")
grep -qF 'orders-team-a.apps.cluster.example.com: gateway.internalDomain is not set' <<< "$got" || en_msg="$en_msg no internalDomain: [$got];"
bootstrap "$WORK/bootstrap-entry-base.yaml" --api-versions "$VAP" --api-versions "$ROUTEAPI" -f "$FIXTURES/entry-values.yaml" --set gateway.internalDomain="$BASE" --set-json 'gateway.internalHosts={"team-a":["orders.'"$BASE"'"]}'
PARAMS="$WORK/params-entry.yaml" render_parent "$WORK/bootstrap-entry-base.yaml" "$WORK/parent-entry-base.yaml"
got=$(K=team-a.internalHosts "$YQ" e "select(.metadata.name == \"$RELEASE-skipped-tenants\") | .data[strenv(K)] // \"\"" "$WORK/parent-entry-base.yaml")
grep -qF "orders.$BASE: inside the base domain $BASE" <<< "$got" || en_msg="$en_msg internal host inside the base domain: [$got];"
bootstrap "$WORK/bootstrap-entry-base2.yaml" --api-versions "$VAP" --api-versions "$ROUTEAPI" -f "$FIXTURES/entry-values.yaml" --set gateway.internalDomain="${BASE#*.}" --set-json 'gateway.internalHosts={"team-a":["'"$BASE"'"]}'
PARAMS="$WORK/params-entry.yaml" render_parent "$WORK/bootstrap-entry-base2.yaml" "$WORK/parent-entry-base2.yaml"
got=$(K=team-a.internalHosts "$YQ" e "select(.metadata.name == \"$RELEASE-skipped-tenants\") | .data[strenv(K)] // \"\"" "$WORK/parent-entry-base2.yaml")
grep -qF "$BASE: inside the base domain $BASE" <<< "$got" || en_msg="$en_msg internal host equal to the base domain: [$got];"
for k in team-b.entry team.entry team-b.hostnames; do
  case "$k" in team-b.hostnames) got=$(grep -c 'shared host\|internal host' <<< "$(en_skip "$k")" || true) ;; *) got=$(grep -c . <<< "$(en_skip "$k")" || true) ;; esac
  [ "$got" = 0 ] || en_msg="$en_msg unexpected $k [$(en_skip "$k" | head -1 || true)];"
done
got=$("$YQ" e -o=json -I=0 'select(.kind == "Template" and .metadata.name == "api-gateway") | .spec.parameters[] | select(.name == "sharedPathsOf" or .name == "internalHostsOf") | {(.name): .value}' "$WORK/parent-entry.yaml" | csv)
[ "$got" = '{"sharedPathsOf":{"team-a":{"front.example.com":["/orders","/payments"]},"team-b":{"front.example.com":["/billing","/shop","/orders-v2"],"whole.example.com":["/"]}}},{"internalHostsOf":{"team-a":["orders-team-a.apps.cluster.example.com"],"team-b":["billing-team-b.apps.cluster.example.com"]}}' ] \
  || en_msg="$en_msg the grants the parent passes [$got];"
# Below 1.2.0 the grants change nothing (ADR-0015): team-a, on 1.0.0 and
# then on 1.1.0, renders every object as with no grant: its gateway, its APIs
# (a-inner and a-front refused the same way) and its child. On 1.1.0 the
# parent says why it gets no Route.
"$YQ" e '.gateway.sharedHosts = [] | .gateway.internalHosts = {}' "$FIXTURES/entry-values.yaml" > "$WORK/entry-values-ng.yaml"
bootstrap "$WORK/bootstrap-entry-ng.yaml" --api-versions "$VAP" --api-versions "$ROUTEAPI" -f "$WORK/entry-values-ng.yaml"
bootstrap "$WORK/bootstrap-entry-ng-certs.yaml" --api-versions "$VAP" --api-versions "$ROUTEAPI" -f "$WORK/entry-values-ng.yaml" --set gateway.tls.certManager.issuerRef.name=platform-ca
"$YQ" e '(.parameters.templateInstances[] | select(.spec.templateRef.name == "api-gateway" and (.metadata.namespace | test("^team-a-"))) | .spec.parameters[] | select(.name == "version") | .value) = "1.1.0"' "$WORK/params-entry.yaml" > "$WORK/params-entry11.yaml"
for run in "e10ng|$WORK/params-entry.yaml|-ng" "e11g|$WORK/params-entry11.yaml|" "e11ng|$WORK/params-entry11.yaml|-ng"; do
  IFS='|' read -r d pe b <<< "$run"
  PARAMS="$pe" render_parent "$WORK/bootstrap-entry$b.yaml" "$WORK/parent-$d.yaml"
  PARAMS="$pe" render_parent "$WORK/bootstrap-entry$b-certs.yaml" "$WORK/parent-$d-certs.yaml"
  API_LIST="$FIXTURES/entry-api-instances.txt" render_tenants "$WORK/$d" "$pe" "$WORK/parent-$d.yaml" "$WORK/parent-$d-certs.yaml"
done
OBJECTS="$WORK/objects.yaml"
for pair in "$E|$WORK/e10ng|1.0.0" "$WORK/e11g|$WORK/e11ng|1.1.0"; do
  IFS='|' read -r g ng v <<< "$pair"
  n=0
  for f in "$g"/team/team-a-*.yaml "$g"/team-certs/team-a-*.yaml "$g"/api/team-a-*.yaml "$g"/child/api-gateway-policy-team-a.yaml "$g"/child-routes/api-gateway-policy-team-a.yaml; do
    n=$((n + 1))
    same "$f" "$ng/${f#"$g/"}" || en_msg="$en_msg ${f#"$g/"} changed by the grants on $v;"
  done
  [ "$n" -ge 10 ] || en_msg="$en_msg only $n files of team-a compared on $v;"
done
grep -qF 'need version 1.2.0 or later of its gateway; it uses 1.1.0' <<< "$(K=team-a.entry "$YQ" e "select(.metadata.name == \"$RELEASE-skipped-tenants\") | .data[strenv(K)] // \"\"" "$WORK/parent-e11g.yaml")" \
  || en_msg="$en_msg no team-a.entry line on 1.1.0;"
# A tenant with internal hosts only gets the entry listener too (both-team-b
# is no longer also a shared host, so it is granted).
bootstrap "$WORK/bootstrap-entry-io.yaml" --api-versions "$VAP" --api-versions "$ROUTEAPI" -f "$FIXTURES/entry-values.yaml" --set-json 'gateway.sharedHosts=[]'
PARAMS="$WORK/params-entry.yaml" render_parent "$WORK/bootstrap-entry-io.yaml" "$WORK/parent-entry-io.yaml"
pick "$WORK/parent-entry-io.yaml" Template api-gateway > "$WORK/entry-io-team.tpl"
render "$WORK/entry-io-team.tpl" "$E/team/team-b-dev.api-gateway.ti" "$WORK/entry-io-team-b.yaml"
got=$("$YQ" e 'select(.kind == "Gateway") | .spec.listeners[] | .name + "=" + (.hostname // "")' "$WORK/entry-io-team-b.yaml" | csv)
[ "$got" = "tenant=*.team-b.$BASE,entry=" ] || en_msg="$en_msg internal hosts only: listeners [$got];"
got=$(per_doc 'select(.kind == "Route") | .spec.host + (.spec.path // "")' "$WORK/entry-io-team-b.yaml" | csv)
[ "$got" = billing-team-b.apps.cluster.example.com,both-team-b.apps.cluster.example.com ] || en_msg="$en_msg internal hosts only: Routes [$got];"
grep -qF 'need version 1.2.0 or later of its gateway; it uses 1.0.0' <<< "$(K=team-a.entry "$YQ" e "select(.metadata.name == \"$RELEASE-skipped-tenants\") | .data[strenv(K)] // \"\"" "$WORK/parent-entry-io.yaml")" \
  || en_msg="$en_msg internal hosts only: no team-a.entry line on 1.0.0;"
# team-b's gateway: the entry listener, the annotation, the Routes, the status.
TB="$E/team/team-b-dev.api-gateway.yaml"
got=$("$YQ" e 'select(.kind == "Gateway") | .spec.listeners[] | .name + "=" + (.hostname // "") + "=" + .tls.certificateRefs[0].name' "$TB" | csv)
[ "$got" = "tenant=*.team-b.$BASE=mto-api-gateway-tls,entry==mto-api-gateway-entry-tls" ] || en_msg="$en_msg team-b listeners [$got];"
got=$("$YQ" e 'select(.kind == "Gateway") | .spec.infrastructure.annotations["service.beta.openshift.io/serving-cert-secret-name"]' "$TB")
[ "$got" = mto-api-gateway-entry-tls ] || en_msg="$en_msg the service CA annotation [$got];"
entry_routes() { per_doc 'select(.kind == "Route") | (.metadata.labels["api-gateway.stakater.com/managed"] // "-") + "|" + (.metadata.labels["stakater.com/tenant"] // "-") + "|" + .spec.host + "|" + (.spec.path // "") + "|" + .spec.tls.termination + "|" + .spec.tls.insecureEdgeTerminationPolicy + "|" + .spec.to.kind + "/" + .spec.to.name + "|" + (.spec.port.targetPort | tostring) + "|" + .spec.wildcardPolicy + "|" + .metadata.labels["api-gateway.stakater.com/version"] + "|" + (.metadata.name | test("^mto-api-entry-[0-9a-f]{10}$") | tostring) + "|" + ((.spec.tls | keys | sort | join(",")))' "$1" | csv; }
want_routes="true|team-b|billing-team-b.apps.cluster.example.com||reencrypt|None|Service/mto-api-gateway-istio|443|None|1.2.0|true|insecureEdgeTerminationPolicy,termination,true|team-b|front.example.com|/billing|reencrypt|None|Service/mto-api-gateway-istio|443|None|1.2.0|true|insecureEdgeTerminationPolicy,termination,true|team-b|front.example.com|/orders-v2|reencrypt|None|Service/mto-api-gateway-istio|443|None|1.2.0|true|insecureEdgeTerminationPolicy,termination,true|team-b|front.example.com|/shop|reencrypt|None|Service/mto-api-gateway-istio|443|None|1.2.0|true|insecureEdgeTerminationPolicy,termination,true|team-b|whole.example.com|/|reencrypt|None|Service/mto-api-gateway-istio|443|None|1.2.0|true|insecureEdgeTerminationPolicy,termination"
got=$(entry_routes "$TB")
[ "$got" = "$want_routes" ] || en_msg="$en_msg team-b Routes [$got];"
[ "$(per_doc 'select(.kind == "Route") | .metadata.name' "$TB" | sort -u | grep -c .)" = 5 ] || en_msg="$en_msg the Route names are not unique;"
got=$("$YQ" e 'select(.kind == "ConfigMap" and .data.status) | .data.sharedHosts + "|" + .data.internalHosts' "$TB")
[ "$got" = "front.example.com/billing,front.example.com/shop,front.example.com/orders-v2,whole.example.com/|billing-team-b.apps.cluster.example.com" ] || en_msg="$en_msg team-b status [$got];"
got=$(per_doc 'select(.kind == "Certificate") | .metadata.name + "=" + (.spec.dnsNames | join(" ")) + "=" + .spec.secretName' "$E/team-certs/team-b-dev.api-gateway.yaml" | csv)
[ "$got" = "mto-api-gateway-tls=*.team-b.$BASE=mto-api-gateway-tls" ] || en_msg="$en_msg team-b certificates [$got] (one; the entry listener's comes from the service CA);"
bad=$(listener_violations "$E/team.yaml" | csv)
[ -z "$bad" ] || en_msg="$en_msg listener violations [$bad];"
# Every object of the entry renders is one that the admission policies guard
# (check 27): the label, a reserved name, a kind they match.
v=$(reserved_violations "$E/team.yaml" "$E/team-certs.yaml" "$E/api.yaml" "$E/child.yaml" | awk 'NR <= 5' | csv)
[ -z "$v" ] || en_msg="$en_msg $v;"
# No Route and no entry listener for a tenant without a grant, or before 1.2.0.
got=$(per_doc 'select(.kind == "Route" or (.kind == "Gateway" and (.spec.listeners[] | .name == "entry"))) | .metadata.namespace' "$E/team.yaml" | sort -u | csv)
[ "$got" = team-b-dev ] || en_msg="$en_msg Routes or entry listeners in [$got];"
# The API requests: each status as listed, the reasons, the hosts.
while read -r ns name want; do
  case "$ns" in ''|'#'*) continue ;; esac
  case "$want" in ok|refused) ;; *) continue ;; esac
  got=$("$YQ" e "select(.kind == \"ConfigMap\" and .metadata.name == \"api.$name\") | .data.status" "$E/api/$ns.$name.yaml")
  [ "$got" = "$want" ] || en_msg="$en_msg api $ns/$name is [$got], want $want;"
done < "$FIXTURES/entry-api-instances.txt"
en_reason() { "$YQ" e "select(.kind == \"ConfigMap\" and .metadata.name == \"api.$2\") | .data.reason" "$E/api/$1.$2.yaml"; }
for want in "team-b-dev|billadmin|path /orders/x on the shared host front.example.com is not under one of tenant team-b's prefixes there (/billing, /shop, /orders-v2)" \
            "team-b-dev|billingx|path /billingx on the shared host front.example.com is not under one of tenant team-b's prefixes there (/billing, /shop, /orders-v2)" \
            "team-b-dev|wrongih|internalHost \"orders-team-a.apps.cluster.example.com\" is not one of tenant team-b's internal hosts (billing-team-b.apps.cluster.example.com)" \
            "team-b-dev|ihhost|is an internal host of tenant team-b: name it in internalHost" \
            "team-b-dev|dash|host \"-\" means the API answers only on its internal host: set internalHost" \
            "team-b-dev|c1|on host billing-team-b.apps.cluster.example.com overlaps the path /c/d" \
            "team-b-dev|c2|on host billing-team-b.apps.cluster.example.com overlaps the path /c " \
            "team-b-dev|badprefix|host \"conflict.example.com\" is not one of tenant team-b's host names" \
            "team-b-dev|badslash|path /bad/x on the shared host front.example.com is not under one of tenant team-b's prefixes there (/billing, /shop, /orders-v2)" \
            "team-a-dev|a-inner|the parameter internalHost is not supported by this release of the API gateway" \
            "team-a-dev|a-front|host \"front.example.com\" is not one of tenant team-a's host names (*.team-a.$BASE, api.team-a.example.org)"; do
  IFS='|' read -r ns name text <<< "$want"
  grep -qF -- "$text" <<< "$(en_reason "$ns" "$name")" || en_msg="$en_msg $ns/$name reason [$(en_reason "$ns" "$name" | cut -c1-160 || true)];"
done
got=$(for n in billing inner both; do "$YQ" e "select(.kind == \"HTTPRoute\") | (\"$n=\" + (.spec.hostnames | join(\" \")))" "$E/api/team-b-dev.$n.yaml"; done | csv)
[ "$got" = "billing=front.example.com,inner=billing-team-b.apps.cluster.example.com,both=both.team-b.$BASE billing-team-b.apps.cluster.example.com" ] || en_msg="$en_msg route host names [$got];"
got=$(for n in inner both; do "$YQ" e "select(.kind == \"ConfigMap\") | (\"$n=\" + .data.url + \" \" + (.data.internalUrl // \"-\"))" "$E/api/team-b-dev.$n.yaml"; done | csv)
[ "$got" = "inner=https://billing-team-b.apps.cluster.example.com/inner -,both=https://both.team-b.$BASE/both https://billing-team-b.apps.cluster.example.com/both" ] || en_msg="$en_msg api URLs [$got];"
# The child (1.2.0): each API rule allows every host of its API, and only
# those; the rate limit entry matches them; a passthrough Route only for a
# host a listener with a host name serves.
CB="$E/child/api-gateway-policy-team-b.yaml"
got=$(for n in billing inner both; do echo "$n=$(N="api.$n" "$YQ" e 'select(.kind == "AuthorizationPolicy" and .metadata.name == strenv(N)) | .spec.rules[].to[].operation.hosts[]' "$CB" | LC_ALL=C sort -u | paste -sd' ' -)"; done | csv)
[ "$got" = "billing=front.example.com front.example.com:*,inner=billing-team-b.apps.cluster.example.com billing-team-b.apps.cluster.example.com:*,both=billing-team-b.apps.cluster.example.com billing-team-b.apps.cluster.example.com:* both.team-b.$BASE both.team-b.$BASE:*" ] \
  || en_msg="$en_msg API rule hosts [$got];"
bad=$(rule_violations "$CB" | csv)
[ -z "$bad" ] || en_msg="$en_msg API rules not closed [$bad];"
got=$("$YQ" e 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-ratelimit") | .. | select(has("descriptor_value") and .descriptor_value == "both") | .headers[0].string_match.safe_regex.regex' "$CB")
[ "$got" = '^(?i:both\.team-b\.apis\.example\.com|billing-team-b\.apps\.cluster\.example\.com)\.?(:[0-9]+)?$' ] || en_msg="$en_msg rate limit host match for both [$got];"
got=$(per_doc 'select(.kind == "Route") | .spec.host' "$E/child-routes/api-gateway-policy-team-b.yaml" | csv)
case ",$got," in *",front.example.com,"*|*",billing-team-b.apps.cluster.example.com,"*|*",conflict.example.com,"*) en_msg="$en_msg a passthrough Route for a shared or internal host [$got];" ;; esac
case ",$got," in *",both.team-b.$BASE,"*) ;; *) en_msg="$en_msg no passthrough Route for both's own host [$got];" ;; esac
grep -qF "https://both.team-b.$BASE/both and https://billing-team-b.apps.cluster.example.com/both" <<< "$("$YQ" e 'select(.kind == "ConfigMap" and .metadata.name == "mto-api-gateway-apis") | .data.apis' "$CB")" || en_msg="$en_msg the apis status does not list both hosts of both;"
# A route that no api instance made, on an API's internal host and path,
# holds the API back, as on its own host (check 25): both answers on its own
# host and on an internal host.
{ cat "$E/objects.yaml"; printf -- '---\n'; cat <<'Y'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: { name: sneak, namespace: team-b-dev }
spec:
  parentRefs: [{ name: mto-api-gateway, namespace: team-b-dev }]
  hostnames: [billing-team-b.apps.cluster.example.com]
  rules:
    - matches: [{ path: { type: PathPrefix, value: /both } }]
      backendRefs: [{ name: other, port: 80 }]
Y
} > "$WORK/objects-entry-hh.yaml"
OBJECTS="$WORK/objects-entry-hh.yaml" render "$WORK/child-v12.tpl" "$E/child/api-gateway-policy-team-b.ti" "$WORK/entry-hh.yaml"
OBJECTS="$WORK/objects.yaml"
got=$(apis_cm "$WORK/entry-hh.yaml" refused)
grep -qF "team-b-dev/both: the route team-b-dev/sneak, which no api instance made, is on this API's host billing-team-b.apps.cluster.example.com and path" <<< "$got" || en_msg="$en_msg a route on an internal host does not hold the API back [$(cut -c1-160 <<< "$got")];"
# Every new object validates against the CRDs (Route, Gateway, HTTPRoute, policies).
cat "$TB" "$E/api.yaml" "$CB" "$E/child-routes/api-gateway-policy-team-b.yaml" > "$WORK/entry-crs.yaml"
want_n=$(count 'select(.apiVersion != null and (.apiVersion | test("^(gateway\.networking\.k8s\.io|cert-manager\.io|security\.istio\.io|networking\.istio\.io|telemetry\.istio\.io|route\.openshift\.io)/")))' "$WORK/entry-crs.yaml")
(cd "$REPO_ROOT" && "$GO" run ./hack/crd-validate -min "$want_n" "$CRDS" "$WORK/entry-crs.yaml") > "$WORK/entry-crd.out" 2>&1 && grep -q "^OK $want_n " "$WORK/entry-crd.out" \
  || en_msg="$en_msg CRD validation: $(grep -v '^OK' "$WORK/entry-crd.out" | head -2 | tr '\n' ' ' || true)"
# 1.2.0 with no grant: every tenant's objects are 1.1.0's, but the version.
"$YQ" e '(.parameters.templateInstances[] | select(.spec.templateRef.name == "api-gateway") | .spec.parameters[] | select(.name == "version" and .value == "1.0.0") | .value) = "1.2.0"' "$PARAMS" > "$WORK/params-all12.yaml"
render "$WORK/parent.yaml.tpl" "$WORK/parent.yaml.ti" "$WORK/parent-all12.yaml" -resolved "$WORK/params-all12.yaml"
render "$WORK/parent-certs.yaml.tpl" "$WORK/parent-certs.yaml.ti" "$WORK/parent-certs-all12.yaml" -resolved "$WORK/params-all12.yaml"
render_tenants "$WORK/all12" "$WORK/params-all12.yaml" "$WORK/parent-all12.yaml" "$WORK/parent-certs-all12.yaml"
OBJECTS="$WORK/objects.yaml"
"$YQ" e "(select(.metadata.labels[\"$VLABEL\"] == \"1.2.0\") | .metadata.labels[\"$VLABEL\"]) = \"1.1.0\" | (select(.kind == \"ConfigMap\" and .data.version == \"1.2.0\") | .data.version) = \"1.1.0\"" "$WORK"/all12/{team,team-certs,api,child,child-routes}.yaml > "$WORK/all12/as11.yaml"
cat "$WORK"/all11/{team,team-certs,api,child,child-routes}.yaml > "$WORK/all11/all.yaml"
sorted_docs "$WORK/all12/as11.yaml" > "$WORK/all12/as11.sorted.yaml"
sorted_docs "$WORK/all11/all.yaml" > "$WORK/all11/all.sorted.yaml"
same "$WORK/all12/as11.sorted.yaml" "$WORK/all11/all.sorted.yaml" || en_msg="$en_msg 1.2.0 with no grant differs from 1.1.0 by more than the version: $(diff "$WORK/all11/all.sorted.yaml" "$WORK/all12/as11.sorted.yaml" | grep '^[<>]' | head -2 | tr '\n' ' ' || true);"
# Mutations: a version gate that opens on 1.0.0 must change team-a's gateway;
# a shared-host path check that never refuses must let billadmin through; an
# edge Route or one that also takes plain HTTP must fail the Route check.
sed 's/\$v12 := and \$v11 (semverCompare ">=1.2.0" \$version)/$v12 := true/' "$E/team.tpl" > "$WORK/mut-entry-gate.tpl"
if cmp -s "$WORK/mut-entry-gate.tpl" "$E/team.tpl"; then en_msg="$en_msg mutation gate: the pattern no longer matches;"
else
  render "$WORK/mut-entry-gate.tpl" "$E/team/team-a-test.edge.ti" "$WORK/mut-entry-gate.yaml"
  ! same "$WORK/mut-entry-gate.yaml" "$WORK/team/team-a-test.edge.yaml" || en_msg="$en_msg a gate that opens on 1.0.0 passes (mutation not caught);"
fi
sed 's/{{- if not \$under -}}/{{- if false -}}/' "$E/api.tpl" > "$WORK/mut-entry-prefix.tpl"
if cmp -s "$WORK/mut-entry-prefix.tpl" "$E/api.tpl"; then en_msg="$en_msg mutation prefix: the pattern no longer matches;"
else
  render "$WORK/mut-entry-prefix.tpl" "$E/api/team-b-dev.billadmin.ti" "$WORK/mut-entry-prefix.yaml"
  [ "$("$YQ" e 'select(.kind == "ConfigMap") | .data.status' "$WORK/mut-entry-prefix.yaml")" = ok ] || en_msg="$en_msg mutation prefix: billadmin still refused, so the check above proves nothing;"
fi
for m in 's/termination: reencrypt/termination: edge/' 's/insecureEdgeTerminationPolicy: None/insecureEdgeTerminationPolicy: Allow/' 's/name: mto-api-gateway-istio/name: other/' 's/^  path: "\/billing"/  path: "\/"/'; do
  sed "$m" "$TB" > "$WORK/mut-entry-route.yaml"
  if cmp -s "$WORK/mut-entry-route.yaml" "$TB"; then en_msg="$en_msg mutation [$m]: the pattern no longer matches;"
  else [ "$(entry_routes "$WORK/mut-entry-route.yaml")" != "$want_routes" ] || en_msg="$en_msg mutation [$m] not caught;"; fi
done
# The Route policy with the shared and internal hosts (entry-admission-cases.yaml).
to_sa_e=$(per_doc 'select((.kind == "ClusterRoleBinding" or .kind == "RoleBinding") and .metadata.name != "mto-api-gateway-preflight") | .subjects[] | "system:serviceaccount:" + .namespace + ":" + .name' "$WORK/bootstrap-entry.yaml" | LC_ALL=C sort -u)
if ! "$WORK/vap-eval" -policies "$WORK/bootstrap-entry.yaml" -cases "$FIXTURES/entry-admission-cases.yaml" -to "$to_sa_e" > "$WORK/vap-eval-entry.out" 2>&1; then
  en_msg="$en_msg admission: $(grep -v '^PASS' "$WORK/vap-eval-entry.out" | head -3 | tr '\n' ' ' || true)"
fi
[ "$(grep -c '^PASS' "$WORK/vap-eval-entry.out" || true)" = "$("$YQ" e '.cases | length' "$FIXTURES/entry-admission-cases.yaml")" ] || en_msg="$en_msg not every entry admission case passed;"
sed "s/? \[variables.genLabel + '.' + \"apps.cluster.example.com\"\] :/? [] :/" "$WORK/bootstrap-entry.yaml" > "$WORK/bootstrap-entry-mut.yaml"
if cmp -s "$WORK/bootstrap-entry.yaml" "$WORK/bootstrap-entry-mut.yaml"; then en_msg="$en_msg mutation generated host: the pattern no longer matches;"
elif "$WORK/vap-eval" -policies "$WORK/bootstrap-entry-mut.yaml" -cases "$FIXTURES/entry-admission-cases.yaml" -to "$to_sa_e" > /dev/null 2>&1; then
  en_msg="$en_msg a Route policy that skips the generated host on internalDomain passes (mutation not caught);"
fi
sed 's/^\(  *\)- name: entry$/\1- name: entry\n\1  hostname: "*.team-b.apis.example.com"/' "$TB" > "$WORK/mut-entry-host.yaml"
[ -n "$(listener_violations "$WORK/mut-entry-host.yaml")" ] || en_msg="$en_msg an entry listener with a host name passes (mutation not caught);"
check entry "$([ -z "$en_msg" ] && echo 0 || echo 1)" "$en_msg"

# ---------------------------------------------------------------- 32. scope
# Story G.32 (AC-ISO-15): a chart for some tenants leaves the other tenants
# alone. team-a is listed; team-b runs its own gateways. No wildcard extra
# hostname, so a Route with no host and a subdomain of two labels may pass.
# Four more renders: team-a and team-c listed (scope-two-admission-cases.yaml),
# a wildcard extra hostname (scope-wild-admission-cases.yaml), the cluster
# domain corp.example.internal (scope-domain-admission-cases.yaml), and the
# tenantLabelKey example.com/team (the scope cases with that key).
sc_msg=""
SC_CASES="$FIXTURES/scope-admission-cases.yaml"
"$YQ" e '.gateway.extraHostnames = {"team-a": ["api.team-a.example.org"]}' "$VALUES" > "$WORK/values-scope.yaml"
"$YQ" e '.gateway.extraHostnames = {"team-a": ["api.team-a.example.org", "*.partner.example.org"]}' "$VALUES" > "$WORK/values-scope-wild.yaml"
VALUES="$WORK/values-scope.yaml" bootstrap "$WORK/bootstrap-scope.yaml" --api-versions "$VAP" --set tenants.mode=list --set 'tenants.list={team-a}'
VALUES="$WORK/values-scope.yaml" bootstrap "$WORK/bootstrap-scope-all.yaml" --api-versions "$VAP"
VALUES="$WORK/values-scope.yaml" bootstrap "$WORK/bootstrap-scope-two.yaml" --api-versions "$VAP" --set tenants.mode=list --set 'tenants.list={team-a,team-c}'
# The short forms of the Service suffix follow api.clusterDomain.
VALUES="$WORK/values-scope.yaml" bootstrap "$WORK/bootstrap-scope-domain.yaml" --api-versions "$VAP" --set tenants.mode=list --set 'tenants.list={team-a}' --set api.clusterDomain=corp.example.internal
grep -qF '[".svc",".svc.corp",".svc.corp.example",".pod",".pod.corp",".pod.corp.example"]' "$WORK/bootstrap-scope-domain.yaml" &&
  [ "$(grep -cF 'request.namespace in ["svc","pod","corp","example","internal"]' "$WORK/bootstrap-scope-domain.yaml")" = 2 ] &&
  grep -qF "h.endsWith('.corp.example.internal')" "$WORK/bootstrap-scope-domain.yaml" ||
  sc_msg="$sc_msg with api.clusterDomain corp.example.internal, other-tenants lacks the short forms of svc.corp.example.internal and pod.corp.example.internal, the namespaces svc, pod, corp, example and internal, or the rule on the cluster domain;"
VALUES="$WORK/values-scope-wild.yaml" bootstrap "$WORK/bootstrap-scope-wild.yaml" --api-versions "$VAP" --set tenants.mode=list --set 'tenants.list={team-a}'
# Another tenant label key: the chart names only that key.
VALUES="$WORK/values-scope.yaml" bootstrap "$WORK/bootstrap-scope-key.yaml" --api-versions "$VAP" --set tenants.mode=list --set 'tenants.list={team-a}' --set tenantLabelKey=example.com/team
! grep -q 'stakater\.com/tenant' "$WORK/bootstrap-scope-key.yaml" || sc_msg="$sc_msg with tenantLabelKey example.com/team, the chart still names stakater.com/tenant;"
# Every admission policy fails closed: a policy that can't run refuses.
fp=$(per_doc 'select(.kind == "ValidatingAdmissionPolicy" and .spec.failurePolicy != "Fail") | .metadata.name' "$WORK/bootstrap-scope.yaml" | csv)
[ -z "$fp" ] || sc_msg="$sc_msg policies without failurePolicy Fail: $fp;"
# sc_run <chart> <cases> <out>: every case must pass.
sc_run() {
  if ! "$WORK/vap-eval" -policies "$1" -cases "$2" -to "$to_sa" > "$3" 2>&1; then
    sc_msg="$sc_msg $(basename "$2"): $(grep -v '^PASS' "$3" | head -3 | tr '\n' ' ' || true)"
  fi
  [ "$(grep -c '^PASS' "$3" || true)" = "$("$YQ" e '.cases | length' "$2")" ] || sc_msg="$sc_msg not every case of $(basename "$2") passed;"
}
sc_run "$WORK/bootstrap-scope.yaml" "$SC_CASES" "$WORK/vap-eval-scope.out"
sc_run "$WORK/bootstrap-scope-two.yaml" "$FIXTURES/scope-two-admission-cases.yaml" "$WORK/vap-eval-scope-two.out"
sc_run "$WORK/bootstrap-scope-wild.yaml" "$FIXTURES/scope-wild-admission-cases.yaml" "$WORK/vap-eval-scope-wild.out"
sc_run "$WORK/bootstrap-scope-domain.yaml" "$FIXTURES/scope-domain-admission-cases.yaml" "$WORK/vap-eval-scope-domain.out"
sed 's#stakater\.com/tenant#example.com/team#g' "$SC_CASES" > "$WORK/scope-key-cases.yaml"
sc_run "$WORK/bootstrap-scope-key.yaml" "$WORK/scope-key-cases.yaml" "$WORK/vap-eval-scope-key.out"
# The red test: on the chart that checks every tenant, each case of a tenant
# that is not listed that wants "allowed" must fail (or it tests nothing).
# Two kinds are left out: the cases named "loses a finalizer", and the
# cases named "(also with tenants.mode all)", which must pass there too.
rc=0; "$WORK/vap-eval" -policies "$WORK/bootstrap-scope-all.yaml" -cases "$SC_CASES" -to "$to_sa" > "$WORK/vap-eval-scope-all.out" 2>&1 || rc=$?
[ "$rc" = 1 ] || sc_msg="$sc_msg the cases on the chart with tenants.mode all: vap-eval exit $rc, want 1;"
n_red=0
while IFS= read -r c; do
  case "$c" in
    *"loses a finalizer"*) continue ;;
    *"(also with tenants.mode all)"*) grep -qxF "PASS $c" "$WORK/vap-eval-scope-all.out" || sc_msg="$sc_msg fails with tenants.mode all: $c;"; continue ;;
  esac
  n_red=$((n_red + 1))
  grep -qF "FAIL $c:" "$WORK/vap-eval-scope-all.out" || sc_msg="$sc_msg passes with tenants.mode all too: $c;"
done < <("$YQ" e '.cases[] | select(.want == "allowed" and ((.namespaceLabels."stakater.com/tenant" // "team-a") != "team-a")) | .name' "$SC_CASES")
[ "$n_red" -ge 69 ] || sc_msg="$sc_msg only $n_red cases of tenants not listed want allowed, want 69 or more;"
# The selectors: tenant-kinds and tenant-policies select the listed tenants;
# the rules on the gateway's names and identity (tenant-workloads,
# tenant-exec, tenant-tokens) and the reserved names every tenant;
# other-tenants (list mode only) the tenants not listed; the rest no
# namespace label.
sel() { per_doc 'select(.kind == "ValidatingAdmissionPolicy") | .metadata.name + "=" + ((.spec.matchConstraints.namespaceSelector.matchExpressions // []) | map(.key + " " + .operator + " " + ((.values // []) | join(","))) | join(";"))' "$1" | csv; }
want_all="mto-api-gateway-no-adoption=,mto-api-gateway-not-root=,mto-api-gateway-rendered-only=,mto-api-gateway-request-finalizer=,mto-api-gateway-requests=,mto-api-gateway-reserved-names=stakater.com/tenant Exists ,mto-api-gateway-tenant-exec=stakater.com/tenant Exists ,mto-api-gateway-tenant-kinds=stakater.com/tenant Exists ,mto-api-gateway-tenant-policies=stakater.com/tenant Exists ,mto-api-gateway-tenant-routes=,mto-api-gateway-tenant-tokens=stakater.com/tenant Exists ,mto-api-gateway-tenant-workloads=stakater.com/tenant Exists "
[ "$(sel "$WORK/bootstrap-scope-all.yaml")" = "$want_all" ] || sc_msg="$sc_msg tenants.mode all selectors [$(sel "$WORK/bootstrap-scope-all.yaml")];"
for l in team-a team-a,team-c; do
  f="$WORK/bootstrap-scope.yaml"; [ "$l" = team-a ] || f="$WORK/bootstrap-scope-two.yaml"
  want_sel=$(printf '%s' "$want_all" | sed -e "s/tenant-kinds=stakater.com\/tenant Exists /tenant-kinds=stakater.com\/tenant In $l/" -e "s/tenant-policies=stakater.com\/tenant Exists /tenant-policies=stakater.com\/tenant In $l/" \
    -e "s/,mto-api-gateway-rendered-only=/,mto-api-gateway-other-tenants=stakater.com\/tenant Exists ;stakater.com\/tenant NotIn $l,mto-api-gateway-rendered-only=/")
  [ "$(sel "$f")" = "$want_sel" ] || sc_msg="$sc_msg selectors with $l listed [$(sel "$f")];"
done
# hack/test-cluster/tenant-precheck.sh uses the label keys of the gateway pods
# that the policies use.
keys_of() { grep -o "$1" "$2" | head -1 | grep -o '"[^"]*"' | tr -d '"' | LC_ALL=C sort | paste -sd, -; }
pk=$(keys_of '^GW_KEYS=.*' "$REPO_ROOT/hack/test-cluster/tenant-precheck.sh")
ck=$(keys_of '\$gwKeys := concat.*' "$BOOTSTRAP/templates/25-tenant-admission.yaml")
[ -n "$ck" ] && [ "$pk" = "$ck" ] || sc_msg="$sc_msg tenant-precheck.sh's GW_KEYS [$pk] differ from the chart's [\$gwKeys: $ck];"
grep -qF '[\"team-a.apis.example.com\",\"team-c.apis.example.com\"]' "$WORK/bootstrap-scope-two.yaml" || sc_msg="$sc_msg two listed tenants: the Route policy lacks their domains;"
# tenant-precheck.sh, offline, with a fake oc (render-fixtures/precheck): it
# lists each object of db.json that it must find (want.txt, sorted) and
# nothing of db-clean.json; a resource it may not read, or a tenant with no
# namespace, gives exit 2, not a clean result.
# The chart fixture's admission settings (values.yaml), as the precheck's inputs.
PC_VSG='istio-system/public-ingress,shared-ingress/*'
PC_CLASSES=$("$YQ" e '.admission.ingressClasses | join(",")' "$VALUES")
PC_KEYS=$("$YQ" e '.admission.extraGatewayPodLabelKeys | join(",")' "$VALUES")
[ "$PC_CLASSES" = "istio,mesh-public" ] && [ "$PC_KEYS" = "example.com/cost-centre" ] || sc_msg="$sc_msg the precheck fixtures expect the classes istio,mesh-public and the key example.com/cost-centre in values.yaml;"
pc_run() { # pc_run <db> <forbid> <out> [tenant]: prints the exit code
  local rc=0
  PRECHECK_DB="$FIXTURES/precheck/$1" PRECHECK_FORBID="$2" PRECHECK_DISCOVERY_FAIL="${PC_DISCOVERY_FAIL:-}" OC="$FIXTURES/precheck/oc" TENANT="${4:-team-x}" BASE_DOMAIN=apis.example.com \
    VS_GATEWAYS="$PC_VSG" INGRESS_CLASSES="$PC_CLASSES" EXTRA_KEYS="$PC_KEYS" "$REPO_ROOT/hack/test-cluster/tenant-precheck.sh" > "$3" 2>&1 || rc=$?
  echo "$rc"
}
rc=$(pc_run db.json "" "$WORK/precheck.out")
[ "$rc" = 1 ] || sc_msg="$sc_msg tenant-precheck.sh on db.json: exit $rc, want 1 ($(tail -1 "$WORK/precheck.out"));"
cut -d: -f1 "$WORK/precheck.out" | LC_ALL=C sort -u > "$WORK/precheck.got"
same "$WORK/precheck.got" "$FIXTURES/precheck/want.txt" || sc_msg="$sc_msg tenant-precheck.sh on db.json: $(diff "$WORK/precheck.got" "$FIXTURES/precheck/want.txt" | grep '^[<>]' | head -3 | tr '\n' ' ' || true);"
rc=$(pc_run db-clean.json "" "$WORK/precheck-clean.out")
[ "$rc" = 0 ] || sc_msg="$sc_msg tenant-precheck.sh on db-clean.json: exit $rc, want 0 ($(head -2 "$WORK/precheck-clean.out" | tr '\n' ' ' || true));"
rc=$(pc_run db-clean.json secrets "$WORK/precheck-forbid.out")
[ "$rc" = 2 ] || sc_msg="$sc_msg tenant-precheck.sh when it may not read secrets: exit $rc, want 2;"
rc=$(pc_run db-clean.json "" "$WORK/precheck-nobody.out" team-nobody)
[ "$rc" = 2 ] || sc_msg="$sc_msg tenant-precheck.sh for a tenant with no namespace: exit $rc, want 2;"
rc=$(PC_DISCOVERY_FAIL=1 pc_run db-clean.json "" "$WORK/precheck-discovery.out")
[ "$rc" = 2 ] || sc_msg="$sc_msg tenant-precheck.sh when discovery lists only some APIs: exit $rc, want 2;"
# The check is incomplete even when it finds something.
rc=$(PC_DISCOVERY_FAIL=1 pc_run db.json "" "$WORK/precheck-discovery-db.out")
[ "$rc" = 2 ] || sc_msg="$sc_msg tenant-precheck.sh on db.json when discovery lists only some APIs: exit $rc, want 2;"
# Another tenant label key (TENANT_LABEL): the same results.
for f in db db-clean; do
  sed 's#stakater\.com/tenant#example.com/team#g' "$FIXTURES/precheck/$f.json" > "$WORK/$f-key.json"
done
pc_key() { # pc_key <db> <out>: prints the exit code
  local rc=0
  PRECHECK_DB="$1" PRECHECK_FORBID="" PRECHECK_DISCOVERY_FAIL="" OC="$FIXTURES/precheck/oc" TENANT=team-x BASE_DOMAIN=apis.example.com TENANT_LABEL=example.com/team \
    VS_GATEWAYS="$PC_VSG" INGRESS_CLASSES="$PC_CLASSES" EXTRA_KEYS="$PC_KEYS" "${PC_SCRIPT:-$REPO_ROOT/hack/test-cluster/tenant-precheck.sh}" > "$2" 2>&1 || rc=$?
  echo "$rc"
}
rc=$(pc_key "$WORK/db-key.json" "$WORK/precheck-key.out")
[ "$rc" = 1 ] && [ "$(cut -d: -f1 "$WORK/precheck-key.out" | LC_ALL=C sort -u)" = "$(cat "$FIXTURES/precheck/want.txt")" ] ||
  sc_msg="$sc_msg tenant-precheck.sh with TENANT_LABEL example.com/team on db.json: exit $rc, or not the list of want.txt;"
rc=$(pc_key "$WORK/db-clean-key.json" "$WORK/precheck-key-clean.out")
[ "$rc" = 0 ] || sc_msg="$sc_msg tenant-precheck.sh with TENANT_LABEL example.com/team on db-clean.json: exit $rc, want 0;"
# The short forms, the cluster domain and the own-namespace exceptions follow
# CLUSTER_DOMAIN: on the clean cluster plus ServiceEntries for
# <service>.<namespace>.svc.corp.example, *.pod.corp.example,
# *.local.corp.example.internal and, in a namespace corp,
# *.corp.svc.corp.example.internal, only these; not team-b-dev's own
# legacy.team-b-dev.svc.corp.example.internal or *.team-b-dev.svc.corp.example.internal.
jq '.objects += ([["domain-short", "orders.team-x-dev.svc.corp.example", "team-b-dev"], ["domain-pod", "*.pod.corp.example", "team-b-dev"],
    ["domain-cd", "*.local.corp.example.internal", "team-b-dev"], ["domain-own", "legacy.team-b-dev.svc.corp.example.internal", "team-b-dev"],
    ["domain-own-wild", "*.team-b-dev.svc.corp.example.internal", "team-b-dev"], ["domain-label-ns", "*.corp.svc.corp.example.internal", "corp"]] |
  map({"apiVersion": "networking.istio.io/v1", "kind": "ServiceEntry", "metadata": {"name": .[0], "namespace": .[2]},
    "spec": {"hosts": [.[1]], "ports": [{"number": 80, "name": "http", "protocol": "HTTP"}], "resolution": "DNS"}}))' \
  "$FIXTURES/precheck/db-clean.json" > "$WORK/db-domain.json"
rc=0
PRECHECK_DB="$WORK/db-domain.json" PRECHECK_FORBID="" PRECHECK_DISCOVERY_FAIL="" OC="$FIXTURES/precheck/oc" TENANT=team-x BASE_DOMAIN=apis.example.com CLUSTER_DOMAIN=corp.example.internal \
  VS_GATEWAYS="$PC_VSG" INGRESS_CLASSES="$PC_CLASSES" EXTRA_KEYS="$PC_KEYS" "$REPO_ROOT/hack/test-cluster/tenant-precheck.sh" > "$WORK/precheck-domain.out" 2>&1 || rc=$?
[ "$rc" = 1 ] && [ "$(cut -d: -f1 "$WORK/precheck-domain.out" | tr '\n' ' ')" = "ServiceEntry corp/domain-label-ns ServiceEntry team-b-dev/domain-cd ServiceEntry team-b-dev/domain-pod ServiceEntry team-b-dev/domain-short " ] ||
  sc_msg="$sc_msg tenant-precheck.sh with CLUSTER_DOMAIN corp.example.internal: exit $rc, $(head -3 "$WORK/precheck-domain.out" | tr '\n' ' ' || true), want only the ServiceEntries corp/domain-label-ns and team-b-dev/domain-cd, domain-pod and domain-short;"
# Mutations of tenant-precheck.sh: each must change what it lists on db.json,
# list something of db-clean.json, or not exit with 2 when discovery fails
# on db.json.
pc_mut() { # pc_mut <label> <sed script>; a mutant that exits 2 is broken, not caught
  local m="$WORK/precheck-mut.sh" rc1=0 rc2=0 rc3=0
  sed "$2" "$REPO_ROOT/hack/test-cluster/tenant-precheck.sh" > "$m"; chmod +x "$m"
  if cmp -s "$m" "$REPO_ROOT/hack/test-cluster/tenant-precheck.sh"; then sc_msg="$sc_msg precheck mutation $1: no change;"; return; fi
  PRECHECK_DB="$FIXTURES/precheck/db.json" PRECHECK_FORBID="" PRECHECK_DISCOVERY_FAIL="" OC="$FIXTURES/precheck/oc" TENANT=team-x BASE_DOMAIN=apis.example.com \
    VS_GATEWAYS="$PC_VSG" INGRESS_CLASSES="$PC_CLASSES" EXTRA_KEYS="$PC_KEYS" "$m" > "$m.db" 2> /dev/null || rc1=$?
  PRECHECK_DB="$FIXTURES/precheck/db-clean.json" PRECHECK_FORBID="" PRECHECK_DISCOVERY_FAIL="" OC="$FIXTURES/precheck/oc" TENANT=team-x BASE_DOMAIN=apis.example.com \
    VS_GATEWAYS="$PC_VSG" INGRESS_CLASSES="$PC_CLASSES" EXTRA_KEYS="$PC_KEYS" "$m" > "$m.clean" 2> /dev/null || rc2=$?
  if [ "$rc1" -gt 1 ] || [ "$rc2" -gt 1 ]; then sc_msg="$sc_msg precheck mutation $1 broken (exit $rc1, $rc2);"; return; fi
  PRECHECK_DB="$FIXTURES/precheck/db.json" PRECHECK_FORBID="" PRECHECK_DISCOVERY_FAIL=1 OC="$FIXTURES/precheck/oc" TENANT=team-x BASE_DOMAIN=apis.example.com \
    "$m" > /dev/null 2>&1 || rc3=$?
  [ "$rc3" != 2 ] || [ "$(cut -d: -f1 "$m.db" | LC_ALL=C sort -u)" != "$(cat "$FIXTURES/precheck/want.txt")" ] ||
    [ "$(head -1 "$m.clean")" != "nothing found for tenant team-x" ] || sc_msg="$sc_msg precheck mutation $1 not caught;"
}
pc_mut label-skip 's/(.kind == "Gateway" or .kind == "HTTPRoute")) or/(.kind == "Gateway" or .kind == "HTTPRoute" or true)) or/'
pc_mut vs-gw-listed 's/select(. != "mesh" and (listed | not))/select(. != "mesh")/'
pc_mut token-type 's/(.type == "kubernetes.io\/service-account-token" and/(true and/'
pc_mut vsg-nsbare 's/ or ((\$x | contains("\/")) and (\$vg/ or (true and ($vg/'
pc_mut incomplete-order 's/^\[ "\$incomplete" = 0 \] || fail/[ "$incomplete" = 0 ] || [ -n "$out" ] || fail/'
# The tenant label key: TENANT_LABEL left out, and the default key written
# in the gateway pods' label keys. Each must change what the script lists
# with TENANT_LABEL example.com/team.
pc_keymut() { # pc_keymut <label> <sed script>
  local m="$WORK/precheck-keymut.sh" rc
  sed "$2" "$REPO_ROOT/hack/test-cluster/tenant-precheck.sh" > "$m"; chmod +x "$m"
  if cmp -s "$m" "$REPO_ROOT/hack/test-cluster/tenant-precheck.sh"; then sc_msg="$sc_msg precheck mutation $1: no change;"; return; fi
  rc=$(PC_SCRIPT="$m" pc_key "$WORK/db-key.json" "$m.out")
  [ "$rc" != 1 ] || [ "$(cut -d: -f1 "$m.out" | LC_ALL=C sort -u)" != "$(cat "$FIXTURES/precheck/want.txt")" ] || sc_msg="$sc_msg precheck mutation $1 not caught;"
}
pc_keymut key-label 's/^KEY="\${TENANT_LABEL:-stakater.com\/tenant}"/KEY="stakater.com\/tenant"/'
pc_keymut key-gw '/^GW_KEYS=/s/--arg k "\$KEY" /--arg k "stakater.com\/tenant" /'
pc_keymut key-gwsel '/^  q --argjson gw/s/--arg k "\$KEY" /--arg k "stakater.com\/tenant" /'
pc_mut vs-wild-nodot 's/ or (startswith("\*") and (contains(".") | not))//'
pc_mut se-nodot 's/any(vshostbad(\$ns; true))/any(vshostbad($ns; false))/'
pc_mut we-ip 's/\$a != "" and (\$ips | index(\[\$a\]))/false/'
pc_mut we-podips 's/((.status.podIPs \/\/ \[\]) | map(.ip)) + //'
pc_mut we-podip 's/ + \[.status.podIP \/\/ empty\]//'
pc_mut reserved-mto '/# The names reserved for the extension/,/^done/s/select((.metadata.name | startswith("mto-api-")) or/select(false or/'
pc_mut reserved-api-cm 's/\["ConfigMap", "HTTPRoute", "AuthorizationPolicy", /["HTTPRoute", /'
pc_mut reserved-api-dr 's/"ServiceEntry", "DestinationRule"\] | any/"ServiceEntry"] | any/'
pc_mut reserved-kinds '/^reserved=/s/configmaps|//'
pc_mut reserved-managed '/# The names reserved for the extension/,/^done/s/has("api-gateway.stakater.com\/managed")) and/has("api-gateway.stakater.com\/managed")) and false and/'
pc_mut routes-grpc '/^routes=/s/grpcroutes|//'
pc_mut routes-tcp '/^routes=/s/|tcproutes//'
pc_mut routes-tls '/^routes=/s/|tlsroutes//'
pc_mut routes-udp '/^routes=/s/|udproutes//'
pc_mut route-parent-kind 's/any(.kind == "Service" and ((.name \/\/ "") | startswith("mto-api-")))/any((.name \/\/ "") | startswith("mto-api-"))/'
pc_mut kinds-x '/^kinds=/s/(x-)?//'
pc_mut workloads-rs '/^workloads=/s/|replicasets//'
pc_mut workloads-dc '/^workloads=/s/|deploymentconfigs\\.apps\\.openshift\\.io//'
pc_mut classes 's/^CLASSES=.*/CLASSES='"'"'["istio"]'"'"'/'
pc_mut extra-keys '/^GW_KEYS=\$(jq/s/ + \$b//'
pc_mut svc-iuw-true 's/ and \$l\["istio.io\/ingress-use-waypoint"\] != "true")/)/'
pc_mut host-star 's/(\$h | startswith("\*")) and (\$se or/true and ($se or/'
pc_mut ingress-class-order 's/((.metadata.annotations \/\/ {})\["kubernetes.io\/ingress.class"\] \/\/ .spec.ingressClassName \/\/ "")/(.spec.ingressClassName \/\/ (.metadata.annotations \/\/ {})["kubernetes.io\/ingress.class"] \/\/ "")/'
pc_mut route-host-and-sub 's/ or (\$h == "" and ((\$sd/ or (((\$sd/'
pc_mut se-own-ns 's/any(vshostbad(\$ns; true))/any(vshostbad(""; true))/'
for k in 'routes\\.route\\.openshift\\.io' 'telemetries\\.telemetry\\.istio\\.io' 'podmonitors\\.monitoring\\.coreos\\.com' 'certificates\\.cert-manager\\.io' peerauthentications requestauthentications serviceentries; do
  pc_mut "reserved-${k%%\\*}" "/^reserved=/s/|$k//"
done
pc_mut istio-gw-skip 's/(\$g == "networking.istio.io" and (.kind == "Gateway" or .kind == "EnvoyFilter"))/($g == "networking.istio.io" and (.kind == "EnvoyFilter"))/'
# A VirtualService of the tenant bound to a gateway that is not the platform's.
pc_mut vs-bound 's/select((\$g | length) > 0 or /select(false or /'
# An Istio Gateway with istiod's internal annotations: the rule off; the
# prefix matched anywhere in the key (example.com/internal.istio.io is clean).
pc_mut internal-off 's/keys | any(startswith("internal.istio.io\/"))/keys | any(false)/'
pc_mut internal-contains 's/keys | any(startswith("internal.istio.io\/"))/keys | any(contains("internal.istio.io"))/'
# The internal annotations on a VirtualService and a ServiceEntry left out;
# the exportTo exemption off.
pc_mut internal-vs '/^get "\$vs" -A/,/^get "\$se" -A/{/^q "\$INTERNAL"$/d;}'
pc_mut internal-se '/^get "\$se" -A/,/^get "\$routes" -A/{/^q "\$INTERNAL"$/d;}'
pc_mut private-vs 's/ and (private | not) and ((.spec.hosts/ and ((.spec.hosts/'
# The exemption for a ServiceEntry too (ztunnel ignores exportTo).
pc_mut se-private 's/select((.spec.hosts \/\/ \[\]) | any(vshostbad(\$ns; true)))/select((private | not) and ((.spec.hosts \/\/ []) | any(vshostbad($ns; true))))/'
# The exemption for any exportTo, for an empty one, or for "." with another
# name; "~" hides the object from every namespace (db-clean.json:
# hidden-vs, vs-none-name); "*" makes it public whatever else is listed
# (db.json: vs-star-none).
pc_mut private-any 's/all(. == "." or . == \$n)/true/'
pc_mut private-empty 's/(.spec.exportTo \/\/ \[\]) | length > 0 and index/(.spec.exportTo \/\/ []) | index/'
pc_mut private-exists 's/all(. == "." or . == \$n)/any(. == "." or . == $n)/'
pc_mut private-hidden 's/(index(\["~"\]) != null or all(/(all(/'
pc_mut private-star 's/length > 0 and index(\["\*"\]) == null and (/length > 0 and (/'
# A ServiceEntry host under another namespace's .svc domain: the rule off;
# its own namespace listed too; the dot before the namespace left out. The
# mto-api- name rule for a VirtualService only.
pc_mut se-svc-off 's/(\$se and (\$h | endswith(\$svc\[4:\]))/(false and ($h | endswith($svc[4:]))/'
pc_mut se-svc-own 's/ and ((\$h | endswith("." + \$ns + \$svc)) and \$own | not)) or/) or/'
pc_mut se-svc-dot 's/endswith("." + \$ns + \$svc)/endswith($ns + $svc)/'
pc_mut se-name-vs 's/^  (\$h | contains("mto-api-")) or \$h == "\*" or/  (($se | not) and ($h | contains("mto-api-"))) or $h == "*" or/'
# The short names ztunnel tries before a Service's full name: the .svc and
# .svc.cluster rule off, or only .svc; the .pod forms left out; the
# cluster-domain rule for .svc only, or without its dot; the own-namespace
# exception off, and each of its parts; the .svc and last-label rules for a
# VirtualService too; the last-label rule off, also for the ServiceEntry's
# own namespace, for one label, for two labels only, for three labels or
# more, or on another label; the tenant's real namespaces, or its name rule
# (each part), off; hosts as written, or only a VirtualService's in lower
# case. Then the headless and ExternalName list, each part.
pc_mut se-svc-short-off 's/(\$se and (\["svc", "pod"\] | map(/(false and (["svc", "pod"] | map(/'
pc_mut se-svc-short-one 's/range(0; \$c | length)/range(0; 1)/'
pc_mut se-short-pod 's/(\["svc", "pod"\] | map(/(["svc"] | map(/'
pc_mut se-cd-svc 's/(\$h | endswith(\$svc\[4:\]))/($h | endswith($svc))/'
pc_mut own-off 's/index(\[\$ns\])) == null) as \$own/index([$ns])) == null or true) as $own/'
pc_mut own-wild 's/(\$h != ("\*." + \$ns + \$svc) or (\$own | not))/($h != ("*." + $ns + $svc))/'
pc_mut own-se 's/((\$h | endswith("." + \$ns + \$svc)) and \$own | not)/(($h | endswith("." + $ns + $svc)) | not)/'
pc_mut own-pod 's/(((\["svc", "pod"\] + /(((["svc"] + /'
pc_mut own-domain 's/(((\["svc", "pod"\] + (\$svc\[5:\] | split(".")))/(((["svc", "pod"])/'
pc_mut own-last 's/(\$svc\[5:\] | split("."))) | index(\[\$ns\])/($svc[5:] | split(".") | .[-1:])) | index([$ns])/'
pc_mut se-svc-short-vs 's/(\$se and (\["svc", "pod"\] | map(/(true and (["svc", "pod"] | map(/'
pc_mut se-short-vs 's/(\$se and ((\$h | split(".")) as \$p/(true and (($h | split(".")) as $p/'
pc_mut se-cd-nodot 's/(\$h | endswith(\$svc\[4:\]))/($h | endswith($svc[5:]))/'
pc_mut se-last-one 's/(\$p | length) >= 2 and \$p\[-1\]/($p | length) >= 1 and $p[-1]/'
pc_mut hd-len 's/(\$p | length) == 2 and (\$hs/($p | length) >= 2 and ($hs/'
# Objects of db-clean.json close to a finding: a name that holds mto-api-
# inside it is the team's own (team-x-mto-api-istio, team-b-mto-api-v2); a
# token Secret of another account; a ServiceEntry for one pod of a headless
# Service, by its full name.
pc_mut sa-contains 's/(\$s.serviceAccountName \/\/ \$s.serviceAccount \/\/ "") | startswith("mto-api-")/($s.serviceAccountName \/\/ $s.serviceAccount \/\/ "") | contains("mto-api-")/'
pc_mut gwlabel-contains '/any(. != null and startswith("mto-api-")))$/s/startswith("mto-api-")/contains("mto-api-")/'
pc_mut svc-gwlabel-contains '/any(. != null and startswith("mto-api-")))) |$/s/startswith("mto-api-")/contains("mto-api-")/'
pc_mut names-contains 's/select((.metadata.name | startswith("mto-api-")) or (.type ==/select((.metadata.name | contains("mto-api-")) or (.type ==/'
pc_mut route-parent-contains 's/any(.kind == "Service" and ((.name \/\/ "") | startswith("mto-api-")))/any(.kind == "Service" and ((.name \/\/ "") | contains("mto-api-")))/'
pc_mut gwsel-contains 's/| all(. == null or startswith("mto-api-")))/| all(. == null or contains("mto-api-")))/'
pc_mut pol-svc-contains 's/or (.kind == "Service" and ((.name \/\/ "") | startswith("mto-api-"))))/or (.kind == "Service" and ((.name \/\/ "") | contains("mto-api-"))))/'
pc_mut names-token-sa 's/\["kubernetes.io\/service-account.name"\] \/\/ "") | startswith("mto-api-"))))/["kubernetes.io\/service-account.name"] \/\/ "") | true)))/'
pc_mut hd-svcpath-two 's/as \$q | (\$q | length) == 2 and/as $q | ($q | length) >= 2 and/'
pc_mut hd-svc 's/(endswith(\$svc) and ((rtrimstr/(false and ((rtrimstr/'
pc_mut se-short-off 's/(\$se and ((\$h | split(".")) as \$p/(false and (($h | split(".")) as $p/'
pc_mut se-short-own 's/ and \$p\[-1\] != \$ns and/ and/'
pc_mut se-short-two 's/(\$p | length) >= 2/($p | length) >= 3/'
pc_mut se-last-two 's/(\$p | length) >= 2 and \$p\[-1\]/($p | length) == 2 and $p[-1]/'
pc_mut se-last-label 's/\$p\[-1\]/$p[1]/g'
pc_mut se-name-off 's/ or \$p\[-1\] == \$tenant or (\$p\[-1\] | startswith(\$tenant + "-"))//'
pc_mut se-name-eq 's/ or \$p\[-1\] == \$tenant or / or /'
pc_mut se-name-dash 's/startswith(\$tenant + "-")/startswith($tenant)/'
pc_mut se-tns-off 's/((\$tns | index(\[\$p\[-1\]\])) != null or /(false or /'
pc_mut hosts-lower-se 's/def vshostbad(\$ns; \$se): ascii_downcase as \$h/def vshostbad($ns; $se): (if $se then . else ascii_downcase end) as $h/'
pc_mut hd-off 's/(\$p | length) == 2 and (\$hs | index/false and ($hs | index/'
pc_mut hd-ext-off 's/(\$p | length) == 1 and (\$xn/false and ($xn/'
pc_mut hd-mine-svc 's/select(mine and .spec.clusterIP == "None")/select(.spec.clusterIP == "None")/'
pc_mut hd-mine-ext 's/select(mine and .spec.type == "ExternalName")/select(.spec.type == "ExternalName")/'
pc_mut hd-mine-se 's/.items\[\] | select(mine | not) |/.items[] |/'
pc_mut hd-headless 's/.spec.clusterIP == "None"/true/'
pc_mut hd-ext-type 's/.spec.type == "ExternalName"/true/'
pc_mut hd-lower 's/any(ascii_downcase | split(".") as \$p/any(split(".") as $p/'
pc_mut hosts-lower 's/def vshostbad(\$ns; \$se): ascii_downcase as \$h/def vshostbad($ns; $se): . as $h/'
# A ServiceEntry of another namespace exported by name to the tenant's
# namespaces: the rule off; also for an export to its own namespace; the
# tenant's real namespaces, its name, or the names that start with it and
# "-" left out; any name that starts with it; also in the tenant's own
# namespaces; also with "*" or with "~" in exportTo.
pc_mut ex-off 's/any(\. as \$e | \$e != \$ns and/any(. as $e | false and/'
pc_mut ex-own 's/any(\. as \$e | \$e != \$ns and/any(. as $e |/'
pc_mut ex-tns 's/((\$tns | index(\[\$e\])) != null or \$e == \$tenant/(false or $e == $tenant/'
pc_mut ex-name 's/ or \$e == \$tenant or / or /'
pc_mut ex-prefix 's/ or (\$e | startswith(\$tenant + "-"))//'
pc_mut ex-dash 's/(\$e | startswith(\$tenant + "-"))/($e | startswith($tenant))/'
pc_mut ex-mine 's/ | select((\$tns | index(\[\$ns\])) == null) |$/ |/'
pc_mut ex-star 's/select((.spec.exportTo \/\/ \[\]) | index(\["\*"\]) == null and index(\["~"\]) == null and any(/select((.spec.exportTo \/\/ []) | index(["~"]) == null and any(/'
pc_mut ex-none 's/select((.spec.exportTo \/\/ \[\]) | index(\["\*"\]) == null and index(\["~"\]) == null and any(/select((.spec.exportTo \/\/ []) | index(["*"]) == null and any(/'
# A ServiceEntry address that is, or may hold, the IP of a Service or a pod:
# the rule off; pod IPs left out; only the first cluster IP; any IPv4 prefix
# holds every IPv4 address; no IPv6 prefix holds one; case kept.
pc_mut se-ip-off 's/select((.spec.addresses \/\/ \[\])/select(([])/'
pc_mut se-ip-pods "s/'\$s\[0\] + \[.items\[\] | ((.status.podIPs/'\$s[0] + [.items[] | select(false) | ((.status.podIPs/"
pc_mut se-ip-first 's/(.spec.clusterIPs \/\/ \[.spec.clusterIP \/\/ empty\])/[.spec.clusterIP \/\/ empty]/'
pc_mut se-ip-prefix 's/pow(2; 32 - (\$l | tonumber))/pow(2; 32)/'
pc_mut se-ip-v6-prefix 's/else (\$n | contains(":")) and (\$ip | contains(":")) end)/else false end)/'
pc_mut se-ip-case 's/else ascii_downcase == (\$ip | ascii_downcase) end;/else . == $ip end;/'
# The prefix length turned round; one octet of an IPv4 address left out; the
# pods' IPv6 addresses left out.
pc_mut se-ip-len 's/pow(2; 32 - (\$l | tonumber))/pow(2; ($l | tonumber))/'
pc_mut se-ip-oct2 's/ + .\[1\] \* 65536//'
pc_mut se-ip-oct3 's/ + .\[2\] \* 256//'
pc_mut se-ip-oct4 's/ + .\[3\];/;/'
pc_mut se-ip-podips "s/'\$s\[0\] + \[.items\[\] | ((.status.podIPs \/\/ \[\]) | map(.ip)) + /'\$s[0] + [.items[] | /"
# Other rules, one mutant each.
pc_mut pol-svc 's/ or (.kind == "Service" and ((.name \/\/ "") | startswith("mto-api-")))//'
pc_mut tpl-reroute 's/(\$a | has("istio.io\/reroute-virtual-interfaces"))/false/'
pc_mut tpl-wp-ns '/^    (if (\$l | has("istio.io\/use-waypoint"))/s/ or (\$l | has("istio.io\/use-waypoint-namespace"))//'
pc_mut tpl-istio-gwname '/^        (\[\$l\["gateway.networking.k8s.io\/gateway-name"\]/s/, \$l\["istio.io\/gateway-name"\]//'
pc_mut svc-wp-ns '/^    select((\$l | has("istio.io\/use-waypoint"))/s/ or (\$l | has("istio.io\/use-waypoint-namespace"))//'
pc_mut route-sub-mid 's/ or (\$sd | contains("." + \$t + "."))//'
pc_mut route-sub-dot 's/(\$sd | endswith("." + \$t))/($sd | endswith($t))/'
pc_mut route-mid-dot 's/contains("." + \$t + ".")/contains($t + ".")/'
pc_mut gw-istio-name 's/\$s\["istio.io\/gateway-name"\], \$s\["service.istio.io\/canonical-name"\]/$s["service.istio.io\/canonical-name"]/'
pc_mut gw-canonical 's/, \$s\["service.istio.io\/canonical-name"\]\] | all/] | all/'
pc_mut gw-waypoint-class 's/ or . == "istio-waypoint"//'
pc_mut vs-star 's/ or \$h == "\*" or/ or/'
pc_mut serviceentries 's/get "\$se" -A/get "" -A/'
pc_mut mesh-routes 's/get "\$routes" -A/get "" -A/'
pc_mut discovery 's/^  incomplete=1$/  incomplete=0/'
pc_mut envoyfilter-skip 's/(.kind == "Gateway" or .kind == "EnvoyFilter")/(.kind == "Gateway")/'
pc_mut target-ref 's/\[.spec.targetRef \/\/ empty\] + //'
pc_mut tpl-managed '/^    (if (\$l | has("istio.io\/use-waypoint"))/s/ or (\$l | has("gateway.istio.io\/managed"))//'
pc_mut tpl-ingress-wp 's/^        ((\$l | has("istio.io\/ingress-use-waypoint")) and \$l\["istio.io\/ingress-use-waypoint"\] != "true")$/        false/'
pc_mut tpl-old-sa-field 's/(\$s.serviceAccountName \/\/ \$s.serviceAccount \/\/ "")/($s.serviceAccountName \/\/ "")/'
pc_mut svc-gwname 's/^      (\[\$l\["gateway.networking.k8s.io\/gateway-name"\], \$l\["istio.io\/gateway-name"\]\] | any(. != null and startswith("mto-api-")))) |$/      false) |/'
pc_mut names-svc '/^names=/s/|services//'
pc_mut names-deploy '/^names=/s/|deployments\\.apps//'
pc_mut pol-targetrefs 's/ + (.spec.targetRefs \/\/ \[\])//'
pc_mut route-dot 's/select((\$h | endswith("." + \$d)) or/select(($h | endswith($d)) or/'
pc_mut ing-all-dot 's/any((.host \/\/ "") | ascii_downcase | endswith("." + \$d))/any((.host \/\/ "") | ascii_downcase | endswith($d))/'
# Mutations: each must make vap-eval fail a case (exit 1; exit 2 is a broken
# mutant, not a caught one).
sc_mut() { # sc_mut <label> <chart> <mutant> <cases>
  local rc=0
  if cmp -s "$2" "$3"; then sc_msg="$sc_msg mutation $1: no change;"; return; fi
  "$WORK/vap-eval" -policies "$3" -cases "$4" -to "$to_sa" > "$3.out" 2>&1 || rc=$?
  [ "$rc" = 1 ] || sc_msg="$sc_msg mutation $1 not caught (vap-eval exit $rc);"
}
sc_sed() { # sc_sed <label> <sed script> [chart] [cases]
  local f="${3:-$WORK/bootstrap-scope.yaml}"
  sed "$2" "$f" > "$WORK/mut-scope-$1.yaml"
  sc_mut "$1" "$f" "$WORK/mut-scope-$1.yaml" "${4:-$SC_CASES}"
}
# A policy that checks only the listed tenants back to every tenant; one that
# checks every tenant scoped to the listed ones; other-tenants removed.
for p in tenant-kinds tenant-policies tenant-workloads tenant-exec tenant-tokens; do
  case $p in tenant-kinds|tenant-policies) m='{"key": "stakater.com/tenant", "operator": "Exists"}' ;; *) m='{"key": "stakater.com/tenant", "operator": "In", "values": ["team-a"]}' ;; esac
  P="$p" "$YQ" e "(select(.kind == \"ValidatingAdmissionPolicy\" and .metadata.name == \"mto-api-gateway-\" + strenv(P)) | .spec.matchConstraints.namespaceSelector.matchExpressions[0]) |= $m" "$WORK/bootstrap-scope.yaml" > "$WORK/mut-scope-$p.yaml"
  sc_mut "$p" "$WORK/bootstrap-scope.yaml" "$WORK/mut-scope-$p.yaml" "$SC_CASES"
done
"$YQ" e 'select(.metadata.name != "mto-api-gateway-other-tenants")' "$WORK/bootstrap-scope.yaml" > "$WORK/mut-scope-no-other.yaml"
sc_mut no-other "$WORK/bootstrap-scope.yaml" "$WORK/mut-scope-no-other.yaml" "$SC_CASES"
# tenant-workloads: each pod label rule for every tenant again (guard left
# out), or for the tenants not listed only (guard turned round).
n_guard=$(grep -c '!variables\.listedNs || ' "$WORK/bootstrap-scope.yaml" || true)
[ "$n_guard" = 4 ] || sc_msg="$sc_msg tenant-workloads: $n_guard rules check listedNs, want 4;"
for i in 1 2 3 4; do
  for r in drop flip; do
    rep=""; [ "$r" = drop ] || rep="variables.listedNs || "
    awk -v n="$i" -v rep="$rep" 'index($0, "!variables.listedNs || ") { c++; if (c == n) sub(/!variables\.listedNs \|\| /, rep) } { print }' \
      "$WORK/bootstrap-scope.yaml" > "$WORK/mut-scope-guard-$i-$r.yaml"
    sc_mut "guard-$i-$r" "$WORK/bootstrap-scope.yaml" "$WORK/mut-scope-guard-$i-$r.yaml" "$SC_CASES"
  done
done
# tenant-workloads: a gateway-name label mto-api-* for a tenant not listed;
# any gateway-name label for a listed one; the message of each one given to
# the other; a Service of a tenant not listed let through.
sc_sed gwlabel-value "s/ && !variables.labels\[k\].startsWith('mto-api-')//"
sc_sed gwlabel-listed "s/(!variables.listedNs && /(/"
sc_sed gwlabel-msg-listed "s/(variables.listedNs ? '' : ' with a value mto-api-\*')/' with a value mto-api-*'/"
sc_sed gwlabel-msg-other "s/(variables.listedNs ? '' : ' with a value mto-api-\*')/''/"
sc_sed gwlabel-svc "s/(!variables.listedNs \&\& !variables.labels\[k\].startsWith('mto-api-'))/(!variables.listedNs \&\& (object.kind == 'Service' || !variables.labels[k].startsWith('mto-api-')))/"
# other-tenants: any gateway name, canonical name, class or tenant may be the
# API gateway's; the class key not one of its pods' keys; the class
# istio-waypoint not the gateway's.
sc_sed gw-name "s/variables.selector\[k\].startsWith('mto-api-')/true/"
sc_sed gw-istio-name "s/'istio.io\/gateway-name', 'service.istio.io\/canonical-name'\]/'service.istio.io\/canonical-name']/"
sc_sed gw-canonical "s/, 'service.istio.io\/canonical-name'\]\.all/].all/"
sc_sed gw-class "s/variables.selector\['gateway.networking.k8s.io\/gateway-class-name'\] in \['istio', 'istio-waypoint'\]/true/"
sc_sed gw-class-key '/name: mayReachGateway/,/name: gateways/s/"gateway.networking.k8s.io\/gateway-class-name",//'
sc_sed gw-tenant 's/variables.selector\["stakater.com\/tenant"\] in \["team-a"\]/true/'
sc_sed gw-class-waypoint "s/in \['istio', 'istio-waypoint'\]/in ['istio']/"
# A VirtualService bound to a gateway mto-api-* let through.
sc_sed vs-gateway "s/variables.gateways.exists(g, g.contains('mto-api-'))/false/"
# other-tenants: Template Operator and the mesh no longer pass; an update
# that removes the spec counts as one that keeps it; a route whose parent is
# a Service mto-api-*, and a ServiceEntry, let through; istiod's names and
# identity let through.
"$YQ" e '(select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "mto-api-gateway-other-tenants") | .spec.matchConditions) = []' "$WORK/bootstrap-scope.yaml" > "$WORK/mut-scope-other-to.yaml"
sc_mut other-to "$WORK/bootstrap-scope.yaml" "$WORK/mut-scope-other-to.yaml" "$SC_CASES"
sc_sed other-mesh 's/"variables.mesh || variables.specKept/"variables.specKept/'
sc_sed speckept-has "/name: mto-api-gateway-other-tenants/,/name: mto-api-gateway-tenant-policies/s/request.operation == 'UPDATE' \&\& has(object.spec) == has(oldObject.spec) \&\&/request.operation == 'UPDATE' \&\&/"
sc_sed route-parent "s/object.spec.parentRefs.exists(p, has(p.kind) \&\& p.kind == 'Service' \&\& p.name.startsWith('mto-api-'))/false/"
sc_sed se-hosts "s/(object.kind == 'ServiceEntry' || (!variables.private \&\& object.kind == 'VirtualService' \&\& (size(variables.gateways) == 0 || 'mesh' in variables.gateways)))/(!variables.private \&\& object.kind == 'VirtualService' \&\& (size(variables.gateways) == 0 || 'mesh' in variables.gateways))/"
sc_sed identity-name "s/object.kind in \['Deployment', 'Service', 'ServiceAccount'\] \&\& has(object.metadata.name) \&\& object.metadata.name.startsWith('mto-api-') ||/false ||/"
sc_sed identity-sa "/name: podIds/,/name: oldPodIds/s/has(object.spec.template.spec.serviceAccountName) ?/has(object.spec.template.spec.serviceAccountNameX) ?/"
sc_sed identity-old-field "/name: podIds/,/name: oldPodIds/s/has(object.spec.template.spec.serviceAccount) ?/has(object.spec.template.spec.serviceAccountX) ?/"
sc_sed identity-gw-label "/name: podIds/,/name: oldPodIds/s/'gateway.networking.k8s.io\/gateway-name' in object/'gateway.networking.k8s.io\/gateway-nameX' in object/"
sc_sed identity-istio-label "/name: podIds/,/name: oldPodIds/s/'istio.io\/gateway-name' in object/'istio.io\/gateway-nameX' in object/"
# The pod identity read from a kind with no pod template (istiod's
# ServiceAccount then refused, by an error).
sc_sed podids-kind "s/object.kind != 'Deployment' || !has(object.spec.template.spec) ? \[\] :/!has(object.spec.template) || !has(object.spec.template.spec) ? [] :/"
# istiod's updates: not checked; any identity mto-api-*, even one kept, or a
# name mto-api-* on an update refused; the new identity compared to itself.
"$YQ" e '(select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "mto-api-gateway-other-tenants") | .spec.matchConstraints.resourceRules[] | select(.apiGroups[0] == "apps") | .operations) = ["CREATE"]' "$WORK/bootstrap-scope.yaml" > "$WORK/mut-scope-identity-update.yaml"
sc_mut identity-update "$WORK/bootstrap-scope.yaml" "$WORK/mut-scope-identity-update.yaml" "$SC_CASES"
sc_sed identity-kept "s/ \&\& !(a in variables.oldPodIds)//"
sc_sed identity-name-update "s/request.operation == 'CREATE' \&\& object.kind in \['Deployment'/object.kind in ['Deployment'/"
sc_sed identity-old-self "/name: oldPodIds/,/name: identityBad/s/oldObject.spec.template.spec.serviceAccountName : ''/object.spec.template.spec.serviceAccountName : ''/"
sc_sed identity-old-istio-label "/name: oldPodIds/,/name: identityBad/{/'istio.io\/gateway-name' in/s/oldObject/object/g;}"
sc_sed identity-old-sa-field "/name: oldPodIds/,/name: identityBad/{/has(oldObject.spec.template.spec.serviceAccount) ?/s/oldObject/object/g;}"
# The label keys of the gateway pods (the chart's, the fixture's extra key,
# and the labels istiod adds to a proxy before it matches a selector): each
# one left out of the keys of other-tenants, and the cluster out of
# tenant-policies'.
gw_keys=$(sed -n '/name: mayReachGateway/,/name: gateways/p' "$WORK/bootstrap-scope.yaml" | grep -o 'k in \[[^]]*\]' | head -1 | grep -o '"[^"]*"' | tr -d '"' || true)
[ "$(printf '%s\n' "$gw_keys" | grep -c .)" = 20 ] || sc_msg="$sc_msg other-tenants: $(printf '%s\n' "$gw_keys" | grep -c . || true) gateway pod label keys, want 20;"
for k in $gw_keys; do
  sc_sed "gw-key-${k//[\/.]/-}" "/name: mayReachGateway/,/name: gateways/{s|\[\"$k\",|[|;s|,\"$k\"\([],]\)|\1|;}"
done
sc_sed policy-key-cluster '/name: mayApplyToGateway/,/name: /s|,"topology.istio.io/cluster"||'
# other-tenants, a VirtualService for the mesh: each kind of host left out;
# a wildcard with no dot after the star let through; a VirtualService
# wildcard with no dot refused, a ServiceEntry one let through; a plain host
# refused as a wildcard; the own-namespace exception off, or off for a
# ServiceEntry; a wildcard under or over .svc.cluster.local let through.
sc_sed vs-host-name "s/variables.hosts.exists(h, h.contains('mto-api-') || /variables.hosts.exists(h, /"
sc_sed vs-host-star "s/ || h == '\*' ||/ ||/"
sc_sed vs-dot "s/h.startsWith('\*') \&\& (h.contains('.') || object.kind == 'ServiceEntry') \&\& (h != /h.startsWith('*.') \&\& (h != /"
sc_sed vs-nodot "s/h.startsWith('\*') \&\& (h.contains('.') || object.kind == 'ServiceEntry') \&\& (h != /h.startsWith('*') \&\& (h != /"
sc_sed se-nodot "s/ || object.kind == 'ServiceEntry') \&\& (h != /) \&\& (h != /"
sc_sed host-star "/name: hostBad/,/name: routeParentBad/s/(h.startsWith('\*') \&\& (h.contains/(true \&\& (h.contains/"
sc_sed se-own-ns "/name: hostBad/,/name: routeParentBad/s/ \&\& (h != '\*.' + request.namespace + '.svc.cluster.local' || / \&\& (object.kind == 'ServiceEntry' || h != '*.' + request.namespace + '.svc.cluster.local' || /"
sc_sed vs-own-ns "s/ \&\& (h != '\*.' + request.namespace + '.svc.cluster.local' || request.namespace in \[\"svc\",\"pod\",\"cluster\",\"local\"\]) \&\&/ \&\&/"
sc_sed vs-svc-under "s/(h.substring(1).endsWith('.svc.cluster.local') || /(/"
sc_sed vs-svc-over "/name: hostBad/,/name: routeParentBad/s/ || '.svc.cluster.local'.endsWith(h.substring(1)))) ||/)) ||/"
# other-tenants, a route whose parent is a Service mto-api-*: any parent
# kind; each route kind left out of the rule; the GRPC, TCP and UDP routes
# left out of the policy's resources; an update not checked.
sc_sed route-parent-kind "s/has(p.kind) \&\& p.kind == 'Service' \&\& p.name.startsWith/p.name.startsWith/"
sc_sed route-grpc "/name: routeParentBad/,/name: specKept/s/'HTTPRoute', 'GRPCRoute', /'HTTPRoute', /"
sc_sed route-tcp "/name: routeParentBad/,/name: specKept/s/'TCPRoute', //"
sc_sed route-udp "/name: routeParentBad/,/name: specKept/s/, 'UDPRoute'\]/]/"
sc_sed route-http "/name: routeParentBad/,/name: specKept/s/'HTTPRoute', //"
sc_sed route-tls "/name: routeParentBad/,/name: specKept/s/'TLSRoute', //"
"$YQ" e '(select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "mto-api-gateway-other-tenants") | .spec.matchConstraints.resourceRules[] | select(.apiGroups[0] == "gateway.networking.k8s.io") | .resources) |= map(select(. != "tcproutes" and . != "udproutes"))' "$WORK/bootstrap-scope.yaml" > "$WORK/mut-scope-route-tcp-rule.yaml"
sc_mut route-tcp-rule "$WORK/bootstrap-scope.yaml" "$WORK/mut-scope-route-tcp-rule.yaml" "$SC_CASES"
"$YQ" e '(select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "mto-api-gateway-other-tenants") | .spec.matchConstraints.resourceRules[] | select(.apiGroups[0] == "gateway.networking.k8s.io") | .resources) |= map(select(. != "grpcroutes"))' "$WORK/bootstrap-scope.yaml" > "$WORK/mut-scope-route-grpc-rule.yaml"
sc_mut route-grpc-rule "$WORK/bootstrap-scope.yaml" "$WORK/mut-scope-route-grpc-rule.yaml" "$SC_CASES"
"$YQ" e '(select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "mto-api-gateway-other-tenants") | .spec.matchConstraints.resourceRules[] | select(.apiGroups[0] == "gateway.networking.k8s.io") | .operations) = ["CREATE"]' "$WORK/bootstrap-scope.yaml" > "$WORK/mut-scope-route-update.yaml"
sc_mut route-update "$WORK/bootstrap-scope.yaml" "$WORK/mut-scope-route-update.yaml" "$SC_CASES"
# other-tenants in a namespace of no tenant too.
"$YQ" e '(select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "mto-api-gateway-other-tenants") | .spec.matchConstraints.namespaceSelector.matchExpressions) |= map(select(.operator != "Exists"))' "$WORK/bootstrap-scope.yaml" > "$WORK/mut-scope-other-exists.yaml"
sc_mut other-exists "$WORK/bootstrap-scope.yaml" "$WORK/mut-scope-other-exists.yaml" "$SC_CASES"
# other-tenants, istiod's internal annotations: the rule off; the mesh let
# through; only the Istio Gateway checked; a changed value let through; an
# annotation kept on an update refused.
sc_sed internal-off "s/object.metadata.annotations.exists(k, k.startsWith('internal.istio.io\/') \&\&/object.metadata.annotations.exists(k, false \&\&/"
sc_sed internal-mesh 's/- expression: "!variables.internalAnnBad"/- expression: "variables.mesh || !variables.internalAnnBad"/'
sc_sed internal-kind "s/object.apiVersion.startsWith('networking.istio.io\/') \&\& has(object.metadata.annotations)/object.kind == 'Gateway' \&\& has(object.metadata.annotations)/"
sc_sed internal-value "s/ \&\& oldObject.metadata.annotations\[k\] == object.metadata.annotations\[k\]))/))/"
sc_sed internal-update "s/!(request.operation == 'UPDATE' \&\& has(oldObject.metadata.annotations) \&\& k in/!(false \&\& has(oldObject.metadata.annotations) \&\& k in/"
# An Istio Gateway with an internal annotation counts as one that reaches a
# gateway (an update of its servers refused).
sc_sed reach-internal "/name: mayReachGateway/,/name: gateways/s/(has(object.metadata.annotations) \&\& object.metadata.annotations.exists(k, k.startsWith('internal.istio.io\/')) ||/(false ||/"
# other-tenants, a VirtualService for the mesh exported only to its own
# namespace: the exemption off; any exportTo, one private entry, an empty
# list, or "." alone (not the namespace's name) let through; "~" with
# other names refused; "*" with "~" let through; the exemption for a
# ServiceEntry too (ztunnel ignores exportTo).
sc_sed private-off "s/(!variables.private \&\& object.kind == 'VirtualService'/(object.kind == 'VirtualService'/"
sc_sed se-private "s/(object.kind == 'ServiceEntry' || (!variables.private/(!variables.private \&\& object.kind == 'ServiceEntry' || (!variables.private/"
sc_sed private-any "s/object.spec.exportTo.all(e, e in \['.', request.namespace\])/true/"
sc_sed private-exists "s/object.spec.exportTo.all(e, e in/object.spec.exportTo.exists(e, e in/"
sc_sed private-empty "s/has(object.spec.exportTo) \&\& size(object.spec.exportTo) > 0 \&\&/has(object.spec.exportTo) \&\&/"
sc_sed private-ns "s/e in \['.', request.namespace\]/e in ['.']/"
sc_sed private-hidden "s/('~' in object.spec.exportTo || object.spec.exportTo.all(/(object.spec.exportTo.all(/"
sc_sed private-star "s/size(object.spec.exportTo) > 0 \&\& !('\*' in object.spec.exportTo) \&\&/size(object.spec.exportTo) > 0 \&\&/"
# A ServiceEntry host under another namespace's .svc domain: the rule off;
# its own namespace refused too; a VirtualService refused too.
sc_sed se-svc-off "s/(object.kind == 'ServiceEntry' \&\& h.endsWith(/(false \&\& h.endsWith(/"
sc_sed se-svc-own "s/ \&\& (!h.endsWith('.' + request.namespace + '.svc.cluster.local') || request.namespace in \[\"svc\",\"pod\",\"cluster\",\"local\"\])) ||/) ||/"
sc_sed se-svc-vs "s/(object.kind == 'ServiceEntry' \&\& h.endsWith(/(h.endsWith(/"
# The dot before the namespace (a namespace api would pass team-a-api), and
# the name rule kept for a ServiceEntry with a short host.
sc_sed se-svc-dot "s/!h.endsWith('.' + request.namespace + '.svc.cluster.local')/!h.endsWith(request.namespace + '.svc.cluster.local')/"
sc_sed se-name-vs "/name: hostBad/,/name: routeParentBad/s/variables.hosts.exists(h, h.contains('mto-api-') ||/variables.hosts.exists(h, (object.kind == 'VirtualService' \&\& h.contains('mto-api-')) ||/"
# The short names ztunnel tries before a Service's full name: the .svc and
# .svc.cluster rule off, or only .svc; the .pod or the .pod.cluster form
# left out; the last-label rule off, also for the
# ServiceEntry's own namespace, without the tenant's own name, without the
# names that start with it and "-", with any name that starts with it, for
# two labels only, on the second label, for a host with no dot, or for a
# VirtualService too.
sc_sed se-svc-short-off "s/\[\".svc\",\".svc.cluster\",\".pod\",\".pod.cluster\"\].exists(s, h.endsWith(s))/[].exists(s, h.endsWith(s))/"
sc_sed se-svc-short-one "s/\[\".svc\",\".svc.cluster\",/[\".svc\",/"
sc_sed se-short-pod "s/,\".pod\",\".pod.cluster\"\]/,\".pod.cluster\"]/"
sc_sed se-short-pod-cluster "s/,\".pod\",\".pod.cluster\"\]/,\".pod\"]/"
sc_sed se-short-off "s/variables.seLastLabels.exists(l, l != request.namespace \&\&/false \&\& variables.seLastLabels.exists(l, l != request.namespace \&\&/"
sc_sed se-short-own "s/variables.seLastLabels.exists(l, l != request.namespace \&\&/variables.seLastLabels.exists(l,/"
sc_sed se-short-eq "s/exists(t, l == t || l.startsWith(t + '-'))/exists(t, l.startsWith(t + '-'))/"
sc_sed se-short-prefix "s/exists(t, l == t || l.startsWith(t + '-'))/exists(t, l == t)/"
sc_sed se-short-dash "s/l.startsWith(t + '-')/l.startsWith(t)/"
sc_sed se-last-two "s/variables.hosts.filter(h, h.contains('.'))/variables.hosts.filter(h, size(h.split('.')) == 2)/"
sc_sed se-last-label "s/h.substring(h.lastIndexOf('.') + 1)/h.split('.')[1]/"
sc_sed se-last-nodot "s/variables.hosts.filter(h, h.contains('.'))/variables.hosts.filter(h, true)/"
sc_sed se-last-vs "s/object.kind == 'ServiceEntry' ? variables.hosts.filter/true ? variables.hosts.filter/"
# The .svc and .pod short forms are a ServiceEntry rule only.
sc_sed se-svc-short-vs "s/(object.kind == 'ServiceEntry' \&\& \[\".svc\"/(true \&\& [\".svc\"/"
# Any host under the cluster domain (pod names, the names a resolver asks
# with a search domain added), not only under .svc, or any host that ends
# with its text (mycluster.local); the own-namespace exception also for a
# namespace svc, pod or a label of the cluster domain, in each rule, and
# without each of these names.
sc_sed se-cd-svc "s/(object.kind == 'ServiceEntry' \&\& h.endsWith('.cluster.local') \&\&/(object.kind == 'ServiceEntry' \&\& h.endsWith('.svc.cluster.local') \&\&/"
sc_sed se-cd-nodot "s/h.endsWith('.cluster.local')/h.endsWith('cluster.local')/"
sc_sed dnsns-se-off "s/(!h.endsWith('.' + request.namespace + '.svc.cluster.local') || request.namespace in \[\"svc\",\"pod\",\"cluster\",\"local\"\])/(!h.endsWith('.' + request.namespace + '.svc.cluster.local'))/"
sc_sed dnsns-wild-off "s/(h != '\*.' + request.namespace + '.svc.cluster.local' || request.namespace in \[\"svc\",\"pod\",\"cluster\",\"local\"\])/(h != '*.' + request.namespace + '.svc.cluster.local')/"
sc_sed dnsns-svc "s/\[\"svc\",\"pod\",\"cluster\",\"local\"\]/[\"pod\",\"cluster\",\"local\"]/g"
sc_sed dnsns-pod "s/\[\"svc\",\"pod\",\"cluster\",\"local\"\]/[\"svc\",\"cluster\",\"local\"]/g"
sc_sed dnsns-domain "s/\[\"svc\",\"pod\",\"cluster\",\"local\"\]/[\"svc\",\"pod\"]/g"
# The own-namespace exceptions with the default cluster domain written in.
sc_sed domain-own "s/(!h.endsWith('.' + request.namespace + '.svc.corp.example.internal')/(!h.endsWith('.' + request.namespace + '.svc.cluster.local')/" "$WORK/bootstrap-scope-domain.yaml" "$FIXTURES/scope-domain-admission-cases.yaml"
sc_sed domain-wild "s/(h != '\*.' + request.namespace + '.svc.corp.example.internal'/(h != '*.' + request.namespace + '.svc.cluster.local'/g" "$WORK/bootstrap-scope-domain.yaml" "$FIXTURES/scope-domain-admission-cases.yaml"
# A ServiceEntry exported by name to a listed tenant's namespace: the rule
# off; also for an export to its own namespace; without the tenant's name;
# without the names that start with it and "-"; any name that starts with
# it; for every kind; the message of another rule; also with "*" or with
# "~" in exportTo (istiod then ignores the names).
sc_sed ex-off "s/ || variables.routeParentBad || variables.seExportBad)/ || variables.routeParentBad)/"
sc_sed ex-own "s/object.spec.exportTo.exists(e, e != request.namespace \&\&/object.spec.exportTo.exists(e,/"
sc_sed ex-eq "s/exists(t, e == t || e.startsWith(t + '-'))/exists(t, e.startsWith(t + '-'))/"
sc_sed ex-prefix "s/exists(t, e == t || e.startsWith(t + '-'))/exists(t, e == t)/"
sc_sed ex-dash "s/e.startsWith(t + '-')/e.startsWith(t)/"
sc_sed ex-kind "s/object.kind == 'ServiceEntry' \&\& has(object.spec) \&\& has(object.spec.exportTo)/has(object.spec) \&\& has(object.spec.exportTo)/"
sc_sed ex-msg "s/variables.seExportBad ?/false ?/"
sc_sed ex-star "s/!('\*' in object.spec.exportTo) \&\& !('~' in object.spec.exportTo) \&\&/!('~' in object.spec.exportTo) \&\&/"
sc_sed ex-none "s/!('\*' in object.spec.exportTo) \&\& !('~' in object.spec.exportTo) \&\&/!('*' in object.spec.exportTo) \&\&/"
# Hosts compared as written, or only a VirtualService's in lower case.
sc_sed hosts-lower "s/object.spec.hosts.map(h, h.lowerAscii()) : \[\]/object.spec.hosts : []/"
sc_sed hosts-lower-se "s/object.spec.hosts.map(h, h.lowerAscii()) : \[\]/(object.kind == 'VirtualService' ? object.spec.hosts.map(h, h.lowerAscii()) : object.spec.hosts) : []/"
# The annotation rule for every kind, not only the Istio ones.
sc_sed internal-any-kind "s/object.apiVersion.startsWith('networking.istio.io\/') \&\& has(object.metadata.annotations) \&\&/has(object.metadata.annotations) \&\&/"
# The Route policy: its host rule back to every tenant; the deeper wildcard,
# the parent domains, the wildcard extra hostnames and the dotted labels
# under them each left out.
sc_sed host "s/variables.tenantDomains.exists(d, h.endsWith('.' + d))/h.endsWith('.apis.example.com')/"
sc_sed deep-wild "s/ || h.substring(2).endsWith('.' + d))/)/"
sc_sed parents "s/ || h.substring(2) in variables.parents//"
sc_sed wild-cover "s/ || variables.wild.exists(w, h.substring(1).endsWith(w))//" "$WORK/bootstrap-scope-wild.yaml" "$FIXTURES/scope-wild-admission-cases.yaml"
sc_sed wild-host "s/ || variables.wild.exists(w, h.endsWith(w))//" "$WORK/bootstrap-scope-wild.yaml" "$FIXTURES/scope-wild-admission-cases.yaml"
sc_sed wild-label "s/(size(variables.wild) > 0 ||/(/" "$WORK/bootstrap-scope-wild.yaml" "$FIXTURES/scope-wild-admission-cases.yaml"
sc_sed tenant-label "s/variables.genLabel.endsWith('.' + t) || //" "$WORK/bootstrap-scope-two.yaml" "$FIXTURES/scope-two-admission-cases.yaml"
# tenant-kinds' wildcard rule over the Service domain, with the default
# domain written in.
sc_sed tk-over-domain "/!h.contains('.') || h.substring(1).endsWith(/s/|| '.svc.corp.example.internal'.endsWith(h.substring(1))/|| '.svc.cluster.local'.endsWith(h.substring(1))/" "$WORK/bootstrap-scope-domain.yaml" "$FIXTURES/scope-domain-admission-cases.yaml"
sc_sed tr-mid-dot "s/variables.genLabel.contains('.' + t + '.')/variables.genLabel.contains(t + '.')/"
# A team's Gateway API Gateway: the rule on the names istiod gives it left
# out; each class that keeps <name>; the unmanaged Gateway and each of its
# two forms; the old object's names, and the compare name by name; each
# annotation and the default name.
sc_sed gwname-off 's/- expression: "!variables.gwNameBad"/- expression: "true"/'
sc_sed gwname-kind "s/object.kind != 'Gateway' || !object.apiVersion.startsWith('gateway.networking.k8s.io\/') ? \[\] :/!object.apiVersion.startsWith('gateway.networking.k8s.io\/') ? [] :/"
sc_sed gwname-group "s/object.kind != 'Gateway' || !object.apiVersion.startsWith('gateway.networking.k8s.io\/') ? \[\] :/object.kind != 'Gateway' ? [] :/"
sc_sed gwname-waypoint "s/\['istio-waypoint', 'istio-east-west'/['istio-east-west'/"
sc_sed gwname-eastwest "s/'istio-waypoint', 'istio-east-west', /'istio-waypoint', /"
sc_sed gwname-agent "s/, 'istio-agentgateway'\]/]/"
sc_sed gwname-unmanaged 's/has(g.spec) \&\& has(g.spec.addresses) \&\& (size/false \&\& (size/'
sc_sed gwname-two 's/(size(g.spec.addresses) > 1 || size/(size/'
sc_sed gwname-size1 "s/ || size(g.spec.addresses) == 1 \&\& has(g.spec.addresses\[0\].type)/ || has(g.spec.addresses[0].type)/"
sc_sed gwname-size0 "s/(size(g.spec.addresses) > 1 || size(g.spec.addresses) == 1 \&\&/(size(g.spec.addresses) != 1 || size(g.spec.addresses) == 1 \&\&/"
sc_sed gwname-contains "s/.filter(n, n.startsWith('mto-api-'))/.filter(n, n.contains('mto-api-'))/"
# The other rules that read a name mto-api-* read only its start too.
sc_sed identity-name-contains "s/has(object.metadata.name) \&\& object.metadata.name.startsWith('mto-api-') ||/has(object.metadata.name) \&\& object.metadata.name.contains('mto-api-') ||/"
sc_sed identity-contains "s/variables.podIds.exists(a, a.substring(3).startsWith('mto-api-')/variables.podIds.exists(a, a.contains('mto-api-')/"
sc_sed route-parent-contains "s/p.kind == 'Service' \&\& p.name.startsWith('mto-api-'))/p.kind == 'Service' \&\& p.name.contains('mto-api-'))/"
sc_sed reach-name-contains "s/|| variables.selector\[k\].startsWith('mto-api-'))/|| variables.selector[k].contains('mto-api-'))/"
sc_sed gwlabel-contains "s/(!variables.listedNs \&\& !variables.labels\[k\].startsWith('mto-api-'))/(!variables.listedNs \&\& !variables.labels[k].contains('mto-api-'))/"
sc_sed sa-contains "s/!(variables.serviceAccount.startsWith('mto-api-') || variables.oldServiceAccount.startsWith('mto-api-'))/!(variables.serviceAccount.contains('mto-api-') || variables.oldServiceAccount.contains('mto-api-'))/"
sc_sed gwname-ipaddr "s/g.spec.addresses\[0\].type != 'IPAddress'/true/"
sc_sed gwname-old 's/!(size(variables.gwNames) == 2 \&\& n in variables.gwNames\[1\])/true/'
sc_sed gwname-object 's/variables.gwNames\[0\].exists(n, !(size(variables.gwNames) == 2 \&\& n in variables.gwNames\[1\]))/size(variables.gwNames[0]) > 0 \&\& !(size(variables.gwNames) == 2 \&\& size(variables.gwNames[1]) > 0)/'
sc_sed gwname-override "s/\['gateway.istio.io\/name-override', 'gateway.istio.io\/service-account'\].map/['gateway.istio.io\/service-account'].map/"
sc_sed gwname-sa "s/\['gateway.istio.io\/name-override', 'gateway.istio.io\/service-account'\].map/['gateway.istio.io\/name-override'].map/"
sc_sed gwname-ann "s/has(g.metadata.annotations) \&\& a in g.metadata.annotations \&\& g.metadata.annotations\[a\] != '' ?/false ?/"
sc_sed gwname-empty "s/ \&\& g.metadata.annotations\[a\] != '' ?/ ?/"
sc_sed gwname-default "s/(has(g.metadata.name) ? g.metadata.name : '') +/'' +/"
# The Istio Gateway rules on every Gateway; the Gateway API Gateways out of
# the policy.
sc_sed istio-gw "s/\"object.kind == 'Gateway' \&\& object.apiVersion.startsWith('networking.istio.io\/')\"/\"object.kind == 'Gateway'\"/"
sc_sed gw-rule 's/resources: \["gateways", "httproutes"/resources: ["httproutes"/'
# Another tenant label key: the default key written in the listed
# namespaces' rule, in other-tenants' selector, and in the Gateway rule.
for k in "listedNs|s/namespaceObject.metadata.labels\[?'example.com\/team'\]/namespaceObject.metadata.labels[?'stakater.com\/tenant']/" \
  'other-sel|s/- { key: "example.com\/team", operator: NotIn/- { key: "stakater.com\/tenant", operator: NotIn/' \
  'gw-tenant|s/(!("example.com\/team" in variables.selector) || variables.selector\["example.com\/team"\]/(!("stakater.com\/tenant" in variables.selector) || variables.selector["stakater.com\/tenant"]/'; do
  sc_sed "key-${k%%|*}" "${k#*|}" "$WORK/bootstrap-scope-key.yaml" "$WORK/scope-key-cases.yaml"
done
check scope "$([ -z "$sc_msg" ] && echo 0 || echo 1)" "$sc_msg"

# --- 33. autohosts (story G.35, ADR-0009; mutation-tested) --------------------

# With gateway.automaticInternalHosts (autohosts-values.yaml), each API of a
# tenant on 1.3.0 gets the internal host <api>-<namespace>.<internalDomain>,
# with a reencrypt Route to its tenant's gateway. The parent refuses a host
# whose label is over 63 characters, that is a granted internal host, a
# shared host or an extra host name; of two APIs with one host, the older
# keeps it and the newer is refused. The API's status gives a reason that
# names no other tenant. team-b and team are on 1.3.0, team-a on 1.2.0,
# 1234 on 1.0.0: team-a gets none, and a line that says why; 1234 has no
# API, so no line. The parent keeps the host of every request, refused ones
# too, in the ConfigMap mto-api-gateway-auto-hosts, the parameter of the
# admission policy mto-api-gateway-auto-hosts
# (autohosts-admission-cases.yaml). And 1.3.0 with the switch off renders as
# 1.2.0, but the version.
au_msg=""
AC="$FIXTURES/autohosts-admission-cases.yaml"
I="apps.cluster.example.com"
L63=api-label-sixty-three-xxxxxxxxxxxxxx-team-b-integration-sandbox
L64=api-label-sixty-four-xxxxxxxxxxxxxxxx-team-b-integration-sandbox
# 1.3.0 with the switch off: team-b of the entry fixture (check 31) renders
# every object as on 1.2.0, but the version; its child is on the 1.3.0
# Template.
"$YQ" e '(.parameters.templateInstances[] | select(.metadata.namespace == "team-b-dev" and .metadata.name == "api-gateway") | .spec.parameters[] | select(.name == "version") | .value) = "1.3.0"' "$WORK/params-entry.yaml" > "$WORK/params-entry13.yaml"
PARAMS="$WORK/params-entry13.yaml" render_parent "$WORK/bootstrap-entry.yaml" "$WORK/parent-entry13.yaml"
PARAMS="$WORK/params-entry13.yaml" render_parent "$WORK/bootstrap-entry-certs.yaml" "$WORK/parent-entry13-certs.yaml"
API_LIST="$FIXTURES/entry-api-instances.txt" render_tenants "$WORK/entry13" "$WORK/params-entry13.yaml" "$WORK/parent-entry13.yaml" "$WORK/parent-entry13-certs.yaml"
OBJECTS="$WORK/objects.yaml"
got=$("$YQ" e 'select(.kind == "TemplateInstance" and .metadata.name == "api-gateway-policy-team-b") | .spec.templateRef.name' "$WORK/parent-entry13.yaml")
[ "$got" = "$CHILD13" ] || au_msg="$au_msg team-b's child on 1.3.0 is on [$got];"
n13=$(count "select(.metadata.labels[\"$VLABEL\"] == \"1.3.0\")" "$WORK"/entry13/{team,team-certs,api,child,child-routes}.yaml)
[ "$n13" -ge 20 ] || au_msg="$au_msg only $n13 objects carry $VLABEL=1.3.0;"
"$YQ" e "(select(.metadata.labels[\"$VLABEL\"] == \"1.3.0\") | .metadata.labels[\"$VLABEL\"]) = \"1.2.0\" | (select(.kind == \"ConfigMap\" and .data.version == \"1.3.0\") | .data.version) = \"1.2.0\"" "$WORK"/entry13/{team,team-certs,api,child,child-routes}.yaml > "$WORK/entry13/as12.yaml"
cat "$E"/{team,team-certs,api,child,child-routes}.yaml > "$WORK/entry/all.yaml"
sorted_docs "$WORK/entry13/as12.yaml" > "$WORK/entry13/as12.sorted.yaml"
sorted_docs "$WORK/entry/all.yaml" > "$WORK/entry/all.sorted.yaml"
same "$WORK/entry13/as12.sorted.yaml" "$WORK/entry/all.sorted.yaml" || au_msg="$au_msg 1.3.0 with the switch off differs from 1.2.0 by more than the version: $(diff "$WORK/entry/all.sorted.yaml" "$WORK/entry13/as12.sorted.yaml" | grep '^[<>]' | head -2 | tr '\n' ' ' || true);"
# The switch on: team-b and team on 1.3.0, team-a on 1.2.0, the two
# namespaces and the api requests of autohosts-instances.yaml. And the same
# with the switch off, for team-a and 1234.
for b in "" "-off"; do
  sw=true; [ -z "$b" ] || sw=false
  bootstrap "$WORK/bootstrap-auto$b.yaml" --api-versions "$VAP" --api-versions "$ROUTEAPI" -f "$FIXTURES/autohosts-values.yaml" --set gateway.automaticInternalHosts=$sw
  bootstrap "$WORK/bootstrap-auto$b-certs.yaml" --api-versions "$VAP" --api-versions "$ROUTEAPI" -f "$FIXTURES/autohosts-values.yaml" --set gateway.automaticInternalHosts=$sw --set gateway.tls.certManager.issuerRef.name=platform-ca
done
AUTO_FX="$FIXTURES/autohosts-instances.yaml" "$YQ" e '
  (.parameters.templateInstances[] | select(.spec.templateRef.name == "api-gateway" and (.metadata.namespace == "team-b-dev" or .metadata.namespace == "team-core")) | .spec.parameters[] | select(.name == "version") | .value) = "1.3.0"
  | (.parameters.templateInstances[] | select(.spec.templateRef.name == "api-gateway" and (.metadata.namespace | test("^team-a-"))) | .spec.parameters[] | select(.name == "version") | .value) = "1.2.0"
  | .parameters.tenantNamespaces += load(strenv(AUTO_FX)).namespaces
  | .parameters.templateInstances += load(strenv(AUTO_FX)).templateInstances' "$PARAMS" > "$WORK/params-auto.yaml"
"$YQ" e '.parameters.tenantNamespaces' "$WORK/params-auto.yaml" > "$WORK/namespaces-auto.yaml"
NAMESPACES="$WORK/namespaces-auto.yaml"
for b in "" "-off"; do
  PARAMS="$WORK/params-auto.yaml" render_parent "$WORK/bootstrap-auto$b.yaml" "$WORK/parent-auto$b.yaml"
  PARAMS="$WORK/params-auto.yaml" render_parent "$WORK/bootstrap-auto$b-certs.yaml" "$WORK/parent-auto$b-certs.yaml"
  API_LIST="$FIXTURES/autohosts-api-instances.txt" render_tenants "$WORK/auto$b" "$WORK/params-auto.yaml" "$WORK/parent-auto$b.yaml" "$WORK/parent-auto$b-certs.yaml"
done
OBJECTS="$WORK/objects.yaml"
A="$WORK/auto"
P="$WORK/parent-auto.yaml"
# The parent: each refused automatic host with its reason, and the tenants
# below 1.3.0.
au_skip() { "$YQ" e "select(.metadata.name == \"$RELEASE-skipped-tenants\")" "${2:-$P}" | K="$1" "$YQ" e '.data[strenv(K)] // ""' -; } # au_skip <key> [parent render]
for want in "team-b.internalHosts|granted-team-b-dev.$I: the automatic internal host of API team-b-dev/granted is also granted to team-b in gateway.internalHosts" \
            "team-b.internalHosts|sharedhost-team-b-dev.$I: the automatic internal host of API team-b-dev/sharedhost is also a shared host in gateway.sharedHosts" \
            "team-b.internalHosts|extrahost-team-b-dev.$I: the automatic internal host of API team-b-dev/extrahost overlaps the extra host name extrahost-team-b-dev.$I of tenant team" \
            "team.internalHosts|shop-team-b-dev.$I: the automatic internal host of API b-dev/shop-team is also that of API team-b-dev/shop, an older request, which keeps it" \
            "team-b.internalHosts|$L64.$I: the automatic internal host of API team-b-integration-sandbox/api-label-sixty-four-xxxxxxxxxxxxxxxx is not one DNS label of at most 63 characters under $I ($L64 has 64 characters)" \
            "team-a.automaticInternalHosts|automatic internal hosts need version 1.3.0 or later of the tenant's gateway; it uses 1.2.0"; do
  grep -qF -- "${want#*|}" <<< "$(au_skip "${want%%|*}")" || au_msg="$au_msg $want not listed;"
done
# 1234 (1.0.0) has no api request: no line.
got=$(for k in team-b.internalHosts team.internalHosts team-b.automaticInternalHosts team.automaticInternalHosts 1234.automaticInternalHosts; do echo "$k=$(au_skip "$k" | grep -c . || true)"; done | csv)
[ "$got" = "team-b.internalHosts=4,team.internalHosts=1,team-b.automaticInternalHosts=0,team.automaticInternalHosts=0,1234.automaticInternalHosts=0" ] || au_msg="$au_msg skipped-tenants lines [$got];"
# The ConfigMap: the host of every request whose label is one DNS label of
# at most 63 characters, accepted or refused, kept or not, with the request
# that holds it: a refused API's (borrowed, readsvalue, and the three
# Template Operator refuses), a host the platform uses (granted, sharedhost,
# extrahost), the host of two requests with the older (shop-team-b-dev);
# not the label of 64. None with the switch off; empty, but there, with no
# API on 1.3.0.
au_cm() { "$YQ" e 'select(.kind == "ConfigMap" and .metadata.name == "mto-api-gateway-auto-hosts") | .metadata.namespace + " " + ((.data // {}) | to_entries | map(.key + "=" + .value) | join(","))' "$1"; }
want_cm="$NS $L63.$I=team-b-integration-sandbox/api-label-sixty-three-xxxxxxxxxxxxxx"
for x in auto1 autodash borrowed both catalog core:corea core:coreb dashboth dotdot emptyvalue extrahost granted madeup mtls plain readsvalue rllocked sharedhost shop unknownparam; do
  case "$x" in core:*) want_cm="$want_cm,${x#core:}-team-core.$I=team-core/${x#core:}" ;; *) want_cm="$want_cm,$x-team-b-dev.$I=team-b-dev/$x" ;; esac
done
[ "$(au_cm "$P")" = "$want_cm" ] || au_msg="$au_msg mto-api-gateway-auto-hosts [$(au_cm "$P")];"
[ -z "$(au_cm "$WORK/parent-auto-off.yaml")" ] || au_msg="$au_msg mto-api-gateway-auto-hosts with the switch off;"
"$YQ" e '(.parameters.templateInstances[] | select(.spec.templateRef.name == "api-gateway") | .spec.parameters[] | select(.name == "version" and .value == "1.3.0") | .value) = "1.2.0"' "$WORK/params-auto.yaml" > "$WORK/params-auto12.yaml"
render "$WORK/parent-auto.yaml.tpl" "$WORK/parent-auto.yaml.ti" "$WORK/parent-auto12.yaml" -resolved "$WORK/params-auto12.yaml"
[ "$(au_cm "$WORK/parent-auto12.yaml")" = "$NS " ] || au_msg="$au_msg with no tenant on 1.3.0, mto-api-gateway-auto-hosts is [$(au_cm "$WORK/parent-auto12.yaml")], want there and empty;"
# team-b's gateway: the entry listener, one reencrypt Route per internal
# host (granted, then automatic), the status.
TB="$A/team/team-b-dev.api-gateway.yaml"
got=$("$YQ" e 'select(.kind == "Gateway") | .spec.listeners[] | .name + "=" + (.hostname // "")' "$TB" | csv)
[ "$got" = "tenant=*.team-b.$BASE,entry=" ] || au_msg="$au_msg team-b listeners [$got];"
want_hosts="$L63.$I,auto1-team-b-dev.$I,autodash-team-b-dev.$I,billing-team-b.$I,both-team-b-dev.$I,catalog-team-b-dev.$I,dashboth-team-b-dev.$I,granted-team-b-dev.$I,mtls-team-b-dev.$I,plain-team-b-dev.$I,rllocked-team-b-dev.$I,shop-team-b-dev.$I"
got=$(per_doc 'select(.kind == "Route") | .spec.host + (.spec.path // "")' "$TB" | csv)
[ "$got" = "$want_hosts" ] || au_msg="$au_msg team-b Routes [$got];"
[ "$(per_doc 'select(.kind == "Route") | .metadata.name' "$TB" | sort -u | grep -c .)" = 12 ] || au_msg="$au_msg the Route names are not unique;"
au_form() { per_doc 'select(.kind == "Route") | (.metadata.labels["api-gateway.stakater.com/managed"] // "-") + "|" + (.metadata.labels["stakater.com/tenant"] // "-") + "|" + (.spec.path // "") + "|" + .spec.tls.termination + "|" + .spec.tls.insecureEdgeTerminationPolicy + "|" + .spec.to.kind + "/" + .spec.to.name + "|" + (.spec.port.targetPort | tostring) + "|" + .spec.wildcardPolicy + "|" + .metadata.labels["api-gateway.stakater.com/version"] + "|" + (.metadata.name | test("^mto-api-entry-[0-9a-f]{10}$") | tostring) + "|" + (.metadata.annotations["api-gateway.stakater.com/host"] == .spec.host | tostring) + "|" + (.spec.tls | keys | sort | join(";"))' "$1" | sort -u | csv; }
want_form="true|team-b||reencrypt|None|Service/mto-api-gateway-istio|443|None|1.3.0|true|true|insecureEdgeTerminationPolicy;termination"
[ "$(au_form "$TB")" = "$want_form" ] || au_msg="$au_msg team-b Route form [$(au_form "$TB")];"
got=$("$YQ" e 'select(.kind == "ConfigMap" and .data.status) | .data.internalHosts' "$TB")
[ "$got" = "billing-team-b.$I,granted-team-b-dev.$I,$L63.$I,auto1-team-b-dev.$I,autodash-team-b-dev.$I,both-team-b-dev.$I,catalog-team-b-dev.$I,dashboth-team-b-dev.$I,mtls-team-b-dev.$I,plain-team-b-dev.$I,rllocked-team-b-dev.$I,shop-team-b-dev.$I" ] || au_msg="$au_msg team-b status internalHosts [$got];"
got=$(per_doc 'select(.kind == "Route") | .spec.host + (.spec.path // "")' "$A/team/team-core.gw.yaml" | csv)
[ "$got" = "corea-team-core.$I,coreb-team-core.$I" ] || au_msg="$au_msg team's Routes [$got];"
got=$(per_doc 'select(.kind == "Route") | .spec.host + (.spec.path // "")' "$A/team/team-a-test.edge.yaml" | csv)
[ "$got" = "sharedhost-team-b-dev.$I/s" ] || au_msg="$au_msg team-a's Routes on 1.2.0 [$got];"
got=$(per_doc 'select(.kind == "Route") | .spec.host' "$WORK/auto-off/team/team-b-dev.api-gateway.yaml" | csv)
[ "$got" = "billing-team-b.$I,granted-team-b-dev.$I" ] || au_msg="$au_msg team-b's Routes with the switch off [$got];"
bad=$(listener_violations "$A/team.yaml" | csv)
[ -z "$bad" ] || au_msg="$au_msg listener violations [$bad];"
v=$(reserved_violations "$A/team.yaml" "$A/team-certs.yaml" "$A/api.yaml" "$A/child.yaml" | awk 'NR <= 5' | csv)
[ -z "$v" ] || au_msg="$au_msg $v;"
# Below 1.3.0 the switch changes nothing: team-a (1.2.0) and 1234 (1.0.0)
# render every object as with the switch off.
n=0
for f in "$A"/team/team-a-*.yaml "$A"/team-certs/team-a-*.yaml "$A"/api/team-a-*.yaml "$A"/team/n1234.*.yaml "$A"/child/api-gateway-policy-team-a.yaml "$A"/child-routes/api-gateway-policy-team-a.yaml "$A"/child/api-gateway-policy-1234.yaml; do
  n=$((n + 1))
  same "$f" "$WORK/auto-off/${f#"$A/"}" || au_msg="$au_msg ${f#"$A/"} changed by the switch;"
done
[ "$n" -ge 20 ] || au_msg="$au_msg only $n files of team-a and 1234 compared;"
# The API requests: each status as listed, the hosts, the URLs, the notes.
# url is the first host the API answers on: its host, or with host "-" its
# internalHost, else its automatic host; internalUrl the second one, from
# 1.2.0; automaticUrl the automatic host, from 1.3.0. A note on a refused
# automatic host names no other tenant: not the API that keeps the host,
# not the tenant the platform gave it to.
while read -r ns name want; do
  case "$ns" in ''|'#'*) continue ;; esac
  case "$want" in ok|refused) ;; *) continue ;; esac
  got=$("$YQ" e "select(.kind == \"ConfigMap\" and .metadata.name == \"api.$name\") | .data.status" "$A/api/$ns.$name.yaml")
  [ "$got" = "$want" ] || au_msg="$au_msg api $ns/$name is [$got], want $want;"
done < "$FIXTURES/autohosts-api-instances.txt"
au_api_of() { # au_api_of <api render> -> host names | url | internalUrl | automaticUrl | internalHostNote
  { "$YQ" e 'select(.kind == "HTTPRoute") | .spec.hostnames | join(" ")' "$1"; echo "|"
    "$YQ" e 'select(.kind == "ConfigMap")' "$1" | "$YQ" e '(.data.url // "-") + "|" + (.data.internalUrl // "-") + "|" + (.data.automaticUrl // "-") + "|" + (.data.internalHostNote // "-")' -; } | tr -d '\n'
}
au_api() { au_api_of "$A/api/$1.$2.yaml"; } # au_api <namespace> <name>
P1="the platform has given this host to another use"
for want in "team-b-dev|auto1|auto1.team-b.$BASE auto1-team-b-dev.$I|https://auto1.team-b.$BASE/auto1|https://auto1-team-b-dev.$I/auto1|https://auto1-team-b-dev.$I/auto1|-" \
            "team-b-dev|autodash|autodash-team-b-dev.$I|https://autodash-team-b-dev.$I/autodash|-|https://autodash-team-b-dev.$I/autodash|-" \
            "team-b-dev|both|both.team-b.$BASE billing-team-b.$I both-team-b-dev.$I|https://both.team-b.$BASE/both|https://billing-team-b.$I/both|https://both-team-b-dev.$I/both|-" \
            "team-b-dev|dashboth|billing-team-b.$I dashboth-team-b-dev.$I|https://billing-team-b.$I/dashboth|https://dashboth-team-b-dev.$I/dashboth|https://dashboth-team-b-dev.$I/dashboth|-" \
            "team-b-integration-sandbox|api-label-sixty-three-xxxxxxxxxxxxxx|$L63.$I|https://$L63.$I/l63|-|https://$L63.$I/l63|-" \
            "team-a-dev|orders|orders.team-a.$BASE|https://orders.team-a.$BASE/orders/v2|-|-|-" \
            "team-b-dev|shop|shop.team-b.$BASE shop-team-b-dev.$I|https://shop.team-b.$BASE/shop|https://shop-team-b-dev.$I/shop|https://shop-team-b-dev.$I/shop|-" \
            "b-dev|shop-team|shop-team.team.$BASE|https://shop-team.team.$BASE/shop-team|-|-|shop-team-b-dev.$I: another, older API already has this automatic internal host" \
            "team-b-dev|granted|granted.team-b.$BASE|https://granted.team-b.$BASE/granted|-|-|granted-team-b-dev.$I: $P1" \
            "team-b-dev|sharedhost|sharedhost.team-b.$BASE|https://sharedhost.team-b.$BASE/sharedhost|-|-|sharedhost-team-b-dev.$I: $P1" \
            "team-b-dev|extrahost|extrahost.team-b.$BASE|https://extrahost.team-b.$BASE/extrahost|-|-|extrahost-team-b-dev.$I: $P1"; do
  IFS='|' read -r ns name rest <<< "$want"
  [ "$(au_api "$ns" "$name")" = "$rest" ] || au_msg="$au_msg api $ns/$name [$(au_api "$ns" "$name")], want [$rest];"
done
got=$("$YQ" e 'select(.kind == "ConfigMap") | .data.reason' "$A/api/team-b-integration-sandbox.api-label-sixty-four-xxxxxxxxxxxxxxxx.yaml")
[ "$got" = "host \"-\" means the API answers only on its internal host: set internalHost; its automatic internal host is refused: $L64.$I: $L64 is not one DNS label of at most 63 characters (it has 64)" ] || au_msg="$au_msg the API with a label of 64 [$got];"
# The child (1.3.0): the API rule and the rate limit entry name the
# automatic host.
CB="$A/child/api-gateway-policy-team-b.yaml"
got=$(for n in auto1 autodash; do echo "$n=$(N="api.$n" "$YQ" e 'select(.kind == "AuthorizationPolicy" and .metadata.name == strenv(N)) | .spec.rules[].to[].operation.hosts[]' "$CB" | LC_ALL=C sort -u | paste -sd' ' -)"; done | csv)
[ "$got" = "auto1=auto1-team-b-dev.$I auto1-team-b-dev.$I:* auto1.team-b.$BASE auto1.team-b.$BASE:*,autodash=autodash-team-b-dev.$I autodash-team-b-dev.$I:*" ] || au_msg="$au_msg API rule hosts [$got];"
bad=$(rule_violations "$CB" | csv)
[ -z "$bad" ] || au_msg="$au_msg API rules not closed [$bad];"
got=$("$YQ" e 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-ratelimit") | .. | select(has("descriptor_value") and .descriptor_value == "auto1") | .headers[0].string_match.safe_regex.regex' "$CB")
[ "$got" = '^(?i:auto1\.team-b\.apis\.example\.com|auto1-team-b-dev\.apps\.cluster\.example\.com)\.?(:[0-9]+)?$' ] || au_msg="$au_msg rate limit host match for auto1 [$got];"
# Every new object validates against the CRDs.
cat "$TB" "$A/team/team-core.gw.yaml" "$A/api.yaml" "$CB" > "$WORK/auto-crs.yaml"
want_n=$(count 'select(.apiVersion != null and (.apiVersion | test("^(gateway\.networking\.k8s\.io|cert-manager\.io|security\.istio\.io|networking\.istio\.io|telemetry\.istio\.io|route\.openshift\.io)/")))' "$WORK/auto-crs.yaml")
(cd "$REPO_ROOT" && "$GO" run ./hack/crd-validate -min "$want_n" "$CRDS" "$WORK/auto-crs.yaml") > "$WORK/auto-crd.out" 2>&1 && grep -q "^OK $want_n " "$WORK/auto-crd.out" \
  || au_msg="$au_msg CRD validation: $(grep -v '^OK' "$WORK/auto-crd.out" | head -2 | tr '\n' ' ' || true)"
# Mutations of the parent: each refusal skipped, the older request not
# kept first, a host that only a served API holds (the old defect) or only an
# accepted one, a status reason that names the other tenant, a line for a
# tenant with no API, the version gate opened on 1.2.0, or the team Template
# given only the granted hosts, must change what this check reads: the
# ConfigMap, team-b's Routes, the skipped-tenants lines, or an API's status
# (au_obs).
AU_OBS_APIS="team-b-dev.auto1 team-b-dev.shop b-dev.shop-team team-b-dev.granted team-b-dev.sharedhost team-b-dev.extrahost team-b-integration-sandbox.api-label-sixty-four-xxxxxxxxxxxxxxxx"
au_obs() { # au_obs <parent render> -> one line per value this check reads
  local f k
  au_cm "$1"
  pick "$1" Template api-gateway > "$WORK/obs-team.tpl"
  render "$WORK/obs-team.tpl" "$A/team/team-b-dev.api-gateway.ti" "$WORK/obs-team-b.yaml"
  per_doc 'select(.kind == "Route") | .spec.host' "$WORK/obs-team-b.yaml" | csv
  for k in team-b.internalHosts team.internalHosts team-a.automaticInternalHosts 1234.automaticInternalHosts team-b.automaticInternalHosts team.automaticInternalHosts; do
    printf '%s=%s\n' "$k" "$(au_skip "$k" "$1" | csv)"
  done
  pick "$1" Template api > "$WORK/obs-api.tpl"
  for f in $AU_OBS_APIS; do
    render "$WORK/obs-api.tpl" "$A/api/$f.ti" "$WORK/obs-api.yaml"
    printf '%s %s|%s\n' "$f" "$(au_api_of "$WORK/obs-api.yaml")" "$("$YQ" e 'select(.kind == "ConfigMap") | .data.reason // "-"' "$WORK/obs-api.yaml")"
  done
}
au_base=$(au_obs "$P")
[ "$(sed -n 2p <<< "$au_base")" = "$want_hosts" ] || au_msg="$au_msg au_obs reads team-b's Routes as [$(sed -n 2p <<< "$au_base")];"
au_mut_parent() { # au_mut_parent <label> <sed script>
  sed "$2" "$WORK/parent-auto.yaml.tpl" > "$WORK/mut-auto.yaml.tpl"
  if cmp -s "$WORK/mut-auto.yaml.tpl" "$WORK/parent-auto.yaml.tpl"; then au_msg="$au_msg mutation $1: the pattern no longer matches;"; return; fi
  render "$WORK/mut-auto.yaml.tpl" "$WORK/parent-auto.yaml.ti" "$WORK/mut-auto.yaml" -resolved "$WORK/params-auto.yaml"
  [ "$(au_obs "$WORK/mut-auto.yaml")" != "$au_base" ] || au_msg="$au_msg mutation $1 not caught;"
}
au_mut_parent length 's/(gt (len $c.label) 63)/false/'
au_mut_parent granted 's/{{- if hasKey $ihTenants $c.h }}/{{- if false }}/'
au_mut_parent shared 's/else if hasKey $shCount $c.h/else if false/'
au_mut_parent duplicate 's/{{- if and (not $why) (hasKey $autoHosts $c.h) }}/{{- if false }}/'
au_mut_parent extra 's/{{- if $o.x }}{{ $why = printf "the automatic internal host of API %s overlaps/{{- if false }}{{ $why = printf "the automatic internal host of API %s overlaps/'
au_mut_parent age 's/(printf "%s|%s" (toString (dig "metadata" "creationTimestamp" "" $ti)) $c.id)/(printf "|%s" $c.id)/'
au_mut_parent reserve-served '/{{- if not (hasKey $autoHosts $c.h) }}{{ $_ := set $autoHosts $c.h $c.id }}{{ end }}/d; s/{{- $mine = append $mine $h }}/{{- $mine = append $mine $h }}{{ $_ := set $autoHosts $h $id }}/'
au_mut_parent reserve-accepted 's/{{- if not (hasKey $autoHosts $c.h) }}{{ $_ := set $autoHosts $c.h $c.id }}{{ end }}/{{- if and (not $why) (not (hasKey $autoHosts $c.h)) }}{{ $_ := set $autoHosts $c.h $c.id }}{{ end }}/'
au_mut_parent note 's/(dict "why" $note)/(dict "why" (printf "%s: %s" $c.h $why))/'
au_mut_parent live 's/{{- if and $autoOn (hasKey $liveApi $t) (semverCompare "<1.3.0" $v) }}/{{- if and $autoOn (semverCompare "<1.3.0" $v) }}/'
au_mut_parent gate 's/{{- if semverCompare ">=1.3.0" (get $ownerVersion $t) }}/{{- if semverCompare ">=1.2.0" (get $ownerVersion $t) }}/'
au_mut_parent team 's/value: {{ toJson $gwInternalOf }}/value: {{ toJson $internalOf }}/'
# Mutations of the api Template: an API that drops its automatic host, a
# host "-" that needs internalHost, or a status with no automaticUrl, must
# change auto1 or autodash. Unchanged, the Template renders both as before.
for n in auto1 autodash; do
  render "$A/api.tpl" "$A/api/team-b-dev.$n.ti" "$WORK/mut-auto-api-$n.yaml"
  same "$WORK/mut-auto-api-$n.yaml" "$A/api/team-b-dev.$n.yaml" || au_msg="$au_msg the api Template renders $n differently with no mutation;"
done
for m in 's/{{- if $auto }}{{ $hosts = append $hosts $auto }}{{ end -}}/{{- if false }}{{ end -}}/' \
         's/{{- else if and (not $ih) (not $auto) -}}/{{- else if not $ih -}}/' \
         '/automaticUrl: {{/d'; do
  sed "$m" "$A/api.tpl" > "$WORK/mut-auto-api.tpl"
  if cmp -s "$WORK/mut-auto-api.tpl" "$A/api.tpl"; then au_msg="$au_msg mutation [$m]: the pattern no longer matches;"; continue; fi
  got=""
  for n in auto1 autodash; do
    render "$WORK/mut-auto-api.tpl" "$A/api/team-b-dev.$n.ti" "$WORK/mut-auto-api-$n.yaml"
    same "$WORK/mut-auto-api-$n.yaml" "$A/api/team-b-dev.$n.yaml" || got=changed
  done
  [ "$got" = changed ] || au_msg="$au_msg mutation [$m] not caught;"
done
# The admission policy: there with the switch only, bound with its
# ConfigMap; every case passes on the policy alone and on the whole chart.
got=$(per_doc 'select(.metadata.name == "mto-api-gateway-auto-hosts") | .kind' "$WORK/bootstrap-auto.yaml" | csv)
[ "$got" = "ValidatingAdmissionPolicy,ValidatingAdmissionPolicyBinding" ] || au_msg="$au_msg the policy and its binding [$got];"
[ "$(count 'select(.metadata.name == "mto-api-gateway-auto-hosts")' "$WORK/bootstrap-auto-off.yaml")" = 0 ] || au_msg="$au_msg the policy renders with the switch off;"
got=$("$YQ" e 'select(.metadata.name == "mto-api-gateway-auto-hosts")' "$WORK/bootstrap-auto.yaml" | "$YQ" e '(.spec.paramKind.apiVersion // "") + "/" + (.spec.paramKind.kind // "") + (.spec.failurePolicy // "") + (.spec.paramRef.namespace // "") + (.spec.paramRef.name // "") + (.spec.paramRef.parameterNotFoundAction // "") + ((.spec.validationActions // []) | join(","))' - | grep -v '^---$' | csv)
[ "$got" = "v1/ConfigMapFail,/${NS}mto-api-gateway-auto-hostsAllowDeny" ] || au_msg="$au_msg the policy's parameter and binding [$got];"
"$YQ" e 'select(.metadata.name == "mto-api-gateway-auto-hosts")' "$WORK/bootstrap-auto.yaml" > "$WORK/auto-vap.yaml"
n_cases=$("$YQ" e '.cases | length' "$AC")
for pol in "$WORK/auto-vap.yaml" "$WORK/bootstrap-auto.yaml"; do
  if ! "$WORK/vap-eval" -policies "$pol" -cases "$AC" -to "$to_sa" -params "$P" > "$WORK/vap-eval-auto.out" 2>&1; then
    au_msg="$au_msg admission ($(basename "$pol")): $(grep -v '^PASS' "$WORK/vap-eval-auto.out" | head -3 | tr '\n' ' ' || true)"
  fi
  [ "$(grep -c '^PASS' "$WORK/vap-eval-auto.out" || true)" = "$n_cases" ] || au_msg="$au_msg not every autohosts admission case passed on $(basename "$pol");"
done
# Mutations of the policy: each must fail a case (exit 1), not break the
# policy (exit 2).
for m in "s/h in variables.autoHosts)/false)/" \
         "s/h.substring(2) == \"$I\" \&\& size(variables.autoHosts) > 0/false/" \
         "s/\[variables.genLabel + '.' + \"$I\"\]/[]/" \
         "s/(size(variables.refused) == 0 || variables.kept)/(size(variables.refused) == 0)/" \
         "s/(!variables.ours || object.spec == oldObject.spec) \&\&/true \&\&/" \
         "s/check('update').allowed()/check('update').allowed() \&\& false/" \
         "s/parameterNotFoundAction: Allow/parameterNotFoundAction: Deny/"; do
  sed "$m" "$WORK/auto-vap.yaml" > "$WORK/auto-vap-mut.yaml"
  if cmp -s "$WORK/auto-vap-mut.yaml" "$WORK/auto-vap.yaml"; then au_msg="$au_msg policy mutation [$m]: the pattern no longer matches;"; continue; fi
  rc=0; "$WORK/vap-eval" -policies "$WORK/auto-vap-mut.yaml" -cases "$AC" -to "$to_sa" -params "$P" > /dev/null 2>&1 || rc=$?
  [ "$rc" = 1 ] || au_msg="$au_msg policy mutation [$m]: vap-eval exit $rc, want 1;"
done
unset NAMESPACES
check autohosts "$([ -z "$au_msg" ] && echo 0 || echo 1)" "$au_msg"

# --- 34. callerheaders (story G.34, ADR-0012; mutation-tested) ----------------

# A team's setting callerHeaders "off" (template version 1.4.0) turns off the
# two headers the gateway sets from the token (auth.headers.caller and
# .roles): the RequestAuthentication has no outputClaimToHeaders entry for
# them, and no such key when no claim header is left. The rest stays: the
# header filter still removes the caller's copies of both names, in both
# spellings; a claim header still can't map to them (settings-cases.yaml);
# the API rule still requires the caller claim; the rate limit reads the
# roles from the token. So with the setting off, every object of the child
# but the RequestAuthentication and the status line is as with it on. On
# 1.3.0, off is refused and the headers stay. And 1.4.0 with no setting (and
# no telemetry.defaultAccessLog) renders as 1.3.0, but the version.
# team-a (claim headers) and team-b (none valid) are on 1.4.0 with off, team
# on 1.3.0 with off, 1234 on 1.0.0.
ch_msg=""
if [ ! -s "$WORK/child-v14.tpl" ]; then
  ch_msg=" no child Template $CHILD14: the release does not ship 1.4.0;"
else
  cp "$PARAMS" "$WORK/params-ch.yaml"; cp "$PARAMS" "$WORK/params-ch-on.yaml"
  gw_set "$WORK/params-ch.yaml" team-a-test/edge version=1.4.0 callerHeaders=off
  gw_set "$WORK/params-ch.yaml" team-b-dev/api-gateway version=1.4.0 callerHeaders=off
  gw_set "$WORK/params-ch.yaml" team-core/gw version=1.3.0 callerHeaders=off
  gw_set "$WORK/params-ch-on.yaml" team-a-test/edge version=1.4.0 callerHeaders=on
  gw_set "$WORK/params-ch-on.yaml" team-b-dev/api-gateway version=1.4.0
  gw_set "$WORK/params-ch-on.yaml" team-core/gw version=1.3.0
  for v in ch ch-on; do
    PARAMS="$WORK/params-$v.yaml" render_parent "$WORK/bootstrap.yaml" "$WORK/parent-$v.yaml"
    PARAMS="$WORK/params-$v.yaml" render_parent "$WORK/bootstrap-certs.yaml" "$WORK/parent-$v-certs.yaml"
    render_tenants "$WORK/$v" "$WORK/params-$v.yaml" "$WORK/parent-$v.yaml" "$WORK/parent-$v-certs.yaml"
  done
  OBJECTS="$WORK/objects.yaml"
  C="$WORK/ch/child"; CO="$WORK/ch-on/child"
  got=$(per_doc 'select(.kind == "TemplateInstance") | .metadata.name + "=" + .spec.templateRef.name' "$WORK/parent-ch.yaml" | csv)
  [ "$got" = "api-gateway-policy-1234=$CHILD,api-gateway-policy-team-a=$CHILD14,api-gateway-policy-team-b=$CHILD14,api-gateway-policy-team=$CHILD13" ] || ch_msg="$ch_msg children [$got];"
  # The parent gives each child callerHeaders false only for a request on
  # 1.4.0 with off.
  got=$(per_doc 'select(.kind == "TemplateInstance") | .metadata.name + "=" + (.spec.parameters[] | select(.name == "settings") | .value | from_json | .callerHeaders | tostring)' "$WORK/parent-ch.yaml" | csv)
  [ "$got" = "api-gateway-policy-1234=true,api-gateway-policy-team-a=false,api-gateway-policy-team-b=false,api-gateway-policy-team=true" ] || ch_msg="$ch_msg callerHeaders the parent gives [$got];"
  # The token headers, per child: whether its rules have the key
  # outputClaimToHeaders, and the headers in it.
  ch_ra() { per_doc 'select(.kind == "RequestAuthentication") | .spec.jwtRules[] | (has("outputClaimToHeaders") | tostring) + "=" + ((.outputClaimToHeaders // []) | map(.header) | join(" "))' "$1" | sort -u | csv; }
  for want in "$C/api-gateway-policy-team-a.yaml|true=x-client x-subject" \
              "$C/api-gateway-policy-team-b.yaml|false=" \
              "$C/api-gateway-policy-team.yaml|true=x-sub x-roles" \
              "$C/api-gateway-policy-1234.yaml|true=x-sub x-roles" \
              "$CO/api-gateway-policy-team-a.yaml|true=x-sub x-roles x-client x-subject" \
              "$CO/api-gateway-policy-team-b.yaml|true=x-sub x-roles"; do
    f="${want%%|*}"
    [ "$(ch_ra "$f")" = "${want#*|}" ] || ch_msg="$ch_msg ${f#"$WORK/"}: token headers [$(ch_ra "$f")], want [${want#*|}];"
  done
  # The child obeys callerHeaders false only from 1.4.0: team-a's instance
  # (off) through the 1.3.0 child still sets both headers.
  OBJECTS="$WORK/ch/objects.yaml" render "$WORK/child-v13.tpl" "$C/api-gateway-policy-team-a.ti" "$WORK/ch-v13-off.yaml"
  got=$(ch_ra "$WORK/ch-v13-off.yaml")
  [ "$got" = "true=x-sub x-roles x-client x-subject" ] || ch_msg="$ch_msg callerHeaders false through the 1.3.0 child: token headers [$got], want [true=x-sub x-roles x-client x-subject];"
  # The header filter still removes the caller's copies of both names.
  got=$(strip_of "$C/api-gateway-policy-team-a.yaml"); want="x-sub,x_sub,x-roles,x_roles,x-client,x_client,x-subject,x_subject,x-old-client,x_old_client"
  [ "$got" = "$want" ] || ch_msg="$ch_msg team-a strip with the headers off [$got] want [$want];"
  got=$(strip_of "$C/api-gateway-policy-team-b.yaml"); want="x-sub,x_sub,x-roles,x_roles,x-team-b,x_team_b,x-old-client,x_old_client"
  [ "$got" = "$want" ] || ch_msg="$ch_msg team-b strip with the headers off [$got] want [$want];"
  # Every other object as with the headers on: the filter, the API rules
  # (the caller claim required), the rate limit, the Telemetry, the status
  # but its settings line.
  ch_rest() { "$YQ" e '(select(.kind == "RequestAuthentication") | .spec.jwtRules[]) |= del(.outputClaimToHeaders) | (select(.kind == "ConfigMap" and .metadata.name == "mto-api-gateway-apis") | .data) |= del(.settings)' "$1" > "$2"; }
  for t in team-a team-b; do
    ch_rest "$C/api-gateway-policy-$t.yaml" "$WORK/ch-rest-off.yaml"
    ch_rest "$CO/api-gateway-policy-$t.yaml" "$WORK/ch-rest-on.yaml"
    [ "$(count 'select(.kind != null)' "$WORK/ch-rest-off.yaml")" -ge 5 ] || ch_msg="$ch_msg $t: the child has too few objects;"
    same "$WORK/ch-rest-off.yaml" "$WORK/ch-rest-on.yaml" || ch_msg="$ch_msg $t: the headers off change more than the token headers and the status: $(diff "$WORK/ch-rest-on.yaml" "$WORK/ch-rest-off.yaml" | grep '^[<>]' | head -2 | tr '\n' ' ' || true);"
  done
  bad=$(rule_violations "$C/api-gateway-policy-team-a.yaml" "$C/api-gateway-policy-team-b.yaml" | csv)
  [ -z "$bad" ] || ch_msg="$ch_msg API rules not closed with the headers off [$bad];"
  rl=$("$YQ" e 'select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-ratelimit")' "$C/api-gateway-policy-team-a.yaml")
  { grep -q 'envoy.filters.http.jwt_authn' <<< "$rl" && ! grep -q 'x-roles\|x_roles' <<< "$rl"; } || ch_msg="$ch_msg team-a's rate limit does not read the roles from the token alone;"
  # The status.
  st_of() { K="$2" "$YQ" e 'select(.kind == "ConfigMap" and .metadata.name == "mto-api-gateway-apis") | .data[strenv(K)]' "$1"; } # st_of <child render> <key>
  [ "$(st_of "$C/api-gateway-policy-team-b.yaml" settings)" = "callerHeaders: off" ] || ch_msg="$ch_msg team-b settings [$(st_of "$C/api-gateway-policy-team-b.yaml" settings)];"
  [ "$(st_of "$C/api-gateway-policy-team-a.yaml" settings | tail -1)" = "callerHeaders: off" ] || ch_msg="$ch_msg team-a settings [$(st_of "$C/api-gateway-policy-team-a.yaml" settings | csv)];"
  ! grep -q callerHeaders <<< "$(st_of "$CO/api-gateway-policy-team-a.yaml" settings)" || ch_msg="$ch_msg team-a with the headers on lists callerHeaders;"
  got=$(st_of "$C/api-gateway-policy-team.yaml" refusedSettings)
  [ "$got" = "callerHeaders: off needs version 1.4.0 or later of the gateway; it uses 1.3.0, so the gateway still sets the caller and roles headers" ] || ch_msg="$ch_msg team on 1.3.0: refusedSettings [$got];"
  # Every object validates against the CRDs, the RequestAuthentication with
  # no outputClaimToHeaders too.
  cat "$C/api-gateway-policy-team-a.yaml" "$C/api-gateway-policy-team-b.yaml" > "$WORK/ch-crs.yaml"
  want_n=$(count 'select(.apiVersion != null and (.apiVersion | test("^(gateway\.networking\.k8s\.io|cert-manager\.io|security\.istio\.io|networking\.istio\.io|telemetry\.istio\.io|route\.openshift\.io)/")))' "$WORK/ch-crs.yaml")
  (cd "$REPO_ROOT" && "$GO" run ./hack/crd-validate -min "$want_n" "$CRDS" "$WORK/ch-crs.yaml") > "$WORK/ch-crd.out" 2>&1 && grep -q "^OK $want_n " "$WORK/ch-crd.out" \
    || ch_msg="$ch_msg CRD validation: $(grep -v '^OK' "$WORK/ch-crd.out" | head -2 | tr '\n' ' ' || true)"
  # 1.4.0 with no setting: team-b of the entry fixture (check 31) renders
  # every object as on 1.3.0 (check 33), but the version.
  "$YQ" e '(.parameters.templateInstances[] | select(.metadata.namespace == "team-b-dev" and .metadata.name == "api-gateway") | .spec.parameters[] | select(.name == "version") | .value) = "1.4.0"' "$WORK/params-entry.yaml" > "$WORK/params-entry14.yaml"
  PARAMS="$WORK/params-entry14.yaml" render_parent "$WORK/bootstrap-entry.yaml" "$WORK/parent-entry14.yaml"
  PARAMS="$WORK/params-entry14.yaml" render_parent "$WORK/bootstrap-entry-certs.yaml" "$WORK/parent-entry14-certs.yaml"
  API_LIST="$FIXTURES/entry-api-instances.txt" render_tenants "$WORK/entry14" "$WORK/params-entry14.yaml" "$WORK/parent-entry14.yaml" "$WORK/parent-entry14-certs.yaml"
  OBJECTS="$WORK/objects.yaml"
  got=$("$YQ" e 'select(.kind == "TemplateInstance" and .metadata.name == "api-gateway-policy-team-b") | .spec.templateRef.name' "$WORK/parent-entry14.yaml")
  [ "$got" = "$CHILD14" ] || ch_msg="$ch_msg team-b's child on 1.4.0 is on [$got];"
  n14=$(count "select(.metadata.labels[\"$VLABEL\"] == \"1.4.0\")" "$WORK"/entry14/{team,team-certs,api,child,child-routes}.yaml)
  [ "$n14" -ge 20 ] || ch_msg="$ch_msg only $n14 objects carry $VLABEL=1.4.0;"
  "$YQ" e "(select(.metadata.labels[\"$VLABEL\"] == \"1.4.0\") | .metadata.labels[\"$VLABEL\"]) = \"1.3.0\" | (select(.kind == \"ConfigMap\" and .data.version == \"1.4.0\") | .data.version) = \"1.3.0\"" "$WORK"/entry14/{team,team-certs,api,child,child-routes}.yaml > "$WORK/entry14/as13.yaml"
  cat "$WORK"/entry13/{team,team-certs,api,child,child-routes}.yaml > "$WORK/entry13/all.yaml"
  sorted_docs "$WORK/entry14/as13.yaml" > "$WORK/entry14/as13.sorted.yaml"
  sorted_docs "$WORK/entry13/all.yaml" > "$WORK/entry13/all.sorted.yaml"
  same "$WORK/entry14/as13.sorted.yaml" "$WORK/entry13/all.sorted.yaml" || ch_msg="$ch_msg 1.4.0 with no setting differs from 1.3.0 by more than the version: $(diff "$WORK/entry13/all.sorted.yaml" "$WORK/entry14/as13.sorted.yaml" | grep '^[<>]' | head -2 | tr '\n' ' ' || true);"
  # Mutations of the child Template (1.4.0): the headers always set, the
  # filter that drops the two names with the headers off, the key kept with
  # no entry, no status line. Each must change what this check reads of
  # team-a's or team-b's child. Unchanged, it renders both as before.
  ch_obs() { ch_ra "$1"; strip_of "$1"; st_of "$1" settings; }
  for t in team-a team-b; do
    OBJECTS="$WORK/ch/objects.yaml" render "$WORK/child-v14.tpl" "$C/api-gateway-policy-$t.ti" "$WORK/ch-again-$t.yaml"
    same "$WORK/ch-again-$t.yaml" "$C/api-gateway-policy-$t.yaml" || ch_msg="$ch_msg the 1.4.0 child renders $t differently with no mutation;"
  done
  for m in 's/{{- if $callerHeaders }}{{ $tokenHeaders = /{{- if true }}{{ $tokenHeaders = /' \
           's/{{- $strip := list $p.headers.caller $p.headers.roles }}/{{- $strip := list }}{{ if $callerHeaders }}{{ $strip = list $p.headers.caller $p.headers.roles }}{{ end }}/' \
           's/{{- if $tokenHeaders }}/{{- if true }}/' \
           '/append $settingLines "callerHeaders: off"/d'; do
    sed "$m" "$WORK/child-v14.tpl" > "$WORK/mut-ch.tpl"
    if cmp -s "$WORK/mut-ch.tpl" "$WORK/child-v14.tpl"; then ch_msg="$ch_msg mutation [$m]: the pattern no longer matches;"; continue; fi
    got=""
    for t in team-a team-b; do
      OBJECTS="$WORK/ch/objects.yaml" render "$WORK/mut-ch.tpl" "$C/api-gateway-policy-$t.ti" "$WORK/mut-ch-$t.yaml"
      [ "$(ch_obs "$WORK/mut-ch-$t.yaml")" = "$(ch_obs "$C/api-gateway-policy-$t.yaml")" ] || got=changed
    done
    [ "$got" = changed ] || ch_msg="$ch_msg mutation [$m] not caught;"
  done
  # Mutations of the settings check: the version gate opened on 1.3.0, any
  # value but on taken as off. Each must fail a case of settings-cases.yaml.
  for m in 's/semverCompare ">=1.4.0"/semverCompare ">=1.3.0"/' \
           's/{{- if eq $raw "off" -}}/{{- if ne $raw "on" -}}/'; do
    sed "$m" "$SETTINGS_TPL" > "$WORK/settings-ch-mut.tpl"
    if cmp -s "$WORK/settings-ch-mut.tpl" "$SETTINGS_TPL"; then ch_msg="$ch_msg settings mutation [$m]: the pattern no longer matches;"; continue; fi
    settings_cases "$WORK/settings-ch-mut.tpl" "$WORK/settings-ch-mut.yaml"
    n_mut=$(per_doc 'select(.kind == "ConfigMap" and .data.result == "PASS") | .metadata.name' "$WORK/settings-ch-mut.yaml" | wc -l | tr -d ' ')
    [ "$n_mut" -lt "$n_want" ] || ch_msg="$ch_msg settings mutation [$m] passes every case (not caught);"
  done
  # A parent that gives the settings check another version than the
  # owner's must change what the parent gives the children.
  ch_parent_obs() { per_doc 'select(.kind == "TemplateInstance") | .metadata.name + "=" + (.spec.parameters[] | select(.name == "settings" or .name == "refusedSettings") | .value)' "$1"; }
  sed 's/"version" (get $ownerVersion $t) "defaultLog"/"version" "1.4.0" "defaultLog"/' "$WORK/parent-ch.yaml.tpl" > "$WORK/mut-ch-parent.yaml.tpl"
  if cmp -s "$WORK/mut-ch-parent.yaml.tpl" "$WORK/parent-ch.yaml.tpl"; then ch_msg="$ch_msg parent mutation version: the pattern no longer matches;"
  else
    render "$WORK/mut-ch-parent.yaml.tpl" "$WORK/parent-ch.yaml.ti" "$WORK/mut-ch-parent.yaml" -resolved "$WORK/params-ch.yaml"
    [ "$(ch_parent_obs "$WORK/mut-ch-parent.yaml")" != "$(ch_parent_obs "$WORK/parent-ch.yaml")" ] || ch_msg="$ch_msg parent mutation version not caught;"
  fi
fi
check callerheaders "$([ -z "$ch_msg" ] && echo 0 || echo 1)" "$ch_msg"

# --- 35. defaultlog (story G.37, ADR-0012; mutation-tested) -------------------

# With telemetry.defaultAccessLog (a provider of accessLogProviders), a tenant
# whose owner request is on 1.4.0 and sets no accessLog gets that provider:
# its Telemetry names it, and the status says "(platform default)". off is
# none: no Telemetry when nothing else needs one. A provider of the list is
# the team's own choice. Below 1.4.0 nothing changes, and with no default
# nothing changes. A refused accessLog gets the default (settings-cases.yaml).
# The install fails when the value is not in the list (check 13). team-a
# (1.4.0) names json-default, team-b (1.4.0) off, team (1.4.0) nothing, 1234
# (1.3.0) nothing.
dl_msg=""
if [ ! -s "$WORK/child-v14.tpl" ]; then
  dl_msg=" no child Template $CHILD14: the release does not ship 1.4.0;"
else
  bootstrap "$WORK/bootstrap-dl.yaml" --api-versions "$VAP" --set telemetry.defaultAccessLog=envoy
  bootstrap "$WORK/bootstrap-dl-certs.yaml" --api-versions "$VAP" --set telemetry.defaultAccessLog=envoy --set gateway.tls.certManager.issuerRef.name=platform-ca
  cp "$PARAMS" "$WORK/params-dl.yaml"
  gw_set "$WORK/params-dl.yaml" team-a-test/edge version=1.4.0
  gw_set "$WORK/params-dl.yaml" team-b-dev/api-gateway version=1.4.0 accessLog=off
  gw_set "$WORK/params-dl.yaml" team-core/gw version=1.4.0
  gw_set "$WORK/params-dl.yaml" n1234/a version=1.3.0
  for b in dl dl-none; do
    boot="$WORK/bootstrap-dl.yaml"; certs="$WORK/bootstrap-dl-certs.yaml"
    [ "$b" = dl ] || { boot="$WORK/bootstrap.yaml"; certs="$WORK/bootstrap-certs.yaml"; }
    PARAMS="$WORK/params-dl.yaml" render_parent "$boot" "$WORK/parent-$b.yaml"
    PARAMS="$WORK/params-dl.yaml" render_parent "$certs" "$WORK/parent-$b-certs.yaml"
    render_tenants "$WORK/$b" "$WORK/params-dl.yaml" "$WORK/parent-$b.yaml" "$WORK/parent-$b-certs.yaml"
  done
  OBJECTS="$WORK/objects.yaml"
  D="$WORK/dl/child"; DN="$WORK/dl-none/child"
  # What the parent gives each child: the provider, and whether it is the
  # platform's default.
  dl_obs() { per_doc 'select(.kind == "TemplateInstance") | .metadata.name + "=" + (.spec.parameters[] | select(.name == "settings") | .value | from_json | .accessLog + "/" + (.accessLogDefault | tostring))' "$1" | csv; }
  got=$(dl_obs "$WORK/parent-dl.yaml")
  [ "$got" = "api-gateway-policy-1234=/false,api-gateway-policy-team-a=json-default/false,api-gateway-policy-team-b=/false,api-gateway-policy-team=envoy/true" ] || dl_msg="$dl_msg the parent gives [$got];"
  got=$(dl_obs "$WORK/parent-dl-none.yaml")
  [ "$got" = "api-gateway-policy-1234=/false,api-gateway-policy-team-a=json-default/false,api-gateway-policy-team-b=/false,api-gateway-policy-team=/false" ] || dl_msg="$dl_msg with no default, the parent gives [$got];"
  # The Telemetry of each gateway namespace, with its access log providers.
  dl_tel() { per_doc 'select(.kind == "Telemetry") | .metadata.namespace + "=" + ([(.spec.accessLogging // [])[] | .providers[] | .name] | join(" "))' "$1" | csv; }
  got=$(dl_tel "$WORK/dl/child.yaml")
  [ "$got" = "team-a-test=json-default,team-core=envoy" ] || dl_msg="$dl_msg Telemetry [$got];"
  got=$(dl_tel "$WORK/dl-none/child.yaml")
  [ "$got" = "team-a-test=json-default" ] || dl_msg="$dl_msg Telemetry with no default [$got];"
  # One Telemetry for the access log and the tracing, as today's per-API
  # charts: with the platform's tracing on (the fixture), team's default-log
  # Telemetry also sets the sampling rate; with tracing off, it has the
  # access log only. With no default, team has no Telemetry (above).
  bootstrap "$WORK/bootstrap-dl-nt.yaml" --api-versions "$VAP" --set telemetry.defaultAccessLog=envoy --set telemetry.tracing.enabled=false
  PARAMS="$WORK/params-dl.yaml" render_parent "$WORK/bootstrap-dl-nt.yaml" "$WORK/parent-dl-nt.yaml"
  pick "$WORK/parent-dl-nt.yaml" TemplateInstance api-gateway-policy-team > "$WORK/dl-nt-team.ti"
  pick "$WORK/bootstrap-dl-nt.yaml" Template "$CHILD14" > "$WORK/child-v14-nt.tpl" # the child Template holds the tracing value
  OBJECTS="$WORK/dl/objects.yaml" render "$WORK/child-v14-nt.tpl" "$WORK/dl-nt-team.ti" "$WORK/dl-nt-team.yaml"
  dl_spec() { per_doc 'select(.kind == "Telemetry") | .spec | del(.selector) | to_json(0)' "$1"; }
  log='"accessLogging":[{"providers":[{"name":"envoy"}]}]'
  for want in "$D/api-gateway-policy-team.yaml|{$log,\"tracing\":[{\"randomSamplingPercentage\":50}]}" \
              "$WORK/dl-nt-team.yaml|{$log}"; do
    f="${want%%|*}"
    [ "$(dl_spec "$f")" = "${want#*|}" ] || dl_msg="$dl_msg ${f#"$WORK/"}: Telemetry [$(dl_spec "$f")], want [${want#*|}];"
  done
  # Mutations of the child: no sampling for the platform's default log, and
  # sampling with tracing off. Each must change team's Telemetry.
  mut_dl() { # mut_dl <sed expression> <child Template> <instance> <unmutated render>
    sed "$1" "$2" > "$WORK/mut-dl-tr.tpl"
    if cmp -s "$WORK/mut-dl-tr.tpl" "$2"; then dl_msg="$dl_msg mutation [$1]: the pattern no longer matches;"; return; fi
    OBJECTS="$WORK/dl/objects.yaml" render "$WORK/mut-dl-tr.tpl" "$3" "$WORK/mut-dl-tr.yaml"
    [ "$(dl_spec "$WORK/mut-dl-tr.yaml")" != "$(dl_spec "$4")" ] || dl_msg="$dl_msg mutation [$1] not caught;"
  }
  mut_dl 's/{{- if $tracing }}/{{- if and $tracing (not $accessLogDefault) }}/' "$WORK/child-v14.tpl" "$D/api-gateway-policy-team.ti" "$D/api-gateway-policy-team.yaml"
  mut_dl 's/{{- if $tracing }}/{{- if true }}/' "$WORK/child-v14-nt.tpl" "$WORK/dl-nt-team.ti" "$WORK/dl-nt-team.yaml"
  # The status: the access log line of each tenant.
  dl_line() { per_doc 'select(.kind == "ConfigMap" and .metadata.name == "mto-api-gateway-apis") | .metadata.namespace + "=" + ((.data.settings | split("\n") | map(select(test("^accessLog: ")))) | join(";"))' "$1" | csv; }
  got=$(dl_line "$WORK/dl/child.yaml")
  [ "$got" = "n1234=,team-a-test=accessLog: json-default,team-b-dev=,team-core=accessLog: envoy (platform default)" ] || dl_msg="$dl_msg status lines [$got];"
  # The default changes only team's child, and there only its Telemetry and
  # its status line; 1234 on 1.3.0, team-b with off and team-a with its own
  # provider render as with no default.
  for t in 1234 team-a team-b; do
    same "$D/api-gateway-policy-$t.yaml" "$DN/api-gateway-policy-$t.yaml" || dl_msg="$dl_msg $t's child changes with the default: $(diff "$DN/api-gateway-policy-$t.yaml" "$D/api-gateway-policy-$t.yaml" | grep '^[<>]' | head -2 | tr '\n' ' ' || true);"
  done
  dl_rest() { "$YQ" e 'select(.kind != "Telemetry") | (select(.kind == "ConfigMap" and .metadata.name == "mto-api-gateway-apis") | .data) |= del(.settings)' "$1" > "$2"; }
  dl_rest "$D/api-gateway-policy-team.yaml" "$WORK/dl-rest.yaml"
  dl_rest "$DN/api-gateway-policy-team.yaml" "$WORK/dl-rest-none.yaml"
  [ "$(count 'select(.kind != null)' "$WORK/dl-rest.yaml")" -ge 5 ] || dl_msg="$dl_msg team's child has too few objects;"
  same "$WORK/dl-rest.yaml" "$WORK/dl-rest-none.yaml" || dl_msg="$dl_msg the default changes more of team's child than its Telemetry and status;"
  for f in "$WORK"/dl/{team,team-certs,api}/*.yaml; do
    same "$f" "$WORK/dl-none/${f#"$WORK/dl/"}" || dl_msg="$dl_msg ${f#"$WORK/"} changes with the default;"
  done
  # The Telemetry validates against the CRDs.
  "$YQ" e 'select(.kind == "Telemetry")' "$D/api-gateway-policy-team.yaml" > "$WORK/dl-crs.yaml"
  (cd "$REPO_ROOT" && "$GO" run ./hack/crd-validate -min 1 "$CRDS" "$WORK/dl-crs.yaml") > "$WORK/dl-crd.out" 2>&1 && grep -q "^OK 1 " "$WORK/dl-crd.out" \
    || dl_msg="$dl_msg CRD validation: $(grep -v '^OK' "$WORK/dl-crd.out" | head -2 | tr '\n' ' ' || true)"
  # Mutations of the parent (with its settings check): the version gate
  # opened on 1.3.0, off taken as no value, the default not given to the
  # check. Each must change what the parent gives the children.
  for m in 's/semverCompare ">=1.4.0"/semverCompare ">=1.3.0"/' \
           's/{{- $off := and (eq $raw "off") (not (hasKey $refused "accessLog")) -}}/{{- $off := false -}}/' \
           's/"defaultLog" $.parameters.teamSettings.defaultLog/"defaultLog" ""/'; do
    sed "$m" "$WORK/parent-dl.yaml.tpl" > "$WORK/mut-dl.yaml.tpl"
    if cmp -s "$WORK/mut-dl.yaml.tpl" "$WORK/parent-dl.yaml.tpl"; then dl_msg="$dl_msg mutation [$m]: the pattern no longer matches;"; continue; fi
    render "$WORK/mut-dl.yaml.tpl" "$WORK/parent-dl.yaml.ti" "$WORK/mut-dl.yaml" -resolved "$WORK/params-dl.yaml"
    [ "$(dl_obs "$WORK/mut-dl.yaml")" != "$(dl_obs "$WORK/parent-dl.yaml")" ] || dl_msg="$dl_msg mutation [$m] not caught;"
  done
  # A refused accessLog that gets none, not the default: a case fails.
  sed 's/(not $log) (not $off)/(not $log) (not $raw)/' "$SETTINGS_TPL" > "$WORK/settings-dl-mut.tpl"
  if cmp -s "$WORK/settings-dl-mut.tpl" "$SETTINGS_TPL"; then dl_msg="$dl_msg settings mutation refused: the pattern no longer matches;"
  else
    settings_cases "$WORK/settings-dl-mut.tpl" "$WORK/settings-dl-mut.yaml"
    n_mut=$(per_doc 'select(.kind == "ConfigMap" and .data.result == "PASS") | .metadata.name' "$WORK/settings-dl-mut.yaml" | wc -l | tr -d ' ')
    [ "$n_mut" -lt "$n_want" ] || dl_msg="$dl_msg a refused accessLog with no default passes every case (mutation not caught);"
  fi
  # A status line that does not say "(platform default)".
  sed 's/(ternary " (platform default)" "" $accessLogDefault)/""/' "$WORK/child-v14.tpl" > "$WORK/mut-dl-child.tpl"
  if cmp -s "$WORK/mut-dl-child.tpl" "$WORK/child-v14.tpl"; then dl_msg="$dl_msg mutation status: the pattern no longer matches;"
  else
    OBJECTS="$WORK/dl/objects.yaml" render "$WORK/mut-dl-child.tpl" "$D/api-gateway-policy-team.ti" "$WORK/mut-dl-child.yaml"
    OBJECTS="$WORK/objects.yaml"
    [ "$(dl_line "$WORK/mut-dl-child.yaml")" != "$(dl_line "$D/api-gateway-policy-team.yaml")" ] || dl_msg="$dl_msg mutation status not caught;"
  fi
fi
check defaultlog "$([ -z "$dl_msg" ] && echo 0 || echo 1)" "$dl_msg"

# --- 36. idle (story G.41, AC-OPS-10; mutation-tested) -----------------------

# Template version 1.5.0: the tenant gateway closes an idle connection to a
# backend before the backend does, so a call never meets the backend's close
# (a 503). team-a's child has one DestinationRule per in-cluster backend
# Service of its APIs (APIs on one Service share one), in the gateway's
# namespace, for the gateway only (exportTo "."), with
# gateway.backendIdleTimeout as its idle timeout, named after the Service.
# Each external backend's DestinationRule gets the same idle timeout, and
# keeps its TLS. With the value empty, 1.5.0 renders as 1.4.0 but the
# version. Below 1.5.0 the value changes nothing (and check 29 keeps 1.0.0).
# The install fails on a value that is not whole seconds, and on 0s, which
# Envoy reads as no timeout. team-a (APIs in the cluster and one outside) and
# team-b (both) on 1.5.0, team (outside only) on 1.4.0, 1234 on 1.0.0.
id_msg=""
if [ ! -s "$WORK/child-v15.tpl" ]; then
  id_msg=" no child Template $CHILD15: the release does not ship 1.5.0;"
else
  cp "$PARAMS" "$WORK/params-id.yaml"
  gw_set "$WORK/params-id.yaml" team-a-test/edge version=1.5.0
  gw_set "$WORK/params-id.yaml" team-b-dev/api-gateway version=1.5.0
  gw_set "$WORK/params-id.yaml" team-core/gw version=1.4.0
  cp "$WORK/params-id.yaml" "$WORK/params-id14.yaml"
  gw_set "$WORK/params-id14.yaml" team-a-test/edge version=1.4.0
  gw_set "$WORK/params-id14.yaml" team-b-dev/api-gateway version=1.4.0
  for b in id id14; do
    p="$WORK/params-$b.yaml"
    PARAMS="$p" render_parent "$WORK/bootstrap.yaml" "$WORK/parent-$b.yaml"
    PARAMS="$p" render_parent "$WORK/bootstrap-certs.yaml" "$WORK/parent-$b-certs.yaml"
    render_tenants "$WORK/$b" "$p" "$WORK/parent-$b.yaml" "$WORK/parent-$b-certs.yaml"
  done
  OBJECTS="$WORK/objects.yaml"
  D="$WORK/id/child"; D14="$WORK/id14/child"
  # Each DestinationRule: namespace, what it is for (the Service, or the
  # external API), host, exportTo, the pods it selects, idle timeout.
  id_drs() { per_doc 'select(.kind == "DestinationRule") | .metadata.namespace + " " + (.metadata.annotations["api-gateway.stakater.com/service"] // ("api " + .metadata.annotations["api-gateway.stakater.com/api"])) + " " + .spec.host + " " + ((.spec.exportTo // []) | join(",")) + " " + ((.spec.workloadSelector.matchLabels // {}) | to_entries | map(.key + "=" + .value) | join(",") | sub("^$"; "-")) + " " + (.spec.trafficPolicy.connectionPool.http.idleTimeout // "-")' "$@"; }
  got=$(id_drs "$WORK/id/child.yaml" | csv)
  want="team-a-test api team-a-dev/partner partner.example.net . - 4s"
  want="$want,team-a-test team-a-dev/e e.team-a-dev.svc.cluster.local . gateway.networking.k8s.io/gateway-name=mto-api-gateway 4s"
  want="$want,team-a-test team-a-dev/orders orders.team-a-dev.svc.cluster.local . gateway.networking.k8s.io/gateway-name=mto-api-gateway 4s"
  want="$want,team-a-test team-a-dev/rl rl.team-a-dev.svc.cluster.local . gateway.networking.k8s.io/gateway-name=mto-api-gateway 4s"
  want="$want,team-a-test team-a-dev/x x.team-a-dev.svc.cluster.local . gateway.networking.k8s.io/gateway-name=mto-api-gateway 4s"
  want="$want,team-a-test team-a-test/payments payments.team-a-test.svc.cluster.local . gateway.networking.k8s.io/gateway-name=mto-api-gateway 4s"
  want="$want,team-b-dev api team-b-dev/mtls mtls.example.net . - 4s"
  want="$want,team-b-dev api team-b-dev/plain plain.example.net . - 4s"
  want="$want,team-b-dev team-b-dev/catalog catalog.team-b-dev.svc.cluster.local . gateway.networking.k8s.io/gateway-name=mto-api-gateway 4s"
  want="$want,team-b-dev team-b-dev/rl rl.team-b-dev.svc.cluster.local . gateway.networking.k8s.io/gateway-name=mto-api-gateway 4s"
  want="$want,team-core api team-core/corea shared.example.net . - -"
  want="$want,team-core api team-core/coreb shared.example.net . - -"
  [ "$got" = "$want" ] || id_msg="$id_msg DestinationRules [$got], want [$want];"
  # No Service rule below 1.5.0: team-a and team-b on 1.4.0 have in-cluster
  # backends too.
  [ "$(count 'select(.kind == "DestinationRule" and (.metadata.name | test("^mto-api-backend-")))' "$WORK/id14/child.yaml")" = 0 ] || id_msg="$id_msg a Service rule on 1.4.0;"
  # A Service's rule is named mto-api-backend-<the first 10 of sha256 of
  # <namespace>/<name>>, so a name never changes with the APIs on it, and
  # carries the extension's and the tenant's labels and the version.
  while read -r name svc tenant version managed; do
    [ "$name" = "mto-api-backend-$(printf '%s' "$svc" | shasum -a 256 | cut -c1-10)" ] || id_msg="$id_msg rule $name for $svc: not named after the Service;"
    [ "$version" = 1.5.0 ] && [ "$managed" = true ] && [ "$tenant" != - ] \
      || id_msg="$id_msg rule $name: labels tenant $tenant, version $version, managed $managed;"
  done < <(per_doc "select(.kind == \"DestinationRule\" and .metadata.annotations[\"api-gateway.stakater.com/service\"] != null) | .metadata.name + \" \" + .metadata.annotations[\"api-gateway.stakater.com/service\"] + \" \" + (.metadata.labels[\"$LABEL\"] // \"-\") + \" \" + (.metadata.labels[\"$VLABEL\"] // \"-\") + \" \" + (.metadata.labels[\"api-gateway.stakater.com/managed\"] // \"-\")" "$WORK/id/child.yaml")
  [ "$(count 'select(.kind == "DestinationRule" and .metadata.annotations["api-gateway.stakater.com/service"] != null)' "$WORK/id/child.yaml")" = 7 ] || id_msg="$id_msg not 7 Service rules;"
  # Without the new rules and the idle timeout, and with the version 1.4.0,
  # each 1.5.0 render is the 1.4.0 render: nothing else changes.
  id_strip() { # id_strip <out> <file...>
    "$YQ" e "select((.metadata.name // \"\") | test(\"^mto-api-backend-\") | not)
      | del(.spec.trafficPolicy.connectionPool)
      | (select(.metadata.labels[\"$VLABEL\"] == \"1.5.0\") | .metadata.labels[\"$VLABEL\"]) = \"1.4.0\"
      | (select(.kind == \"ConfigMap\" and .data.version == \"1.5.0\") | .data.version) = \"1.4.0\"" "${@:2}" > "$1.tmp"
    sorted_docs "$1.tmp" > "$1"
  }
  for t in team-a team-b; do
    id_strip "$WORK/id-$t.yaml" "$D/api-gateway-policy-$t.yaml"
    id_strip "$WORK/id14-$t.yaml" "$D14/api-gateway-policy-$t.yaml"
    [ "$(count 'select(.kind != null)' "$WORK/id14-$t.yaml")" -ge 5 ] || id_msg="$id_msg $t's 1.4.0 child has too few objects;"
    same "$WORK/id-$t.yaml" "$WORK/id14-$t.yaml" || id_msg="$id_msg $t's child on 1.5.0 differs from 1.4.0 by more than the idle timeout: $(diff "$WORK/id14-$t.yaml" "$WORK/id-$t.yaml" | grep '^[<>]' | head -2 | tr '\n' ' ' || true);"
  done
  for f in "$WORK"/id/{team,team-certs,api,child-routes}/*.yaml; do
    rel=${f#"$WORK/id/"}
    id_strip "$WORK/id-r.yaml" "$f"; id_strip "$WORK/id14-r.yaml" "$WORK/id14/$rel"
    same "$WORK/id-r.yaml" "$WORK/id14-r.yaml" || id_msg="$id_msg $rel differs from 1.4.0 by more than the version;"
  done
  # The external rules keep their TLS: only the connection pool is new.
  [ "$(per_doc 'select(.kind == "DestinationRule" and .metadata.name == "api.mtls.external") | .spec.trafficPolicy | del(.connectionPool) | to_json(0)' "$D/api-gateway-policy-team-b.yaml")" \
    = "$(per_doc 'select(.kind == "DestinationRule" and .metadata.name == "api.mtls.external") | .spec.trafficPolicy | to_json(0)' "$D14/api-gateway-policy-team-b.yaml")" ] \
    || id_msg="$id_msg api.mtls.external lost its TLS on 1.5.0;"
  # Another value is that value; the value empty is no rule and no timeout:
  # 1.5.0 then renders as 1.4.0 but the version. The child Template holds the
  # value, so team-a's child is rendered from each bootstrap's Template.
  bootstrap "$WORK/bootstrap-id7.yaml" --api-versions "$VAP" --set gateway.backendIdleTimeout=7s
  bootstrap "$WORK/bootstrap-idoff.yaml" --api-versions "$VAP" --set gateway.backendIdleTimeout=
  for v in id7 idoff; do
    pick "$WORK/bootstrap-$v.yaml" Template "$CHILD15" > "$WORK/child-v15-$v.tpl"
    pick "$WORK/bootstrap-$v.yaml" Template "$CHILD14" > "$WORK/child-v14-$v.tpl"
    OBJECTS="$WORK/id/objects.yaml" render "$WORK/child-v15-$v.tpl" "$D/api-gateway-policy-team-a.ti" "$WORK/$v-team-a.yaml"
    OBJECTS="$WORK/id/objects.yaml" render "$WORK/child-v14-$v.tpl" "$D/api-gateway-policy-team.ti" "$WORK/$v-team.yaml"
  done
  got=$(id_drs "$WORK/id7-team-a.yaml" | awk '{print $NF}' | sort -u | csv)
  [ "$got" = "7s" ] || id_msg="$id_msg with 7s, team-a's idle timeouts [$got];"
  [ "$(count 'select(.kind == "DestinationRule")' "$WORK/id7-team-a.yaml")" = 6 ] || id_msg="$id_msg with 7s, not 6 rules for team-a;"
  got=$(id_drs "$WORK/idoff-team-a.yaml" | csv)
  [ "$got" = "team-a-test api team-a-dev/partner partner.example.net . - -" ] || id_msg="$id_msg with the value empty, team-a's rules [$got];"
  id_strip "$WORK/idoff-team-a-s.yaml" "$WORK/idoff-team-a.yaml"
  same "$WORK/idoff-team-a-s.yaml" "$WORK/id14-team-a.yaml" || id_msg="$id_msg with the value empty, 1.5.0 differs from 1.4.0 by more than the version;"
  # Below 1.5.0 the value changes nothing: team's 1.4.0 child is the same
  # with 7s, with none and with the default.
  for v in id7 idoff; do
    same "$WORK/$v-team.yaml" "$D/api-gateway-policy-team.yaml" || id_msg="$id_msg team's 1.4.0 child changes with the value ($v);"
  done
  # The rules validate against the CRDs.
  "$YQ" e 'select(.kind == "DestinationRule")' "$WORK/id/child.yaml" > "$WORK/id-crs.yaml"
  (cd "$REPO_ROOT" && "$GO" run ./hack/crd-validate -min 12 "$CRDS" "$WORK/id-crs.yaml") > "$WORK/id-crd.out" 2>&1 && grep -q "^OK 12 " "$WORK/id-crd.out" \
    || id_msg="$id_msg CRD validation: $(grep -v '^OK' "$WORK/id-crd.out" | head -2 | tr '\n' ' ' || true)"
  # Values the schema refuses.
  for v in 0s 4 4ms 1.5s 1m; do
    if "$HELM" template "$RELEASE" "$BOOTSTRAP" -n "$NS" -f "$VALUES" --api-versions "$VAP" --api-versions "$PODMON" --set-string gateway.backendIdleTimeout="$v" > /dev/null 2> "$WORK/id-schema.err"; then
      id_msg="$id_msg gateway.backendIdleTimeout=$v renders;"
    elif ! grep -q "backendIdleTimeout" "$WORK/id-schema.err"; then
      id_msg="$id_msg gateway.backendIdleTimeout=$v fails for another reason: $(grep -v '^$' "$WORK/id-schema.err" | tail -1 || true);"
    fi
  done
  # Mutations of the child, each caught: the version gate opened on 1.4.0
  # (team's 1.4.0 child changes), a constant timeout (the 7s render), the
  # rule for every proxy (exportTo), the host in the gateway's namespace, the
  # external rule without the timeout.
  mut_id() { # mut_id <sed expression> <child Template> <instance> <unmutated render>
    sed "$1" "$2" > "$WORK/mut-id.tpl"
    if cmp -s "$WORK/mut-id.tpl" "$2"; then id_msg="$id_msg mutation [$1]: the pattern no longer matches;"; return; fi
    OBJECTS="$WORK/id/objects.yaml" render "$WORK/mut-id.tpl" "$3" "$WORK/mut-id.yaml"
    [ "$(id_drs "$WORK/mut-id.yaml")" != "$(id_drs "$4")" ] || id_msg="$id_msg mutation [$1] not caught;"
  }
  mut_id 's/semverCompare ">=1.5.0"/semverCompare ">=1.4.0"/' "$WORK/child-v14.tpl" "$D/api-gateway-policy-team.ti" "$D/api-gateway-policy-team.yaml"
  mut_id 's/idleTimeout: {{ $idle | quote }}/idleTimeout: "4s"/' "$WORK/child-v15-id7.tpl" "$D/api-gateway-policy-team-a.ti" "$WORK/id7-team-a.yaml"
  mut_id '/mto-api-backend-%s/,/exportTo:/s/exportTo: \["."\]/exportTo: ["*"]/' "$WORK/child-v15.tpl" "$D/api-gateway-policy-team-a.ti" "$D/api-gateway-policy-team-a.yaml"
  mut_id 's/\$b.service \$b.namespace/$b.service $gwNs/' "$WORK/child-v15.tpl" "$D/api-gateway-policy-team-a.ti" "$D/api-gateway-policy-team-a.yaml"
  mut_id '/mto-api-backend-%s/,/idleTimeout/s/gateway-name: mto-api-gateway$/gateway-name: other/' "$WORK/child-v15.tpl" "$D/api-gateway-policy-team-a.ti" "$D/api-gateway-policy-team-a.yaml"
  mut_id '/api.%s.external/,/idleTimeout/s/{{- if \$idle }}/{{- if false }}/' "$WORK/child-v15.tpl" "$D/api-gateway-policy-team-a.ti" "$D/api-gateway-policy-team-a.yaml"
  OBJECTS="$WORK/objects.yaml"
fi
check idle "$([ -z "$id_msg" ] && echo 0 || echo 1)" "$id_msg"

# --- 37. baseline (AC-R-2; mutation-tested) -----------------------------------

# AC-R-2, with root (the two root policies, every issuer of auth.issuers),
# token (the token only from Authorization) and filters (each filter's
# shape): every namespace where a team request renders the tenant's Gateway
# gets, from its child, the token check, the header strip and the rate limit
# filter, and no child renders one anywhere else.
BASELINE="RequestAuthentication/mto-api-gateway-jwt EnvoyFilter/mto-api-gateway-strip-headers EnvoyFilter/mto-api-gateway-ratelimit"
baseline_missing() { # baseline_missing <team render> <child render> -> one line per piece not in exactly the gateways' namespaces
  local want got kn
  want=$(per_doc 'select(.kind == "Gateway" and .metadata.name == "mto-api-gateway") | .metadata.namespace' "$1" | csv)
  [ -n "$want" ] || echo "no Gateway in $1"
  for kn in $BASELINE; do
    got=$(K="${kn%%/*}" N="${kn#*/}" per_doc 'select(.kind == strenv(K) and .metadata.name == strenv(N)) | .metadata.namespace' "$2" | csv)
    [ "$got" = "$want" ] || echo "$kn in [$got], gateways in [$want]"
  done
}
bl_msg=$(baseline_missing "$WORK/team.yaml" "$WORK/child.yaml" | csv)
[ "$(per_doc 'select(.kind == "Gateway") | .metadata.namespace' "$WORK/team.yaml" | wc -l | tr -d ' ')" -ge 3 ] || bl_msg="$bl_msg fewer than 3 gateways rendered;"
for kn in $BASELINE; do
  K="${kn%%/*}" N="${kn#*/}" "$YQ" e 'select((.kind == strenv(K) and .metadata.name == strenv(N) and .metadata.namespace == "team-b-dev") | not)' "$WORK/child.yaml" > "$WORK/mut-baseline.yaml"
  [ -n "$(baseline_missing "$WORK/team.yaml" "$WORK/mut-baseline.yaml")" ] || bl_msg="$bl_msg team-b-dev without $kn passes (mutation not caught);"
done
check baseline "$([ -z "$bl_msg" ] && echo 0 || echo 1)" "$bl_msg"

# --- 38. allrenders (AC-R-1, AC-R-6; every version) ---------------------------

# The filters and rules checks read the 1.0.0 renders. This reads every
# team, api and child render of the run: each render_tenants directory, so
# every case and every shipped version. A filter or an API rule that only a
# later version renders is held to the same rules.
ar_msg=""
ar_dirs=()
while IFS= read -r d; do ar_dirs+=("$d"); done < <(find "$WORK" -type d -name child | sed 's#/child$##' | LC_ALL=C sort)
ar_files=()
for d in "${ar_dirs[@]}"; do
  for k in team team-certs api child child-routes; do
    for f in "$d/$k"/*.yaml; do [ -f "$f" ] && ar_files+=("$f"); done
  done
done
ar_bad=$(filter_violations "${ar_files[@]}" | csv)
[ -z "$ar_bad" ] || ar_msg="$ar_msg filter violations [$ar_bad];"
ar_versions=$(per_doc 'select(.kind == "EnvoyFilter") | .metadata.labels["api-gateway.stakater.com/version"] // "1.0.0"' "${ar_files[@]}" | uniq | csv)
[ "$ar_versions" = "1.0.0,1.1.0,1.2.0,1.3.0,1.4.0,1.5.0" ] || ar_msg="$ar_msg the renders read hold the filters of versions [$ar_versions], not every shipped one;"
for d in "${ar_dirs[@]}"; do
  [ -f "$d/api.yaml" ] && [ -f "$d/child.yaml" ] || { ar_msg="$ar_msg ${d#"$WORK"} has no api.yaml or child.yaml;"; continue; }
  b=$(rule_violations "$d/child.yaml" | csv)
  [ -z "$b" ] || ar_msg="$ar_msg ${d#"$WORK"}: rule violations [$b];"
  b=$(api_scope_violations "$d/api.yaml" "$d/child.yaml" | csv)
  [ -z "$b" ] || ar_msg="$ar_msg ${d#"$WORK"}: scope [$b];"
done
# A Lua filter in a 1.5.0 child render is caught like one in 1.0.0's.
ar_v15=""
for f in "${ar_files[@]}"; do
  [ "${f%/child/*}" != "$f" ] || continue
  if [ -n "$(per_doc 'select(.kind == "EnvoyFilter" and .metadata.labels["api-gateway.stakater.com/version"] == "1.5.0") | .metadata.name' "$f")" ]; then
    ar_v15="$f"; break
  fi
done
if [ -z "$ar_v15" ]; then
  ar_msg="$ar_msg no 1.5.0 child render;"
else
  "$YQ" e '(select(.kind == "EnvoyFilter" and .metadata.name == "mto-api-gateway-strip-headers") | .spec.configPatches[0].patch.value.typed_config["@type"]) = "type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua"' "$ar_v15" > "$WORK/mut-v15-lua.yaml"
  [ -n "$(filter_violations "$WORK/mut-v15-lua.yaml")" ] || ar_msg="$ar_msg a Lua filter in a 1.5.0 render passes (mutation not caught);"
fi
check allrenders "$([ -z "$ar_msg" ] && echo 0 || echo 1)" "${#ar_dirs[@]} directories, ${#ar_files[@]} renders;$ar_msg"

echo
if [ "$fails" -gt 0 ]; then
  echo "chart-render-tests: $fails check(s) failed"
  exit 1
fi
echo "chart-render-tests: all checks passed"
