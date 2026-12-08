#!/usr/bin/env bash
# The OpenShift router (HAProxy) on the kind lab, for story G.0 (R1, R2, R4 of
# docs/gateway-baseline.md). See router.yaml.
#
#   setup.sh                      the lab CA, the default certificate, the Route CRD and the router;
#                                 waits until the router is ready. Safe to run again.
#   setup.sh cert <name> <dns>... a serving certificate signed by the lab CA, as OpenShift's service CA
#                                 would issue for a Service (<svc>.<ns>.svc), in .state/router/<name>.{crt,key}
#
# The lab CA stands in for OpenShift's service CA: the router trusts it for a reencrypt Route that has
# no destinationCACertificate. Keys and certificates are made at run time in hack/lab/.state/router/,
# which git ignores. Settings (environment): CLUSTER (api-gw-lab).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
LAB=$(cd "$HERE/.." && pwd)
REPO_ROOT=$(cd "$LAB/../.." && pwd)
STATE=$LAB/.state
OUT=$STATE/router
CRD=$REPO_ROOT/hack/crds/route.openshift.io_routes.yaml
NS=openshift-ingress
export KUBECONFIG=$STATE/kubeconfig

say() { printf '\n== %s\n' "$*"; }

ca() {
  [ -s "$OUT/ca.crt" ] && [ -s "$OUT/ca.key" ] && return
  say "lab service CA ($OUT/ca.crt)"
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=lab-service-ca" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$OUT/ca.key" -out "$OUT/ca.crt" 2>/dev/null
  chmod 600 "$OUT/ca.key"
}

# cert <name> <dns>...: a serving certificate for the given names, signed by the lab CA.
cert() {
  local name=$1; shift
  [ -s "$OUT/$name.crt" ] && [ -s "$OUT/$name.key" ] && return
  local san="" d ext
  for d in "$@"; do san="$san,DNS:$d"; done
  ext=$(mktemp)
  printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\nkeyUsage=critical,digitalSignature,keyEncipherment\n' \
    "${san#,}" > "$ext"
  openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$1" -keyout "$OUT/$name.key" 2>/dev/null |
    openssl x509 -req -CA "$OUT/ca.crt" -CAkey "$OUT/ca.key" -set_serial "0x$(openssl rand -hex 8)" \
      -days 825 -extfile "$ext" -out "$OUT/$name.crt" 2>/dev/null
  rm -f "$ext"
  chmod 600 "$OUT/$name.key"
}

up() {
  mkdir -p "$OUT"
  ca
  cert default '*.apps.lab' apps.lab
  say "Route CRD (route.openshift.io/v1)"
  kubectl apply --server-side -f "$CRD" >/dev/null
  kubectl wait --for=condition=Established crd/routes.route.openshift.io --timeout=60s >/dev/null
  say "router in $NS: default certificate *.apps.lab, the lab CA as the service CA"
  kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl create secret tls router-certs-default -n "$NS" --cert="$OUT/default.crt" --key="$OUT/default.key" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl create configmap service-ca-bundle -n "$NS" --from-file=service-ca.crt="$OUT/ca.crt" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl apply -f "$HERE/router.yaml" >/dev/null
  say "waiting for the router (amd64 image, emulated on arm64: a few minutes the first time)"
  kubectl rollout status deploy/router-default -n "$NS" --timeout=600s
}

case "${1:-up}" in
  up) up ;;
  cert)
    [ $# -ge 3 ] || { echo "usage: $0 cert <name> <dns>..." >&2; exit 2; }
    mkdir -p "$OUT"; ca; shift; cert "$@"; echo "$OUT/$1.crt" ;;
  *) echo "usage: $0 [up | cert <name> <dns>...]" >&2; exit 2 ;;
esac
