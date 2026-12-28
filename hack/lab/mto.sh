# shellcheck shell=bash
# lab.sh mto (story DX.3): the Multi-Tenant Operator, Basic edition (two tenants, no license), from its public
# chart, with the Template Operator it ships (Managed mode), then the fixture's Quota and its two tenants, team-y and
# team-z. As stakater/mto-docs installs it on kind in CI (.github/workflows/doctest.yaml). Sourced by lab.sh.
#
# Settings: MTO_VERSION (1.11.1). With TO_SRC, the Template Operator built from it (lab.sh up) stays the only one,
# and Managed mode stays off.

MTO_VERSION=${MTO_VERSION:-1.11.1}
MTO_CHART=oci://ghcr.io/stakater/public/charts/tenant-operator
MTO_NS=multi-tenant-operator
MTO_CONFIG=integrationconfigs.tenantoperator.stakater.com/tenant-operator-config
TO_DEPLOY=template-operator-v2-controller-manager

# retry SECONDS COMMAND...: runs COMMAND every 5 seconds until it succeeds; after SECONDS, shows its last error and
# fails. A webhook takes a moment to answer after its pod is ready.
retry() {
  local end=$((SECONDS + $1)) err; shift
  until err=$("$@" 2>&1 >/dev/null); do
    [ "$SECONDS" -lt "$end" ] || { printf 'lab.sh: gave up on: %s\n%s\n' "$*" "$err" >&2; return 1; }
    sleep 5
  done
}

cert_manager() {
  say "cert-manager $CERT_MANAGER_VERSION"
  kubectl apply -f "https://github.com/cert-manager/cert-manager/releases/download/$CERT_MANAGER_VERSION/cert-manager.yaml" >/dev/null
  kubectl -n cert-manager wait deploy --all --for=condition=Available --timeout=300s >/dev/null
}

mto() {
  mkdir -p "$STATE"
  cert_manager
  say "the Multi-Tenant Operator $MTO_VERSION, Basic edition"
  helm upgrade --install tenant-operator "$MTO_CHART" --version "$MTO_VERSION" -n "$MTO_NS" --create-namespace \
    --set 'webhook.manager.env.bypassedGroups=system:masters' --wait --timeout 10m >/dev/null
  retry 300 kubectl -n "$MTO_NS" get "$MTO_CONFIG"
  if [ -n "${TO_SRC:-}" ]; then
    say "Template Operator: the one built from TO_SRC; Managed mode stays off"
  else
    say "Template Operator: the one the Multi-Tenant Operator ships (Managed mode)"
    kubectl -n "$MTO_NS" patch "$MTO_CONFIG" --type merge \
      -p '{"spec":{"components":{"templateOperatorV2":{"mode":"Managed"}}}}' >/dev/null
    retry 300 kubectl -n "$MTO_NS" get "deploy/$TO_DEPLOY"
    kubectl -n "$MTO_NS" rollout status "deploy/$TO_DEPLOY" --timeout=300s >/dev/null
  fi
  retry 120 kubectl get crd tenants.tenantoperator.stakater.com templateinstances.templates.v2.stakater.com
  say "the fixture's Quota and tenants (chart/fixture.yaml)"
  retry 300 kubectl apply -f "$HERE/chart/fixture.yaml"
  local tenants
  tenants=$(kubectl get tenants.tenantoperator.stakater.com -o jsonpath='{.items[*].metadata.name}')
  [ "$tenants" = "team-y team-z" ] || { echo "lab.sh mto: want the tenants team-y and team-z, found: ${tenants:-none}" >&2; return 1; }
  versions
}

# What the run tested, for the CI job summary: $STATE/versions.md.
versions() {
  local to
  to=$(kubectl get deploy -A --field-selector "metadata.name=$TO_DEPLOY" -o jsonpath='{.items[*].spec.template.spec.containers[*].image}')
  {
    echo "| Component | Version |"
    echo "|---|---|"
    echo "| Kubernetes (kind node) | \`$NODE_IMAGE\` |"
    echo "| kind nodes | $LAB_NODES |"
    echo "| Istio | $ISTIO_VERSION |"
    echo "| Gateway API | $GATEWAY_API_VERSION |"
    echo "| Multi-Tenant Operator chart | $MTO_VERSION |"
    echo "| Template Operator | \`${to:-none}\` |"
  } >"$STATE/versions.md"
}
