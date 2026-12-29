#!/usr/bin/env bats
# Steps 4 and 5 of the tutorial, as the tenant's owner: a gateway request and
# a new API, called through the router, then deleted (story G.38).

setup_file() {
  export NEW_API="$RUN_ID-api" NEW_HOST="$RUN_ID.$TENANT.$BASE_DOMAIN"
  export NEW_HOST_PARAM=$NEW_HOST
  # PASSTHROUGH_ROUTES=false (the chart's entryPoint.passthroughRoutes): no
  # Route reaches a host under the base domain. The new API then has the
  # host "-" and answers on its automatic internal host only.
  if [ "$PASSTHROUGH_ROUTES" = false ]; then
    NEW_HOST="$NEW_API-$NS.$INTERNAL_DOMAIN" NEW_HOST_PARAM="-"
  fi
}

setup() { load helpers; }

# The router's Route for a host: its Admitted status, or nothing.
route_admitted() {
  "$OC" get routes.route.openshift.io -n "$NS" -o json |
    jq -r --arg h "$1" '[.items[] | select(.spec.host == $h) | .status.ingress[]?.conditions[]? | select(.type == "Admitted") | .status] | join(",")'
}

@test "the tenant's owner may ask for a gateway; the other tenant's owner may not" {
  # A server dry run: the tenant has its gateway already, and a second
  # request in the same tenant would risk it. No acceptance id: the
  # scenario of a new tenant's first request needs a real request.
  local version
  version=$(version_of "$NS" "$GATEWAY_REQUEST")
  run as_owner create --dry-run=server -f - < <(gateway_request "$RUN_ID-gw" "$NS" "{ name: version, value: \"$version\" }")
  [ "$status" = 0 ] && [[ $output == *"created (server dry run)"* ]] || fail "the owner of $TENANT: $output"
  [ -n "$OTHER_TENANT" ] || skip "OTHER_TENANT is empty: the owner of $TENANT may ask for a gateway, and there is no other owner to refuse"
  run as_other create --dry-run=server -f - < <(gateway_request "$RUN_ID-gw" "$NS" "{ name: version, value: \"$version\" }")
  [ "$status" != 0 ] && [[ $output == *forbidden* ]] || fail "the owner of $OTHER_TENANT in $NS: want forbidden, got: $output"
}

@test "AC-ISO-6: the tenant's owner publishes an API; its status is ok, its route is accepted, and the router admits its Route" {
  as_owner create -f - < <(api_request "$NEW_API" "$NS" "$NEW_HOST_PARAM" "$API_PATH" "${BACKEND%:*}" "${BACKEND##*:}") > /dev/null
  record "templateinstance $NS/$NEW_API (api request, as $OWNER)"
  wait_for 240 eval '[ "$(cm "$NS" "api.$NEW_API" status)" = ok ]' ||
    fail "api.$NEW_API: $(cm "$NS" "api.$NEW_API" status) $(cm "$NS" "api.$NEW_API" reason)"
  [ "$(cm "$NS" "api.$NEW_API" url)" = "https://$NEW_HOST$API_PATH" ] || fail "url: $(cm "$NS" "api.$NEW_API" url)"
  [ "$(cm "$NS" "api.$NEW_API" rule)" = "api.$TENANT.$NEW_API" ] || fail "rule: $(cm "$NS" "api.$NEW_API" rule)"
  wait_for 120 eval '[ "$("$OC" get httproutes.gateway.networking.k8s.io "api.$NEW_API" -n "$NS" -o "jsonpath={.status.parents[0].conditions[?(@.type==\"Accepted\")].status}/{.status.parents[0].conditions[?(@.type==\"ResolvedRefs\")].status}")" = True/True ]'
  wait_for 120 eval '[ "$(route_admitted "$NEW_HOST")" = True ]'
}

@test "AC-AUTH-3: the router sends the new host to the tenant's gateway, which refuses shop there and serves it on its own API" {
  # shop holds api.<tenant>.orders, not the new API's role.
  [ "$(cm "$NS" "api.$NEW_API" status)" = ok ] || skip "the new API is not published (the case before failed)"
  local shop
  shop=$(token "$CALLER")
  # Until the router and the gateway know the new host: no answer, or 503.
  RETRY_ON="000 503" RETRY_FOR=120 expect_code 403 "" "https://$NEW_HOST$API_PATH/headers"
  grep -q 'RBAC: access denied' "$BATS_TEST_TMPDIR/body" || fail "the 403 is not the gateway's: $(head -c 200 "$BATS_TEST_TMPDIR/body")"
  expect_code 403 "$shop" "https://$NEW_HOST$API_PATH/headers"
  expect_code 200 "$shop" "$API_URL/headers"
}

@test "AC-LIFE-2: deleting the API removes its route, its rule and its Route; the tutorial's API still serves" {
  # In part: the backend lock stays, as the tutorial's API uses the same
  # Service.
  "$OC" get templateinstances.templates.v2.stakater.com "$NEW_API" -n "$NS" -o name > /dev/null 2>&1 ||
    skip "the new API was not made (the case before failed)"
  as_owner delete templateinstances.templates.v2.stakater.com "$NEW_API" -n "$NS" --wait=false > /dev/null
  wait_for 180 eval '! "$OC" get templateinstances.templates.v2.stakater.com "$NEW_API" -n "$NS" -o name > /dev/null 2>&1'
  wait_for 120 eval '[ -z "$("$OC" get configmap/api.$NEW_API httproutes.gateway.networking.k8s.io/api.$NEW_API authorizationpolicies.security.istio.io/api.$NEW_API -n "$NS" -o name --ignore-not-found)" ]'
  wait_for 120 eval '! "$OC" get routes.route.openshift.io -n "$NS" -o jsonpath="{.items[*].spec.host}" | grep -qF "$NEW_HOST"'
  expect_code 200 "$(token "$CALLER")" "$API_URL/headers"
}
