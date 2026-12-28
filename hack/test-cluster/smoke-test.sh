#!/usr/bin/env bash
# Smoke test of the API gateway extension on a real cluster
# (docs/test-cluster.md).
#
# Run it with `oc` (or kubectl) logged in as a cluster admin, after the chart
# is installed and a team has asked for its gateway and one API. It reads the
# objects, then calls the API through the tenant's gateway.
#
# Required:
#   GW_NS        the namespace of the team's gateway request
#   API_NS       the namespace of the team's api request
#   API_NAME     the name of the api request (the API's name)
# A token for the call that must pass, one of:
#   TOKEN        a token whose roles claim holds api.<tenant>.<API_NAME>
#   TOKEN_URL, CLIENT_ID, CLIENT_SECRET
#                the realm's token endpoint and a client that gets such a
#                token (client credentials grant)
# Optional:
#   OTHER_TOKEN  a valid token WITHOUT that value: the call must get 403
#   GW_REQUEST   the gateway request's name (default api-gateway)
#   PLATFORM_NS  the chart's namespace (default mto-api-gateways)
#   ROOT_NS      the Istio root namespace (default istio-system)
#   VIA          port-forward (default): call the gateway Service directly;
#                route: call https://<host> through the OpenShift router
#   CALL_METHOD  default GET; CALL_PATH  default the API's path. For an API
#                with operations, set both to one of them.
#   TEAM_USER    a tenant editor (oc --as): checks that they can't remove
#                Template Operator's finalizer from the gateway request
#   PF_PORT      the local port for port-forward (default: a random free one)
#   ECHO         1 when the API's backend returns the request headers in its
#                body (for example httpbin's /headers or /anything): checks
#                that the gateway removes forged headers and sets the
#                correlation ID
#   RL_BURST     a number of calls with TOKEN, sent at once, more than its
#                tier allows in one unit: with the rate limit on for the API,
#                at least one must get 429, and none a 5xx. A tier per second
#                may be too fast to reach from far away: test with a tier per
#                minute
#   LOCK_FROM    a namespace in the ambient mesh, not the gateway's, where the
#                test may start a short pod: with the API's backend lock on,
#                the pod calls the backend Service directly (CALL_PATH) and
#                must get 403 from the waypoint
#   CURL_IMAGE   the image of that pod; it needs curl (default: the approved
#                ubi9/ubi-minimal, by digest; docs/test-images.md)
#
# It prints PASS, WARN or FAIL per check and exits 1 when a check fails.
set -uo pipefail

: "${GW_NS:?set GW_NS, the namespace of the gateway request}"
: "${API_NS:?set API_NS, the namespace of the api request}"
: "${API_NAME:?set API_NAME, the name of the api request}"
GW_REQUEST="${GW_REQUEST:-api-gateway}"
PLATFORM_NS="${PLATFORM_NS:-mto-api-gateways}"
ROOT_NS="${ROOT_NS:-istio-system}"
VIA="${VIA:-port-forward}"
CALL_METHOD="${CALL_METHOD:-GET}"
CURL_IMAGE="${CURL_IMAGE:-registry.access.redhat.com/ubi9/ubi-minimal:9.9-1796160797@sha256:8f9823218c47955ba8bb32eb9840a3c0ee5c95a026f301cc96d041afa9fec411}"
OC="${OC:-$(command -v oc || command -v kubectl)}"
[ -n "$OC" ] || { echo "FAIL setup: neither oc nor kubectl found"; exit 1; }
command -v curl > /dev/null || { echo "FAIL setup: curl not found"; exit 1; }

# Tokens go to curl in files, never on its command line, where other users of
# the machine could read them.
tmp=$(umask 077 && mktemp -d) || { echo "FAIL setup: mktemp"; exit 1; }
pf=""; lock_pod=""
cleanup() {
  [ -n "$pf" ] && kill "$pf" 2> /dev/null
  [ -n "$lock_pod" ] && "$OC" delete pod "$lock_pod" -n "$LOCK_FROM" --ignore-not-found --wait=false > /dev/null 2>&1
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
auth_file() { # auth_file <name> <token> -> a file with the token's Authorization header
  printf 'Authorization: Bearer %s\n' "$2" > "$tmp/$1.h" && printf '%s' "$tmp/$1.h"
}

fails=0
pass() { printf 'PASS %s\n' "$1"; }
warn() { printf 'WARN %s: %s\n' "$1" "$2"; }
fail() { printf 'FAIL %s: %s\n' "$1" "$2"; fails=$((fails + 1)); }
get() { "$OC" get "$@" 2> /dev/null; } # get <args> -> the output, or nothing
cond() { # cond <kind> <name> <namespace> <type> -> the condition's status
  get "$1" "$2" -n "$3" -o "jsonpath={.status.conditions[?(@.type==\"$4\")].status}"
}
why() { # why <kind> <name> <namespace> <type> -> the condition's reason and message
  get "$1" "$2" -n "$3" -o "jsonpath={.status.conditions[?(@.type==\"$4\")].reason}: {.status.conditions[?(@.type==\"$4\")].message}"
}

# --- the platform -------------------------------------------------------------

ready=$(cond templateinstance.templates.v2.stakater.com mto-extension-api-gateway-parent "$PLATFORM_NS" Ready)
[ "$ready" = True ] && pass "parent TemplateInstance is Ready" \
  || fail "parent" "TemplateInstance mto-extension-api-gateway-parent in $PLATFORM_NS is not Ready ($ready): oc describe it"
# The policy Template is the one of the version the team's gateway request
# names: api-gateway-policy-v1-4-0 for 1.4.0.
version=$(get templateinstance.templates.v2.stakater.com "$GW_REQUEST" -n "$GW_NS" -o 'jsonpath={.spec.parameters[?(@.name=="version")].value}')
policy=""
if [ -n "$version" ]; then
  policy="api-gateway-policy-v${version//./-}"
else
  fail "templates" "can't read the version of the gateway request $GW_NS/$GW_REQUEST: is it there, with this name? (set GW_REQUEST)"
fi
for t in api-gateway api ${policy:+"$policy"}; do
  what=""; [ "$t" = "$policy" ] && what=" (version $version, of $GW_NS/$GW_REQUEST)"
  [ -n "$(get template.templates.v2.stakater.com "$t" -n "$PLATFORM_NS" -o name)" ] \
    && pass "Template $t exists$what" || fail "templates" "Template $t$what is not in $PLATFORM_NS: read the parent's Ready message (oc describe templateinstances.templates.v2.stakater.com mto-extension-api-gateway-parent -n $PLATFORM_NS)"
done
# A Template that was deleted while requests still use it waits for them, and
# the parent can't publish a new one: see "Remove it" in docs/test-cluster.md.
if deleting=$("$OC" get template.templates.v2.stakater.com -n "$PLATFORM_NS" -o 'jsonpath={range .items[?(@.metadata.deletionTimestamp)]}{.metadata.name} {end}' 2>&1); then
  [ -z "$deleting" ] && pass "no Template is stuck in deletion" \
    || fail "templates" "Templates being deleted while requests use them: [$deleting]; delete those requests, then install again"
else
  fail "templates" "can't list the Templates in $PLATFORM_NS: $deleting"
fi
for p in mto-api-gateway-token-floor mto-api-gateway-default-deny; do
  [ -n "$(get authorizationpolicy.security.istio.io "$p" -n "$ROOT_NS" -o name)" ] \
    && pass "root policy $p exists" || fail "root" "AuthorizationPolicy $p is not in $ROOT_NS (is istio.rootNamespace right?)"
done
# api-resources exits 1 when any aggregated API is down, also after it printed
# the groups that work: read its output, not its exit code.
vap_api=$("$OC" api-resources --api-group=admissionregistration.k8s.io -o name 2> /dev/null || true)
if printf '%s\n' "$vap_api" | grep '^validatingadmissionpolicies' > /dev/null; then
  for p in no-adoption rendered-only reserved-names not-root requests request-finalizer; do
    [ -n "$(get validatingadmissionpolicy "mto-api-gateway-$p" -o name)" ] && [ -n "$(get validatingadmissionpolicybinding "mto-api-gateway-$p" -o name)" ] \
      && pass "admission policy mto-api-gateway-$p and its binding exist" \
      || fail "admission" "ValidatingAdmissionPolicy or binding mto-api-gateway-$p is missing: run the helm upgrade again"
  done
else
  fail "admission" "the cluster has no ValidatingAdmissionPolicy API: the chart needs OpenShift 4.17 or later"
fi

# --- the gateway --------------------------------------------------------------

tenant=$(get namespace "$GW_NS" -o 'jsonpath={.metadata.labels.stakater\.com/tenant}')
[ -n "$tenant" ] && pass "namespace $GW_NS belongs to tenant $tenant" \
  || fail "tenant" "namespace $GW_NS has no stakater.com/tenant label"
status=$(get configmap "mto-api-gateway-status.$GW_REQUEST" -n "$GW_NS" -o 'jsonpath={.data.status}')
if [ "$status" = ok ]; then
  pass "gateway request $GW_NS/$GW_REQUEST is ok"
elif [ -z "$status" ]; then
  fail "request" "no ConfigMap mto-api-gateway-status.$GW_REQUEST in $GW_NS: is the gateway request there, with this name? (set GW_REQUEST)"
else
  fail "request" "status [$status]: $(get configmap "mto-api-gateway-status.$GW_REQUEST" -n "$GW_NS" -o 'jsonpath={.data.reason}')"
fi
programmed=$(cond gateway.gateway.networking.k8s.io mto-api-gateway "$GW_NS" Programmed)
[ "$programmed" = True ] && pass "Gateway mto-api-gateway is Programmed" \
  || fail "gateway" "Gateway $GW_NS/mto-api-gateway Programmed=[$programmed] ($(why gateway.gateway.networking.k8s.io mto-api-gateway "$GW_NS" Programmed)): oc describe gateway -n $GW_NS. If the calls below pass, Istio's status may only be late; check again in a few minutes"
svc=$(get service mto-api-gateway-istio -n "$GW_NS" -o 'jsonpath={.spec.type}')
[ "$svc" = ClusterIP ] && pass "gateway Service is ClusterIP" \
  || fail "service" "Service mto-api-gateway-istio type [$svc], want ClusterIP: is the Gateway's ClusterIP annotation there? (oc get gateway mto-api-gateway -n $GW_NS -o yaml)"
labelled=$(get pods -n "$GW_NS" -l api-gateway.stakater.com/gateway=true -o name | wc -l | tr -d ' ')
[ "$labelled" -gt 0 ] && pass "$labelled gateway pods carry the label the root policies select" \
  || fail "pods" "no pod in $GW_NS has api-gateway.stakater.com/gateway=true: oc get deployment mto-api-gateway-istio -n $GW_NS, and its events"
# The entry Routes (OpenShift; stories G.18, G.35): one per shared-host prefix
# and per internal host, granted or automatic. The router admits each, unless
# an older Route of another namespace holds the host (HostAlreadyClaimed): then
# the router sends the host's calls there, not to the gateway. Another Route
# can also be admitted beside an entry Route: in the gateway's namespace, or
# in any namespace when the router lets namespaces share a host
# (InterNamespaceAllowed). With a path that the entry Route covers (all of
# an internal host; the prefix, and the paths under it, on a shared host),
# it takes those calls past the gateway.
route_api=$("$OC" api-resources --api-group=route.openshift.io -o name 2> /dev/null || true)
if printf '%s\n' "$route_api" | grep '^routes' > /dev/null; then
  # Every Route of the cluster: namespace, name, host and path.
  routes_listed=true
  routes=$(get routes.route.openshift.io -A -o 'jsonpath={range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.spec.host}{" "}{.spec.path}{"\n"}{end}') \
    || { routes=""; routes_listed=false; }
  entries=""
  if ! gw_routes=$(get routes.route.openshift.io -n "$GW_NS" -o 'jsonpath={range .items[*]}{.metadata.name}{"\n"}{end}'); then
    fail "entry route" "can't list the Routes in $GW_NS, so its entry Routes were not checked: run the smoke test as a cluster admin"
  elif ! entries=$(printf '%s\n' "$gw_routes" | grep '^mto-api-entry-'); then
    pass "no entry Route in $GW_NS to check (no shared, internal or automatic internal host)"
  elif [ "$routes_listed" = false ]; then
    fail "entry route" "can't list the Routes of all namespaces, so other Routes for the entry hosts were not checked: run the smoke test as a cluster admin"
  fi
  for r in $entries; do
    host=$(get routes.route.openshift.io "$r" -n "$GW_NS" -o 'jsonpath={.spec.host}')
    path=$(get routes.route.openshift.io "$r" -n "$GW_NS" -o 'jsonpath={.spec.path}')
    adm=$(get routes.route.openshift.io "$r" -n "$GW_NS" -o 'jsonpath={.status.ingress[*].conditions[?(@.type=="Admitted")].status}')
    case " $adm " in
      *" False "*) reason=$(get routes.route.openshift.io "$r" -n "$GW_NS" -o 'jsonpath={.status.ingress[*].conditions[?(@.type=="Admitted")].reason}: {.status.ingress[*].conditions[?(@.type=="Admitted")].message}')
        fail "entry route" "Route $GW_NS/$r for $host is not Admitted ($reason). With HostAlreadyClaimed, another Route holds the host: find it with oc get routes -A | grep -F $host" ;;
      "  ") fail "entry route" "Route $GW_NS/$r for $host has no status from a router yet: wait a minute; when it stays so, no router shard selects the Route" ;;
      *) pass "entry Route $r for $host is Admitted" ;;
    esac
    # Every other Route for the host on a path the entry Route covers, but the
    # gateway's own entry Routes.
    others=$(printf '%s\n' "$routes" | awk -v h="$host" -v p="$path" -v ns="$GW_NS" '
      $3 == h && !($1 == ns && $2 ~ /^mto-api-entry-/) && (p == "" || p == "/" || $4 == p || index($4, p "/") == 1) {
        printf "%s%s/%s (path %s)", (n++ ? ", " : ""), $1, $2, ($4 == "" ? "none" : $4) }')
    if [ -n "$others" ]; then
      fail "entry route" "other Routes take calls for $host${path} past the gateway: $others. Delete them, or move them to another host"
    elif [ -n "$routes" ]; then
      pass "no other Route takes calls for $host${path}"
    fi
  done
  # The parent reserves the automatic internal host of every API in the
  # ConfigMap mto-api-gateway-auto-hosts, also a host that a Route of another
  # owner already holds (story G.36 will refuse it). The router keeps that
  # Route; when it is deleted, admission refuses to make it again, and the
  # entry Route takes the host. The ConfigMap's first line is its name, so
  # one that is there and empty still gets checked.
  if ! auto=$(get configmap mto-api-gateway-auto-hosts -n "$PLATFORM_NS" --ignore-not-found -o 'go-template={{.metadata.name}}{{"\n"}}{{range $h, $id := .data}}{{$h}} {{$id}}{{"\n"}}{{end}}'); then
    fail "automatic host" "can't read the ConfigMap mto-api-gateway-auto-hosts in $PLATFORM_NS, so the automatic internal hosts were not checked against other Routes: run the smoke test as a cluster admin"
  # A Route made with spec.subdomain has no spec.host; the router gives it
  # one, so the hosts in its status count too.
  elif [ -n "$auto" ] && ! held_by=$(get routes.route.openshift.io -A -o 'jsonpath={range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.spec.host}{" "}{.status.ingress[*].host}{"\n"}{end}'); then
    fail "automatic host" "can't list the Routes of all namespaces, so the automatic internal hosts were not checked against other Routes: run the smoke test as a cluster admin"
  elif [ -n "$auto" ]; then
    # One line per held host: the host, its API, and the other Routes. The
    # extension's own Routes are named mto-api-*, a name only Template
    # Operator may use in a tenant namespace.
    held=$(printf '%s\n' "$held_by" | awk '
      NR == FNR { if (FNR > 1 && NF == 2) api[$1] = $2; next }
      $2 !~ /^mto-api-/ { for (i = 3; i <= NF; i++) if (($i in api) && !seen[$i, $1, $2]++) by[$i] = by[$i] (by[$i] == "" ? "" : ", ") $1 "/" $2 }
      END { for (h in by) print h, api[h], by[h] }' <(printf '%s\n' "$auto") - | sort)
    if [ -z "$held" ]; then
      pass "no Route but the extension's holds an automatic internal host"
    else
      while read -r h id holders; do
        fail "automatic host" "$h, the automatic internal host of the API $id, is also the host of Routes that the extension did not make: $holders. The router keeps such a Route; when it is deleted, only a cluster admin can make it again, and the API's entry Route takes the host. When it is the old gateway's Route of this API, delete it at the switch (docs/migration.md, 3.f); else rename the API, or move it to another namespace"
      done <<< "$held"
    fi
  fi
fi

# --- the tenant's policy ------------------------------------------------------

ready=$(cond templateinstance.templates.v2.stakater.com "api-gateway-policy-$tenant" "$PLATFORM_NS" Ready)
[ "$ready" = True ] && pass "policy TemplateInstance api-gateway-policy-$tenant is Ready" \
  || fail "policy" "TemplateInstance api-gateway-policy-$tenant in $PLATFORM_NS is not Ready ($ready): oc describe templateinstances.templates.v2.stakater.com api-gateway-policy-$tenant -n $PLATFORM_NS"
[ -n "$(get requestauthentication.security.istio.io mto-api-gateway-jwt -n "$GW_NS" -o name)" ] \
  && pass "token check exists" || fail "token" "RequestAuthentication mto-api-gateway-jwt is not in $GW_NS: read the policy TemplateInstance's status (above)"
[ -n "$(get envoyfilter.networking.istio.io mto-api-gateway-strip-headers -n "$GW_NS" -o name)" ] \
  && pass "header filter exists" || fail "filter" "EnvoyFilter mto-api-gateway-strip-headers is not in $GW_NS: read the policy TemplateInstance's status (above)"

# --- team settings (drop 2) ---------------------------------------------------

claim_headers=""; corr_header=""; caller_off=""
if get configmap mto-api-gateway-apis -n "$GW_NS" -o json | grep '"refusedSettings"' > /dev/null; then
  apis_cm() { get configmap mto-api-gateway-apis -n "$GW_NS" -o "jsonpath={.data.$1}"; }
  settings=$(apis_cm settings); refused_settings=$(apis_cm refusedSettings)
  [ -z "$refused_settings" ] && pass "no team setting is refused" \
    || fail "settings" "the gateway request $GW_NS/$GW_REQUEST has refused settings; fix them in the request: $(printf '%s' "$refused_settings" | tr '\n' ';')"
  printf 'INFO team settings in use: %s\n' "$( [ -n "$settings" ] && printf '%s' "$settings" | tr '\n' ';' || echo none)"
  claim_headers=$(printf '%s\n' "$settings" | sed -n 's/^claimHeaders: //p' | tr ',' '\n' | sed 's/.*=//; s/ //g' | sed '/^$/d')
  set_headers=$(get requestauthentication.security.istio.io mto-api-gateway-jwt -n "$GW_NS" -o 'jsonpath={.spec.jwtRules[0].outputClaimToHeaders[*].header}')
  removed=$(get envoyfilter.networking.istio.io mto-api-gateway-strip-headers -n "$GW_NS" -o 'jsonpath={..remove}')
  for h in $claim_headers; do
    case " $set_headers " in *" $h "*) pass "the gateway sets $h from the token" ;;
      *) fail "claims" "the RequestAuthentication does not set $h ([$set_headers]): read the policy TemplateInstance's status" ;; esac
    case " $removed " in *" $h "*) pass "the header filter removes the caller's $h" ;;
      *) fail "claims" "the header filter does not remove $h ([$removed]): a caller could forge it" ;; esac
  done
  # callerHeaders off (version 1.4.0): the gateway sets neither the caller
  # nor the roles header; the ECHO checks below test that.
  printf '%s\n' "$settings" | grep -qx 'callerHeaders: off' && caller_off=1
  corr_header=$(printf '%s\n' "$settings" | sed -n 's/^correlationId: on, header //p')
  has_corr=$(get envoyfilter.networking.istio.io mto-api-gateway-correlation-id -n "$GW_NS" -o name)
  if [ -n "$corr_header" ]; then
    [ -n "$has_corr" ] && pass "correlation ID filter exists ($corr_header)" \
      || fail "correlation" "correlationId is on, but EnvoyFilter mto-api-gateway-correlation-id is not in $GW_NS"
  else
    [ -z "$has_corr" ] && pass "no correlation ID filter (correlationId off)" \
      || fail "correlation" "correlationId is off, but EnvoyFilter mto-api-gateway-correlation-id is in $GW_NS"
  fi
  # "envoy (platform default)": the platform's telemetry.defaultAccessLog (1.4.0).
  log=$(printf '%s\n' "$settings" | sed -n 's/^accessLog: //p' | sed 's/ (platform default)$//')
  tel=$(get telemetry.telemetry.istio.io mto-api-gateway-telemetry -n "$GW_NS" -o 'jsonpath={.spec.accessLogging[0].providers[0].name}|{.metadata.name}')
  if [ -n "$log" ]; then
    [ "${tel%%|*}" = "$log" ] && pass "Telemetry sends the access log to $log" \
      || fail "telemetry" "accessLog is $log, but Telemetry mto-api-gateway-telemetry in $GW_NS has [$tel]"
  elif [ -z "$(printf '%s\n' "$settings" | grep '^traceHeaders: ')" ]; then
    [ -z "${tel#*|}" ] && pass "no Telemetry (no accessLog, no traceHeaders)" \
      || fail "telemetry" "the team set no accessLog or traceHeaders, but Telemetry mto-api-gateway-telemetry is in $GW_NS"
  fi
else
  warn "settings" "ConfigMap mto-api-gateway-apis in $GW_NS has no team settings: is the chart older than drop 2?"
fi

# --- the API ------------------------------------------------------------------

status=$(get configmap "api.$API_NAME" -n "$API_NS" -o 'jsonpath={.data.status}')
url=$(get configmap "api.$API_NAME" -n "$API_NS" -o 'jsonpath={.data.url}')
if [ "$status" = ok ]; then
  pass "API $API_NS/$API_NAME is ok: $url"
elif [ -z "$status" ]; then
  fail "api" "no ConfigMap api.$API_NAME in $API_NS: is the api request there, with this name? (oc describe templateinstances.templates.v2.stakater.com $API_NAME -n $API_NS)"
else
  fail "api" "status [$status]: $(get configmap "api.$API_NAME" -n "$API_NS" -o 'jsonpath={.data.reason}')"
fi
accepted=$(get httproute.gateway.networking.k8s.io "api.$API_NAME" -n "$API_NS" -o 'jsonpath={.status.parents[0].conditions[?(@.type=="Accepted")].status}')
resolved=$(get httproute.gateway.networking.k8s.io "api.$API_NAME" -n "$API_NS" -o 'jsonpath={.status.parents[0].conditions[?(@.type=="ResolvedRefs")].status}')
[ "$accepted/$resolved" = True/True ] && pass "HTTPRoute api.$API_NAME is Accepted, its backend resolved" \
  || fail "route" "HTTPRoute $API_NS/api.$API_NAME Accepted=[$accepted] ResolvedRefs=[$resolved]: oc describe httproute -n $API_NS"
[ -n "$(get authorizationpolicy.security.istio.io "api.$API_NAME" -n "$GW_NS" -o name)" ] \
  && pass "API rule api.$API_NAME exists" \
  || fail "rule" "AuthorizationPolicy api.$API_NAME is not in $GW_NS: read the refused list of the policy TemplateInstance (oc get templateinstances.templates.v2.stakater.com api-gateway-policy-$tenant -n $PLATFORM_NS -o yaml)"
# The tenant's status (drop 2, story G.3): the API's own lines, and the routes
# on the gateway that no api request made.
if get configmap mto-api-gateway-apis -n "$GW_NS" -o json | grep '"notApis"' > /dev/null; then
  sts() { get configmap mto-api-gateway-apis -n "$GW_NS" -o "jsonpath={.data.$1}"; }
  for key in refused invalid unattached outsideMesh lockBypass; do
    line=$(sts "$key" | grep -F "$API_NS/$API_NAME: " || true)
    [ -z "$line" ] && pass "$key: nothing about $API_NS/$API_NAME" || fail "status" "$key: $line"
  done
  not_apis=$(sts notApis)
  [ -z "$not_apis" ] && pass "no route on the gateway that an api request did not make" \
    || warn "status" "routes on the gateway that no api request made (they serve nothing): $(printf '%s' "$not_apis" | tr '\n' ';')"
  pm_api=$("$OC" api-resources --api-group=monitoring.coreos.com -o name 2> /dev/null || true)
  if printf '%s\n' "$pm_api" | grep '^podmonitors' > /dev/null; then
    [ -n "$(get podmonitor.monitoring.coreos.com mto-api-gateway -n "$GW_NS" -o name)" ] && pass "PodMonitor mto-api-gateway exists in $GW_NS" \
      || warn "metrics" "no PodMonitor mto-api-gateway in $GW_NS: is monitoring.podMonitor.enabled false?"
  fi
else
  warn "status" "ConfigMap mto-api-gateway-apis in $GW_NS has no notApis: is the chart older than drop 2?"
fi
backend=$(get configmap "api.$API_NAME" -n "$API_NS" -o 'jsonpath={.data.backend}')
case "$backend" in
  external*)
    ext=$(get service "mto-api-$API_NAME-external" -n "$API_NS" -o 'jsonpath={.spec.type} {.spec.externalName}')
    [ "${ext%% *}" = ExternalName ] && pass "backend outside the cluster: ExternalName Service to ${ext#* }" \
      || fail "external" "Service mto-api-$API_NAME-external in $API_NS is [$ext], want an ExternalName Service"
    for k in serviceentry.networking.istio.io destinationrule.networking.istio.io; do
      [ -n "$(get "$k" "api.$API_NAME.external" -n "$GW_NS" -o name)" ] && pass "${k%%.*} api.$API_NAME.external exists in $GW_NS" \
        || fail "external" "${k%%.*} api.$API_NAME.external is not in $GW_NS: read the policy TemplateInstance's status"
    done
    case "$backend" in *MUTUAL*)
      if [ "$("$OC" auth can-i list secrets -n "$GW_NS" --as "system:serviceaccount:$GW_NS:mto-api-gateway-istio" 2> /dev/null)" = yes ]; then
        pass "the gateway may list Secrets in $GW_NS, so istiod gives it its client certificate (MUTUAL)"
      else
        fail "external" "tls MUTUAL: the gateway's ServiceAccount may not list Secrets in $GW_NS, so it gets no client key; grant it (charts/README.md)"
      fi ;;
    esac ;;
esac

# --- the rate limit (drop 2) -------------------------------------------------

rl=$(get configmap "api.$API_NAME" -n "$API_NS" -o 'jsonpath={.data.rateLimit}')
case "$rl" in
  on*)
    entries=" $(get envoyfilter.networking.istio.io mto-api-gateway-ratelimit -n "$GW_NS" \
      -o 'jsonpath={range .spec.configPatches[1].patch.value.rate_limits[*]}{.actions[1].header_value_match.descriptor_value}{" "}{end}') "
    case "$entries" in
      *" $API_NAME "*) pass "rate limit [$rl]: the gateway's rate limit filter has an entry for $API_NAME" ;;
      *) fail "ratelimit" "api.$API_NAME says rateLimit [$rl], but EnvoyFilter mto-api-gateway-ratelimit in $GW_NS has no entry for it: read the policy TemplateInstance's status" ;;
    esac
    avail=$(get deployment ratelimit -n "$PLATFORM_NS" -o 'jsonpath={.status.availableReplicas}')
    [ "${avail:-0}" -ge 1 ] 2> /dev/null && pass "the rate limit service has $avail pod(s) ready" \
      || fail "ratelimit" "no ready pod of deployment/ratelimit in $PLATFORM_NS: its health check needs Redis (oc logs deploy/ratelimit -n $PLATFORM_NS; check rateLimit.redis and the password Secret)"
    # The chart's policy allows nothing; each tenant's policy allows only its own gateway.
    base=$(get authorizationpolicy.security.istio.io ratelimit -n "$PLATFORM_NS" -o 'jsonpath={.spec.action}/{.spec.rules}')
    [ "$base" = "ALLOW/" ] && pass "AuthorizationPolicy ratelimit allows nothing by itself" \
      || fail "ratelimit" "AuthorizationPolicy ratelimit in $PLATFORM_NS is [$base], want ALLOW with no rules: run the helm upgrade again"
    who=$(get authorizationpolicy.security.istio.io "mto-api-gateway-ratelimit-$tenant" -n "$PLATFORM_NS" -o 'jsonpath={.spec.rules[*].from[*].source.principals[*]}')
    case "$who" in
      */ns/"$GW_NS"/sa/mto-api-gateway-istio)
        [ "${who#* }" = "$who" ] && pass "only the gateway of $tenant may call the rate limit service for it: $who" \
          || fail "ratelimit" "AuthorizationPolicy mto-api-gateway-ratelimit-$tenant allows more than the gateway: [$who]" ;;
      *) fail "ratelimit" "AuthorizationPolicy mto-api-gateway-ratelimit-$tenant in $PLATFORM_NS allows [$who], want only <trust domain>/ns/$GW_NS/sa/mto-api-gateway-istio: read the policy TemplateInstance's status" ;;
    esac
    ;;
  off*) pass "rate limit [$rl]" ;;
  "") warn "ratelimit" "api.$API_NAME has no rateLimit key: the chart is older than drop 2" ;;
  *) fail "ratelimit" "api.$API_NAME says rateLimit [$rl]" ;;
esac

# --- the backend lock (drop 2, story G.4) -----------------------------------

lock=$(get configmap "api.$API_NAME" -n "$API_NS" -o 'jsonpath={.data.backendLock}')
be_svc=$(get httproute.gateway.networking.k8s.io "api.$API_NAME" -n "$API_NS" -o 'jsonpath={.spec.rules[0].backendRefs[0].name}')
be_port=$(get httproute.gateway.networking.k8s.io "api.$API_NAME" -n "$API_NS" -o 'jsonpath={.spec.rules[0].backendRefs[0].port}')
case "$lock" in
  on*)
    ap=$(get authorizationpolicy.security.istio.io "mto-api-gateway-lock-$be_svc" -n "$API_NS" \
      -o 'jsonpath={.spec.action} {.spec.rules[0].from[0].source.notPrincipals[0]}')
    case "$ap" in
      "DENY "*"/ns/$GW_NS/sa/mto-api-gateway-istio") pass "backend lock [$lock]: DENY on Service $be_svc for every caller but the gateway" ;;
      *) fail "lock" "api.$API_NAME says backendLock [$lock], but AuthorizationPolicy mto-api-gateway-lock-$be_svc in $API_NS is [$ap]: read the policy TemplateInstance's status" ;;
    esac
    wp=$(get namespace "$API_NS" -o 'jsonpath={.metadata.labels.istio\.io/use-waypoint}')
    wp_ns=$(get namespace "$API_NS" -o 'jsonpath={.metadata.labels.istio\.io/use-waypoint-namespace}')
    wp_ns="${wp_ns:-$API_NS}"
    programmed=$(cond gateway.gateway.networking.k8s.io "$wp" "$wp_ns" Programmed)
    [ -n "$wp" ] && [ "$programmed" = True ] && pass "the waypoint $wp_ns/$wp of $API_NS is Programmed" \
      || fail "lock" "namespace $API_NS uses the waypoint [$wp_ns/$wp], Programmed=[$programmed] ($([ -n "$wp" ] && why gateway.gateway.networking.k8s.io "$wp" "$wp_ns" Programmed)): oc describe gateway $wp -n $wp_ns"
    bound=$(get authorizationpolicy.security.istio.io "mto-api-gateway-lock-$be_svc" -n "$API_NS" -o 'jsonpath={.status.conditions[?(@.type=="WaypointAccepted")].status}')
    case "$bound" in
      True) pass "the waypoint enforces mto-api-gateway-lock-$be_svc (WaypointAccepted)" ;;
      "") warn "lock" "mto-api-gateway-lock-$be_svc has no WaypointAccepted condition: this Istio writes no policy status; the call below shows the lock" ;;
      *) fail "lock" "mto-api-gateway-lock-$be_svc: WaypointAccepted=[$bound]: oc get authorizationpolicy mto-api-gateway-lock-$be_svc -n $API_NS -o yaml" ;;
    esac
    if [ -n "${LOCK_FROM:-}" ]; then
      mode=$(get namespace "$LOCK_FROM" -o 'jsonpath={.metadata.labels.istio\.io/dataplane-mode}')
      if [ "$LOCK_FROM" = "$GW_NS" ]; then
        fail "lock" "LOCK_FROM is the gateway's namespace; choose another namespace in the mesh"
      elif [ "$mode" != ambient ]; then
        warn "lock" "namespace $LOCK_FROM is not in the ambient mesh: a call from outside the mesh skips the waypoint (a known limit), so the test proves nothing there"
      else
        # The API's path, as in the calls below.
        lock_path="/${url#https://*/}"; [ "$lock_path" = "/$url" ] && lock_path=/
        # .svc: the pod's DNS search path adds the cluster's own domain.
        direct="http://$be_svc.$API_NS.svc:$be_port${CALL_PATH:-$lock_path}"
        # Small requests and limits for a namespace with a quota; the
        # restricted security settings. No runAsUser: OpenShift sets it.
        lock_pod="smoke-lock-$RANDOM"
        spec=$(printf '{"spec":{"securityContext":{"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"%s","image":"%s","command":["curl","-s","-w","\\n%%{http_code}","--max-time","10","%s"],"resources":{"requests":{"cpu":"10m","memory":"32Mi"},"limits":{"cpu":"100m","memory":"64Mi"}},"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}' \
          "$lock_pod" "$CURL_IMAGE" "$direct")
        out=$("$OC" run "$lock_pod" -n "$LOCK_FROM" --image="$CURL_IMAGE" \
          --restart=Never --rm -i --quiet --overrides="$spec" 2>&1)
        lock_pod=""
        code=$(printf '%s' "$out" | tail -c 3)
        # The waypoint's own refusal: a backend that answers 403 itself proves nothing.
        denied=$(printf '%s' "$out" | grep 'RBAC: access denied' || true)
        case "$code" in
          403) if [ -n "$denied" ]; then pass "a pod in $LOCK_FROM calls $direct directly: 403 from the waypoint, the lock holds"
               else fail "lock" "a pod in $LOCK_FROM called $direct directly and got 403 from the backend itself, not the waypoint's 'RBAC: access denied' ([$out]): the lock does not hold"; fi ;;
          *) fail "lock" "a pod in $LOCK_FROM called $direct directly and got [$out], want 403: is CALL_PATH an open path (backendLock.publicPaths)? Is $LOCK_FROM in the mesh?" ;;
        esac
      fi
    else
      warn "lock" "no LOCK_FROM: the direct call to the backend that must get 403 was not tried"
    fi
    ;;
  off*) warn "lock" "backend lock [$lock]: any caller in the cluster can call Service $API_NS/$be_svc directly; the backend must check the caller itself" ;;
  "") case "$backend" in
        external*) ;;
        *) warn "lock" "api.$API_NAME has no backendLock key: the chart is older than drop 2" ;;
      esac ;;
  *) fail "lock" "api.$API_NAME says backendLock [$lock]" ;;
esac

# --- admission ----------------------------------------------------------------

refused() { # refused <check> <what> <text the refusal must hold>: a server dry run of stdin must fail with that text
  local out rc=0
  out=$("$OC" apply --dry-run=server -f - 2>&1) || rc=$?
  if [ "$rc" != 0 ] && printf '%s' "$out" | grep -F "$3" > /dev/null; then
    pass "admission refuses $2"
  else
    fail "$1" "$2: want a refusal that says [$3]; got exit $rc: $out"
  fi
}
if [ -n "$(get validatingadmissionpolicy mto-api-gateway-reserved-names -o name)" ]; then
  # A name the extension renders, made in advance, would stay in its place.
  refused admission "a ConfigMap with a name reserved for the extension, in a tenant namespace" "reserved for the API gateway extension" <<EOF
apiVersion: v1
kind: ConfigMap
metadata: { name: mto-api-gateway-smoke-probe, namespace: $GW_NS }
data: { probe: "yes" }
EOF
fi
if [ -n "$(get validatingadmissionpolicy mto-api-gateway-requests -o name)" ]; then
  refused admission "a version the platform does not allow" "the platform allows" <<EOF
apiVersion: templates.v2.stakater.com/v2alpha1
kind: TemplateInstance
metadata: { name: smoke-probe, namespace: $GW_NS }
spec:
  templateRef: { name: api-gateway, namespace: $PLATFORM_NS }
  parameters: [{ name: version, value: "0.0.0-smoke" }]
EOF
  refused admission "a parameter read with valueFrom" "valueFrom is not allowed" <<EOF
apiVersion: templates.v2.stakater.com/v2alpha1
kind: TemplateInstance
metadata: { name: smoke-probe, namespace: $API_NS }
spec:
  templateRef: { name: api, namespace: $PLATFORM_NS }
  parameters: [{ name: path, valueFrom: { secretKeyRef: { name: smoke-probe, key: k } } }]
EOF
  refused admission "an object with the extension's label, made by someone else" "only Template Operator" <<EOF
apiVersion: v1
kind: ConfigMap
metadata: { name: smoke-probe, namespace: $GW_NS, labels: { api-gateway.stakater.com/managed: "true" } }
data: { probe: "yes" }
EOF
  if [ -n "${TEAM_USER:-}" ]; then
    out=$("$OC" patch templateinstance.templates.v2.stakater.com "$GW_REQUEST" -n "$GW_NS" --as "$TEAM_USER" --dry-run=server \
      --type=json -p '[{"op": "remove", "path": "/metadata/finalizers"}]' 2>&1) && rc=0 || rc=$?
    if [ "$rc" != 0 ] && printf '%s' "$out" | grep -F "only Template Operator removes its finalizer" > /dev/null; then
      pass "admission refuses a team that removes the finalizer from its request"
    else
      fail "admission" "TEAM_USER $TEAM_USER removing the finalizer of $GW_NS/$GW_REQUEST: want a refusal from mto-api-gateway-request-finalizer; got exit $rc: $out"
    fi
  else
    warn "admission" "no TEAM_USER: the check that a team can't remove the finalizer was not tried"
  fi
fi

# --- calls --------------------------------------------------------------------

if [ -z "$url" ]; then
  echo; echo "smoke-test: no API URL, so no calls; $fails check(s) failed"; exit 1
fi
host="${url#https://}"; host="${host%%/*}"
path="/${url#https://*/}"; [ "$path" = "/$url" ] && path=/
CALL_PATH="${CALL_PATH:-$path}"

ops=$(get configmap "api.$API_NAME" -n "$API_NS" -o 'jsonpath={.data.operations}')
if [ -z "${TOKEN:-}" ] && [ -n "${TOKEN_URL:-}" ]; then
  # The secret goes through stdin, never on curl's command line.
  TOKEN=$(printf '%s' "${CLIENT_SECRET:?set CLIENT_SECRET}" | curl -s --max-time 20 "$TOKEN_URL" -d grant_type=client_credentials \
    --data-urlencode "client_id=${CLIENT_ID:?set CLIENT_ID}" --data-urlencode "client_secret@-" \
    | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')
  [ -n "$TOKEN" ] && pass "got a token from $TOKEN_URL" \
    || fail "token" "no access_token from $TOKEN_URL: check the URL, CLIENT_ID and CLIENT_SECRET, and that the client has the client credentials grant"
fi

if [ -n "${TOKEN:-}" ]; then
  tok_h=$(auth_file token "$TOKEN")
  printf '%s' "$TOKEN" > "$tmp/token.raw"
fi
if [ "$VIA" = route ]; then
  base="https://$host"; resolve=()
else
  # A random port, so the calls never reach another program on a fixed one.
  port="${PF_PORT:-$((20000 + RANDOM % 10000))}"
  # The listener's port on the Service (the chart's gateway.port), not 15021.
  svc_port=$(get service mto-api-gateway-istio -n "$GW_NS" -o 'jsonpath={.spec.ports[?(@.name=="tenant")].port}')
  [ -n "$svc_port" ] || { fail "service" "Service mto-api-gateway-istio has no port named tenant: is gateway.port the listener's port?"; svc_port=443; }
  "$OC" port-forward -n "$GW_NS" svc/mto-api-gateway-istio "$port:$svc_port" > /dev/null 2>&1 &
  pf=$!
  base="https://$host:$port"; resolve=(--resolve "$host:$port:127.0.0.1")
  up=""
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$pf" 2> /dev/null || break
    curl -sk -o /dev/null --max-time 3 "${resolve[@]}" "$base/" && { up=yes; break; }
    sleep 1
  done
  if [ -z "$up" ]; then
    fail "port-forward" "no answer through oc port-forward to svc/mto-api-gateway-istio:$svc_port on local port $port (in use? set PF_PORT; or try VIA=route)"
    echo; echo "smoke-test: no calls; $fails check(s) failed"; exit 1
  fi
fi
call() { # call [curl args...] -> the HTTP status code
  curl -sk -o /dev/null -w '%{http_code}' --max-time 10 ${resolve[@]+"${resolve[@]}"} -H "Host: $host" -X "$CALL_METHOD" "$@" "$base$CALL_PATH"
}
body() { # body [curl args...] -> the response body
  curl -sk --max-time 10 ${resolve[@]+"${resolve[@]}"} -H "Host: $host" -X "$CALL_METHOD" "$@" "$base$CALL_PATH"
}

code=$(call)
[ "$code" = 403 ] && pass "no token: 403" \
  || fail "no-token" "got $code, want 403: are the root policies selecting the gateway pods (see above)?"
code=$(call -H "Authorization: Bearer not.a.token")
[ "$code" = 401 ] && pass "a broken token: 401" \
  || fail "bad-token" "got $code, want 401: is the token check (RequestAuthentication) on the gateway?"
if [ -n "${TOKEN:-}" ]; then
  code=$(call -H @"$tok_h")
  case "$code" in
    2??|3??) pass "TOKEN: $code" ;;
    401) fail "token" "got 401 with TOKEN: istiod can't check it; its iss must be a registered issuer's url, and istiod must reach the keys (jwksUri, the CA)" ;;
    403) if [ -n "$ops" ]; then
           fail "token" "got 403 with TOKEN for $CALL_METHOD $CALL_PATH: the API serves only [$ops]; set CALL_METHOD and CALL_PATH to one of them, or check the token's aud, azp and roles claim (api.$tenant.$API_NAME)"
         else
           fail "token" "got 403 with TOKEN: check its aud, its azp, and that its roles claim holds api.$tenant.$API_NAME"
         fi ;;
    404) warn "token" "got 404 with TOKEN: the gateway let the call through, but the backend has no $CALL_PATH (set CALL_PATH to a path it serves)" ;;
    5*) fail "token" "got $code with TOKEN: the token passed, the backend failed (is the Service up?)" ;;
    000) fail "token" "no answer from $base$CALL_PATH" ;;
    *) fail "token" "got $code with TOKEN, want 2xx or 3xx" ;;
  esac
  code=$(call -G --data-urlencode "access_token@$tmp/token.raw")
  [ "$code" = 403 ] && pass "a token in the query string only: 403" \
    || fail "query-token" "got $code, want 403: the token check must read only the Authorization header"
  if [ "${ECHO:-}" = 1 ]; then
    # The backend shows what reached it. A forged header must never arrive.
    # A marker header of our own must arrive, or the body proves nothing.
    marker="smoke-echo-$RANDOM$RANDOM"
    # The caller and roles headers: the header filter lists them first, each
    # in both spellings, also when the team turned them off.
    std=$(get envoyfilter.networking.istio.io mto-api-gateway-strip-headers -n "$GW_NS" -o 'jsonpath={..remove}' \
      | tr ' ' '\n' | grep -v _ | head -2 | tr '\n' ' ')
    [ -n "${std// /}" ] || std="x-sub x-roles"
    # Each header also in its underscore form (x_sub): Envoy can pass it on as x-sub.
    for name in $std $claim_headers; do
      for h in "$name" "${name//-/_}"; do
        b=$(body -H @"$tok_h" -H "x-smoke-echo: $marker" -H "$h: smoke-forged-value")
        if ! printf '%s' "$b" | grep "$marker" > /dev/null; then
          fail "echo" "the backend did not return the request's headers at $CALL_PATH: set CALL_PATH to a path that echoes them (httpbin /headers or /anything), or leave ECHO out"; break 2
        elif printf '%s' "$b" | grep -i 'smoke-forged-value' > /dev/null; then
          fail "forged" "a caller's own $h reached the backend: the header filter must remove it"
        else
          pass "a caller's own $h never reaches the backend"
        fi
      done
    done
    if [ -n "$caller_off" ]; then
      b=$(body -H @"$tok_h" -H "x-smoke-echo: $marker")
      for name in $std; do
        if ! printf '%s' "$b" | grep "$marker" > /dev/null; then
          fail "echo" "the backend did not return the request's headers at $CALL_PATH"; break
        elif printf '%s' "$b" | grep -i "\"$name\"" > /dev/null; then
          fail "caller-off" "callerHeaders is off, but the backend got $name: read RequestAuthentication mto-api-gateway-jwt in $GW_NS"
        else
          pass "callerHeaders off: the backend gets no $name"
        fi
      done
    fi
    if [ -n "$corr_header" ]; then
      b=$(body -H @"$tok_h")
      printf '%s' "$b" | grep -i "$corr_header" > /dev/null && pass "the gateway adds $corr_header when the caller sends none" \
        || fail "correlation" "the backend got no $corr_header: read EnvoyFilter mto-api-gateway-correlation-id in $GW_NS"
      mine="smoke-$RANDOM$RANDOM"
      b=$(body -H @"$tok_h" -H "$corr_header: $mine")
      printf '%s' "$b" | grep "$mine" > /dev/null && pass "the gateway keeps the caller's $corr_header" \
        || fail "correlation" "the caller's $corr_header did not reach the backend unchanged"
    fi
  else
    warn "echo" "no ECHO=1: the header checks through an echo backend were not tried"
  fi
  if [ -n "${RL_BURST:-}" ]; then
    # Last: the burst uses up TOKEN's calls for this minute, so a call after it gets 429.
    # All at once: the limit counts calls per unit of time, and one call
    # after the other through a port-forward may stay under it.
    # ",<code>x<count>,...": a count can never read as a code.
    mkdir -p "$tmp/burst"; pids=()
    for i in $(seq "$RL_BURST"); do call -H @"$tok_h" > "$tmp/burst/$i" & pids+=($!); done
    wait "${pids[@]}"
    codes=",$(for f in "$tmp"/burst/*; do cat "$f"; echo; done | sort | uniq -c | awk '{printf "%sx%s,", $2, $1}')"
    case "$rl:$codes" in
      *",5"[0-9][0-9]"x"*) fail "ratelimit" "$RL_BURST calls with TOKEN: [$codes]; a 5xx: is the rate limit service up (failureModeAllow false refuses when it is not)?" ;;
      on*",429x"*) pass "$RL_BURST calls with TOKEN: [$codes]; the limit holds" ;;
      on*) fail "ratelimit" "$RL_BURST calls at once with TOKEN: [$codes], no 429: does the gateway know the rate limit service (oc logs of a gateway pod)? With a tier per second, the calls may be too slow: give the test a tier per minute" ;;
      *",429x"*) fail "ratelimit" "$RL_BURST calls with TOKEN: [$codes]: a 429, but the API's rate limit is [$rl]" ;;
      *",2"[0-9][0-9]"x"*) pass "$RL_BURST calls with TOKEN: [$codes]; no limit, as the API's status says" ;;
      *) fail "ratelimit" "$RL_BURST calls with TOKEN: [$codes]; no call got through" ;;
    esac
  fi
else
  warn "token" "no TOKEN, TOKEN_URL: the call that must pass was not tried"
fi
if [ -n "${OTHER_TOKEN:-}" ]; then
  code=$(call -H @"$(auth_file other "$OTHER_TOKEN")")
  [ "$code" = 403 ] && pass "a token without the API: 403" \
    || fail "other-token" "got $code, want 403: is OTHER_TOKEN really without api.$tenant.$API_NAME? Then the API rule lets in too much"
else
  warn "other-token" "no OTHER_TOKEN: the call that must get 403 for lack of the API's rule was not tried"
fi

echo
if [ "$fails" -gt 0 ]; then
  echo "smoke-test: $fails check(s) failed"
  exit 1
fi
echo "smoke-test: all checks passed"
