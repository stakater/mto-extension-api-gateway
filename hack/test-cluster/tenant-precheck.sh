#!/usr/bin/env bash
# Before the platform adds a tenant to tenants.list (story G.32,
# docs/test-cluster.md, "A tenant added to tenants.list"): lists what the
# tenant's namespaces, and the cluster, hold that admission would refuse once
# the tenant is listed, or that could act on, or as, its tenant gateway.
# Admission checks only new requests, so what this lists stays after the
# tenant is listed. The script only reads.
#
# Run it with oc (or kubectl) and jq, logged in as a cluster admin, before
# the tenant is listed, and again after, before the tenant has a gateway:
# once its gateway runs, the script also lists the gateway's own pods and
# service accounts.
#
# Required:
#   TENANT           the tenant to add
#   BASE_DOMAIN      the chart's gateway.baseDomain
# Optional:
#   TENANT_LABEL     the chart's tenantLabelKey (default stakater.com/tenant)
#   INGRESS_CLASSES  the chart's admission.ingressClasses, comma-separated
#                    (default istio)
#   CLUSTER_DOMAIN   the chart's api.clusterDomain (default cluster.local)
#   EXTRA_KEYS       the chart's admission.extraGatewayPodLabelKeys,
#                    comma-separated
#   VS_GATEWAYS      the chart's admission.virtualServiceGateways,
#                    comma-separated
#
# Exit 0: nothing found. Exit 1: each line names an object and why; delete or
# change it before you add the tenant. Exit 2: the script could not read
# everything, or no namespace has the tenant's label (it says what on
# stderr).
set -euo pipefail
fail() { echo "tenant-precheck: $*" >&2; exit 2; }
[ -n "${TENANT:-}" ] || fail "set TENANT"
[ -n "${BASE_DOMAIN:-}" ] || fail "set BASE_DOMAIN"
KEY="${TENANT_LABEL:-stakater.com/tenant}"
SVC=".svc.${CLUSTER_DOMAIN:-cluster.local}"
OC="${OC:-$(command -v oc || command -v kubectl || true)}"
[ -n "$OC" ] || fail "oc or kubectl is required"
command -v jq > /dev/null || fail "jq is required"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
: > "$TMP/found"
incomplete=0

T=$(printf '%s' "$TENANT" | tr '[:upper:]' '[:lower:]')
DOM="$T.$(printf '%s' "$BASE_DOMAIN" | tr '[:upper:]' '[:lower:]')"
csv_json() { printf '%s' "$1" | jq -Rsc 'split(",") | map(select(. != ""))'; }
CLASSES=$(csv_json "${INGRESS_CLASSES:-istio}")
VS_GW=$(csv_json "${VS_GATEWAYS:-}")
# The label keys a tenant's gateway and waypoint pods carry: $gwKeys in
# charts/mto-extension-api-gateway-bootstrap/templates/25-tenant-admission.yaml
# (render check 32 compares the two lists).
GW_KEYS='["api-gateway.stakater.com/gateway","api-gateway.stakater.com/managed","gateway.istio.io/managed","gateway.networking.k8s.io/gateway-class-name","gateway.networking.k8s.io/gateway-name","istio.io/gateway-name","istio.io/dataplane-mode","istio.io/rev","pod-template-hash","service.istio.io/canonical-name","service.istio.io/canonical-revision","sidecar.istio.io/inject","topology.istio.io/network","topology.istio.io/cluster","kubernetes.io/hostname","topology.kubernetes.io/region","topology.kubernetes.io/zone","topology.istio.io/subzone"]'
GW_KEYS=$(jq -nc --argjson a "$GW_KEYS" --argjson b "$(csv_json "${EXTRA_KEYS:-}")" --arg k "$KEY" '$a + $b + [$k]')

# Discovery may fail for one aggregated API and still list the others.
if ! resources=$("$OC" api-resources --namespaced=true -o name 2> "$TMP/err"); then
  [ -n "$resources" ] || fail "oc api-resources: $(tail -1 "$TMP/err")"
  echo "tenant-precheck: oc api-resources, some APIs not listed: $(tail -1 "$TMP/err")" >&2
  incomplete=1
fi
has() { printf '%s\n' "$resources" | grep -qx "$1"; }
pick() { printf '%s\n' "$resources" | grep -xE "$1" | paste -sd, - || true; }
# get <resources, comma-separated> <oc get args>: the objects, as one JSON
# list, in $TMP/out.json. A failed read stops the script (exit 2).
get() {
  local r="$1"; shift
  if [ -z "$r" ]; then echo '{"items":[]}' > "$TMP/out.json"; return; fi
  "$OC" get "$r" "$@" -o json > "$TMP/out.json" 2> "$TMP/err" || fail "oc get $r $*: $(tail -1 "$TMP/err")"
}
# q <jq args>: the lines a jq filter prints on $TMP/out.json are findings.
q() { jq -r "$@" "$TMP/out.json" >> "$TMP/found" || fail "jq failed on $(head -c 80 "$TMP/out.json")"; }

nss=$("$OC" get ns -l "$KEY=$TENANT" -o jsonpath='{.items[*].metadata.name}' 2> "$TMP/err") || fail "oc get ns: $(tail -1 "$TMP/err")"
[ -n "$nss" ] || fail "no namespace has the label $KEY=$TENANT: check TENANT, and TENANT_LABEL (the chart's tenantLabelKey)"
# The tenant's namespaces, as JSON: a ServiceEntry host <name>.<namespace>
# (or *.<namespace>) for one of them takes its pods' calls (VS_HOST_BAD).
TNS=$(printf '%s\n' $nss | jq -Rsc 'split("\n") | map(select(. != ""))')

kinds=$(pick '[^.]+\.gateway\.networking\.(x-)?k8s\.io|[^.]+\.extensions\.istio\.io|(envoyfilters|gateways)\.networking\.istio\.io')
pols=$(pick '(authorizationpolicies|requestauthentications)\.security\.istio\.io|telemetries\.telemetry\.istio\.io|proxyconfigs\.networking\.istio\.io')
workloads=$(pick 'pods|replicationcontrollers|(deployments|replicasets|statefulsets|daemonsets)\.apps|(jobs|cronjobs)\.batch|deploymentconfigs\.apps\.openshift\.io')
names=$(pick 'serviceaccounts|secrets|services|deployments\.apps')
# The kinds of mto-api-gateway-reserved-names.
reserved=$(pick 'configmaps|(gateways|httproutes)\.gateway\.networking\.k8s\.io|(authorizationpolicies|requestauthentications|peerauthentications)\.security\.istio\.io|(gateways|envoyfilters|serviceentries|destinationrules)\.networking\.istio\.io|telemetries\.telemetry\.istio\.io|podmonitors\.monitoring\.coreos\.com|routes\.route\.openshift\.io|certificates\.cert-manager\.io')
svcs=$(pick 'services')
vs=$(pick 'virtualservices\.networking\.istio\.io')
se=$(pick 'serviceentries\.networking\.istio\.io')
routes=$(pick '(httproutes|grpcroutes|tcproutes|tlsroutes|udproutes)\.gateway\.networking\.k8s\.io')
ing=$(pick 'ingresses\.networking\.k8s\.io')
# A host for the mesh that may match a Service of another namespace, as
# mto-api-gateway-other-tenants refuses it. Istio gives a VirtualService host
# with no dot the namespace's suffix, but keeps a ServiceEntry's ($se) as it is.
# ztunnel answers a ServiceEntry's hosts in every ambient pod's DNS, whatever
# its exportTo. Before a Service's full name, it tries the name with the pod's
# search domain, then with it taken off (<service>.<namespace>, or with .svc),
# each with its wildcards. For a name it does not serve itself (a pod of a
# headless Service, an ExternalName Service), it tries <name>.<namespace> of
# any length, and each name the resolver asks with a search domain added,
# before it asks the cluster DNS. So no ServiceEntry host under the cluster
# domain, but for its own namespace's .svc domain ($own: not for a namespace
# svc, pod or a label of the cluster domain); none that ends with a short
# form of the Service or pod domain (.svc, .svc.cluster, .pod, .pod.cluster);
# and none with a dot whose last label is one of the tenant's namespaces
# ($tns), or may be one later (the tenant's name, or a name that starts with
# it and "-", as admission refuses). Hosts compare in lower case, as istiod's.
VS_HOST_BAD='def vshostbad($ns; $se): ascii_downcase as $h | (((["svc", "pod"] + ($svc[5:] | split("."))) | index([$ns])) == null) as $own |
  ($h | contains("mto-api-")) or $h == "*" or
  (($h | startswith("*")) and ($se or ($h | contains("."))) and ($h != ("*." + $ns + $svc) or ($own | not)) and
   (($h | .[1:]) as $r | ($r | endswith($svc)) or ($svc | endswith($r)))) or
  ($se and ($h | endswith($svc[4:])) and (($h | endswith("." + $ns + $svc)) and $own | not)) or
  ($se and (["svc", "pod"] | map(. as $k | ($svc[5:] | split(".")) as $c | range(0; $c | length) | "." + ([$k] + $c[0:.] | join("."))) | any(. as $t | $h | endswith($t)))) or
  ($se and (($h | split(".")) as $p | ($p | length) >= 2 and $p[-1] != $ns and
   (($tns | index([$p[-1]])) != null or $p[-1] == $tenant or ($p[-1] | startswith($tenant + "-")))));
  def private: .metadata.namespace as $n | (.spec.exportTo // []) | length > 0 and index(["*"]) == null and (index(["~"]) != null or all(. == "." or . == $n));'
for n in $nss; do
  # Every Gateway API object, EnvoyFilter, Istio Gateway, WasmPlugin and
  # TrafficExtension that is not the extension's. Only for the kinds of
  # mto-api-gateway-rendered-only does the extension's label show that
  # Template Operator made it; a team may set it on the other kinds. The
  # label is trusted: after the install, admission lets only Template
  # Operator make or label one (rendered-only, no-adoption), so one made
  # with the label before the install is not listed (a known limit,
  # docs/test-cluster.md).
  get "$kinds" -n "$n"
  q '.items[] | select(((.metadata.labels // {}) | has("api-gateway.stakater.com/managed")) and
      ((.apiVersion | split("/")[0]) as $g | ($g == "gateway.networking.k8s.io" and (.kind == "Gateway" or .kind == "HTTPRoute")) or
        ($g == "networking.istio.io" and (.kind == "Gateway" or .kind == "EnvoyFilter"))) | not) |
    "\(.kind) \(.metadata.namespace)/\(.metadata.name): only the API gateway extension makes one here once the tenant is listed; in the namespace of the tenant gateway it can change what the gateway does"'
  # A VirtualService bound to a gateway, or with a host that tenant-kinds
  # refuses: mto-api-*, or a wildcard over the Services.
  get "$vs" -n "$n"
  q --arg svc "$SVC" --arg tenant "$T" --argjson tns "$TNS" --argjson vg "$VS_GW" "$VS_HOST_BAD"'
    def listed: . as $x | ($vg | index([$x])) != null or (($x | contains("/")) and ($vg | index([($x | split("/")[0]) + "/*"])) != null);
    .items[] | ((.spec.gateways // []) | map(select(. != "mesh" and (listed | not)))) as $g | .metadata.namespace as $ns |
    select(($g | length) > 0 or ((.spec.hosts // []) | any(vshostbad(""; false) or (startswith("*") and (contains(".") | not))))) |
    "VirtualService \(.metadata.namespace)/\(.metadata.name): bound to a gateway that is not in VS_GATEWAYS (admission.virtualServiceGateways), or a host that may match the API gateway'"'"'s Service"'
  get "$ing" -n "$n"
  q --argjson c "$CLASSES" '.items[] |
    ((.metadata.annotations // {})["kubernetes.io/ingress.class"] // .spec.ingressClassName // "") as $k | select($c | index([$k])) |
    "Ingress \(.metadata.namespace)/\(.metadata.name): of the class \($k), which istiod serves past the backend lock"'
  # A policy that may apply to the tenant gateway's pods once they run here.
  get "$pols" -n "$n"
  q --argjson gw "$GW_KEYS" '.items[] |
    ([.spec.targetRef // empty] + (.spec.targetRefs // [])) as $t | ((.spec.selector.matchLabels // {}) | keys) as $s |
    select(($t | any(.kind == "Gateway" or (.kind == "Service" and ((.name // "") | startswith("mto-api-"))))) or (($t | length) == 0 and ($s - $gw | length) == 0)) |
    select(.kind != "AuthorizationPolicy" or ((.spec.action // "ALLOW") as $a | ($a == "CUSTOM") or ($a == "ALLOW" and ((.spec.rules // []) | length) > 0))) |
    "\(.kind) \(.metadata.namespace)/\(.metadata.name): it may apply to the tenant gateway'"'"'s pods (no selector, a selector made only of labels they have, or a target on a gateway)"'
  # Pods, and the pod templates of every workload kind (a workload at 0
  # replicas has no pod yet).
  get "$workloads" -n "$n"
  q '.items[] |
    (if .kind == "Pod" then . elif .kind == "CronJob" then (.spec.jobTemplate.spec.template // {}) else (.spec.template // {}) end) as $t |
    ($t.metadata.labels // {}) as $l | ($t.metadata.annotations // {}) as $a | ($t.spec // {}) as $s |
    (if ($a | has("sidecar.istio.io/status")) or $l["istio.io/dataplane-mode"] == "none" or $l["sidecar.istio.io/inject"] == "true" or
        $a["sidecar.istio.io/inject"] == "true" or ($l | has("istio.io/rev")) or ($a | has("ambient.istio.io/bypass-inbound-capture")) or
        ($a | has("istio.io/reroute-virtual-interfaces"))
     then "\(.kind) \(.metadata.namespace)/\(.metadata.name): its pods have a sidecar or are outside the ambient mesh, so calls to them skip the backend lock" else empty end),
    (if ($l | has("istio.io/use-waypoint")) or ($l | has("istio.io/use-waypoint-namespace")) or ($l | has("gateway.istio.io/managed")) or
        (($l | has("istio.io/ingress-use-waypoint")) and $l["istio.io/ingress-use-waypoint"] != "true")
     then "\(.kind) \(.metadata.namespace)/\(.metadata.name): its pods'"'"' waypoint labels send calls past the namespace'"'"'s waypoint, which locks the backends" else empty end),
    (if (($s.serviceAccountName // $s.serviceAccount // "") | startswith("mto-api-")) or
        ([$l["gateway.networking.k8s.io/gateway-name"], $l["istio.io/gateway-name"]] | any(. != null and startswith("mto-api-")))
     then "\(.kind) \(.metadata.namespace)/\(.metadata.name): its pods run as the gateway'"'"'s service account or carry its gateway-name label, so they act as the gateway" else empty end)'
  get "$svcs" -n "$n"
  q '.items[] | (.metadata.labels // {}) as $l |
    select(($l | has("istio.io/use-waypoint")) or ($l | has("istio.io/use-waypoint-namespace")) or ($l | has("gateway.istio.io/managed")) or
      (($l | has("istio.io/ingress-use-waypoint")) and $l["istio.io/ingress-use-waypoint"] != "true") or
      ([$l["gateway.networking.k8s.io/gateway-name"], $l["istio.io/gateway-name"]] | any(. != null and startswith("mto-api-")))) |
    "Service \(.metadata.namespace)/\(.metadata.name): its waypoint or gateway labels send calls past the namespace'"'"'s waypoint, which locks the backends, or act as the gateway"'
  # The gateway's names: none should exist before the tenant has a gateway.
  get "$names" -n "$n"
  q '.items[] |
    select((.metadata.name | startswith("mto-api-")) or (.type == "kubernetes.io/service-account-token" and (((.metadata.annotations // {})["kubernetes.io/service-account.name"] // "") | startswith("mto-api-")))) |
    "\(.kind) \(.metadata.namespace)/\(.metadata.name): it has a name of the tenant gateway, or is a token for its service account"'
  # The names reserved for the extension (mto-api-gateway-reserved-names),
  # but the extension's own objects of the kinds whose label shows it.
  get "$reserved" -n "$n"
  q '.items[] | select((.metadata.name | startswith("mto-api-")) or
      ((.kind as $k | ["ConfigMap", "HTTPRoute", "AuthorizationPolicy", "ServiceEntry", "DestinationRule"] | any(. == $k)) and (.metadata.name | test("^api\\.[a-z0-9-]+(\\.external)?$")))) |
    select(((.metadata.labels // {}) | has("api-gateway.stakater.com/managed")) and
      ((.apiVersion | split("/")[0]) as $g | ($g == "gateway.networking.k8s.io" and (.kind == "Gateway" or .kind == "HTTPRoute")) or
        ($g == "networking.istio.io" and (.kind == "Gateway" or .kind == "EnvoyFilter"))) | not) |
    "\(.kind) \(.metadata.namespace)/\(.metadata.name): a name reserved for the API gateway extension; made before, it keeps the extension from making its own, and the gateway may use it (for example the ConfigMap mto-api-gateway-infra)"'
done

# Every namespace: a Route or an Ingress for the tenant's gateway hosts.
if has routes.route.openshift.io; then
  get routes.route.openshift.io -A
  q --arg d "$DOM" --arg t "$T" '.items[] | ((.spec.host // "") | ascii_downcase) as $h |
    ((.spec.subdomain // "") | ascii_downcase) as $sd |
    select(($h | endswith("." + $d)) or ($h == "" and (($sd | endswith("." + $t)) or ($sd | contains("." + $t + "."))))) |
    "Route \(.metadata.namespace)/\(.metadata.name): it is for, or may get, a host of the tenant gateway (*.\($d)); the router would send its calls past the gateway"'
fi
get "$ing" -A
q --arg d "$DOM" '.items[] | select((.spec.rules // []) | any((.host // "") | ascii_downcase | endswith("." + $d))) |
  "Ingress \(.metadata.namespace)/\(.metadata.name): it is for a host of the tenant gateway (*.\($d))"'
# istiod's own annotations (internal.istio.io/*), on an Istio Gateway,
# VirtualService or ServiceEntry: with internal.istio.io/gateway-service and
# parent-namespace, istiod skips an Istio Gateway's selector and adds it to
# that Service's pods. mto-api-gateway-other-tenants refuses them.
INTERNAL='.items[] | select((.metadata.annotations // {}) | keys | any(startswith("internal.istio.io/"))) |
  "\(if .kind == "Gateway" then "Istio Gateway" else .kind end) \(.metadata.namespace)/\(.metadata.name): an annotation internal.istio.io/*, which istiod sets only on what it makes; with them, istiod may add an Istio Gateway to any gateway'"'"'s pods"'
# Every namespace: an Istio Gateway whose selector may match the tenant
# gateway's pods (istiod adds it to them from any namespace), a
# VirtualService bound to a gateway mto-api-*, a VirtualService for the mesh
# or a ServiceEntry with a host that may match its Service, and a route whose
# parent is a Service mto-api-* (istiod makes a VirtualService for the mesh
# from it).
if has gateways.networking.istio.io; then
  get gateways.networking.istio.io -A
  q --argjson gw "$GW_KEYS" --arg k "$KEY" --arg t "$TENANT" '.items[] | (.spec.selector // {}) as $s |
    select(((($s | keys) - $gw) | length) == 0 and
      ([$s["gateway.networking.k8s.io/gateway-name"], $s["istio.io/gateway-name"], $s["service.istio.io/canonical-name"]] | all(. == null or startswith("mto-api-"))) and
      ([$s["gateway.networking.k8s.io/gateway-class-name"]] | all(. == null or . == "istio" or . == "istio-waypoint")) and
      ($s[$k] == null or $s[$k] == $t)) |
    "Istio Gateway \(.metadata.namespace)/\(.metadata.name): its selector may match the tenant gateway'"'"'s pods"'
  q "$INTERNAL"
fi
get "$vs" -A
q --arg svc "$SVC" --arg tenant "$T" --argjson tns "$TNS" "$VS_HOST_BAD"'
  .items[] | .metadata.namespace as $ns | (.spec.gateways // []) as $g |
  select(($g | any(contains("mto-api-"))) or ((($g | length) == 0 or ($g | index(["mesh"]))) and (private | not) and ((.spec.hosts // []) | any(vshostbad($ns; false))))) |
  "VirtualService \(.metadata.namespace)/\(.metadata.name): bound to a gateway mto-api-*, or for the mesh with a host that may match the tenant gateway'"'"'s Service"'
q "$INTERNAL"
get "$se" -A
cp "$TMP/out.json" "$TMP/se.json"
q --arg svc "$SVC" --arg tenant "$T" --argjson tns "$TNS" "$VS_HOST_BAD"'
  .items[] | .metadata.namespace as $ns | select((.spec.hosts // []) | any(vshostbad($ns; true))) |
  "ServiceEntry \(.metadata.namespace)/\(.metadata.name): a host that may match a Service of another namespace; ztunnel answers it for every ambient pod, whatever its exportTo"'
# A ServiceEntry of another namespace exported by name to one of the
# tenant's namespaces, or to a name that may be one later: istiod puts it in
# one list with that namespace's own ServiceEntries, oldest first, so it may
# take an API's external host from the tenant gateway. With "*" or "~" in
# exportTo, istiod ignores the names.
q --arg tenant "$T" --argjson tns "$TNS" '.items[] | .metadata.namespace as $ns | select(($tns | index([$ns])) == null) |
  select((.spec.exportTo // []) | index(["*"]) == null and index(["~"]) == null and any(. as $e | $e != $ns and (($tns | index([$e])) != null or $e == $tenant or ($e | startswith($tenant + "-"))))) |
  "ServiceEntry \(.metadata.namespace)/\(.metadata.name): exported by name to a namespace of the tenant; the oldest ServiceEntry for a host takes it there, so it may take an external host from the tenant gateway"'
q "$INTERNAL"
get "$routes" -A
q '.items[] | select((.spec.parentRefs // []) | any(.kind == "Service" and ((.name // "") | startswith("mto-api-")))) |
  "\(.kind) \(.metadata.namespace)/\(.metadata.name): its parent is a Service mto-api-*, so the sidecars of every namespace may follow it to another backend"'
# A WorkloadEntry whose address is the IP of a pod: istiod takes that pod's
# Services from the WorkloadEntry, in the WorkloadEntry's namespace, so a
# team's own Gateway may take over a gateway pod (known limit,
# docs/test-cluster.md). Admission can't know pod IPs.
we=$(pick 'workloadentries\.networking\.istio\.io')
if [ -n "$we" ]; then
  get "$we" -A
  cp "$TMP/out.json" "$TMP/we.json"
  get pods -A
  q --slurpfile we "$TMP/we.json" '[.items[] | ((.status.podIPs // []) | map(.ip)) + [.status.podIP // empty] | .[]] as $ips |
    $we[0].items[] | select((.spec.address // "") as $a | $a != "" and ($ips | index([$a]))) |
    "WorkloadEntry \(.metadata.namespace)/\(.metadata.name): its address is the IP of a pod, so istiod takes that pod'"'"'s Services from it"'
fi

# A ServiceEntry whose address is the IP of a Service or a pod: ztunnel
# sends the calls of other namespaces' ambient pods to that IP to the
# ServiceEntry's endpoints (known limit, docs/test-cluster.md). Admission
# can't know these IPs. An address with a prefix counts if it may hold one
# (IPv4 by its bits; any IPv6 prefix).
if [ -n "$se" ]; then
  get "$svcs" -A
  cp "$TMP/out.json" "$TMP/svcs.json"
  jq -c '[.items[] | (.spec.clusterIPs // [.spec.clusterIP // empty]) | .[] | select(. != "None" and . != "")]' "$TMP/out.json" > "$TMP/ips.json" ||
    fail "jq failed on the Services"
  get pods -A
  jq -c --slurpfile s "$TMP/ips.json" '$s[0] + [.items[] | ((.status.podIPs // []) | map(.ip)) + [.status.podIP // empty] | .[]] | unique' "$TMP/out.json" > "$TMP/ips2.json" ||
    fail "jq failed on the pods"
  cp "$TMP/se.json" "$TMP/out.json"
  q --slurpfile ips "$TMP/ips2.json" '
    def v4: test("^[0-9]+([.][0-9]+){3}$");
    def int4: split(".") | map(tonumber) | .[0] * 16777216 + .[1] * 65536 + .[2] * 256 + .[3];
    def holds($ip): if contains("/") then (split("/") as [$n, $l] |
        if ($n | v4) and ($ip | v4) then pow(2; 32 - ($l | tonumber)) as $z | (($n | int4) / $z | floor) == (($ip | int4) / $z | floor)
        else ($n | contains(":")) and ($ip | contains(":")) end)
      else ascii_downcase == ($ip | ascii_downcase) end;
    .items[] | select((.spec.addresses // []) | any(. as $a | $ips[0] | any(. as $ip | $a | holds($ip)))) |
    "ServiceEntry \(.metadata.namespace)/\(.metadata.name): an address that is, or may hold, the IP of a Service or a pod; ztunnel sends the calls to that IP to this ServiceEntry"'
  # A host that admission can't tell from an external one: <pod>.<service>
  # (or *.<service>) for a headless Service of the tenant, also with .svc and
  # the cluster domain (a namespace named as that Service passes admission),
  # and <service> for one of its ExternalName Services. ztunnel tries it for
  # the tenant's pods that call that name, before it asks the cluster DNS
  # (known limit, docs/test-cluster.md).
  q --slurpfile sv "$TMP/svcs.json" --argjson tns "$TNS" --arg svc "$SVC" '
    def mine: .metadata.namespace as $n | ($tns | index([$n])) != null;
    [$sv[0].items[] | select(mine and .spec.clusterIP == "None") | .metadata.name | ascii_downcase] as $hs |
    [$sv[0].items[] | select(mine and .spec.type == "ExternalName") | .metadata.name | ascii_downcase] as $xn |
    .items[] | select(mine | not) | select((.spec.hosts // []) | any(ascii_downcase | split(".") as $p |
      (($p | length) == 2 and ($hs | index([$p[1]])) != null) or (($p | length) == 1 and ($xn | index([$p[0]])) != null) or
      (endswith($svc) and ((rtrimstr($svc) | split(".")) as $q | ($q | length) == 2 and ($hs | index([$q[1]])) != null)))) |
    "ServiceEntry \(.metadata.namespace)/\(.metadata.name): a host that the tenant'"'"'s pods may call for one of its headless or ExternalName Services; ztunnel tries it before it asks the cluster DNS"'
fi

out=$(sed '/^$/d' "$TMP/found" | LC_ALL=C sort -u)
[ -z "$out" ] || printf '%s\n' "$out"
[ "$incomplete" = 0 ] || fail "the check is incomplete (see above)"
[ -z "$out" ] || exit 1
echo "nothing found for tenant $TENANT"
