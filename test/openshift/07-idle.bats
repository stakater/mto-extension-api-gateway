#!/usr/bin/env bats
# AC-OPS-10 on OpenShift (story G.41): from version 1.5.0 the tenant's
# gateway closes an idle connection to a backend before the backend does, so
# a caller that pauses about 5 s between calls gets no 503 (story G.38).

setup() { load helpers; }

teardown() {
  kill "$(cat "$BATS_TEST_TMPDIR/client.pid" 2> /dev/null)" 2> /dev/null || true
}

# version_at_least <version> <minimum>: the version is the minimum or later.
version_at_least() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n | head -1)" = "$2" ]; }

# envoy_idle_timeout <pod> <cluster>: the idle timeout of a cluster in a
# gateway pod's Envoy, from its config_dump. Empty for none (Envoy's
# default, 1 hour), "no cluster" when the pod has no such cluster. It only
# reads.
envoy_idle_timeout() {
  "$OC" exec -n "$NS" "$1" -c istio-proxy -- pilot-agent request GET 'config_dump?resource=dynamic_active_clusters' 2> /dev/null |
    sed -n '/^{/,$p' |
    jq -r --arg c "$2" '[.configs[]?.cluster? | select(.name? == $c)]
      | if length == 0 then "no cluster" else
          .[0].typed_extension_protocol_options["envoy.extensions.upstreams.http.v3.HttpProtocolOptions"].common_http_protocol_options.idle_timeout // "" end'
}

# raw_get <token> <connection header>: one GET of the API's /headers, as raw HTTP/1.1.
raw_get() {
  printf 'GET %s/headers HTTP/1.1\r\nHost: %s\r\nAuthorization: Bearer %s\r\nConnection: %s\r\n\r\n' \
    "${API_URL#https://"$API_HOST"}" "$API_HOST" "$1" "$2"
}

# calls_on_one_connection <token> <pause>...: one TLS connection through the
# router, as every call of the suite: a GET of the API, then one more GET
# after each pause, in seconds. The last GET asks the gateway to close the
# connection. Prints the status code of each answer, one per line. The token
# goes to openssl on its standard input, and CA_FILE checks the certificate.
# A status line can follow a body with no final newline (Envoy's own 503 has
# none), so it is found anywhere in the stream, not only at a line's start.
calls_on_one_connection() {
  local tok=$1 out="$BATS_TEST_TMPDIR/one-connection.out" connect="$API_HOST:443" p n=0 client deadline
  shift
  router_up
  [ "$ROUTER" != port-forward ] || connect="127.0.0.1:$ROUTER_PORT"
  {
    raw_get "$tok" keep-alive
    for p in "$@"; do
      n=$((n + 1))
      sleep "$p"
      if [ "$n" -lt "$#" ]; then raw_get "$tok" keep-alive; else raw_get "$tok" close; fi
    done
  } 3>&- | openssl s_client -quiet -connect "$connect" -servername "$API_HOST" -verify_hostname "$API_HOST" \
    -verify_return_error ${CA_FILE:+-CAfile "$CA_FILE"} > "$out" 2> "$BATS_TEST_TMPDIR/openssl.err" 3>&- &
  client=$!
  echo "$client" > "$BATS_TEST_TMPDIR/client.pid"
  # The gateway closes the connection after the last answer; never wait for ever.
  deadline=$((SECONDS + 60 + $(printf '%s\n' "$@" | awk '{ s += $1 } END { printf "%d", s }')))
  while kill -0 "$client" 2> /dev/null; do
    [ "$SECONDS" -lt "$deadline" ] || { kill "$client" 2> /dev/null; break; }
    sleep 1
  done
  LC_ALL=C grep -a -o 'HTTP/1\.[01] [0-9][0-9][0-9] ' "$out" | awk '{ print $2 }'
}

@test "AC-OPS-10: from version 1.5.0 the gateway closes an idle backend connection first; calls after pauses of about 5 s get no 503" {
  local v svc=${BACKEND%:*} port=${BACKEND##*:} dr host idle pods pod tok pauses codes calls answers ok what rl need
  v=$(version_of "$NS" "$GATEWAY_REQUEST")
  [ -n "$v" ] || fail "can't read the version of the gateway request $NS/$GATEWAY_REQUEST"
  version_at_least "$v" 1.5.0 || skip "the gateway request $NS/$GATEWAY_REQUEST is on version $v; the gateway's idle timeout comes with version 1.5.0"
  openssl s_client -help 2>&1 | grep -q -- -verify_hostname ||
    fail "$(command -v openssl) ($(openssl version)) has no s_client -verify_hostname; put OpenSSL 1.1.1 or later first in PATH"
  # A 429 is the rate limit's answer, given before the backend: it says
  # nothing about the backend connection. So 6 calls must reach the backend,
  # or every call when there are fewer, and the case can't pass on 429s.
  # With the rate limit on, only the first RL_LIMIT calls reach it: a lower
  # RL_LIMIT would leave the longer pauses untested.
  rl=$(cm "$NS" "api.$API" rateLimit)
  read -r -a pauses <<< "$IDLE_PAUSES"
  [ "${#pauses[@]}" -ge 1 ] || fail "IDLE_PAUSES is empty; want one or more pauses, so that a call comes after a pause"
  calls=$((${#pauses[@]} + 1))
  need=$((calls < 6 ? calls : 6))
  [[ $rl == off* ]] || [ "$RL_LIMIT" -ge "$need" ] ||
    fail "the rate limit is on ($rl), so only the first RL_LIMIT $RL_LIMIT calls reach the backend; want $need or more, so that the calls after the longer pauses of IDLE_PAUSES [$IDLE_PAUSES] reach it"
  # The gateway's DestinationRule for the backend Service, for its own pods.
  dr=$("$OC" get destinationrules.networking.istio.io -n "$NS" -l api-gateway.stakater.com/managed=true -o json |
    jq -c --arg s "$NS/$svc" '[.items[] | select(.metadata.annotations["api-gateway.stakater.com/service"] == $s)][0] // {}
      | {host: (.spec.host // ""), idle: (.spec.trafficPolicy.connectionPool.http.idleTimeout // "")}')
  host=$(jq -r .host <<< "$dr")
  idle=$(jq -r .idle <<< "$dr")
  [ -n "$host" ] && [ "$idle" = "$BACKEND_IDLE_TIMEOUT" ] ||
    fail "the gateway's DestinationRule for $NS/$svc: $dr, want the idle timeout $BACKEND_IDLE_TIMEOUT"
  # Each gateway pod's Envoy has it for the backend.
  pods=$("$OC" get pods -n "$NS" -l api-gateway.stakater.com/gateway=true --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}')
  [ -n "$pods" ] || fail "no running gateway pod in $NS"
  for pod in $pods; do
    wait_for 120 eval 'idle=$(envoy_idle_timeout "$pod" "outbound|$port||$host"); [ "$idle" = "$BACKEND_IDLE_TIMEOUT" ]' ||
      fail "gateway pod $pod: the idle timeout of outbound|$port||$host is [$idle], want $BACKEND_IDLE_TIMEOUT"
  done
  # The cases before used up the caller's rate limit window, and the calls
  # take about 55 s.
  [[ $rl == off* ]] || new_rate_window
  tok=$(token "$CALLER")
  codes=$(calls_on_one_connection "$tok" "${pauses[@]}")
  answers=$(printf '%s' "$codes" | grep -c . || true)
  ok=$(printf '%s\n' "$codes" | grep -cx 200 || true)
  what="$calls calls on one connection, with pauses of [${pauses[*]}] s, got [$(printf '%s' "$codes" | tr '\n' ' ')]"
  [ "$answers" = "$calls" ] ||
    fail "$what: $answers answers; openssl: $(grep -i -m 5 -E 'error|unknown' "$BATS_TEST_TMPDIR/openssl.err" || head -c 300 "$BATS_TEST_TMPDIR/openssl.err")"
  [ -z "$(printf '%s\n' "$codes" | grep -vx -e 200 -e 429)" ] || fail "$what: want 200, or 429 from the rate limit, for each"
  [ "$ok" -ge "$need" ] || fail "$what: $ok reached the backend, want at least $need"
}
