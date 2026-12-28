#!/usr/bin/env bats
# The platform as the tutorial left it, on OpenShift: the chart's parent and
# Templates, each tenant's gateway, and the router's Routes (story G.38).

setup() { load helpers; }

@test "the parent is Ready, the Templates of each tenant's version exist, and none is stuck in deletion" {
  [ "$(cond templateinstances.templates.v2.stakater.com mto-extension-api-gateway-parent "$PLATFORM_NS" Ready)" = True ] ||
    fail "TemplateInstance $PLATFORM_NS/mto-extension-api-gateway-parent is not Ready"
  local t ns req v
  for t in api-gateway api; do
    "$OC" get templates.templates.v2.stakater.com "$t" -n "$PLATFORM_NS" -o name > /dev/null || fail "no Template $t in $PLATFORM_NS"
  done
  for ns in "$NS" ${OTHER_NS:+"$OTHER_NS"}; do
    if [ "$ns" = "$NS" ]; then req=$GATEWAY_REQUEST; else req=$OTHER_GATEWAY_REQUEST; fi
    v=$(version_of "$ns" "$req")
    [ -n "$v" ] || fail "a gateway request names no version"
    "$OC" get templates.templates.v2.stakater.com "api-gateway-policy-v${v//./-}" -n "$PLATFORM_NS" -o name > /dev/null ||
      fail "no policy Template for version $v in $PLATFORM_NS"
  done
  local deleting
  deleting=$("$OC" get templates.templates.v2.stakater.com -n "$PLATFORM_NS" -o 'jsonpath={range .items[?(@.metadata.deletionTimestamp)]}{.metadata.name} {end}')
  [ -z "$deleting" ] || fail "Templates stuck in deletion: $deleting"
}

@test "each tenant's gateway is ok and Programmed behind a ClusterIP Service, and its pods run under restricted-v2" {
  # The requests the owners made in the tutorial have their gateways, and
  # need no security context constraint beyond OpenShift's default. No
  # acceptance id: the scenario of a new tenant's first request needs a
  # tenant without a gateway.
  local ns req tenant pods
  for ns in "$NS" ${OTHER_NS:+"$OTHER_NS"}; do
    if [ "$ns" = "$NS" ]; then req=$GATEWAY_REQUEST tenant=$TENANT; else req=$OTHER_GATEWAY_REQUEST tenant=$OTHER_TENANT; fi
    [ "$(cm "$ns" "mto-api-gateway-status.$req" status)" = ok ] ||
      fail "gateway request $ns/$req: $(cm "$ns" "mto-api-gateway-status.$req" status) $(cm "$ns" "mto-api-gateway-status.$req" reason)"
    [ "$(cm "$ns" "mto-api-gateway-status.$req" hostnames)" = "*.$tenant.$BASE_DOMAIN" ] ||
      fail "gateway request $ns/$req has the host names $(cm "$ns" "mto-api-gateway-status.$req" hostnames), want *.$tenant.$BASE_DOMAIN"
    [ "$(cond gateways.gateway.networking.k8s.io mto-api-gateway "$ns" Programmed)" = True ] ||
      fail "Gateway $ns/mto-api-gateway is not Programmed"
    [ "$("$OC" get service mto-api-gateway-istio -n "$ns" -o jsonpath='{.spec.type}')" = ClusterIP ] ||
      fail "Service $ns/mto-api-gateway-istio is not ClusterIP"
    pods=$("$OC" get pods -n "$ns" -l 'api-gateway.stakater.com/gateway=true' \
      -o 'jsonpath={range .items[*]}{.metadata.name} {.status.phase} {.metadata.annotations.openshift\.io/scc}{"\n"}{end}')
    [ -n "$pods" ] || fail "no gateway pod in $ns carries api-gateway.stakater.com/gateway=true"
    [ -z "$(printf '%s\n' "$pods" | awk '$2 != "Running" || $3 != "restricted-v2"')" ] ||
      fail "gateway pods in $ns not Running under restricted-v2: $pods"
  done
}

@test "the router admits every Route of the extension, and no other Route takes calls for its hosts" {
  # The router's admission is OpenShift's own: an older Route for the same
  # host (HostAlreadyClaimed) would take the API's calls past the gateway.
  local ns mine routes all others auto held
  mine=$(for ns in "$NS" ${OTHER_NS:+"$OTHER_NS"}; do
    "$OC" get routes.route.openshift.io -n "$ns" -o json |
      jq -r --arg ns "$ns" '.items[] | select(.metadata.name | startswith("mto-api-"))
        | [$ns, .metadata.name, .spec.host, (.spec.path // ""),
           ([.status.ingress[]?.conditions[]? | select(.type == "Admitted") | .status] | join(","))] | @tsv'
  done)
  printf '%s\n' "$mine" | awk -F'\t' -v h="$API_HOST" '$3 == h' | grep -q . || fail "no Route of the extension for $API_HOST in $NS"
  [ -z "$(printf '%s\n' "$mine" | awk -F'\t' '$5 == "" || $5 ~ /False/')" ] ||
    fail "Routes of the extension that the router did not admit: $(printf '%s\n' "$mine" | awk -F'\t' '$5 == "" || $5 ~ /False/')"
  routes=$("$OC" get routes.route.openshift.io -A -o json)
  all=$(jq -r '.items[] | [.metadata.namespace, .metadata.name, .spec.host, (.spec.path // "")] | @tsv' <<< "$routes")
  # Every other Route on such a host, on a path the extension's Route covers.
  others=$(printf '%s\n' "$mine" | while IFS=$'\t' read -r ns name host path _; do
    printf '%s\n' "$all" | awk -F'\t' -v ns="$ns" -v h="$host" -v p="$path" '
      $3 == h && !($1 == ns && $2 ~ /^mto-api-/) && (p == "" || p == "/" || $4 == p || index($4, p "/") == 1) { print $1 "/" $2 }'
  done)
  [ -z "$others" ] || fail "other Routes take calls for the extension's hosts: $others"
  # The automatic internal host of every API (story G.35): no Route of
  # another owner holds one. A Route made with spec.subdomain has its host
  # only in its status.
  auto=$("$OC" get configmap mto-api-gateway-auto-hosts -n "$PLATFORM_NS" -o json --ignore-not-found)
  [ -n "$auto" ] || return 0
  held=$(jq -r --argjson auto "$auto" '
    ($auto.data // {}) as $hosts | .items[] | select(.metadata.name | startswith("mto-api-") | not)
    | . as $r | ([.spec.host] + [.status.ingress[]?.host]) | unique[] | select(. != null and $hosts[.] != null)
    | "\($r.metadata.namespace)/\($r.metadata.name) holds \(.), the automatic host of \($hosts[.])"' <<< "$routes")
  [ -z "$held" ] || fail "Routes that the extension did not make hold automatic internal hosts: $held"
}
