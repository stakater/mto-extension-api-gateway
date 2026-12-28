#!/usr/bin/env bats
# Step 7 of the tutorial: the caller's tier limit holds (story G.38).

setup() { load helpers; }

# gateway_second: the second of the minute on the gateway's own clock (its
# date header), from a call without a token, which the limit does not count.
gateway_second() {
  http "" "$API_URL/headers" > /dev/null
  sed -n 's/^[Dd]ate: .* [0-9]*:[0-9]*:\([0-9]*\) GMT.*/\1/p' "$BATS_TEST_TMPDIR/headers" | sed 's/^0//'
}

@test "AC-RL-1: shop gets 200 up to its tier's limit in one window, then 429" {
  local shop codes=() want=() i s minute_start
  [[ $(cm "$NS" "api.$API" rateLimit) == on* ]] || skip "the rate limit is off for $NS/$API: $(cm "$NS" "api.$API" rateLimit)"
  shop=$(token "$CALLER")
  # The limit counts per minute. The cases before used some of this minute's
  # calls, so wait until a minute has started and none of its calls is used.
  s=$(gateway_second)
  [ -n "$s" ] || fail "no date header from the gateway"
  minute_start=$((SECONDS - s))
  wait_for 75 eval 's=$(gateway_second); [ "$SECONDS" -ge $((minute_start + 60)) ] && [ "$s" -le 10 ]'
  for i in $(seq $((RL_LIMIT + 5))); do codes+=("$(http "$shop" "$API_URL/headers")"); done
  for i in $(seq "$RL_LIMIT"); do want+=(200); done
  for i in 1 2 3 4 5; do want+=(429); done
  [ "${codes[*]}" = "${want[*]}" ] || fail "$((RL_LIMIT + 5)) calls in one minute: got [${codes[*]}], want [${want[*]}]"
}
