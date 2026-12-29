#!/usr/bin/env bats
# AC-EXT-1 on OpenShift (story G.16): an API whose backend is outside the
# cluster, called through the router and the tenant's gateway with real
# tokens (story G.38). The backend is this file's own host, outside the
# mesh behind an edge Route, or EXTERNAL_HOST. In part: no case checks
# the rate limit on the API, and MUTUAL skips (test/openshift/README.md).

setup_file() {
  load helpers
  local taken
  # Before anything is made: this file's API must not stop another API, or
  # be refused for one.
  taken=$(in_the_way) || fail "can't read the api requests and the namespaces of $TENANT" || return 1
  [ -z "$taken" ] || fail "nothing made: this file's API collides with these api requests:
$taken" || return 1
  export EXT_NS="$RUN_ID-ext" EXT_SECRET="$RUN_ID-ext-ca" EXT_CA="$BATS_FILE_TMPDIR/ext-ca.crt" EXT_HOST=$EXTERNAL_HOST
  export EXT_PUBLIC="$RUN_ID-ext.$TENANT.$BASE_DOMAIN" EXT_PUBLIC_PARAM
  EXT_PUBLIC_PARAM=$EXT_PUBLIC
  # PASSTHROUGH_ROUTES=false: the API answers on its automatic internal
  # host only, as the new API of 03-requests.bats.
  if [ "$PASSTHROUGH_ROUTES" = false ]; then
    EXT_PUBLIC="$EXT_API-$NS.$INTERNAL_DOMAIN" EXT_PUBLIC_PARAM="-"
  fi
  if [ -n "$EXTERNAL_HOST" ]; then
    [ -s "$EXTERNAL_CA_FILE" ] || fail "EXTERNAL_HOST is set: set EXTERNAL_CA_FILE to a file with the CA of its certificate" || return 1
    cp "$EXTERNAL_CA_FILE" "$EXT_CA"
  else
    echo_host
  fi
}

setup() { load helpers; }

# in_the_way: the api requests that this file's API collides with, one
# "<namespace>/<name>: <why>" line each. The tenant's namespaces are NS and
# those with the Multi-Tenant Operator's label stakater.com/tenant. The
# host is looked for in every namespace.
in_the_way() {
  local tenant_ns all
  tenant_ns=$("$OC" get namespaces -l "stakater.com/tenant=$TENANT" -o name) || return 1
  all=$("$OC" get templateinstances.templates.v2.stakater.com -A -o json) || return 1
  jq -r --arg tpl "$PLATFORM_NS" --arg api "$EXT_API" --arg host "$EXTERNAL_HOST" --arg ns "$NS" --arg tns "$tenant_ns" '
    ([$ns] + ($tns | split("\n") | map(ltrimstr("namespace/")))) as $tenant
    | .items[]
    | select(.spec.templateRef.name == "api" and .spec.templateRef.namespace == $tpl)
    | "\(.metadata.namespace)/\(.metadata.name)" as $id
    | (select(.metadata.name == $api and (.metadata.namespace | IN($tenant[])))
        | "\($id): an API named \($api) in the tenant. The oldest request keeps an API name, so the API of the run would be refused. Set EXT_API to a free name"),
      (select($host != "" and any(.spec.parameters[]?; .name == "externalHost" and .value == $host))
        | "\($id): its backend is EXTERNAL_HOST. In a tenant, the parent refuses every API that names the host while their TLS settings differ, and the tlsSecret of the run differs, so the run would stop that API. Set EXTERNAL_HOST to a host that no API uses")' <<< "$all"
}

# echo_host: this file's own external host: go-httpbin in a namespace with
# no mesh label, behind an edge Route with the router's default
# certificate. The gateway reaches it as a host outside the cluster: by
# DNS, through the router, over TLS. Sets EXT_HOST, and writes the CA from
# the cluster to EXT_CA.
echo_host() {
  "$OC" create -f - > /dev/null << EOF || return 1
apiVersion: v1
kind: Namespace
metadata: { name: $EXT_NS, labels: { test-run: $RUN_ID } }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: echo, namespace: $EXT_NS }
spec:
  selector: { matchLabels: { app: echo } }
  template:
    metadata: { labels: { app: echo } }
    spec:
      securityContext: { runAsNonRoot: true, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: httpbin
          image: $ECHO_IMAGE
          ports: [{ containerPort: 8080 }]
          resources:
            requests: { cpu: 10m, memory: 32Mi }
            limits: { cpu: 200m, memory: 64Mi }
          readinessProbe: { httpGet: { path: /status/200, port: 8080 }, periodSeconds: 5 }
          securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: [ALL] } }
---
apiVersion: v1
kind: Service
metadata: { name: echo, namespace: $EXT_NS }
spec:
  selector: { app: echo }
  ports: [{ name: http, port: 80, targetPort: 8080 }]
---
apiVersion: route.openshift.io/v1
kind: Route
metadata: { name: echo, namespace: $EXT_NS }
spec:
  to: { kind: Service, name: echo }
  port: { targetPort: http }
  tls: { termination: edge, insecureEdgeTerminationPolicy: None }
EOF
  record "namespace $EXT_NS (the external host: go-httpbin, its Service, an edge Route)"
  "$OC" rollout status deployment/echo -n "$EXT_NS" --timeout=180s > /dev/null || fail "the external host in $EXT_NS is not ready" || return 1
  wait_for 120 eval '[ "$("$OC" get routes.route.openshift.io echo -n "$EXT_NS" -o "jsonpath={.status.ingress[0].conditions[?(@.type==\"Admitted\")].status}")" = True ]' || return 1
  EXT_HOST=$("$OC" get routes.route.openshift.io echo -n "$EXT_NS" -o 'jsonpath={.spec.host}')
  # Outside the mesh: ztunnel does not redirect the pod's traffic.
  [ "$("$OC" get pods -n "$EXT_NS" -l app=echo -o 'jsonpath={.items[*].metadata.annotations.ambient\.istio\.io/redirection}')" != enabled ] ||
    fail "the external host's pod is in the mesh" || return 1
  # The CA from the cluster: the router's certificate chain, and the
  # cluster's trusted roots, which hold the root of a public chain.
  {
    "$OC" get configmap default-ingress-cert -n openshift-config-managed -o 'jsonpath={.data.ca-bundle\.crt}'
    echo
    "$OC" get configmap trusted-ca-bundle -n openshift-config-managed -o 'jsonpath={.data.ca-bundle\.crt}' 2> /dev/null || true
  } > "$EXT_CA"
  grep -q 'BEGIN CERTIFICATE' "$EXT_CA" || fail "no CA in openshift-config-managed/default-ingress-cert; set EXTERNAL_HOST and EXTERNAL_CA_FILE" || return 1
  # The host answers through the router, and the CA checks its certificate.
  router_up
  wait_for 60 eval '[ "$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 --cacert "$EXT_CA" ${CONNECT_TO:+--connect-to "$CONNECT_TO"} "https://$EXT_HOST/status/200")" = 200 ]' ||
    fail "the external host does not answer 200 through the router with the CA from the cluster" || return 1
}

# ca_secret <file>: the Secret tlsSecret names, with the file as ca.crt, as
# YAML.
ca_secret() {
  printf 'apiVersion: v1\nkind: Secret\nmetadata: { name: %s, namespace: %s, labels: { test-run: %s } }\ndata:\n  ca.crt: %s\n' \
    "$EXT_SECRET" "$NS" "$RUN_ID" "$(base64 < "$1" | tr -d '\n')"
}

# ours: the api request EXT_API in NS exists, and this run made it.
ours() {
  [ -n "$("$OC" get templateinstances.templates.v2.stakater.com -n "$NS" -l "test-run=$RUN_ID" --field-selector "metadata.name=$EXT_API" -o name 2> /dev/null)" ]
}

# allow_rule: the gateway's ALLOW api.EXT_API in NS, the gateway's
# namespace, as "<request> <action> <values of its conditions>", or
# nothing. policy-gotemplate.tpl names the request in the annotation
# api-gateway.stakater.com/api.
allow_rule() {
  "$OC" get authorizationpolicies.security.istio.io "api.$EXT_API" -n "$NS" -o json 2> /dev/null |
    jq -r '"\(.metadata.annotations["api-gateway.stakater.com/api"]) \(.spec.action) \([.spec.rules[]?.when[]?.values[]?] | join(" "))"'
}

# has_allow: the ALLOW is this request's, and it lets in the role
# api.<TENANT>.<EXT_API>. Without it, a 403 proves nothing: the gateway
# answers 403 to any call that no ALLOW matches.
has_allow() { [[ " $(allow_rule) " == " $NS/$EXT_API ALLOW"*" api.$TENANT.$EXT_API "* ]]; }

need_api() {
  ours && [ "$(cm "$NS" "api.$EXT_API" status)" = ok ] && has_allow ||
    skip "the API $NS/$EXT_API is not published, or has no ALLOW with its role (the first case failed)"
}

# holds_role <token>: the token holds the API's role, exact or followed by
# "." and a tier (ADR-0006).
holds_role() {
  claims "$1" | jq -e --arg r "api.$TENANT.$EXT_API" \
    '[.allowed_apis // [] | if type == "string" then . else .[] end] | any(. == $r or startswith($r + "."))' > /dev/null
}

# role_token [what]: sets tok to a token of EXT_CALLER. When the token does
# not hold the API's role, the case skips if the user did not set
# EXT_CALLER (it is then CALLER), as the tutorial's realm has no such
# caller; what comes first in the reason. If the user set EXT_CALLER, also
# to CALLER, the case fails, so a realm change can't turn it into a skip.
role_token() {
  local why
  tok=$(token "$EXT_CALLER")
  holds_role "$tok" && return 0
  why="the token of $EXT_CALLER holds no role for api.$TENANT.$EXT_API (it holds $(claims "$tok" | jq -c .allowed_apis))"
  [ -z "$EXT_CALLER_SET" ] || fail "$why; EXT_CALLER names it, so its realm must give it that role" || return 1
  skip "${1:+$1: }$why; give a caller of the realm that role and set EXT_CALLER"
}

# host_log: the log of this file's own host; go-httpbin logs each request
# with its path.
host_log() { "$OC" logs -n "$EXT_NS" deployment/echo 2> /dev/null; }

# gateway_log: the last 5 minutes of the log of the tenant's gateway, from
# each of its pods. With the mesh's access log on, the gateway logs each
# call with its path, its code, and why the connection to the backend
# failed. A string with the shape of a token shows as <token>, in case the
# log format names a header that holds one. --ignore-errors: a container
# that does not run does not stop the read of the others.
gateway_log() {
  "$OC" logs -n "$NS" -l gateway.networking.k8s.io/gateway-name=mto-api-gateway --all-containers --ignore-errors --since=5m --tail=-1 2> /dev/null |
    sed -E 's/eyJ[[:alnum:]_-]+\.[[:alnum:]_-]+\.[[:alnum:]_-]*/<token>/g'
}

@test "AC-EXT-1: the tenant's owner publishes an API with a backend outside the cluster; its status lists it as external, and the router admits its Route" {
  local what routes auto
  # The Secret holds a wrong CA first. The wrong CA case then comes before
  # any call reaches the host, as a connection that the gateway opened with
  # the right CA could stay open and serve after the change.
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$BATS_FILE_TMPDIR/wrong.key" -out "$BATS_FILE_TMPDIR/wrong-ca.crt" \
    -subj "/CN=$RUN_ID wrong CA" -days 1 2> /dev/null
  ca_secret "$BATS_FILE_TMPDIR/wrong-ca.crt" | as_owner create -f - > /dev/null
  record "secret $NS/$EXT_SECRET (ca.crt for the external host, as $OWNER)"
  as_owner create -f - > /dev/null << EOF
apiVersion: templates.v2.stakater.com/v2alpha1
kind: TemplateInstance
metadata:
  name: $EXT_API
  namespace: $NS
  labels: { test-run: $RUN_ID }
spec:
  templateRef: { name: api, namespace: $PLATFORM_NS }
  parameters:
    - { name: host, value: "$EXT_PUBLIC_PARAM" }
    - { name: path, value: /v1 }
    - { name: rewrite, value: "/anything/$EXT_API" }
    - { name: externalHost, value: "$EXT_HOST" }
    - { name: port, value: "$EXTERNAL_PORT" }
    - { name: tls, value: SIMPLE }
    - { name: tlsSecret, value: "$EXT_SECRET" }
EOF
  record "templateinstance $NS/$EXT_API (api request, backend outside the cluster, as $OWNER)"
  # Only this request renders these names in NS, its own namespace.
  rendered "$NS" "configmap/api.$EXT_API" "httproutes.gateway.networking.k8s.io/api.$EXT_API" "service/mto-api-$EXT_API-external"
  wait_for 240 eval '[ "$(cm "$NS" "api.$EXT_API" status)" = ok ]' ||
    fail "api.$EXT_API: $(cm "$NS" "api.$EXT_API" status) $(cm "$NS" "api.$EXT_API" reason)"
  # The gateway's objects in NS have the API's name only, as those of
  # another API of the tenant with this name would. Status ok: this request
  # keeps the name, so they are its own.
  rendered "$NS" "authorizationpolicies.security.istio.io/api.$EXT_API" \
    "serviceentries.networking.istio.io/api.$EXT_API.external" "destinationrules.networking.istio.io/api.$EXT_API.external"
  wait_for 120 has_allow ||
    fail "the ALLOW api.$EXT_API in $NS: [$(allow_rule)]; want one for $NS/$EXT_API that lets in api.$TENANT.$EXT_API"
  [ "$(cm "$NS" "api.$EXT_API" url)" = "https://$EXT_PUBLIC/v1" ] || fail "url: $(cm "$NS" "api.$EXT_API" url)"
  [ "$(cm "$NS" "api.$EXT_API" backend)" = "external $EXT_HOST:$EXTERNAL_PORT, tls SIMPLE" ] ||
    fail "backend: $(cm "$NS" "api.$EXT_API" backend)"
  # The gateway's namespace (the tenant's, NS) holds the ServiceEntry and
  # the DestinationRule, for its own proxies only; the request's namespace
  # holds the ExternalName Service.
  wait_for 120 eval 'what=$("$OC" get serviceentries.networking.istio.io "api.$EXT_API.external" -n "$NS" -o "jsonpath={.spec.hosts[0]} {.spec.exportTo}" 2> /dev/null); [ "$what" = "$EXT_HOST [\".\"]" ]' ||
    fail "the ServiceEntry: [$what]"
  what=$("$OC" get destinationrules.networking.istio.io "api.$EXT_API.external" -n "$NS" \
    -o 'jsonpath={.spec.exportTo} {.spec.trafficPolicy.tls.mode} {.spec.trafficPolicy.tls.sni} {.spec.trafficPolicy.tls.credentialName}')
  [ "$what" = "[\".\"] SIMPLE $EXT_HOST $EXT_SECRET" ] || fail "the DestinationRule: [$what]"
  what=$("$OC" get service "mto-api-$EXT_API-external" -n "$NS" -o 'jsonpath={.spec.type} {.spec.externalName}')
  [ "$what" = "ExternalName $EXT_HOST" ] || fail "the Service: [$what]"
  wait_for 120 eval '[ "$("$OC" get httproutes.gateway.networking.k8s.io "api.$EXT_API" -n "$NS" -o "jsonpath={.status.parents[0].conditions[?(@.type==\"Accepted\")].status}/{.status.parents[0].conditions[?(@.type==\"ResolvedRefs\")].status}")" = True/True ]'
  wait_for 120 eval '[ "$(route_admitted "$EXT_PUBLIC")" = True ]'
  # The cleanup waits for the API's Routes by their names: with
  # PASSTHROUGH_ROUTES=false, or on the API's automatic host, neither the
  # name nor the host has RUN_ID.
  auto=$(cm "$NS" "api.$EXT_API" automaticUrl)
  auto=${auto#https://}
  auto=${auto%%/*}
  routes=$("$OC" get routes.route.openshift.io -n "$NS" -o json |
    jq -r --arg h "$EXT_PUBLIC" --arg a "$auto" '.items[] | select(.spec.host == $h or ($a != "" and .spec.host == $a)) | "routes.route.openshift.io/\(.metadata.name)"')
  [ -n "$routes" ] || fail "can't read the Route of $EXT_PUBLIC in $NS"
  rendered "$NS" $routes
}

@test "AC-EXT-1: with a wrong CA in the Secret, the gateway refuses the host's certificate (503, CERTIFICATE_VERIFY_FAILED in its access log) and the call never reaches the host; with the right CA, 200" {
  need_api
  local tok url tag got seen proof i deadline=$((SECONDS + 150))
  role_token
  url=$(cm "$NS" "api.$EXT_API" url)
  # The call's path is new in each run of the case, so a log line of an
  # earlier run with the same RUN_ID can't be taken for this call's.
  tag="wrong-ca-$RUN_ID-$(openssl rand -hex 3)"
  # Until the router and the gateway know the API: no answer, 403, 404,
  # 429, or a 503 that the gateway did not give for its connection to the
  # host (no route, no healthy upstream). A 200 fails at once.
  until got=$(http "$tok" "$url/$tag") && [ "$got" = 503 ] && grep -q '^upstream connect error' "$BATS_TEST_TMPDIR/body"; do
    case $got in
      000 | 403 | 404 | 429 | 503) ;;
      *) fail "with a wrong CA: want 503, got $got: $(head -c 300 "$BATS_TEST_TMPDIR/body")" || return 1 ;;
    esac
    [ "$SECONDS" -lt "$deadline" ] || fail "with a wrong CA: no 503 for the connection to the host; last $got: $(head -c 300 "$BATS_TEST_TMPDIR/body")" || return 1
    sleep 2
  done
  # The 503's body does not say why the connection failed. The gateway's
  # access log does, some seconds later. A line for the call without the
  # certificate's error fails: the connection failed for another reason,
  # as with the host down. No line at all: the access log is off, and the
  # same call again, the right CA's 200 and the host's log are the proof.
  if wait_for 30 eval 'gateway_log | grep -F "$tag" | grep -q CERTIFICATE_VERIFY_FAILED' 2> /dev/null; then
    proof="the gateway's access log shows CERTIFICATE_VERIFY_FAILED for the call"
  else
    seen=$(gateway_log | grep -F "$tag" | tail -3)
    [ -z "$seen" ] || fail "with a wrong CA: the gateway's access log shows the call, but not CERTIFICATE_VERIFY_FAILED: $seen" || return 1
    # The first 503 may have had a short-lived cause other than the CA. The
    # same call, 5 more times about 2 seconds apart, must get the 503 each
    # time. A 429 (the caller's rate limit) does not count, for up to 120 s.
    i=0 deadline=$((SECONDS + 120))
    while [ "$i" -lt 5 ]; do
      sleep 2
      got=$(http "$tok" "$url/$tag")
      if [ "$got" = 429 ] && [ "$SECONDS" -lt "$deadline" ]; then continue; fi
      [ "$got" = 503 ] && grep -q '^upstream connect error' "$BATS_TEST_TMPDIR/body" ||
        fail "with a wrong CA, and no line for the call in the gateway's log: call $((i + 1)) of 5 more got $got, want 503 (upstream connect error): $(head -c 300 "$BATS_TEST_TMPDIR/body")" || return 1
      i=$((i + 1))
    done
    proof="the gateway's log has no line for the call (access log off); the proof is the 503 on 5 more calls, the right CA's 200"
    [ -n "$EXTERNAL_HOST" ] || proof="$proof and the host's log"
  fi
  { printf '# with a wrong CA: %s\n' "$proof" >&3; } 2> /dev/null || true
  ca_secret "$EXT_CA" | as_owner replace -f - > /dev/null
  RETRY_ON="503 429" RETRY_FOR=120 expect_code 200 "$tok" "$url/right-ca-$RUN_ID"
  # The host's log shows the call with the right CA, so it would show one
  # with the wrong CA.
  [ -n "$EXTERNAL_HOST" ] || {
    wait_for 30 eval 'host_log | grep -qF "/anything/$EXT_API/right-ca-$RUN_ID"' || fail "the host's log does not show the call that reached it"
    ! host_log | grep -qF "$tag" || fail "a call with the wrong CA reached the host"
  }
}

@test "AC-EXT-1: a caller with the API's role gets the host's answer; the host saw its own name in Host, the rewritten path, x-sub and x-roles, and no Authorization" {
  need_api
  local tok url path roles
  role_token
  url=$(cm "$NS" "api.$EXT_API" url)
  # The right CA, also when the case before stopped before it put it back.
  ca_secret "$EXT_CA" | as_owner replace -f - > /dev/null
  RETRY_ON="000 403 404 503 429" RETRY_FOR=150 expect_code 200 "$tok" "$url/headers-$RUN_ID"
  [ "$(echoed host)" = "$EXT_HOST" ] || fail "the host got Host [$(echoed host)], want its own name"
  path=$(jq -r '.url // empty' "$BATS_TEST_TMPDIR/body" | sed -E 's|^[a-z]+://[^/]*||')
  [ "$path" = "/anything/$EXT_API/headers-$RUN_ID" ] || fail "the host got the path [$path], want /anything/$EXT_API/headers-$RUN_ID"
  [ -z "$(echoed authorization)" ] || fail "the host got the caller's Authorization header"
  if cm "$NS" mto-api-gateway-apis settings | grep -qx 'callerHeaders: off'; then
    [ -z "$(echoed x-sub)$(echoed x-roles)" ] || fail "callerHeaders is off, but the host got x-sub or x-roles"
  else
    roles=$(claims "$tok" | jq -c .allowed_apis)
    [ "$(echoed x-sub)" = "$EXT_CALLER" ] || fail "the host got x-sub [$(echoed x-sub)], want $EXT_CALLER"
    [ "$(echoed x-roles | base64 -d | jq -c .)" = "$roles" ] || fail "the host got x-roles [$(echoed x-roles)], want $roles in base64"
  fi
}

@test "AC-EXT-1: a token without the API's role gets the 403 of the API's ALLOW; a caller with the role gets 200" {
  need_api
  local who=$CALLER tok url
  url=$(cm "$NS" "api.$EXT_API" url)
  tok=$(token "$CALLER")
  if holds_role "$tok"; then
    [ -n "$BARE_CALLER" ] || skip "$CALLER holds the role for api.$TENANT.$EXT_API, and BARE_CALLER is empty: no caller without it"
    who=$BARE_CALLER
    tok=$(token "$BARE_CALLER")
  fi
  # need_api found the API's ALLOW with its role, so this 403 is the
  # answer of that rule to a token without the role.
  RETRY_ON="000 503" RETRY_FOR=120 expect_code 403 "$tok" "$url/denied-$RUN_ID"
  grep -q 'RBAC: access denied' "$BATS_TEST_TMPDIR/body" || fail "the 403 for $who is not the gateway's: $(head -c 200 "$BATS_TEST_TMPDIR/body")"
  # The matching allow: a caller with the role, on this API only.
  role_token "the 403 passed; the matching 200 needs a caller with the role"
  RETRY_ON="503 429" expect_code 200 "$tok" "$url/allowed-$RUN_ID"
}

@test "with tls MUTUAL, the host sees the gateway's client certificate" {
  skip "go-httpbin neither asks for nor reports a client certificate; MUTUAL needs another echo server with its own certificate behind a passthrough Route, a second Secret, and a Role and RoleBinding so the gateway may read Secrets (ADR-0014). The kind lab checks it (check_external)"
}

@test "AC-LIFE-2: deleting the API removes its route, its rule, its ExternalName Service, ServiceEntry, DestinationRule and Route; the tutorial's API still serves" {
  # In part: an API outside the cluster has no backend lock.
  ours || skip "the API was not made (the first case failed)"
  local left
  # The ALLOW is there before the deletion, so its absence after it is the
  # deletion's work.
  has_allow || fail "before the deletion, the ALLOW api.$EXT_API in $NS: [$(allow_rule)]; want one for $NS/$EXT_API that lets in api.$TENANT.$EXT_API"
  as_owner delete templateinstances.templates.v2.stakater.com "$EXT_API" -n "$NS" --wait=false > /dev/null
  wait_for 180 eval '! ours'
  wait_for 120 eval 'left=$("$OC" get "configmap/api.$EXT_API" "httproutes.gateway.networking.k8s.io/api.$EXT_API" "authorizationpolicies.security.istio.io/api.$EXT_API" "service/mto-api-$EXT_API-external" "serviceentries.networking.istio.io/api.$EXT_API.external" "destinationrules.networking.istio.io/api.$EXT_API.external" -n "$NS" -o name --ignore-not-found) && [ -z "$left" ]' ||
    fail "still there: $left"
  wait_for 120 eval '! "$OC" get routes.route.openshift.io -n "$NS" -o jsonpath="{.items[*].spec.host}" | grep -qF "$EXT_PUBLIC"'
  expect_code 200 "$(token "$CALLER")" "$API_URL/headers"
}
