#!/usr/bin/env bats
# Step 7 of the tutorial: the caller's tier limit holds (story G.38).

setup() { load helpers; }

@test "AC-RL-1: shop gets 200 up to its tier's limit in one window, then 429" {
  local shop codes=() want=() i
  [[ $(cm "$NS" "api.$API" rateLimit) != off* ]] || skip "the rate limit is off for $NS/$API: $(cm "$NS" "api.$API" rateLimit)"
  shop=$(token "$CALLER")
  # The cases before used some of this minute's calls.
  new_rate_window
  for i in $(seq $((RL_LIMIT + 5))); do codes+=("$(http "$shop" "$API_URL/headers")"); done
  for i in $(seq "$RL_LIMIT"); do want+=(200); done
  for i in 1 2 3 4 5; do want+=(429); done
  [ "${codes[*]}" = "${want[*]}" ] || fail "$((RL_LIMIT + 5)) calls in one minute: got [${codes[*]}], want [${want[*]}]"
}
