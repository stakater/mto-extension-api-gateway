#!/usr/bin/env bash
# The G.19 kind lab (docs/planning/G19-kind-spike.md, hack/lab/README.md).
#
#   lab.sh up      kind cluster, Gateway API, Istio (ambient), the fixture; with TO_SRC, Template Operator
#   lab.sh test    every check; results in hack/lab/.state/results-<ISTIO_VERSION>.md
#   lab.sh mto     the Multi-Tenant Operator (Basic edition) with the Template Operator it ships, and the
#                  fixture's two tenants (mto.sh)
#   lab.sh chart   install the bootstrap chart and the drop-1 fixture (tenant team-y); needs Template
#                  Operator and the Multi-Tenant Operator in the cluster
#   lab.sh chart-test   the drop-1 checks; results in hack/lab/.state/results-<ISTIO_VERSION>-drop1.md
#   lab.sh chart-from   as chart, with the chart and the lab fixture of the git ref FROM (story G.10)
#   lab.sh upgrade-test the upgrade to this tree's chart and the rollback (chart-test --only upgrade)
#   lab.sh ops-test     the gateway under load and in a node drain (chart-test --only load,drain), with metrics-server
#                       for the time of the run; needs LAB_NODES=2 (story G.40)
#   lab.sh dump    the cluster state, to read after a failed run
#   lab.sh down    delete the cluster
#
# Settings (environment): ISTIO_VERSION (1.30.8), CLUSTER (api-gw-lab), TO_SRC (a Template Operator source
# tree; builds TO_IMAGE from it when the image is missing), TO_IMAGE (local/template-operator-v2:lab),
# MTO_VERSION (1.11.1), LAB_OFFLINE (set: skip the check that needs internet), FROM (chart-from: a git ref),
# LAB_NODES (1: the number of kind nodes; every node takes pods).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
STATE=$HERE/.state
CLUSTER=${CLUSTER:-api-gw-lab}
ISTIO_VERSION=${ISTIO_VERSION:-1.30.8}
NODE_IMAGE=${NODE_IMAGE:-kindest/node:v1.33.12}
LAB_NODES=${LAB_NODES:-1}
GATEWAY_API_VERSION=v1.5.1
CERT_MANAGER_VERSION=v1.20.0
# Istio moved its charts here; the old storage.googleapis.com bucket refuses anonymous reads (403).
ISTIO_CHARTS=https://blob.istio.io/istio-release/charts
# Its charts default to registry.istio.io/release, which also refuses anonymous pulls (403); Docker Hub has the same images.
ISTIO_HUB=${ISTIO_HUB:-docker.io/istio}
TO_IMAGE=${TO_IMAGE:-local/template-operator-v2:lab}
# The resource metrics API for the autoscalers, in lab.sh ops-test only (story G.40): OpenShift's monitoring serves it.
METRICS_SERVER_CHART=3.14.0
METRICS_SERVER_IMAGE=registry.k8s.io/metrics-server/metrics-server:v0.9.0@sha256:d9862115e7c7881280d3d75ca26bda8ffc0fc213315979575bf23ce9826205c0
# One kubeconfig per cluster: a run on another cluster (make live) never repoints the default lab's.
if [ "$CLUSTER" = api-gw-lab ]; then export KUBECONFIG=$STATE/kubeconfig; else export KUBECONFIG=$STATE/kubeconfig-$CLUSTER; fi

# shellcheck source=mto.sh
. "$HERE/mto.sh"

say() { printf '\n== %s\n' "$*"; }

# CPU requests sized for a small node: a GitHub runner has 4 CPUs, and the Multi-Tenant Operator and the
# Kubernetes control plane already request about 2.7 of them. Istio's defaults (istiod 500m, each gateway and
# waypoint pod 100m) left the gateways and waypoints Pending ("Insufficient cpu"). Requests only place pods;
# no check reads them.
istio() {
  say "Istio $ISTIO_VERSION, ambient, key reload 3 minutes"
  helm upgrade --install istio-base base --repo "$ISTIO_CHARTS" --version "$ISTIO_VERSION" \
    -n istio-system --create-namespace --wait >/dev/null
  helm upgrade --install istiod istiod --repo "$ISTIO_CHARTS" --version "$ISTIO_VERSION" -n istio-system \
    --set profile=ambient --set global.hub="$ISTIO_HUB" --set pilot.env.PILOT_JWT_PUB_KEY_REFRESH_INTERVAL=3m \
    --set resources.requests.cpu=50m --set global.proxy.resources.requests.cpu=10m \
    --set global.waypoint.resources.requests.cpu=10m --wait >/dev/null
  helm upgrade --install istio-cni cni --repo "$ISTIO_CHARTS" --version "$ISTIO_VERSION" -n istio-system \
    --set profile=ambient --set global.hub="$ISTIO_HUB" --set resources.requests.cpu=20m --wait >/dev/null
  helm upgrade --install ztunnel ztunnel --repo "$ISTIO_CHARTS" --version "$ISTIO_VERSION" -n istio-system \
    --set hub="$ISTIO_HUB" --set resources.requests.cpu=50m --wait >/dev/null
}

# The lab's client.py, in the ConfigMap the client pods mount; the kubelet
# updates the mounted file within about a minute.
client_config() {
  local ns
  for ns in team-a-test team-a-outside; do
    kubectl create configmap lab-client -n "$ns" --from-file=client.py="$HERE/lib/client.py" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  done
}

fixture() {
  say "fixture (docs/acceptance.md)"
  python3 "$HERE/lib/tokens.py" keys
  local m=$HERE/manifests
  kubectl apply -f "$m/00-namespaces.yaml" -f "$m/10-root.yaml" >/dev/null
  sed "s|__JWKS_A__|$(python3 "$HERE/lib/tokens.py" jwks a)|" "$m/20-gateway.yaml" | kubectl apply -f - >/dev/null
  kubectl apply -f "$m/30-backends.yaml" -f "$m/40-rules.yaml" -f "$m/50-ratelimit.yaml" >/dev/null
  python3 "$HERE/lib/ratelimit_filter.py" | kubectl apply -f - >/dev/null
  kubectl apply -f "$m/60-lock.yaml" -f "$m/70-external.yaml" >/dev/null
  client_config
  kubectl apply -f "$m/80-clients.yaml" >/dev/null
  say "waiting for the gateway, the waypoint and the pods"
  kubectl wait --for=condition=Programmed gateway/mto-api-gateway gateway/mto-api-gateway-waypoint -n team-a-dev --timeout=300s
  for ns in team-a-dev team-a-test mto-api-gateways; do
    kubectl rollout status deploy -n "$ns" --timeout=300s >/dev/null
  done
  kubectl wait --for=condition=Ready pod/intruder -n team-a-test --timeout=180s
  kubectl wait --for=condition=Ready pod/outsider -n team-a-outside --timeout=180s
}

load_image() {
  kind load docker-image "$1" --name "$CLUSTER" >/dev/null 2>&1 && return
  # Docker Desktop's containerd image store breaks `kind load` ("failed to detect containerd snapshotter").
  local node
  for node in $(kind get nodes --name "$CLUSTER"); do
    docker save "$1" | docker exec -i "$node" ctr -n k8s.io images import --snapshotter=overlayfs - >/dev/null
  done
}

template_operator() {
  [ -n "${TO_SRC:-}" ] || { say "Template Operator skipped (set TO_SRC to a Template Operator source tree)"; return; }
  cert_manager
  say "Template Operator ($TO_IMAGE)"
  docker image inspect "$TO_IMAGE" >/dev/null 2>&1 || docker build -q -t "$TO_IMAGE" "$TO_SRC" >/dev/null
  load_image "$TO_IMAGE"
  kubectl kustomize "$TO_SRC/config/default" \
    | sed -E "s#image: [^ ]*template-operator-v2[^ ]*#image: $TO_IMAGE#" \
    | kubectl apply --server-side --force-conflicts -f - >/dev/null
  kubectl -n template-operator-v2-system rollout status deploy --timeout=300s >/dev/null
  kubectl apply -f "$HERE/to/rbac.yaml" >/dev/null
}

# The lab's Template Operator: the one the Multi-Tenant Operator ships (lab.sh mto) or the one built from TO_SRC
# (lab.sh up). Prints "<namespace> <service account>"; fails unless there is exactly one.
template_operator_sa() {
  local found
  found=$(kubectl get deploy -A --field-selector "metadata.name=$TO_DEPLOY" \
    -o jsonpath='{range .items[*]}{.metadata.namespace} {.spec.template.spec.serviceAccountName}{"\n"}{end}')
  [ "$(grep -c . <<<"$found")" = 1 ] \
    || { echo "lab.sh: want one Template Operator, found: ${found:-none} (lab.sh mto, or TO_SRC with lab.sh up)" >&2; return 1; }
  echo "$found"
}

# The chart's lab values, $STATE/chart-values.yaml: values.yaml of the lab folder (default chart/) with the
# issuers' key sets and the lab's Template Operator, which chart_checks.py also acts as (TO_SA).
values() {
  local lab=${1:-$HERE/chart} to
  python3 "$HERE/lib/tokens.py" keys
  to=$(template_operator_sa)
  sed -e "s|__JWKS_A__|$(python3 "$HERE/lib/tokens.py" jwks a)|" -e "s|__JWKS_B__|$(python3 "$HERE/lib/tokens.py" jwks b)|" \
    -e "s|__TO_NAMESPACE__|${to% *}|" -e "s|__TO_SA__|${to#* }|" "$lab/values.yaml" > "$STATE/chart-values.yaml"
  export TO_SA="system:serviceaccount:${to% *}:${to#* }"
}

# chart [CHART LAB]: the chart folder (default this tree's) and the lab folder with its values and fixture
# (default chart/).
chart() {
  local repo; repo=$(cd "$HERE/../.." && pwd)
  local src=${1:-$repo/charts/mto-extension-api-gateway-bootstrap} lab=${2:-$HERE/chart}
  say "the bootstrap chart and the drop-1 fixture (${src#"$repo"/})"
  values "$lab"
  # The lab's hand-written copies of the chart's cluster-wide objects make way for the chart's.
  for o in "authorizationpolicy/mto-api-gateway-token-floor -n istio-system" \
           "authorizationpolicy/mto-api-gateway-default-deny -n istio-system" \
           "validatingadmissionpolicybinding/mto-api-gateway-no-adoption" \
           "validatingadmissionpolicy/mto-api-gateway-no-adoption" \
           "clusterrole/mto-api-gateway-templateinstance-edit"; do
    # shellcheck disable=SC2086
    [ "$(kubectl get $o -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null)" = Helm ] \
      || kubectl delete $o --ignore-not-found >/dev/null
  done
  kubectl get crd podmonitors.monitoring.coreos.com >/dev/null 2>&1 \
    || kubectl apply -f "$HERE/manifests/podmonitor-crd.yaml" >/dev/null
  # AC-OPS-4 compares team-y's objects before and after an upgrade from a
  # release without 1.1.0 (drop 2); any other install leaves no snapshot.
  rm -f "$STATE/drop3-before-install.json"
  # A helm or kubectl error here stops the run (set -e), so it never reads as
  # "no earlier install" or "no 1.1.0".
  rel=$(helm list -n mto-api-gateways -q -f '^mto-api-gateway$')
  yns=$(kubectl get ns team-y-gw --ignore-not-found -o name)
  if [ -n "$rel" ] && [ -n "$yns" ]; then
    v11=$(kubectl get templates.templates.v2.stakater.com api-gateway-policy-v1-1-0 -n mto-api-gateways --ignore-not-found -o name)
    if [ -z "$v11" ]; then
      say "saving team-y's objects before the upgrade that adds 1.1.0, for AC-OPS-4"
      (cd "$HERE/lib" && python3 -c 'import chart_checks; chart_checks.snapshot()')
    fi
  fi
  helm upgrade --install mto-api-gateway "$src" -n mto-api-gateways -f "$STATE/chart-values.yaml" --wait >/dev/null
  kubectl apply -f "$lab/fixture.yaml" >/dev/null
  say "waiting for the Multi-Tenant Operator to make team-y-gw and team-y-api"
  for ns in team-y-gw team-y-api; do
    for _ in $(seq 60); do kubectl get ns "$ns" >/dev/null 2>&1 && break; sleep 5; done
  done
  kubectl apply -f "$lab/backend.yaml" -f "$lab/requests.yaml" >/dev/null
  say "waiting for the gateway"
  for _ in $(seq 60); do kubectl get gateway mto-api-gateway -n team-y-gw >/dev/null 2>&1 && break; sleep 5; done
  # Its pods, not Programmed: Istio can keep Programmed=False after pods that
  # start late (docs/test-cluster.md, known limits).
  for _ in $(seq 60); do kubectl get deploy mto-api-gateway-istio -n team-y-gw >/dev/null 2>&1 && break; sleep 5; done
  kubectl rollout status deploy/mto-api-gateway-istio -n team-y-gw --timeout=300s >/dev/null
  kubectl rollout status deploy -n team-y-api --timeout=300s >/dev/null
  say "ready: hack/lab/lab.sh chart-test"
}

# The upgrade test's starting point (story G.10): the chart and the lab folder of the git ref FROM, copied to
# $STATE/from/, installed as lab.sh chart installs this tree's. A real upgrade starts from the old release's
# values, so the lab values are FROM's too. Fails when FROM has no chart: there is nothing to upgrade from.
chart_from() {
  local repo sha from=$STATE/from
  repo=$(cd "$HERE/../.." && pwd)
  [ -n "${FROM:-}" ] || { echo "lab.sh chart-from: set FROM to the git ref of the chart to upgrade from" >&2; return 2; }
  sha=$(git -C "$repo" rev-parse --verify "$FROM^{commit}")
  git -C "$repo" cat-file -e "$sha:charts/mto-extension-api-gateway-bootstrap/Chart.yaml" 2>/dev/null \
    || { echo "lab.sh chart-from: $FROM ($sha) has no chart: nothing to upgrade from" >&2; return 1; }
  rm -rf "$from" && mkdir -p "$from"
  git -C "$repo" archive "$sha" charts/mto-extension-api-gateway-bootstrap hack/lab/chart | tar -x -C "$from"
  chart "$from/charts/mto-extension-api-gateway-bootstrap" "$from/hack/lab/chart"
  # Written last, and removed by lab.sh chart: it names the release installed now, for check_upgrade's report.
  echo "$FROM $sha" >"$from/ref"
  [ ! -f "$STATE/versions.md" ] || echo "| Chart upgraded from | \`$FROM\` at \`$sha\` |" >>"$STATE/versions.md"
}

# The resource metrics API for the autoscalers (story G.40): metrics-server, while lab.sh ops-test runs. kind's
# kubelets serve a self-signed certificate, so it skips their TLS check.
metrics_server() {
  say "metrics-server ${METRICS_SERVER_IMAGE#*:}"
  helm upgrade --install metrics-server metrics-server --repo https://kubernetes-sigs.github.io/metrics-server/ \
    --version "$METRICS_SERVER_CHART" -n kube-system --set "image.repository=${METRICS_SERVER_IMAGE%%:*}" \
    --set "image.tag=${METRICS_SERVER_IMAGE#*:}" --set 'args={--kubelet-insecure-tls}' --wait >/dev/null
  kubectl wait --for=condition=Available apiservice/v1beta1.metrics.k8s.io --timeout=180s >/dev/null
}

# ops-test: the load and drain checks with metrics-server, which goes after the run: without it, no autoscaler acts,
# as in every other check (a pod that an autoscaler adds or removes would be read as a restart).
ops_test() {
  local rc=0
  [ "$(kubectl get nodes -o name | grep -c .)" -ge 2 ] \
    || { echo "lab.sh ops-test: the node drain needs two nodes: make the lab with LAB_NODES=2" >&2; return 1; }
  client_config; values; metrics_server
  python3 "$HERE/lib/chart_checks.py" --istio "$ISTIO_VERSION" --only load,drain || rc=$?
  helm uninstall metrics-server -n kube-system --wait >/dev/null || rc=1
  return "$rc"
}

# What a failed run leaves to read before make live deletes the lab, as stakater/mto-docs' doc tests dump it.
dump() {
  say "the cluster state after a failure"
  kubectl get nodes -o wide || true
  kubectl get pods -A -o wide || true
  kubectl get tenants.tenantoperator.stakater.com || true
  kubectl get templateinstances.templates.v2.stakater.com -A -o wide || true
  kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp 2>/dev/null | tail -n 40 || true
  local ns
  for ns in $(kubectl get deploy -A --field-selector "metadata.name=$TO_DEPLOY" -o jsonpath='{.items[*].metadata.namespace}' 2>/dev/null); do
    say "Template Operator log ($ns)"
    kubectl -n "$ns" logs "deploy/$TO_DEPLOY" --tail=200 || true
  done
}

up() {
  mkdir -p "$STATE"
  if ! grep -qx "$CLUSTER" <<< "$(kind get clusters 2>/dev/null)"; then
    say "kind cluster $CLUSTER ($NODE_IMAGE, $LAB_NODES node(s))"
    # One control plane and LAB_NODES-1 workers (story G.40: a node drain needs a second node).
    { printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n  - role: control-plane\n'
      for _ in $(seq 2 "$LAB_NODES"); do printf '  - role: worker\n'; done; } >"$STATE/kind-$CLUSTER.yaml"
    kind create cluster --name "$CLUSTER" --image "$NODE_IMAGE" --config "$STATE/kind-$CLUSTER.yaml" \
      --kubeconfig "$KUBECONFIG" --wait 120s
  fi
  kind get kubeconfig --name "$CLUSTER" >"$KUBECONFIG"
  kubectl wait --for=condition=Ready node --all --timeout=180s >/dev/null
  # kind keeps the control plane's NoSchedule taint when it has workers. The lab's pods go on every node, so a drain
  # of one node has another to move to.
  kubectl taint node -l node-role.kubernetes.io/control-plane node-role.kubernetes.io/control-plane:NoSchedule- \
    >/dev/null 2>&1 || true
  say "Gateway API $GATEWAY_API_VERSION"
  kubectl apply --server-side -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/$GATEWAY_API_VERSION/standard-install.yaml" >/dev/null
  istio
  fixture
  template_operator
  say "ready: hack/lab/lab.sh test"
}

case "${1:-}" in
  up) up ;;
  test) python3 "$HERE/lib/checks.py" --istio "$ISTIO_VERSION" "${@:2}" ;;
  mto) mto ;;
  chart) rm -f "$STATE/from/ref"; chart ;;
  chart-test) client_config; values; python3 "$HERE/lib/chart_checks.py" --istio "$ISTIO_VERSION" "${@:2}" ;;
  chart-from) chart_from ;;
  upgrade-test) client_config; values; python3 "$HERE/lib/chart_checks.py" --istio "$ISTIO_VERSION" --only upgrade ;;
  ops-test) ops_test ;;
  dump) dump ;;
  down) kind delete cluster --name "$CLUSTER" ;;
  *) sed -n '2,21p' "$0"; exit 2 ;;
esac
