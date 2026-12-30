#!/usr/bin/env bats
# Step 9 of the tutorial: each team moves its gateway to a version when it
# chooses, and only to one the platform allows (story G.38).

setup_file() {
  export ORIGINAL_VERSION
  ORIGINAL_VERSION=$("$OC" get templateinstances.templates.v2.stakater.com "$GATEWAY_REQUEST" -n "$NS" \
    -o 'jsonpath={.spec.parameters[?(@.name=="version")].value}')
}

setup() { load helpers; }

# set_version <version>: the tenant's owner sets the version of its gateway
# request, and keeps its other parameters.
set_version() {
  local params
  params=$("$OC" get templateinstances.templates.v2.stakater.com "$GATEWAY_REQUEST" -n "$NS" -o json |
    jq -c --arg v "$1" '{spec: {parameters: (.spec.parameters | map(if .name == "version" then .value = $v else . end))}}')
  as_owner patch templateinstances.templates.v2.stakater.com "$GATEWAY_REQUEST" -n "$NS" --type=merge -p "$params" > /dev/null
}

# on_version <version>: the tenant's status, the platform's list and the
# Gateway all say the version.
on_version() {
  [ "$(cm "$NS" "mto-api-gateway-status.$GATEWAY_REQUEST" version)" = "$1" ] &&
    [ "$("$OC" get configmap mto-api-gateway-versions -n "$PLATFORM_NS" -o "jsonpath={.data.$TENANT}")" = "$1" ] &&
    { [ "$1" = 1.0.0 ] || [ "$("$OC" get gateways.gateway.networking.k8s.io mto-api-gateway -n "$NS" -o 'jsonpath={.metadata.labels.api-gateway\.stakater\.com/version}')" = "$1" ]; }
}

# gateway_pods: each gateway pod of the tenant, with its restarts.
gateway_pods() {
  "$OC" get pods -n "$NS" -l 'api-gateway.stakater.com/gateway=true' \
    -o 'jsonpath={range .items[*]}{.metadata.uid} {.status.containerStatuses[*].restartCount}{"\n"}{end}' | sort
}

@test "AC-OPS-5: a gateway request with a version the platform does not allow, or with none, is refused; the platform lists each tenant's version" {
  refused "set to one of the versions the platform allows" as_owner create < <(gateway_request "$RUN_ID-gw" "$NS" '{ name: version, value: "0.0.0" }')
  refused "needs the parameter version" as_owner create < <(gateway_request "$RUN_ID-gw" "$NS" '{ name: correlationId, value: "on" }')
  local listed
  listed=$("$OC" get configmap mto-api-gateway-versions -n "$PLATFORM_NS" -o jsonpath='{.data}')
  [ "$(jq -r --arg t "$TENANT" '.[$t]' <<< "$listed")" = "$ORIGINAL_VERSION" ] &&
    { [ -z "$OTHER_TENANT" ] || [ "$(jq -r --arg t "$OTHER_TENANT" '.[$t]' <<< "$listed")" = "$(version_of "$OTHER_NS" "$OTHER_GATEWAY_REQUEST")" ]; } ||
    fail "mto-api-gateway-versions lists $listed; $NS/$GATEWAY_REQUEST names $ORIGINAL_VERSION${OTHER_TENANT:+, $OTHER_NS/$OTHER_GATEWAY_REQUEST names $(version_of "$OTHER_NS" "$OTHER_GATEWAY_REQUEST")}"
}

@test "AC-OPS-5: the gateway moves to another version and back with no restart; a client sees no 5xx and no 403" {
  [ -n "$MOVE_TO" ] || skip "set MOVE_TO=<version> to run it: it changes $NS/$GATEWAY_REQUEST, which this run does not own"
  [ "$MOVE_TO" != "$ORIGINAL_VERSION" ] || fail "MOVE_TO is the version the request names already ($ORIGINAL_VERSION)"
  local pods other shop codes="$BATS_TEST_TMPDIR/codes" v
  pods=$(gateway_pods)
  [ -z "$OTHER_TENANT" ] || other=$(version_of "$OTHER_NS" "$OTHER_GATEWAY_REQUEST")
  shop=$(token "$CALLER")
  # A client calls once a second through both moves. 429 is its tier's
  # limit, not a failure.
  ( while [ ! -f "$BATS_TEST_TMPDIR/stop" ]; do
      http "$shop" "$API_URL/headers" >> "$codes"
      echo >> "$codes"
      sleep 1
    done ) 3>&- &
  for v in "$MOVE_TO" "$ORIGINAL_VERSION"; do
    set_version "$v"
    record "moved $NS/$GATEWAY_REQUEST to version $v (as $OWNER)"
    wait_for 240 on_version "$v" || { touch "$BATS_TEST_TMPDIR/stop"; return 1; }
    [ "$(gateway_pods)" = "$pods" ] || { touch "$BATS_TEST_TMPDIR/stop"; fail "on $v, gateway pods restarted: before [$pods], now [$(gateway_pods)]"; }
    [ -z "$OTHER_TENANT" ] || [ "$(version_of "$OTHER_NS" "$OTHER_GATEWAY_REQUEST")" = "$other" ] || { touch "$BATS_TEST_TMPDIR/stop"; fail "$OTHER_TENANT moved too"; }
  done
  touch "$BATS_TEST_TMPDIR/stop"
  wait
  [ -z "$(grep -E '^(5..|403|000)$' "$codes")" ] || fail "the client got: $(sort "$codes" | uniq -c | tr '\n' ' ')"
  grep -qx 200 "$codes" || fail "the client got no 200: $(sort "$codes" | uniq -c | tr '\n' ' ')"
}

teardown_file() {
  load helpers
  # The move's case failed half-way: give the request its version back.
  if [ -n "$MOVE_TO" ] && [ -n "$ORIGINAL_VERSION" ] && [ "$(version_of "$NS" "$GATEWAY_REQUEST")" != "$ORIGINAL_VERSION" ]; then
    set_version "$ORIGINAL_VERSION"
    wait_for 240 on_version "$ORIGINAL_VERSION"
  fi
}
