# The OpenShift suite (story G.38): its settings, the way to the router, and
# the cleanup of everything the run made. test/openshift/README.md says how
# to run it; every setting has the public tutorial's value as its default.

setup_suite() {
  load helpers

  export OC="${OC:-$(command -v oc || command -v kubectl || true)}"
  local tool
  for tool in "$OC" curl jq openssl base64; do
    command -v "$tool" > /dev/null || fail "setup_suite: $tool not found (OC names oc or kubectl)" || return 1
  done
  [ "$("$OC" auth can-i '*' '*' --all-namespaces 2> /dev/null)" = yes ] ||
    fail "setup_suite: log in as a cluster admin first (KUBECONFIG)" || return 1

  export TENANT="${TENANT:-team-a}" NS="${NS:-team-a-dev}" OWNER="${OWNER:-anna}"
  # OTHER_TENANT= (empty): one served tenant. The cases that need a second
  # tenant skip with the reason.
  export OTHER_TENANT="${OTHER_TENANT-team-b}" OTHER_NS="${OTHER_NS:-team-b-dev}" OTHER_OWNER="${OTHER_OWNER:-ben}"
  [ -n "$OTHER_TENANT" ] || OTHER_NS="" OTHER_OWNER=""
  export PLATFORM_NS="${PLATFORM_NS:-mto-api-gateways}" GATEWAY_REQUEST="${GATEWAY_REQUEST:-api-gateway}"
  export OTHER_GATEWAY_REQUEST="${OTHER_GATEWAY_REQUEST:-api-gateway}"
  export API="${API:-orders}" OPEN_PATH="${OPEN_PATH:-/healthz}"
  export KEYCLOAK_NS="${KEYCLOAK_NS:-keycloak}" CALLERS_SECRET="${CALLERS_SECRET:-api-callers}"
  # BARE_CALLER= (empty): the realm has no caller without an API role.
  export CALLER="${CALLER:-shop}" BARE_CALLER="${BARE_CALLER-bare}"
  export CA_SECRET="${CA_SECRET-tutorial-ca}" CA_NS="${CA_NS:-cert-manager}"
  export RL_LIMIT="${RL_LIMIT:-10}" MOVE_TO="${MOVE_TO:-}"
  # Other platform setups (README.md, "Settings").
  export LEGACY_ROLE="${LEGACY_ROLE:-}" CALLER_SECRETS_DIR="${CALLER_SECRETS_DIR:-}" PASSTHROUGH_ROUTES="${PASSTHROUGH_ROUTES:-true}"
  # The idle case (07-idle.bats): the chart's gateway.backendIdleTimeout, and
  # the pauses in seconds between the calls on one connection.
  export BACKEND_IDLE_TIMEOUT="${BACKEND_IDLE_TIMEOUT:-4s}" IDLE_PAUSES="${IDLE_PAUSES:-4.9 4.95 5 5 5.05 5.1 5.2 5.5 6 7}"
  # The external backend case (08-external.bats): the API's name, fixed so a
  # realm can give a caller its role, and that caller (EXT_CALLER_SET: yes
  # when the user set it). EXTERNAL_HOST= (empty): the case makes its own
  # host, outside the mesh, behind an edge Route.
  export EXT_API="${EXT_API:-partner}" EXT_CALLER_SET="${EXT_CALLER:+yes}" EXT_CALLER="${EXT_CALLER:-$CALLER}"
  export EXTERNAL_HOST="${EXTERNAL_HOST:-}" EXTERNAL_PORT="${EXTERNAL_PORT:-443}" EXTERNAL_CA_FILE="${EXTERNAL_CA_FILE:-}"
  export ROUTER="${ROUTER:-port-forward}" ROUTER_SERVICE="${ROUTER_SERVICE:-openshift-ingress/router-internal-default}"
  # The curl pod of the backend lock case: approved, by digest (docs/test-images.md).
  export CURL_IMAGE="${CURL_IMAGE:-registry.access.redhat.com/ubi9/ubi-minimal:9.9-1796160797@sha256:8f9823218c47955ba8bb32eb9840a3c0ee5c95a026f301cc96d041afa9fec411}"
  # The external backend case's own host: the lab's go-httpbin, by digest (exempt in docs/test-images.md).
  export ECHO_IMAGE="${ECHO_IMAGE:-ghcr.io/mccutchen/go-httpbin:2.15.0@sha256:24528cf5229d0b70065ac27e6c9e4d96f5452a84a3ce4433e56573c18d96827a}"
  export RUN_ID="${RUN_ID:-ocp-$(openssl rand -hex 3)}"
  export REPORT="${OPENSHIFT_REPORT:-$BATS_RUN_TMPDIR}"
  mkdir -p "$REPORT"
  : > "$BATS_RUN_TMPDIR/made.txt"
  : > "$BATS_RUN_TMPDIR/rendered.txt"

  # The cluster's domain, read from the cluster as the tutorial does: no
  # file names it.
  export APPS_DOMAIN="${APPS_DOMAIN:-$("$OC" get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2> /dev/null)}"
  [ -n "$APPS_DOMAIN" ] || [ -n "${BASE_DOMAIN:-}" ] ||
    fail "setup_suite: can't read the apps domain (ingresses.config.openshift.io cluster); set BASE_DOMAIN and KEYCLOAK_URL" || return 1
  export BASE_DOMAIN="${BASE_DOMAIN:-apis.$APPS_DOMAIN}"
  export KEYCLOAK_URL="${KEYCLOAK_URL:-https://keycloak.$APPS_DOMAIN/realms/apis}"
  export INTERNAL_DOMAIN="${INTERNAL_DOMAIN:-$APPS_DOMAIN}"

  # The tenant owners' groups, as the tutorial finds them.
  local groups
  groups=$("$OC" get groups.user.openshift.io -o name 2> /dev/null | sed 's|^.*/||')
  export OWNER_GROUP="${OWNER_GROUP:-$(printf '%s\n' "$groups" | grep -x "$TENANT-owner-group-.*" || true)}"
  [ "$(printf '%s' "$OWNER_GROUP" | grep -c .)" = 1 ] ||
    fail "setup_suite: want one owner group of $TENANT, got [$OWNER_GROUP]; set OWNER_GROUP" || return 1
  if [ -n "$OTHER_TENANT" ]; then
    export OTHER_OWNER_GROUP="${OTHER_OWNER_GROUP:-$(printf '%s\n' "$groups" | grep -x "$OTHER_TENANT-owner-group-.*" || true)}"
    [ "$(printf '%s' "$OTHER_OWNER_GROUP" | grep -c .)" = 1 ] ||
      fail "setup_suite: want one owner group of $OTHER_TENANT, got [$OTHER_OWNER_GROUP]; set OTHER_OWNER_GROUP" || return 1
  fi

  # The tutorial's CA: it signs Keycloak's and the gateways' certificates.
  # A public certificate, not a secret. CA_SECRET= uses the system's trust.
  if [ -n "$CA_SECRET" ]; then
    export CA_FILE="$BATS_RUN_TMPDIR/ca.crt"
    "$OC" get secret "$CA_SECRET" -n "$CA_NS" -o 'jsonpath={.data.ca\.crt}' | base64 -d > "$CA_FILE" && [ -s "$CA_FILE" ] ||
      fail "setup_suite: no ca.crt in Secret $CA_NS/$CA_SECRET; set CA_SECRET, or CA_SECRET= for the system's trust" || return 1
  fi

  # The precondition: the tutorial's API is published (steps 4 and 5).
  [ "$(cm "$NS" "api.$API" status)" = ok ] ||
    fail "setup_suite: the API $NS/$API is not ok ($(cm "$NS" "api.$API" status): $(cm "$NS" "api.$API" reason)); run the tutorial through step 10 first" || return 1
  export API_URL BACKEND
  API_URL=$(cm "$NS" "api.$API" url)
  BACKEND=$(cm "$NS" "api.$API" backend)
  export API_HOST="${API_URL#https://}"
  API_HOST=${API_HOST%%/*}
  export API_PATH="/${API_URL#https://*/}"

  if [ "$ROUTER" = port-forward ]; then
    start_router || return 1
    local deadline=$((SECONDS + 30))
    until [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 ${CA_FILE:+--cacert "$CA_FILE"} --connect-to "$CONNECT_TO" "https://$API_HOST/" || true)" != 000 ]; do
      [ "$SECONDS" -lt "$deadline" ] || fail "setup_suite: no answer from the router through the port-forward" || return 1
      sleep 1
    done
  fi

  {
    echo "| Part | Version |"
    echo "|---|---|"
    echo "| OpenShift | $("$OC" get clusterversion version -o jsonpath='{.status.desired.version}' 2> /dev/null) |"
    echo "| Service Mesh (Istio) | $("$OC" get istios.sailoperator.io -o jsonpath='{.items[0].spec.version}' 2> /dev/null) |"
    echo "| Multi-Tenant Operator | $("$OC" get csv -n multi-tenant-operator -o name 2> /dev/null | sed -n 's|.*/\(tenant-operator\.v.*\)|\1|p' | head -1) |"
    echo "| Gateway versions | $("$OC" get configmap mto-api-gateway-versions -n "$PLATFORM_NS" -o jsonpath='{.data}' 2> /dev/null) |"
    echo "| Run | $RUN_ID, router via $ROUTER |"
  } > "$REPORT/versions.md"
}

# leftovers: one line per object of this run still on the cluster: the
# requests, pods, Secrets and namespaces it labelled, and what its requests
# rendered.
leftovers() {
  local ns obj
  "$OC" get namespaces -l "test-run=$RUN_ID" -o name 2> /dev/null
  while read -r ns obj; do
    "$OC" get "$obj" -n "$ns" -o name --ignore-not-found 2> /dev/null | sed "s|^|$ns |"
  done < "$BATS_RUN_TMPDIR/rendered.txt"
  for ns in "$NS" ${OTHER_NS:+"$OTHER_NS"}; do
    "$OC" get templateinstances.templates.v2.stakater.com,pods,secrets -n "$ns" -l "test-run=$RUN_ID" -o name 2> /dev/null | sed "s|^|$ns |"
    "$OC" get configmaps,httproutes.gateway.networking.k8s.io,authorizationpolicies.security.istio.io -n "$ns" -o name 2> /dev/null |
      grep -F "$RUN_ID" | sed "s|^|$ns |"
    "$OC" get routes.route.openshift.io -n "$ns" -o jsonpath='{range .items[*]}{.metadata.name} {.spec.host}{"\n"}{end}' 2> /dev/null |
      grep -F "$RUN_ID" | sed "s|^|$ns route |"
  done
}

teardown_suite() {
  load helpers
  kill "$(cat "$BATS_RUN_TMPDIR/router.pid" 2> /dev/null)" 2> /dev/null || true
  # setup_suite stopped before it named the run: nothing was made.
  [ -n "${REPORT:-}" ] && [ -n "${NS:-}" ] || return 0
  local ns left rc=0 deadline=$((SECONDS + 240))
  for ns in "$NS" ${OTHER_NS:+"$OTHER_NS"}; do
    "$OC" delete templateinstances.templates.v2.stakater.com,pods,secrets -n "$ns" -l "test-run=$RUN_ID" --ignore-not-found --wait=false > /dev/null 2>&1 || true
  done
  "$OC" delete namespaces -l "test-run=$RUN_ID" --ignore-not-found --wait=false > /dev/null 2>&1 || true
  until left=$(leftovers) && [ -z "$left" ]; do
    [ "$SECONDS" -lt "$deadline" ] || { rc=1; break; }
    sleep 3
  done
  {
    echo "Run $RUN_ID made:"
    sed 's/^/- /' "$BATS_RUN_TMPDIR/made.txt"
    if [ "$rc" = 0 ]; then
      echo "Left on the cluster after the cleanup: nothing."
    else
      echo "Left on the cluster after the cleanup:"
      printf '%s\n' "$left" | sed 's/^/- /'
    fi
  } | say_to "$REPORT/cleanup.txt"
  return "$rc"
}

# say_to <file>: stdin, with the cluster's domain left out, into the file
# and onto the TAP stream as comments.
say_to() {
  local line
  : > "$1"
  while IFS= read -r line; do
    line=${line//"$BASE_DOMAIN"/<base domain>}
    [ -z "${APPS_DOMAIN:-}" ] || line=${line//"$APPS_DOMAIN"/<apps domain>}
    printf '%s\n' "$line" >> "$1"
    { printf '# %s\n' "$line" >&3; } 2> /dev/null || true
  done
}
