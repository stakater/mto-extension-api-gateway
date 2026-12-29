#!/usr/bin/env bats
# Steps 6 and 7 of the tutorial: callers with and without a right token call
# the tutorial's API through the router and the tenant's gateway (story G.38).

setup() {
  load helpers
  url="$API_URL/headers"
  shop=$(token "$CALLER")
}

@test "AC-AUTH-1: no token, or a token in the query string only, gets 403; shop gets 200" {
  expect_code 403 "" "$url"
  local got
  got=$(http_query_token "$shop" "$url")
  [ "$got" = 403 ] || fail "a token in the query string only: want 403, got $got"
  expect_code 200 "$shop" "$url"
}

@test "AC-AUTH-2: a value that is not a token, and shop's claims signed with another key, get 401; shop gets 200" {
  # In part: an expired token and a token for another audience need a
  # change of the realm.
  expect_code 401 "not-a-token" "$url"
  expect_code 401 "$(resign "$shop")" "$url"
  expect_code 200 "$shop" "$url"
}

@test "AC-AUTH-3: bare, whose token holds no API role, gets 403; shop gets 200" {
  [ -n "$BARE_CALLER" ] || skip "BARE_CALLER is empty: the realm has no caller without an API role"
  local bare
  bare=$(token "$BARE_CALLER")
  expect_code 403 "$bare" "$url"
  expect_code 200 "$shop" "$url"
}

@test "AC-AUTH-4: forged caller headers never reach the backend; the gateway sets x-sub and x-roles from the token" {
  local roles mark="forged-$RUN_ID"
  ! cm "$NS" mto-api-gateway-apis settings | grep -qx 'callerHeaders: off' ||
    skip "the gateway request $NS/$GATEWAY_REQUEST turns callerHeaders off, so the backend gets no x-sub and no x-roles; the kind lab checks that setting (G.34)"
  roles=$(claims "$shop" | jq -c '.allowed_apis')
  # A migrated API also takes its old role name with a tier: <LEGACY_ROLE>-<tier>.
  [[ $roles == *"\"api.$TENANT.$API."* ]] || { [ -n "$LEGACY_ROLE" ] && [[ $roles == *"\"$LEGACY_ROLE-"* ]]; } ||
    fail "the token of $CALLER holds no role for api.$TENANT.$API: $roles"
  for forged in yes no; do
    if [ "$forged" = yes ]; then
      expect_code 200 "$shop" "$url" -H "x-sub: $mark" -H "x_sub: $mark" -H "x-roles: api.$OTHER_TENANT.$mark"
    else
      expect_code 200 "$shop" "$url"
    fi
    [ "$(echoed x-sub)" = "$CALLER" ] || fail "forged=$forged: the backend got x-sub [$(echoed x-sub)], want $CALLER"
    [ "$(echoed x-roles | base64 -d | jq -c .)" = "$roles" ] ||
      fail "forged=$forged: the backend got x-roles [$(echoed x-roles)], want $roles in base64"
    [ -z "$(echoed x_sub)" ] || fail "forged=$forged: a caller's x_sub reached the backend"
    [ "$(jq --arg m "$mark" '[.headers[] | if type == "array" then .[] else . end | tostring] | any(contains($m))' "$BATS_TEST_TMPDIR/body")" = false ] ||
      fail "forged=$forged: a forged value reached the backend: $(jq -c .headers "$BATS_TEST_TMPDIR/body")"
  done
}

@test "AC-KNOB-1: the team's correlation ID is set when the caller sends none, and kept when it sends one" {
  # In part: the tutorial's team turns correlationId on (step 9).
  local header mine
  header=$(cm "$NS" mto-api-gateway-apis settings | sed -n 's/^correlationId: on, header //p')
  [ -n "$header" ] || skip "the gateway request $NS/$GATEWAY_REQUEST does not turn correlationId on"
  expect_code 200 "$shop" "$url"
  [ -n "$(echoed "$header")" ] || fail "the backend got no $header"
  mine="$RUN_ID-$RANDOM"
  expect_code 200 "$shop" "$url" -H "$header: $mine"
  [ "$(echoed "$header")" = "$mine" ] || fail "the caller's $header [$mine] reached the backend as [$(echoed "$header")]"
}
