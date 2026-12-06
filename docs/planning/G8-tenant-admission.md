# G.8 — Admission, before any API is served

Story: `docs/roadmap.md` G.8 (📝 Draft: the status changes only when the
user approves it). Acceptance: AC-ISO-6, and the team side of AC-LIFE-6.

## Why (one paragraph)

Each tenant's gateway runs in a namespace of its tenant (ADR-0002), so the
tenant's users have rights in the gateway's namespace. Drop 1 and 2 refused only what
touched the extension's own objects (no adoption, reserved names, requests).
A tenant user with Istio rights could still let other calls through the
gateway, act as it, or take a backend out of its lock. Measured on the kind
lab (Istio 1.30.8): an `ALLOW` with no selector in the gateway's namespace,
or one that selects the gateway pods by
`gateway.networking.k8s.io/gateway-name`, lets a token for another API
through (`403` became `200`); the lab's `check_namespace_allow` repeats the
first. The token floor still refused a
call with no token. Drop 3 closes this before the pilot team publishes more
APIs.

## Governing constraints

- ADR-0008: tenants never create gateways or policies for the gateway; only
  Template Operator passes; a team's Argo CD counts as the team.
- ADR-0007: the backend lock trusts the gateway's identity
  (`mto-api-gateway-istio`) and the namespace's waypoint; a pod out of the
  mesh, or a Service or pod with its own waypoint label, skips it.
- ADR-0004: the token floor and the default deny in the root namespace stay
  the first line; these policies are the second.
- The policies select tenant namespaces by `tenantLabelKey`, so other
  namespaces and products are not touched.
- M12: an `ALLOW` with no rules refuses everything no other `ALLOW` allows;
  any other `ALLOW` that applies to the gateway pod adds to what passes.

## Design

New file `charts/mto-extension-api-gateway-bootstrap/templates/25-tenant-admission.yaml`,
five `ValidatingAdmissionPolicy` objects with `Deny` bindings, all with a
`namespaceSelector` on `tenantLabelKey`. The roadmap's first text said "for
tenant users only". The policies refuse platform admins too: Template
Operator and the mesh's control plane pass the policies on objects, a user
who may change admission bindings passes the exec policy, and a node's
kubelet the token policy. ADR-0008 lets only Template Operator write these
objects, and an admin who needs to may change the bindings.

| Policy | Refuses (Template Operator and the mesh's control plane pass the first three; each row says who else passes) |
|---|---|
| `mto-api-gateway-tenant-kinds` | a create, or a change of the spec, labels or annotations, of any Gateway API object (`gateway.networking.k8s.io`, `gateway.networking.x-k8s.io`), `EnvoyFilter`, Istio `Gateway`, or `extensions.istio.io` object (`WasmPlugin`, `TrafficExtension`); a `VirtualService` bound to a gateway other than the mesh and the platform's gateways in `admission.virtualServiceGateways`, or that names a Service `mto-api-*` by name or by a wildcard host (a waypoint applies a `VirtualService` of the Service's namespace to the gateway's Service); an `Ingress` of a class in `admission.ingressClasses` (istiod serves it on the platform's Istio ingress, past the backend lock). Istio adds an Istio `Gateway`, and the `VirtualService`s bound to it, to every gateway pod its selector matches. Cluster-wide objects (a `GatewayClass`) are not checked |
| `mto-api-gateway-tenant-policies` | an `AuthorizationPolicy` (action not `DENY` or `AUDIT`, and an `ALLOW` with rules), `RequestAuthentication`, `Telemetry` or `ProxyConfig` (istiod builds the gateway's pods with it) that targets a `Gateway` or a Service `mto-api-*` (a waypoint may serve the gateway's Service), or has no target and a selector made only of the gateway pods' label keys (an empty selector included). An `ALLOW` with no rules (Istio's "allow-nothing") allows nothing, so it passes; an update that keeps the spec passes, so an old policy can lose a finalizer. In a tenant of `backendLock.strictMtlsTenants`, a `PeerAuthentication` with a selector that is not `STRICT` on every port: Istio uses the oldest one for a pod, so a team's made first would undo the lock's |
| `mto-api-gateway-tenant-workloads` | a pod or workload (Deployment, ReplicaSet, StatefulSet, DaemonSet, Job, CronJob, ReplicationController, DeploymentConfig) with a service account `mto-api-*`, or a change of the pod template of one (a rolling restart's `restartedAt` annotation passes); the pod label `istio.io/dataplane-mode=none` or `sidecar.istio.io/inject=true` (label or annotation) or a new `istio.io/rev`, or the pod annotation `ambient.istio.io/bypass-inbound-capture`, `istio.io/reroute-virtual-interfaces` or `sidecar.istio.io/status`, added or changed (each takes the pod out of ambient capture: inbound calls skip the mesh, the lock and STRICT mTLS); `istio.io/use-waypoint`, `istio.io/use-waypoint-namespace`, `gateway.istio.io/managed` (Istio sends no call to a Service with it through a waypoint), `istio.io/ingress-use-waypoint` other than `true` (an Istio ingress gateway's calls skip the waypoint; removing a `true` one too), `gateway.networking.k8s.io/gateway-name` or `istio.io/gateway-name` (the gateway's Service selects its pods by it) added or changed on a pod or Service; a Service named `mto-api-*` created, or its spec changed, and a Deployment named `mto-api-*` created (istiod makes them, and does not take over one it did not make: a Deployment made first keeps the waypoint from starting); the label `gateway.istio.io/managed` removed or changed on such a Service or Deployment (istiod keeps only what carries it); the waypoint `mto-api-gateway-waypoint` scaled to 0 or paused, also through its `scale` subresource (a new waypoint with no ready pod leaves the lock off for good). Kubernetes' controllers in `admission.workloadControllers` also pass: they make pods from workloads the policy checked |
| `mto-api-gateway-tenant-exec` | `pods/exec`, `pods/attach`, `pods/portforward` (CONNECT) and `pods/ephemeralcontainers` on a pod named `mto-api-*`, unless the user may update `validatingadmissionpolicybindings` |
| `mto-api-gateway-tenant-tokens` | a `TokenRequest` for a service account `mto-api-*`, or a token `Secret` for one, except a node's kubelet's `TokenRequest` |

New values (and schema): `admission.meshControlPlaneNamespace` (default
`istio-system`: its service accounts pass), `admission.workloadControllers`
(the kube-system controllers, OpenShift's DeploymentConfig controller,
`system:kube-controller-manager`), `admission.virtualServiceGateways`
(default empty: a team's `VirtualService` binds only to the mesh),
`admission.ingressClasses` (default `["istio"]`) and
`admission.extraGatewayPodLabelKeys` (the label keys a cluster puts on every
pod).

The gateway pods' label keys are a list in the template; the lab check
compares it with the live gateway and waypoint pods, so a new label from a
new Istio version fails the check. A cluster that adds a label to every pod
(for example by a mutating policy) lists its key in
`admission.extraGatewayPodLabelKeys`.

Not changing: the six policies of `20-admission.yaml`; the RBAC of tenant
roles; `teamAccess.templateInstances` (already in drop 1).

## Tests (red first)

- `hack/vap-eval` learns CONNECT, subresources (`resource: pods/exec`),
  `requestName` and `resourceGroup`. It compiles every expression first,
  with the CEL functions that a Kubernetes 1.30 API server, the oldest the
  chart supports, accepts in a new policy (those of 1.29). Functions that
  newer cel-go releases add to libraries with no Kubernetes version are not
  caught.
- `hack/render-fixtures/admission-cases.yaml`: 191 new cases (refused and
  allowed for each rule; Kubernetes' controllers, istiod and the kubelet
  pass; a `GatewayClass`; the shared ingress listed for `VirtualService`s;
  an `Ingress` of the class `istio`, by annotation or by `ingressClassName`;
  a finalizer removed from an old object; an exec outside tenant
  namespaces). The fixture's `backendLock.strictMtlsTenants` names
  `team-s`, a tenant only these cases use, and its
  `admission.ingressClasses` adds `mesh-public`.
- `hack/chart-render-tests.sh` (admission): the five new policies and their
  `Deny` bindings; two mutations must fail a case: a namespace-wide policy
  that reaches the gateway, and a pod template change of the gateway
  Deployment. A function from Kubernetes 1.30 CEL, in a variable or in a
  message, must stop `vap-eval` before any case.
- Lab `check_tenant_admission` (as `alice`, with a lab role that grants
  Istio and Gateway API rights, so the refusal comes from admission): the
  AC-ISO-6 refusals (an Istio `Gateway`, a `VirtualService` bound to a
  gateway or naming the gateway's Service, the bypass annotation, the
  gateway's name label on a pod, a namespace-wide `ProxyConfig`, a
  `Telemetry` that targets the gateway's Service, `sidecar.istio.io/status`,
  a Deployment labelled `sidecar.istio.io/inject=true`, a Service named
  `mto-api-gateway-istio` made by hand, a new selector on the gateway's
  Service, a Service labelled `gateway.istio.io/managed` or
  `istio.io/ingress-use-waypoint=false`, a pod annotated
  `istio.io/reroute-virtual-interfaces`, an `Ingress` of the class
  `istio`, a Deployment named `mto-api-*`, the waypoint scaled to 0, and the
  label `gateway.istio.io/managed` removed from the waypoint's Deployment;
  `attach`, the `PeerAuthentication` rule and a paused waypoint only
  offline), the waypoint scaled to 2, an
  `api` instance, an `ALLOW` for her pods, a `DENY` and an allow-nothing
  policy for the namespace, a `VirtualService` for the mesh and an `Ingress`
  with no class accepted; exec, debug, port-forward and a token for the
  gateway refused; her own token and exec into her backend not refused; a
  platform admin's exec accepted; a rolling restart of the gateway accepted,
  its new pods start, and `orders` serves; the label keys guard.
  `check_tenant_rights`: the owner `dave`'s exec into a gateway pod is
  refused.
- Old lab steps that make a route, a team waypoint or an impostor pod in a
  tenant namespace now apply them as Template Operator (`platform_apply`),
  as objects made before the install.

## Out of scope

- Istio `Gateway` objects outside tenant namespaces: on Istio 1.30 and
  earlier, istiod adds one from any namespace to the gateway pods its
  selector matches. The policies touch only tenant namespaces;
  `test-cluster.md` gives the istiod setting that scopes them.
- A tenant's OpenShift `Route` under the base domain, and one shared list of
  refused kinds with the Service Mesh extension: G.23. That list also
  decides on the Istio kinds these policies leave to the team
  (`ServiceEntry`, `DestinationRule`, `Sidecar`, `WorkloadEntry`).
- A team's `ALLOW` that targets its own backend Service stays allowed: the
  backend lock is a `DENY` (G.4), which an `ALLOW` can't open; the lab's
  `check_backend_lock` measures it.
- Objects made before the install: the preflight (design §9) can list them
  later; `test-cluster.md` gives the command for namespace-wide `ALLOW`s.

## Done means

The roadmap Done line; `make verify` green; the golden regenerated; the
lab's `check_tenant_admission` and `check_tenant_rights` pass (64 results,
0 failed, on Istio 1.30.8), and `check_namespace_allow` shows why; `design.md` §3.1, `team-guide.md` §11 and `test-cluster.md`
§6 updated.
