# Helpers of the OpenShift suite (story G.38). setup_suite.bash sets the
# variables they read; test/openshift/README.md lists them.
#
# Tokens stay in shell variables. A token reaches curl on its standard input
# (-H @- or -K -), never on a command line or in a file, and no helper prints
# one.

# say <text>: a message on stderr, with the cluster's domain left out, so
# no report names the cluster.
say() {
  local m="$*"
  [ -z "${BASE_DOMAIN:-}" ] || m=${m//"$BASE_DOMAIN"/<base domain>}
  [ -z "${APPS_DOMAIN:-}" ] || m=${m//"$APPS_DOMAIN"/<apps domain>}
  printf '%s\n' "$m" >&2
}
fail() { say "$*"; return 1; }

# Act as a tenant's owner, with the group the Multi-Tenant Operator
# generates for the tenant's owners, as the tutorial's anna and ben helpers.
as_owner() { "$OC" --as="$OWNER" --as-group="$OWNER_GROUP" "$@"; }
as_other() { "$OC" --as="$OTHER_OWNER" --as-group="$OTHER_OWNER_GROUP" "$@"; }

# record <what>: one line in the list of what this run made (cleanup.txt).
record() { printf '%s\n' "$*" >> "$BATS_RUN_TMPDIR/made.txt"; }

# rendered <namespace> <kind/name>...: objects that a request of this run
# renders under a name without the run's prefix. The cleanup waits until
# each is gone, and lists it in cleanup.txt when it is not.
rendered() {
  local ns=$1 o
  shift
  for o in "$@"; do printf '%s %s\n' "$ns" "$o" >> "$BATS_RUN_TMPDIR/rendered.txt"; done
}

# cm <namespace> <name> <key>: a key of a ConfigMap, or nothing.
cm() { "$OC" get configmap "$2" -n "$1" -o "jsonpath={.data.$3}" 2> /dev/null || true; }

# cond <kind> <name> <namespace> <type>: the status of a condition, or nothing.
cond() {
  "$OC" get "$1" "$2" -n "$3" -o "jsonpath={.status.conditions[?(@.type==\"$4\")].status}" 2> /dev/null || true
}

# route_admitted <host>: the router's Admitted status of the Route for a
# host in NS, or nothing.
route_admitted() {
  "$OC" get routes.route.openshift.io -n "$NS" -o json |
    jq -r --arg h "$1" '[.items[] | select(.spec.host == $h) | .status.ingress[]?.conditions[]? | select(.type == "Admitted") | .status] | join(",")'
}

# version_of <namespace> <request>: the version a gateway request names.
version_of() {
  "$OC" get templateinstances.templates.v2.stakater.com "$2" -n "$1" \
    -o 'jsonpath={.spec.parameters[?(@.name=="version")].value}' 2> /dev/null || true
}

# wait_for <seconds> <command...>: run the command until it succeeds, for up
# to <seconds>.
wait_for() {
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$deadline" ] || fail "still not true after the wait: $*" || return 1
    sleep 2
  done
}

# token <client>: a token of the realm for the client, with the client
# credentials grant, as the tutorial gets it. Use it only as VAR=$(token x):
# with no token it fails, and so does the case, at that line. The client
# secret comes from the file CALLER_SECRETS_DIR/<client> when
# CALLER_SECRETS_DIR is set, else from the Secret CALLERS_SECRET.
token() {
  local secret tok
  if [ -n "$CALLER_SECRETS_DIR" ]; then
    secret=$(cat "$CALLER_SECRETS_DIR/$1") || return 1
  else
    secret=$("$OC" get secret "$CALLERS_SECRET" -n "$KEYCLOAK_NS" -o "jsonpath={.data.$1}" | base64 -d) || return 1
  fi
  tok=$(printf '%s' "$secret" |
    curl -sS --max-time 20 ${CA_FILE:+--cacert "$CA_FILE"} "$KEYCLOAK_URL/protocol/openid-connect/token" \
      -d grant_type=client_credentials --data-urlencode "client_id=$1" --data-urlencode client_secret@- |
    jq -r '.access_token // empty')
  [ -n "$tok" ] || { fail "no token for $1 from $KEYCLOAK_URL"; return 1; }
  printf '%s' "$tok"
}

# claims <token>: the token's claims, as JSON.
claims() {
  local p=${1#*.}
  p=${p%%.*}
  p=$(printf '%s' "$p" | tr '_-' '/+')
  while [ $((${#p} % 4)) -ne 0 ]; do p="$p="; done
  printf '%s' "$p" | base64 -d
}

# resign <token>: the token's header and claims, signed with a new RSA key
# that the issuer never had.
resign() {
  local key="$BATS_TEST_TMPDIR/other.key" head body
  openssl genrsa -out "$key" 2048 2> /dev/null
  head=${1%%.*}
  body=${1#*.}
  body=${body%%.*}
  printf '%s.%s.%s' "$head" "$body" \
    "$(printf '%s.%s' "$head" "$body" | openssl dgst -sha256 -sign "$key" | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
}

# start_router: a port-forward to the router's internal Service, on
# ROUTER_PORT, or a free port when it is empty (ROUTER=port-forward). The
# calls then pass the router and the API's passthrough Route, as a caller's.
start_router() {
  local log="$BATS_RUN_TMPDIR/router.log" deadline=$((SECONDS + 30))
  : > "$log"
  # fd 3 closed: bats waits for every process that holds it.
  "$OC" port-forward -n "${ROUTER_SERVICE%%/*}" "svc/${ROUTER_SERVICE#*/}" "${ROUTER_PORT:-}:443" > "$log" 2>&1 3>&- &
  echo $! > "$BATS_RUN_TMPDIR/router.pid"
  until ROUTER_PORT=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$log" | head -1) && [ -n "$ROUTER_PORT" ]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "no port-forward to $ROUTER_SERVICE: $(tail -1 "$log")" || return 1
    sleep 1
  done
  export ROUTER_PORT CONNECT_TO="::127.0.0.1:$ROUTER_PORT"
}

# router_up: start the port-forward again when it stopped.
router_up() {
  [ "$ROUTER" = port-forward ] || return 0
  kill -0 "$(cat "$BATS_RUN_TMPDIR/router.pid" 2> /dev/null)" 2> /dev/null || start_router
}

# http <token> <url> [curl args...]: one call; prints the status code. The
# body is in $BATS_TEST_TMPDIR/body, the response headers in
# $BATS_TEST_TMPDIR/headers. No answer (000) is tried twice more.
http() {
  local tok=$1 url=$2 code=000 i
  shift 2
  for i in 1 2 3; do
    router_up
    code=$(if [ -n "$tok" ]; then printf 'Authorization: Bearer %s\n' "$tok"; fi |
      curl -sS --max-time 15 ${CA_FILE:+--cacert "$CA_FILE"} ${CONNECT_TO:+--connect-to "$CONNECT_TO"} \
        -H @- -D "$BATS_TEST_TMPDIR/headers" -o "$BATS_TEST_TMPDIR/body" -w '%{http_code}' "$@" "$url" \
        2> "$BATS_TEST_TMPDIR/curl.err" || true)
    [ "$code" = 000 ] || break
    sleep 1
  done
  printf '%s' "$code"
}

# http_query_token <token> <url>: one call with the token in the query string
# (access_token), and no Authorization header; prints the status code.
http_query_token() {
  router_up
  printf 'data-urlencode = "access_token=%s"\n' "$1" |
    curl -sS --max-time 15 -G -K - ${CA_FILE:+--cacert "$CA_FILE"} ${CONNECT_TO:+--connect-to "$CONNECT_TO"} \
      -o "$BATS_TEST_TMPDIR/body" -w '%{http_code}' "$2" 2> "$BATS_TEST_TMPDIR/curl.err" || true
}

# expect_code <want> <token> <url> [curl args...]: the call answers <want>.
# Codes in RETRY_ON (default 429, the caller's rate limit window used up by
# the calls before) are called again, every 2 seconds, for up to RETRY_FOR
# seconds (default 70, so the window turns). Any other code fails at once.
expect_code() {
  local want=$1 got deadline=$((SECONDS + ${RETRY_FOR:-70}))
  shift
  while :; do
    got=$(http "$@")
    [ "$got" != "$want" ] || return 0
    case " ${RETRY_ON:-429} " in
      *" $got "*) [ "$SECONDS" -ge "$deadline" ] || { sleep 2; continue; } ;;
    esac
    fail "want $want, got $got from $2 $(tail -c 300 "$BATS_TEST_TMPDIR/curl.err" 2> /dev/null): $(head -c 400 "$BATS_TEST_TMPDIR/body" 2> /dev/null)"
    return 1
  done
}

# echoed <header>: a request header as the echo backend reports it, or
# nothing. The name matches in any case. A backend that reports a list of
# values (go-httpbin) gives its first value.
echoed() {
  jq -r --arg h "$1" '[.headers | to_entries[] | select(.key | ascii_downcase == ($h | ascii_downcase)) | .value][0] // empty
    | if type == "array" then .[0] // empty else . end' "$BATS_TEST_TMPDIR/body"
}

# gateway_second: the second of the minute on the gateway's own clock (its
# date header), from a call without a token, which the rate limit does not
# count.
gateway_second() {
  http "" "$API_URL/headers" > /dev/null
  sed -n 's/^[Dd]ate: .* [0-9]*:[0-9]*:\([0-9]*\) GMT.*/\1/p' "$BATS_TEST_TMPDIR/headers" | sed 's/^0//'
}

# new_rate_window: wait until the next minute on the gateway's clock has
# started. The rate limit counts per minute, so the calls before have used
# none of the new window.
new_rate_window() {
  local s minute_start
  s=$(gateway_second)
  [ -n "$s" ] || { fail "no date header from the gateway"; return 1; }
  minute_start=$((SECONDS - s))
  wait_for 75 eval 's=$(gateway_second); [ "$SECONDS" -ge $((minute_start + 60)) ] && [ "$s" -le 10 ]'
}

# refused <text> <command...>: a server dry run of stdin through the command
# (for example `as_other create`), which admission must refuse with <text>.
refused() {
  local want=$1 out rc=0
  shift
  out=$("$@" --dry-run=server -f - 2>&1) || rc=$?
  [ "$rc" != 0 ] || fail "admission let it in: $out" || return 1
  [[ $out == *"$want"* ]] || fail "refused, but not with [$want]: $out"
}

# api_request <name> <namespace> <host> <path> <service> <port>: an api
# request, labelled with the run.
api_request() {
  cat << EOF
apiVersion: templates.v2.stakater.com/v2alpha1
kind: TemplateInstance
metadata:
  name: $1
  namespace: $2
  labels: { test-run: $RUN_ID }
spec:
  templateRef: { name: api, namespace: $PLATFORM_NS }
  parameters:
    - { name: host, value: "$3" }
    - { name: path, value: "$4" }
    - { name: service, value: "$5" }
    - { name: port, value: "$6" }
EOF
}

# gateway_request <name> <namespace> [parameter lines...]: a gateway request.
gateway_request() {
  local name=$1 ns=$2
  shift 2
  printf 'apiVersion: templates.v2.stakater.com/v2alpha1\nkind: TemplateInstance\n'
  printf 'metadata: { name: %s, namespace: %s, labels: { test-run: %s } }\n' "$name" "$ns" "$RUN_ID"
  printf 'spec:\n  templateRef: { name: api-gateway, namespace: %s }\n  parameters:\n' "$PLATFORM_NS"
  printf '    - %s\n' "$@"
}
