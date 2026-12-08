# Vendored CRDs

The CRDs the render tests validate against (`hack/crd-validate`). Each file is
one `CustomResourceDefinition`, copied unchanged from its upstream release.

| File | Source | Version |
|---|---|---|
| `gateway.networking.k8s.io_gateways.yaml` | [Gateway API standard-install.yaml](https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.5.1/standard-install.yaml) | v1.5.1, the version Service Mesh 3.4 supports (`../../docs/gateway-baseline.md`) |
| `cert-manager.io_certificates.yaml` | [cert-manager.crds.yaml](https://github.com/cert-manager/cert-manager/releases/download/v1.19.1/cert-manager.crds.yaml) | v1.19.1, as in the cert-manager Operator 1.19 for OpenShift |
| `gateway.networking.k8s.io_httproutes.yaml` | [Gateway API standard-install.yaml](https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.5.1/standard-install.yaml) | v1.5.1, as above |
| `security.istio.io_requestauthentications.yaml` | [Istio base chart, `files/crd-all.gen.yaml`](https://github.com/istio/istio/blob/1.27.9/manifests/charts/base/files/crd-all.gen.yaml) | Istio 1.27.9, the oldest Istio the extension supports |
| `security.istio.io_authorizationpolicies.yaml` | as above | Istio 1.27.9 |
| `security.istio.io_peerauthentications.yaml` | as above | Istio 1.27.9 |
| `networking.istio.io_envoyfilters.yaml` | as above | Istio 1.27.9 |
| `telemetry.istio.io_telemetries.yaml` | as above | Istio 1.27.9 |
| `networking.istio.io_serviceentries.yaml` | as above | Istio 1.27.9 |
| `networking.istio.io_destinationrules.yaml` | as above | Istio 1.27.9 |
| `templates.v2.stakater.com_templates.yaml` | Template Operator v2 source, `config/crd/bases` | main at f572cb5 (the parameter `value` of an instance is text) |
| `templates.v2.stakater.com_templateinstances.yaml` | as above | main at f572cb5 |
| `route.openshift.io_routes.yaml` | [openshift/api `route/v1/zz_generated.crd-manifests/routes-Default.crd.yaml`](https://github.com/openshift/api/blob/f9b2d1ae30ebf759bc287c38474b41f246852cae/route/v1/zz_generated.crd-manifests/routes-Default.crd.yaml) | `release-4.18` at f9b2d1a; also applied to the kind lab for the router (`../lab/router/`) |

To update one, download the release file and extract the CRD with
`yq 'select(.kind == "CustomResourceDefinition" and .metadata.name == "<name>")'`,
then update this table and the baseline.
