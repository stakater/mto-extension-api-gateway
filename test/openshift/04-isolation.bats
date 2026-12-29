#!/usr/bin/env bats
# Steps 8 and 10 of the tutorial: the other tenant can't reach this tenant's
# backend, host or gateway, and a tenant can't change its gateway (story G.38).

setup() { load helpers; }

@test "AC-ISO-5: a pod of the other tenant, in the mesh, is refused by the waypoint; the open path answers; shop through the gateway gets 200" {
  [ -n "$OTHER_TENANT" ] || skip "OTHER_TENANT is empty: one served tenant, so no pod of another tenant"
  local pod="$RUN_ID-intruder" direct out
  as_other create -f - > /dev/null << EOF
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $OTHER_NS
  labels: { test-run: $RUN_ID }
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 1
  securityContext: { runAsNonRoot: true, seccompProfile: { type: RuntimeDefault } }
  containers:
    - name: curl
      image: $CURL_IMAGE
      command: [sleep, "900"]
      resources:
        requests: { cpu: 10m, memory: 32Mi }
        limits: { cpu: 100m, memory: 64Mi }
      securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: [ALL] } }
EOF
  record "pod $OTHER_NS/$pod (as $OTHER_OWNER)"
  "$OC" wait --for=condition=Ready "pod/$pod" -n "$OTHER_NS" --timeout=180s > /dev/null
  # In the mesh: ztunnel redirects the pod's traffic.
  wait_for 60 eval '[ "$("$OC" get pod "$pod" -n "$OTHER_NS" -o "jsonpath={.metadata.annotations.ambient\.istio\.io/redirection}")" = enabled ]'
  direct="http://${BACKEND%:*}.$NS.svc:${BACKEND##*:}"
  out=$(as_other exec "$pod" -n "$OTHER_NS" -- curl -s --max-time 10 -w '\n%{http_code}' "$direct$API_PATH/headers")
  [ "${out##*$'\n'}" = 403 ] && [[ $out == *"RBAC: access denied"* ]] ||
    fail "a pod of $OTHER_TENANT called $direct$API_PATH/headers: want 403 from the waypoint, got: $out"
  out=$(as_other exec "$pod" -n "$OTHER_NS" -- curl -s --max-time 10 -o /dev/null -w '%{http_code}' "$direct$OPEN_PATH")
  [ "$out" = 200 ] || fail "the open path $OPEN_PATH: want 200 from the backend, got $out"
  expect_code 200 "$(token "$CALLER")" "$API_URL/headers"
}

@test "AC-ISO-2: an API of the other tenant on this tenant's host is refused, with the reason; the tutorial's API still serves" {
  [ -n "$OTHER_TENANT" ] || skip "OTHER_TENANT is empty: one served tenant, so no other tenant asks for this host"
  local name="$RUN_ID-copy"
  as_other create -f - < <(api_request "$name" "$OTHER_NS" "$API_HOST" "$API_PATH" "$name" 80) > /dev/null
  record "templateinstance $OTHER_NS/$name (api request, as $OTHER_OWNER)"
  wait_for 180 eval '[ -n "$(cm "$OTHER_NS" "api.$name" status)" ]'
  [ "$(cm "$OTHER_NS" "api.$name" status)" = refused ] || fail "api.$name: $(cm "$OTHER_NS" "api.$name" status), want refused"
  [[ $(cm "$OTHER_NS" "api.$name" reason) == *"is not one of tenant $OTHER_TENANT's host names"* ]] ||
    fail "api.$name refused for another reason: $(cm "$OTHER_NS" "api.$name" reason)"
  [ -z "$("$OC" get httproutes.gateway.networking.k8s.io "api.$name" -n "$OTHER_NS" -o name --ignore-not-found)" ] ||
    fail "the refused API has a route in $OTHER_NS"
  expect_code 200 "$(token "$CALLER")" "$API_URL/headers"
}

@test "AC-ISO-6: a route written by hand, and a request parameter read with valueFrom, are refused" {
  # With one served tenant, its own owner writes the route, in its own namespace.
  local writer=as_other route_ns=$OTHER_NS
  [ -n "$OTHER_TENANT" ] || writer=as_owner route_ns=$NS
  refused "only the API gateway extension makes a HTTPRoute" "$writer" create << EOF
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: { name: $RUN_ID-route, namespace: $route_ns }
spec:
  parentRefs: [{ name: mto-api-gateway, namespace: $NS }]
  hostnames: ["$API_HOST"]
  rules:
    - matches: [{ path: { type: PathPrefix, value: "$API_PATH" } }]
      backendRefs: [{ name: $RUN_ID-route, port: 80 }]
EOF
  refused "valueFrom is not allowed" as_owner create << EOF
apiVersion: templates.v2.stakater.com/v2alpha1
kind: TemplateInstance
metadata: { name: $RUN_ID-probe, namespace: $NS }
spec:
  templateRef: { name: api, namespace: $PLATFORM_NS }
  parameters: [{ name: path, valueFrom: { secretKeyRef: { name: $RUN_ID-probe, key: k } } }]
EOF
}

@test "AC-LIFE-7: the tenant's owner can't take a name reserved for the extension, or its label" {
  refused "is reserved for the API gateway extension" as_owner create << EOF
apiVersion: v1
kind: ConfigMap
metadata: { name: mto-api-gateway-$RUN_ID, namespace: $NS }
data: { probe: "yes" }
EOF
  refused "only Template Operator creates an object with the label" as_owner create << EOF
apiVersion: v1
kind: ConfigMap
metadata: { name: $RUN_ID-probe, namespace: $NS, labels: { api-gateway.stakater.com/managed: "true" } }
data: { probe: "yes" }
EOF
}

@test "AC-LIFE-6: the tenant's owner can't remove Template Operator's finalizer from its gateway request" {
  run as_owner patch templateinstances.templates.v2.stakater.com "$GATEWAY_REQUEST" -n "$NS" --dry-run=server \
    --type=json -p '[{"op": "remove", "path": "/metadata/finalizers"}]'
  [ "$status" != 0 ] && [[ $output == *"only Template Operator removes its finalizer"* ]] || fail "want a refusal, got: $output"
}

@test "a caller with a role for another tenant's API is refused" {
  skip "the tutorial's realm has no caller with a role for an API of the other tenant (the scenario's bank); adding one changes the realm"
}
