# Try drop 1 on a test cluster

This guide installs drop 1 of the API gateway extension on an OpenShift test
cluster. A pilot team then asks for its gateway, publishes one API, and calls
it with a token. A script checks every step.

**Drop 1 gives a team:**

- its own gateway, `mto-api-gateway`, in one of its namespaces;
- a token check: a call without a valid token from a registered issuer is
  refused;
- an API: a route from `https://<api>.<tenant>.<baseDomain><path>` to its
  Service, open only to callers whose token holds `api.<tenant>.<api>`;
- optional passthrough Routes, so callers outside the cluster reach the
  gateway through the OpenShift router.

**Drop 2 adds:**

- the team settings on the gateway request (story G.25, charts/README.md):
  headers set from token claims (the caller's own copy is removed), a
  correlation ID, an access log and trace headers (version `1.4.0` adds
  `callerHeaders`, to turn `x-sub` and `x-roles` off, and the platform's
  default access log, `telemetry.defaultAccessLog`);
- backends outside the cluster (story G.16): an API sets `externalHost`
  instead of `service`, with TLS `SIMPLE`, `MUTUAL` or `DISABLE`;
- the rate limit (story G.5), off until the platform sets
  `rateLimit.enabled: true` and gives a Redis (`rateLimit.redis`). Then each
  caller has a counter per API and tier, and an API may turn its limit off
  with `rateLimit: "off"`. Each API's status says `rateLimit: on` or `off`,
  with the reason;
- the tenant's routes in the status (story G.3): routes on the gateway that
  no `api` request made (`notApis`), and APIs whose Service is missing or
  lacks the port (`invalid`), whose route the gateway did not accept
  (`unattached`), or whose namespace is outside the mesh (`outsideMesh`). A
  route that no `api` request made, on an API's host and path, stops that
  API, and so does an `ExternalName` Service as its backend;
- a PodMonitor per tenant gateway (story G.6), for its metrics;
- the backend lock (story G.4), on by default: a waypoint in the backend's
  namespace refuses every caller of the API's Service but the tenant's
  gateway, except on the open paths (`/metrics`, `/health` and others). The
  backend's namespace needs two labels (see "Backend namespaces" below).
  Without them, the API is not served. A team can turn the lock off with
  `backendLock: "off"`; then its backend must check the caller itself.

**Drop 3 adds:**

- admission in tenant namespaces, for platform admins too (story G.8): see
  "Who admission refuses in a tenant namespace" in "Known limits";
- versions (story G.28): the release ships the versions `1.0.0` and `1.1.0`.
  A team names its version in its gateway request (`version`) and moves to
  another one, and back, when it chooses. `1.0.0` renders as in drop 2,
  but an API whose Service carries `gateway.istio.io/managed` is no longer
  served (`lockBypass`). `1.1.0` adds the label `api-gateway.stakater.com/version` to each
  object and lists the allowed versions in the team's status. The platform
  can allow fewer versions (`versions.allowed`), and can put one tenant's
  gateway on another Istio revision (`gateway.meshRevision`). The ConfigMap
  `mto-api-gateway-versions` in the platform namespace lists each tenant's
  version;
- a check before each install, upgrade and rollback (the preflight `Job`):
  it stops the install when a gateway request names a version the install
  does not allow, and names the tenant;
- lifecycle checks (story G.7): a deleted API takes its route, its API
  rule and its lock, and changes no other object of the tenant; a deleted
  tenant takes its gateway, its child and its line in
  `mto-api-gateway-versions` (the Multi-Tenant Operator keeps its
  namespaces); a deleted gateway request takes its gateway, its child and
  its APIs' rules with it.

**Drop 4 adds** the full entry point on OpenShift (story G.18), in the new
version `1.2.0`; `1.0.0` and `1.1.0` render as in drop 3:

- shared hosts: the platform grants each tenant path prefixes on a host that
  several tenants share (`gateway.sharedHosts`). The router sends each
  prefix to its tenant's gateway through one reencrypt `Route`
  `mto-api-entry-<hash>`. An API on the shared host has its path under one
  of its tenant's prefixes there;
- internal hosts: the platform grants each tenant host names on the cluster
  router's domain (`gateway.internalDomain`, `gateway.internalHosts`), each
  with one reencrypt `Route` with no path. An API also answers on one with
  `internalHost`; with `host: "-"`, only there;
- the listener `entry` on the gateway, with no host name, and its
  certificate from OpenShift's service CA (the Secret
  `mto-api-gateway-entry-tls`);
- every refused grant listed, with the reason, in the skipped-tenants
  ConfigMap (`<tenant>.paths`, `<tenant>.internalHosts`), and a tenant below
  `1.2.0` with grants under `<tenant>.entry`;
- the admission policy `mto-api-gateway-tenant-routes`: in every namespace,
  nobody but Template Operator and a user who may update admission policy
  bindings makes a `Route` or an `Ingress` for a host the extension serves,
  or changes the spec of the extension's own `Route`s. See "Admission and `Route`s" in "Known
  limits": on OpenShift, check that it applies to `Route`s.

**Drop 5 adds** room for other teams' gateways on the same cluster (story
G.32). With `tenants.mode: list`, a tenant that is not in the list keeps its
own gateways. In its namespaces, a team, its Argo CD and a cluster admin may
still make and change their own Gateway API objects, `EnvoyFilter`s, Istio
`Gateway`s, `VirtualService`s, Istio policies and sidecar workloads. The
`Route` policy refuses only the listed tenants' gateway hosts under
`gateway.baseDomain`. So the platform can try the extension with one new
tenant while other teams keep their own gateways. These stay refused:

- in every tenant namespace, the names the extension uses: an object of the
  extension's kinds named `mto-api-*` or `api.<api>`;
- in every tenant namespace, the gateway's identity:
    - a pod or workload that runs as a service account `mto-api-*`, or that
      has a gateway-name label `mto-api-*`;
    - a token for such a service account;
    - a shell in a pod `mto-api-*`;
- in the namespaces of the tenants that are not listed, a team's own
  `Gateway` for which istiod would make these names:
    - istiod names the `Deployment`, `Service` and service account of a
      managed `Gateway` `<name>-<class>`, or as
      `gateway.istio.io/name-override` and
      `gateway.istio.io/service-account` say.
    - The classes `istio-waypoint`, `istio-east-west` and
      `istio-agentgateway` keep `<name>`.
    - An unmanaged `Gateway` gets no objects, so it passes. A `Gateway`
      is unmanaged if it has more than one address, or one address that
      is not of type `IPAddress`. A `Gateway` with no address is managed.
    - We read these names in the Istio 1.30.8 source. The lab measures
      only what admission does.
    - So a `Gateway` `mto-api` of class `istio` is refused: istiod would
      name its objects `mto-api-istio`.
- in the namespaces of the tenants that are not listed, what istiod makes
  for a team's own `Gateway` that asks for these names. It asks in its
  parameters, or it asked before the install:
    - a new `Service`, `Deployment` or `ServiceAccount` named `mto-api-*`;
    - a `Deployment` whose pods get a service account or a gateway-name
      label `mto-api-*`.

  Made before a tenant is listed, they would act as its gateway after.
  What istiod made before keeps its names;
- in the namespaces of the tenants that are not listed:
    - an Istio `Gateway` whose selector may match a listed tenant's gateway
      or waypoint pods. istiod adds it to them from any namespace. It also
      matches the labels that istiod adds to every proxy: the cluster, the
      node, and the region, zone and subzone;
    - a `VirtualService` bound to a gateway `mto-api-*`;
    - a `VirtualService` for the mesh, or a `ServiceEntry`, with a host that
      names a Service `mto-api-*`, is `*`, or is a wildcard that matches the
      Services of other namespaces. Istio matches a wildcard by suffix:
      `*.svc.cluster.local` and `*-gw.svc.cluster.local` are refused, and
      `*.<its own namespace>.svc.cluster.local` passes. It does not pass in
      a namespace named `svc`, `pod`, `cluster` or `local`;
    - but such a `VirtualService` passes if it is exported only to its own
      namespace (`exportTo` `.` or its name). It also passes if it is
      exported to no namespace (`~`), with or without other names, but not
      with `*`. istiod gives it to no sidecar or gateway of another
      namespace. A
      waypoint takes a `VirtualService` only from its own namespace or the
      Service's. We read this in the Istio 1.30.8 source. It is not measured:
      the lab checks only that admission accepts such an object;
    - a `ServiceEntry` gets no such exemption. istiod sends every
      `ServiceEntry` to ztunnel, whatever its `exportTo`. ztunnel then
      answers its hosts in the DNS of every ambient pod. Before the full
      name of a Service, it tries the name the pod asked for with the pod's
      search domain (`<name>.<pod's namespace>.svc.cluster.local`). Then it
      tries that name with the search domain taken off
      (`<service>.<namespace>`, or with `.svc`). It tries each name with its
      wildcards. Some names it does not serve itself: a pod of a headless
      Service, an `ExternalName` Service, and a pod's DNS name. For these,
      it tries all these forms before it asks the cluster DNS. It tries
      `<name>.<namespace>` of any length, and each name the pod's resolver
      asks with a search domain added. We read this in the Istio and ztunnel 1.30.8 source; it
      is not measured. So a `ServiceEntry` may not have these hosts,
      wildcard or not:
        - a host under `cluster.local`, but for its own namespace's
          Services (`.<its namespace>.svc.cluster.local`). A namespace
          named `svc`, `pod`, `cluster` or `local` gets no such exception:
          ztunnel builds names in its `.svc` domain from other names;
        - a host that ends with `.svc`, `.svc.cluster`, `.pod` or
          `.pod.cluster`;
        - a host with a dot whose last label may be a listed tenant's
          namespace: the tenant's name, or a name that starts with the
          tenant's name and `-`. Its own namespace passes;
    - a `ServiceEntry` exported by name to a namespace that may be a listed
      tenant's: the tenant's name, or a name that starts with it and `-`.
      istiod puts it in one list with that namespace's own `ServiceEntry`
      objects, oldest first. The oldest one takes the host in the proxies
      there. So an older one may take an API's external host from the
      tenant gateway. We read this in the Istio 1.30.8 source; it is not
      measured. Export to your own namespaces, or to all (`*`). With `*`
      or `~` in `exportTo`, istiod ignores the names, so such an entry
      passes;
    - a Gateway API route whose parent is a Service `mto-api-*`. istiod makes
      a `VirtualService` for the mesh from it;
    - an Istio `Gateway`, `VirtualService` or `ServiceEntry` that gets an
      annotation `internal.istio.io/*`. istiod sets these annotations only on
      what it makes in memory. With `internal.istio.io/gateway-service` and
      `internal.istio.io/parent-namespace`, an Istio `Gateway` skips its
      selector and joins the pods of that Service in that namespace;
    - the rules compare hosts in lower case. Istio keeps a host's case, and
      istiod matches `VirtualService` hosts in lower case;
- in the listed tenants' namespaces, the tenant policies refuse every Istio
  `Gateway`. They refuse a `VirtualService` by its gateways and hosts, not
  by its annotations. They do not check a `ServiceEntry` (Known limits,
  below);
- in every namespace, a `Route` or an `Ingress` for a host in
  `gateway.sharedHosts`, `gateway.internalHosts` or
  `gateway.extraHostnames`, and a wildcard `Route` with no host. Grant no
  host that other teams' gateways still use.

The price: the backend lock of a listed tenant does not stop the other
tenants' pods with a sidecar, or their own ingress gateways with a
`VirtualService` to the listed tenant's Services. A pod outside the mesh,
and a call to a pod's IP address, pass the lock anyway (The backend lock,
below). Before you add a tenant to the list, run
`hack/test-cluster/tenant-precheck.sh` (A tenant added to `tenants.list`,
below). With `tenants.mode: all`, two fixes apply. A policy that selects
pods only by the labels istiod adds to every proxy is refused (Labels on
every pod, below). A team's `VirtualService` hosts are compared in lower
case.

**Drop 6 adds** automatic internal hosts on OpenShift (story G.35, in
progress), in the new version `1.3.0`; `1.0.0` to `1.2.0` render as in drop
5, and `1.3.0` renders as `1.2.0` while the value is off:

- with `gateway.automaticInternalHosts: true` (it needs
  `gateway.internalDomain`), each API of a tenant on `1.3.0` gets the
  internal host `<api>-<namespace>.<gateway.internalDomain>`, with one
  reencrypt `Route` `mto-api-entry-<hash>` and no grant. With `host: "-"`,
  the API answers only there;
- the API's status gives `url`, `internalUrl` and `automaticUrl`;
- a refused automatic host (a label over 63 characters, a granted internal
  host, a shared host, an extra host name, or a host an older API has) is
  listed under `<tenant>.internalHosts`, with the names, and in the API's
  status as `internalHostNote`, with no other tenant's names; a tenant below
  `1.3.0` with an API gets a line under `<tenant>.automaticInternalHosts`;
- the parent keeps the host of every API, refused ones too, in the
  `ConfigMap` `mto-api-gateway-auto-hosts`, and the admission policy of the
  same name reads it: in every namespace, nobody else makes a `Route` or an
  `Ingress` for such a host, with or without a path;
- the install fails when `gateway.internalDomain` is `gateway.baseDomain`
  or under it;
- the smoke test fails when the router did not admit an entry `Route`, and
  names its host and the router's reason (`HostAlreadyClaimed`); and when
  another `Route`, in any namespace, has an entry `Route`'s host on a path
  that the entry `Route` covers, and names it, with its namespace and path;
  and when a `Route` that the extension did not make holds a host of
  `mto-api-gateway-auto-hosts`, and names it, with the API that has the
  host.

**Not in drop 1:** the rate limit, backends outside the cluster, the tenant's
routes in the status and the backend lock (all in drop 2). In drop 1 an API
request accepts `backendLock`, but it has no effect; the API's status
ConfigMap says so.

Important when a team moves an API from its own gateway:

- **Caller headers and the default access log.** Today a per-API gateway
  sets `x-sub` and `x-roles` only when its chart forwards them, and logs to a
  common provider when its values set nothing. A team that moves such an API
  sets `callerHeaders: "off"` where today's chart did not forward them (version
  `1.4.0`). The platform sets `telemetry.defaultAccessLog` to the common
  provider.
- **Team claim headers.** In drop 1 the gateway sets only `x-sub` and
  `x-roles` from the token. A backend that trusts a header of its own gets the
  caller's value. Keep real callers of that backend off drop 1. In drop 2 the
  team sets that header with `claimHeaders`, and the gateway removes the
  caller's copy.
- **Metrics** of the gateway pods (a PodMonitor) come in drop 2.

## 1. Check the cluster

Run these as a cluster admin. Each must give the result in the comment.

```sh
# OpenShift 4.17 or later, for the admission policies
oc version

# Service Mesh 3 in ambient mode, with the istio GatewayClass, and (drop 2)
# the istio-waypoint GatewayClass for the backend lock
oc get gatewayclass istio istio-waypoint
oc get istio -A        # note the namespace: it is istio.rootNamespace

# Template Operator v2, with locked and required parameters: each command
# must print a line
oc explain templates.spec.parameters --api-version=templates.v2.stakater.com/v2alpha1 | grep disableOverride
oc explain templates.spec.parameters --api-version=templates.v2.stakater.com/v2alpha1 | grep required

# The Multi-Tenant Operator labels each tenant namespace
oc get ns -L stakater.com/tenant

# Drop 2: each backend namespace of an API is in the ambient mesh and uses
# the waypoint (see "Backend namespaces")
oc get ns -L istio.io/dataplane-mode,istio.io/use-waypoint

# Drop 3: the preflight's default image comes from the internal registry,
# which must run (Managed), with the cli image stream tag
oc get configs.imageregistry.operator.openshift.io cluster -o jsonpath='{.spec.managementState}{"\n"}'
oc get istag cli:latest -n openshift

# Drop 4, with gateway.sharedHosts shared by several tenants: the
# IngressController of the router that serves the host (here the default
# one) prints InterNamespaceAllowed
oc get ingresscontroller -n openshift-ingress-operator default -o jsonpath='{.spec.routeAdmission.namespaceOwnership}{"\n"}'
```

Also check:

- **Mesh scope.** When the `Istio` resource sets `discoverySelectors`, the
  pilot tenant's namespaces must match them. Otherwise istiod ignores the
  gateway.
- **Backend namespaces (drop 2).** The backend lock needs each backend
  namespace in the ambient mesh, with the waypoint label. The extension
  doesn't label namespaces: the platform adds the labels in the `Tenant`,
  for example:

  ```yaml
  spec:
    namespaces:
      metadata:
        specific:
          - namespaces: [<backend namespace>]
            labels:
              istio.io/dataplane-mode: ambient
              istio.io/use-waypoint: mto-api-gateway-waypoint
  ```

  The waypoint label puts every Service of the namespace behind the
  waypoint, not only the APIs' backends. A namespace that already uses a
  waypoint of its own keeps it: name it in the platform value
  `backendLock.existingWaypoints` (`<namespace>: <waypoint>`), and the
  extension makes no waypoint there. Without the labels, the API is not
  served, and the tenant's status lists it under `outsideMesh` with the
  reason. To try an API before the labels are there, the team sets
  `backendLock: "off"` on its `api` request.
- **Quota.** The gateway runs 2 or 3 pods in the tenant's namespace. The
  tenant's quota must allow them. With the backend lock, each backend
  namespace also runs a waypoint: 3 to 5 pods by default, 2 in
  [values.example.yaml](../hack/test-cluster/values.example.yaml)
  (`backendLock.waypoint`).
- **Keys.** istiod reads each issuer's keys from
  `<issuer url>/.well-known/openid-configuration`. When istiod can't reach
  that host, set `jwksUri` to a host it can reach. When Keycloak's
  certificate comes from a private CA, istiod must trust that CA; otherwise
  every call gets 401.
- **Certificates.** With `gateway.tls.certManager.issuerRef.name` set,
  cert-manager must be installed. Without it, make the Secret
  `mto-api-gateway-tls` in the gateway's namespace yourself.
- **Extra host names.** Give a tenant an extra host name
  (`gateway.extraHostnames`) only when the tenant alone uses that host. A
  host that other teams share, such as a front door that sends each path to
  another team, is a shared host (`gateway.sharedHosts`, drop 4, version
  `1.2.0`).
- **Team rights.** Tenant owners and editors must be able to create
  `TemplateInstance`s in their own namespaces. When the platform does not
  grant this, `teamAccess.templateInstances: true` lets the chart grant it.
  This right then applies in every project, and to every Template that
  allows the namespace, not only this extension's.

## 2. Install the chart

1. Copy [values.example.yaml](../hack/test-cluster/values.example.yaml) to a
   folder **outside** this repository, and fill in every `<...>`.
1. Install:

   ```sh
   helm upgrade --install mto-api-gateway charts/mto-extension-api-gateway-bootstrap \
     -n mto-api-gateways --create-namespace -f <your values file> --wait
   ```

1. Check that the parent is Ready:

   ```sh
   oc get templateinstances.templates.v2.stakater.com mto-extension-api-gateway-parent -n mto-api-gateways
   oc get templates.templates.v2.stakater.com -n mto-api-gateways   # api-gateway, api, api-gateway-policy-v1-0-0 to -v1-4-0 (one for each version)
   ```

When a value is wrong, `helm` stops with a message that names it.

Before each install, upgrade and rollback, the chart runs the preflight `Job`
`mto-api-gateway-preflight` in the release namespace (an Argo CD `PreSync`
hook). When it fails, the install stops and nothing changes. Read why:

```sh
oc logs job/mto-api-gateway-preflight -n mto-api-gateways
```

The check reads every gateway request, also a tenant's second request that
has no gateway. Move that one to an allowed version too, or delete it.

The `Job` uses the cluster's `cli` image from the internal registry
(`preflight.image`). A cluster without it needs another image with `sh` and
`kubectl`.

**Upgrade from drop 5.** All tenants stay on their version, and nothing
changes while `gateway.automaticInternalHosts` is off. To try automatic
internal hosts, set it to `true`, with `gateway.internalDomain`, and the team
sets `version: "1.3.0"` in its gateway request. Look first for `Route`s that
already use a host of the form `<api>-<namespace>.<internalDomain>`, for
example an old per-API gateway's: the router keeps the older `Route` for a
host. Setting the version back to `1.2.0` removes the automatic hosts and
their `Route`s.

**Upgrade from drop 3.** All tenants stay on their version. Their gateways,
routes and policies do not change; on `1.1.0`, the request's status also
lists `1.2.0` in `versionsAllowed` (with the default `versions.allowed`). To try the shared and internal hosts, the platform grants them,
and the team sets `version: "1.2.0"` in its gateway request. Setting it back
to `1.1.0` removes the `entry` listener and the `Route`s, and refuses the
APIs that use these hosts.

**Upgrade from drop 2.** All tenants stay on their version, `1.0.0`; their
objects do not change, but an API whose Service carries
`gateway.istio.io/managed` is no longer served (`lockBypass`). To try `1.1.0`, set `version: "1.1.0"` in one gateway
request, and set it back to `1.0.0` to move back. Each move changes the
objects in place, with no restart of the gateway.

**Upgrade from drop 1.** The chart's version stays `1.0.0`, so the upgrade
changes the tenants' gateway policy in place. The backend lock is on by
default in drop 2. An API whose backend namespace is not in the ambient mesh
or does not name the waypoint stops serving at once, with the reason in the
tenant's status (`outsideMesh`). Before the upgrade, label the backend
namespaces in the Tenant (see "Backend namespaces"), or ask the teams to set
`backendLock: "off"` on those APIs for the time being.

Check that a tenant editor may now create a request:

```sh
oc auth can-i create templateinstances.templates.v2.stakater.com -n <a tenant namespace> --as <a tenant editor>   # yes
```

On OpenShift, `template` and `templateinstance` also name OpenShift's own
kinds. Always write the full names, as above.

## 3. The pilot team asks for its gateway and one API

The team fills in [requests.example.yaml](../hack/test-cluster/requests.example.yaml)
and applies it with its own login. Then it reads the result:

```sh
oc get configmap mto-api-gateway-status.api-gateway -n <gateway namespace> -o yaml
oc get configmap api.<api name> -n <backend namespace> -o yaml
```

`status: ok` gives the URL. `status: refused` gives the reason.

The API's own `status: ok` says only that its request is valid. The
tenant's policy can still hold the API back: for example, a route that is not
an API on its host, or a backend lock that can't work. The tenant's status is
the final answer. An API serves only when it is in the `apis` key there:

```sh
oc get configmap mto-api-gateway-apis -n <gateway namespace> -o yaml
```

The cluster refuses a request at once when it sets a parameter its Template
does not offer, sets a parameter to empty text, or reads one with
`valueFrom`. The API's name is a DNS label of at most 46 characters. Only
Template Operator may remove its finalizer from a request: to remove a
request, delete it.

## 4. Get a token

The gateway accepts a token when:

- its `iss` is the `url` of a registered issuer, and its signature is valid;
- its `aud` holds one of that issuer's `audiences`;
- it has `azp` (Keycloak sets it to the client ID);
- the claim named in `auth.claims.allowedApis` is a list that holds
  `api.<tenant>.<api>`. A value `api.<tenant>.<api>.<anything>` also works.
  An old role name works too, when `migration.legacyRoles` maps it.

In Keycloak, add to the test client:

- an **Audience** mapper, for `aud`;
- a mapper that puts the API values in the roles claim, as a list. For
  example, a client role `api.<tenant>.<api>` and a **User Client Role**
  mapper with *Multivalued* on and the claim name of
  `auth.claims.allowedApis`;
- the client role, assigned to the client's service account (the client's
  **Service account roles** tab). The client credentials grant gives the
  roles of that account.

Then get a token with the client credentials grant:

```sh
read -rs CLIENT_SECRET && export CLIENT_SECRET     # type the secret; no echo, not in the history
printf '%s' "$CLIENT_SECRET" | curl -s https://<keycloak host>/realms/<realm>/protocol/openid-connect/token \
  -d grant_type=client_credentials -d client_id=<client> --data-urlencode client_secret@-
```

## 5. Run the smoke test

[smoke-test.sh](../hack/test-cluster/smoke-test.sh) checks the objects, then
calls the API. On OpenShift, it also checks that the router admitted each
entry `Route` (`mto-api-entry-*`) in the gateway's namespace; for one that it
did not admit, it names the host and the router's reason. It also lists the
`Route`s of all namespaces and names each other `Route` that has an entry
`Route`'s host on a path that the entry `Route` covers (any path of an
internal host; the prefix, or a path under it, of a shared host), with its
namespace and path: the router can admit such a `Route` beside the entry
`Route`, in the same namespace or when namespaces may share a host
(`InterNamespaceAllowed`), and then sends those calls past the gateway. Run
it as a cluster admin:

```sh
GW_NS=<gateway namespace> API_NS=<backend namespace> API_NAME=<api name> \
TOKEN_URL=https://<keycloak host>/realms/<realm>/protocol/openid-connect/token \
CLIENT_ID=<client> \
  hack/test-cluster/smoke-test.sh
```

The script reads `CLIENT_SECRET` from the shell (step 4).
`ROOT_NS=<namespace>` names the Istio root namespace when it is not
`istio-system` (the value of `istio.rootNamespace`).

By default it calls the gateway through `oc port-forward`, on a random local
port (`PF_PORT` sets it). Add `VIA=route` to call it through the router.
Optional values; without one, the script gives a `WARN`:

- `OTHER_TOKEN=<token>`: a valid token without the API's value. The script
  checks that it gets 403.
- `TEAM_USER=<a tenant editor>`: the script checks that this user can't
  remove Template Operator's finalizer from the gateway request.
- `ECHO=1`, when the backend returns the request's headers in its body (for
  example httpbin's `/headers` or `/anything`): the script checks that a
  caller's own claim headers never reach the backend.
- `RL_BURST=<number>`, with the rate limit on: the script makes that many
  calls, one after the other. At least one must get 429, and none a 5xx.
- `LOCK_FROM=<namespace>`, a namespace in the ambient mesh, not the
  gateway's: the script starts a short pod there that calls the backend's
  Service directly. With the lock on, it must get 403. The pod's image needs
  `curl` (`CURL_IMAGE`, default the approved `ubi9/ubi-minimal` from
  `registry.access.redhat.com`, by digest: [test-images.md](test-images.md)).

Set `CALL_PATH` to a path the backend serves: a 404 with a valid token gives
a `WARN`. For an API with `operations`, set `CALL_METHOD` and `CALL_PATH` to
one of them.

| Call | Result |
|---|---|
| No token | 403 |
| A broken token | 401 |
| A token in the query string only | 403 |
| A valid token without `api.<tenant>.<api>` | 403 |
| A valid token with it | the backend's answer |
| A pod in the mesh calls the backend's Service directly (`LOCK_FROM`) | 403 |

Each line of the output is `PASS`, `WARN` or `FAIL`, with the reason. Send
the output to the team that builds the extension.

## 6. Known limits

- **Encoded slashes.** The mesh keeps `%2F` in a path as it is. A call to
  `/orders%2Fx` matches no API path `/orders/...`, so it is refused. A
  backend that decodes `%2F` itself must not trust the path for access.
- **Tested Istio.** The checks ran on Istio 1.30.8 in a kind cluster. Istio
  1.27 was not run.
- **Who admission refuses in a tenant namespace.** In tenant namespaces,
  admission refuses anyone who tries to change or act as the gateway (story
  G.8), platform admins and a platform's GitOps too. With `tenants.mode:
  list`, the namespaces of the other tenants keep fewer of these checks
  (Drop 5 adds, above). Only Template Operator
  and the mesh's control plane change the gateway's objects; only a user who
  may change admission bindings opens a shell in a gateway pod; only a
  node's kubelet gets a token for the gateway. It refuses a `Gateway` (Gateway API
  or Istio), a route or a `ListenerSet`, an `EnvoyFilter`, `WasmPlugin` or
  `TrafficExtension`; a `VirtualService` bound to a gateway (the mesh, and
  the gateways in `admission.virtualServiceGateways`, are fine), or that
  names a Service `mto-api-*` by name or by a wildcard host; an
  `Ingress` of the mesh's class (`admission.ingressClasses`); an
  `AuthorizationPolicy` (other than `DENY`, `AUDIT` or an `ALLOW` with no
  rules), `RequestAuthentication`, `Telemetry` or `ProxyConfig` that may
  apply to a gateway pod or targets a Service `mto-api-*`; a pod or workload that runs as a service account
  named `mto-api-*`; a pod labelled `istio.io/dataplane-mode=none` or
  `sidecar.istio.io/inject=true` (label or annotation), a new
  `istio.io/rev` label on a pod (the injector adds a sidecar), or annotated
  `ambient.istio.io/bypass-inbound-capture`,
  `istio.io/reroute-virtual-interfaces` or `sidecar.istio.io/status`;
  the waypoint labels (`gateway.istio.io/managed` too, and
  `istio.io/ingress-use-waypoint` other than `true`), or a gateway's
  name label (`gateway.networking.k8s.io/gateway-name`,
  `istio.io/gateway-name`), on a pod or Service (with `tenants.mode: list`,
  a tenant not listed may use these for its own gateways and waypoints, but
  a gateway's name label stays refused with a value `mto-api-*`); a Service
  named `mto-api-*` made by hand, or a change of its spec; a Deployment
  named `mto-api-*` made by hand; the label `gateway.istio.io/managed`
  removed from such a Service or Deployment; the waypoint scaled to 0 or
  paused; a shell,
  port-forward or debug container in a gateway pod; a token for the
  gateway's service account; from drop 4, a `Route` or an `Ingress` for a
  host the extension serves (see "Admission and `Route`s"). In a tenant
  with STRICT mTLS, a
  `PeerAuthentication` for workloads that is not `STRICT` on every port is
  refused too. If the platform's GitOps puts a namespace-wide Istio policy
  or `ProxyConfig` in tenant namespaces, it must select the team's pods
  instead, or come through a Template. Measured on the kind lab
  (`check_namespace_allow`): an `ALLOW` for a whole namespace also applies
  to the gateway in it, and lets a token for another API through. So in
  every tenant namespace, a team's `ALLOW` must select its own pods or
  target its own Service. An object made before the chart was installed
  stays. Before you install, look for `ALLOW` policies with rules that may
  apply to a gateway (no selector and no target, an empty selector, or a
  `Gateway` target):
  `oc get authorizationpolicy -A -o json | jq -r '.items[] | select((.spec.action // "ALLOW") == "ALLOW" and ((.spec.rules // []) | length) > 0 and (([.spec.targetRef // empty] + (.spec.targetRefs // [])) as $t | (($t | length) == 0 and ((.spec.selector.matchLabels // {}) | length) == 0) or ($t | any(.kind == "Gateway")))) | .metadata.namespace + "/" + .metadata.name'`.
  Look only at the tenant namespaces in the output. Also look at a policy
  whose selector uses only labels that a gateway pod has.
  A platform admin who may change the cluster's admission policy bindings
  may still open a shell in a gateway pod, for example for `istioctl
  proxy-config`. A tool that port-forwards into a gateway pod with its own
  service account, such as Kiali's Envoy view, is refused unless that
  account may change those bindings.
- **Sidecars in tenant namespaces.** A pod with a sidecar leaves ambient
  capture, and so the backend lock. Admission refuses the sidecar labels
  (`sidecar.istio.io/inject=true`, a new `istio.io/rev`) and annotations
  on a team's pods. A tenant namespace that the platform
  labels for sidecar injection (`istio-injection=enabled`) still gets
  sidecars on the pods that controllers make, and a team's bare pod there
  is refused. Keep sidecar injection off in tenant namespaces.
- **A tenant added to STRICT mTLS later.** Admission checks a team's
  `PeerAuthentication` only in a tenant that is already in
  `backendLock.strictMtlsTenants`. Istio uses the oldest one for a pod, so
  an older, weaker one keeps the backend open after the tenant is added.
  Before you add a tenant, list such policies in its namespaces:
  `oc get peerauthentication -A -o json | jq -r '.items[] | select(.spec.selector and ((.spec.mtls.mode // "") != "STRICT" or ((.spec.portLevelMtls // {}) | any(.mode != "STRICT")))) | .metadata.namespace + "/" + .metadata.name'`.
- **A tenant added to `tenants.list`.** Admission checks only new
  requests. When the platform adds a tenant to the list, what the tenant
  made before stays, as at an install (above): its own gateways, routes,
  filters, policies and sidecars, and `Route`s for its gateway hosts. Some
  of these act on its tenant gateway once it runs, or send calls past it.
  So before you add a tenant, run, as a cluster admin, with `jq` installed:

  ```sh
  TENANT=<tenant> BASE_DOMAIN=<gateway.baseDomain> hack/test-cluster/tenant-precheck.sh
  ```

  The script only reads. It prints each object it finds and why. It exits
  with 1 if it found one. It exits with 2 if it could not read everything,
  or if no namespace has the tenant's label (it says what). Then its list
  is not complete.

  In the tenant's namespaces, it looks for:

    - its Gateway API objects, `EnvoyFilter`s, Istio `Gateway`s,
      `WasmPlugin`s and `TrafficExtension`s;
    - its `VirtualService`s bound to a gateway, and its `Ingress`es of an
      Istio class;
    - its policies that may apply to the gateway pods;
    - its pods and the pod templates of its workloads (`Deployment`s,
      `CronJob`s and the like) with a sidecar, outside the ambient mesh, with
      waypoint labels, or with the gateway's service account or gateway-name
      label;
    - its `Service`s with waypoint or gateway labels;
    - a `ServiceAccount`, `Secret`, `Service` or `Deployment` named
      `mto-api-*`, and a token for the gateway's service account;
    - the objects with a name reserved for the extension: `mto-api-*` of its
      kinds, and `api.<api>` of the kinds it names so. An example is a
      `ConfigMap` `mto-api-gateway-infra`, which the gateway would use.

  In every namespace, it looks for:

    - the `Route`s and `Ingress`es for the tenant's gateway hosts;
    - the Istio `Gateway`s whose selector may match its gateway pods;
    - the Istio `Gateway`s, `VirtualService`s and `ServiceEntry`s with an
      annotation `internal.istio.io/*`;
    - the `VirtualService`s bound to a gateway `mto-api-*`;
    - the `VirtualService`s for the mesh with a host that may match its
      gateway's Service. It skips such an object outside the tenant's
      namespaces if it is exported only to its own namespace, or to none
      (`~`). In the tenant's namespaces, it lists such an object anyway: the
      pods that call the gateway are there;
    - the `ServiceEntry`s with such a host, whatever their `exportTo`;
    - the `ServiceEntry`s with a host under `cluster.local`, but for their
      own namespace's Services (not in a namespace `svc`, `pod`, `cluster`
      or `local`), or a host that ends with `.svc`, `.svc.cluster`, `.pod`
      or `.pod.cluster`;
    - the `ServiceEntry`s with a host with a dot whose last label is one of
      the tenant's namespaces. It also lists a last label that may be one
      later: the tenant's name, or a name that starts with it and `-`;
    - the `ServiceEntry`s outside the tenant's namespaces with a host that
      admission can't tell from an external one: `<pod>.<service>` or
      `*.<service>` for one of the tenant's headless Services, also with
      `.svc.cluster.local`, and `<service>` for one of its `ExternalName`
      Services;
    - the `ServiceEntry`s outside the tenant's namespaces exported by name
      to one of its namespaces, or to a name that may be one later;
    - the `ServiceEntry`s with an address that is, or may hold, the IP
      address of a `Service` or a pod. An IPv4 prefix counts if it holds the
      address. Any IPv6 prefix counts. It compares an IPv6 address as
      written, in lower case;
    - the Gateway API routes whose parent is a Service `mto-api-*`;
    - the `WorkloadEntry`s whose address is the IP address of a pod.

  Set `TENANT_LABEL`, `INGRESS_CLASSES`, `CLUSTER_DOMAIN`, `EXTRA_KEYS` and
  `VS_GATEWAYS` when the chart's values differ from the defaults.

  Until the `helm upgrade` that lists the tenant, its team can still make
  such objects, and they stay. So do these steps in this order:

    1. Run the script. Delete or change what it lists.
    1. Make sure that the tenant has no gateway request. Delete one that
       it made before: it would get its gateway as soon as the tenant is
       listed.
    1. Add the tenant to `tenants.list`, and run `helm upgrade`. Admission
       now refuses such new objects.
    1. Run the script again. Now its list is final. Delete or change what
       it lists, until it exits with 0.
    1. Then the team asks for its gateway. When the gateway runs, the
       script also lists the gateway's own objects (`mto-api-gateway-istio`),
       so a later run can't exit with 0.

  Also:

    - The script trusts the extension's label on a `Gateway`, an `HTTPRoute`,
      an Istio `Gateway` and an `EnvoyFilter`. After the install, admission
      lets only Template Operator make one with this label, or add it. One
      made with the label before the chart was installed is not listed.
    - A `Secret` `mto-api-gateway-tls` that cert-manager left from an earlier
      gateway of the tenant may stay. cert-manager uses it again.
    - If the tenant is in `backendLock.strictMtlsTenants`, run the
      `PeerAuthentication` command above too.
    - Checked on the kind lab (`chart-test --only scope`): the script lists
      what `team-z` made, and nothing of its backend.

  Once a tenant is listed, its own gateways, routes and filters can no
  longer be made or changed, only deleted. So list a tenant that still runs
  its own gateways only when it moves (docs/migration.md).
- **A namespace moved between tenants.** When the platform changes the
  `Tenant` objects, Multi-Tenant Operator can move a namespace from one
  tenant to another. Admission checks only new requests, so what the
  namespace holds stays. That can be a team's policies and routes, the
  extension's requests, or the gateway's TLS keys. After a move, these can
  act on a tenant's gateway, or another team can read them. So the
  extension does not support a move into or out of a tenant that the chart
  serves: a listed tenant, or any tenant with `tenants.mode: all`. Instead:
    1. Make a new namespace in the other tenant.
    1. Deploy the workloads there.
    1. Delete the old namespace.

  A namespace with no tenant is the same. Do not give it the label of a
  tenant that the chart serves. Do not take that label off a namespace.
  Not tested on the lab.
- **A tenant removed from `tenants.list`.** Admission stops checking the
  tenant's namespaces at the `helm upgrade`, but Template Operator removes
  the tenant's gateway and policies only when it renders next. In between,
  the gateway runs with less admission. So first delete the tenant's gateway
  request, wait until its gateway is gone (this prints nothing:
  `oc get gateways.gateway.networking.k8s.io -A -l stakater.com/tenant=<tenant>,api-gateway.stakater.com/managed=true`),
  then remove the tenant from the list. Not tested on the lab.
- **What a tenant user can still do to its own gateway.** A tenant user
  with rights on Deployments can scale or pause its gateway's Deployment
  (not the waypoint's). A user who makes a `ServiceAccount`,
  `HorizontalPodAutoscaler` or `PodDisruptionBudget` named `mto-api-*`
  before istiod does, or removes the label `gateway.istio.io/managed` from
  one istiod made, keeps istiod from keeping it. istiod takes over no
  object it did not make, unless the object has that label. This stops
  only its own tenant's APIs, or changes how its gateway scales.
- **Edits of the rendered objects.** The tenant policies refuse a change
  to the rendered `Gateway`, `HTTPRoute` and `EnvoyFilter`, to the spec of
  the gateway's `Service`, and to a policy that reaches the gateway pods.
  An edit of another rendered object is stopped by Template Operator's
  strict sync alone, for example of the ConfigMaps `mto-api-gateway-infra`
  and `mto-api-gateway-waypoint-infra`, whose patches istiod applies to the
  gateway's and the waypoint's Deployments. Keep Template Operator's
  admission webhook in place.
- **Istio `Gateway` objects outside tenant namespaces.** On Istio 1.30
  and earlier, istiod adds an Istio `Gateway` from any namespace to every
  gateway pod its selector matches. Measured on the kind lab
  (`chart-test --only scope`): an Istio `Gateway` in a namespace of no
  tenant that selects `gateway.networking.k8s.io/gateway-name:
  mto-api-gateway` added a listener to `team-y`'s gateway pod. Admission
  refuses such an Istio `Gateway` in every tenant namespace (with
  `tenants.mode: list`, in the namespaces of the tenants not listed too),
  but not in a namespace of no tenant. So a user who may write an Istio
  `Gateway` there could reach a tenant's gateway. So could an Istio
  `Gateway` there with istiod's own annotations
  `internal.istio.io/gateway-service` and
  `internal.istio.io/parent-namespace`: istiod then skips its selector and
  adds it to the pods of that Service in that namespace. Istio's validating
  webhook refuses `internal.istio.io/parent-namespace` where it checks the
  object (on a default install, every object). Not measured. Set
  `PILOT_SCOPE_GATEWAY_TO_NAMESPACE=true` on istiod when every Istio
  `Gateway` of the platform is in the namespace of the pods it selects,
  or limit who may write Istio `Gateway` objects outside tenant namespaces.
  With `tenants.mode: list`, a tenant that is not listed may also bind its
  `VirtualService`s to such a gateway (with `tenants.mode: all`, only to
  the gateways in `admission.virtualServiceGateways`).
- **A wildcard over another namespace of the same tenant
  (`tenants.mode: list`).** Admission does not know which namespaces belong
  to one tenant. So in a tenant that is not listed, a `VirtualService` for
  the mesh or a `ServiceEntry` with the host
  `*.<another namespace>.svc.cluster.local` is refused, also when that
  namespace is the team's own. In a `VirtualService`, name the Services
  one by one. A `ServiceEntry` may not name a host under another
  namespace's `.svc.cluster.local` domain at all. Make it in that
  namespace.
- **Short `ServiceEntry` hosts and namespace names (`tenants.mode:
  list`).** Admission does not know the namespaces of a listed tenant. It
  refuses a `ServiceEntry` host with a dot whose last label is the
  tenant's name or starts with it and `-`. Five cases follow:
    - A listed tenant's namespace with another name (for example, made
      without the tenant prefix) is not protected. Such a host may then
      take the calls of ambient pods to that namespace's Services. Not
      measured. `hack/test-cluster/tenant-precheck.sh` lists such a
      `ServiceEntry`, as it reads the tenant's real namespaces. The same
      is true for a `ServiceEntry` exported by name to such a namespace,
      for example a gateway namespace without the prefix. The precheck
      runs only before the tenant is listed, so check such namespaces
      again before you add an API with an external host.
    - A tenant named as a top-level domain (for example `dev`) makes
      admission refuse every external host under that domain, such as
      `web.dev`, for the other tenants.
    - Admission can't tell some names from an external host. ztunnel tries
      `<pod>.<service>` (or `*.<service>`) when a pod calls a pod of a
      headless Service in its own namespace by that short name. It also
      tries it for the full name
      (`<pod>.<service>.<namespace>.svc.cluster.local`), the usual form for
      a `StatefulSet`: ztunnel takes the pod's own search domain off the
      name. It tries `<service>` when a pod calls an `ExternalName` Service
      in its own namespace, by the short or the full name. Another
      tenant's `ServiceEntry` with such a host may take these calls. Not
      measured. `hack/test-cluster/tenant-precheck.sh` lists such a
      `ServiceEntry` for the tenant's headless and `ExternalName` Services,
      as they are when it runs.
    - A namespace of another tenant named as one of the listed tenant's
      headless Services (for example `kafka-headless`) may have a
      `ServiceEntry` over its own Services
      (`*.kafka-headless.svc.cluster.local`). ztunnel tries that name when
      a pod calls `<pod>.kafka-headless`, by the short or the full name. The
      precheck script lists such a
      `ServiceEntry`.
    - Take a tenant whose name starts with a listed tenant's name and `-`,
      for example `team-a-ext`. It can't use a short host or a named export
      for its own other namespaces, such as `team-a-ext-prod`. Admission
      can't tell them from a namespace of `team-a`. Make such a `ServiceEntry` in
      that namespace. For a named export, you can also export it to `*`.
- **`ServiceEntry` objects of the listed tenants.** Admission does not
  check a `ServiceEntry` in a listed tenant's namespace, or with
  `tenants.mode: all` (as before drop 5). One with the host of a gateway's
  Service, or a host under the `.svc.cluster.local` domain of another
  namespace, may send calls elsewhere. So may one with a short name of
  another namespace's Service (`<service>.<namespace>`). Sidecar pods
  follow it, and ambient pods do too, through ztunnel's DNS. Not measured.
  One exported by name to another tenant's gateway namespace may also take
  an API's external host, if it is older than the gateway's own (G.23). `hack/test-cluster/tenant-precheck.sh` lists such
  `ServiceEntry` objects in every namespace, whatever their `exportTo`. It
  lists the same hosts as for a tenant that is not listed (A tenant added
  to `tenants.list`).
- **A `ServiceEntry` with a wildcard over an external domain.** Admission
  lets another tenant's `ServiceEntry` for `*.com`, or for any external
  domain, pass. ztunnel answers it for every ambient pod. So it may take a
  listed tenant's calls to hosts under that domain. It may also take calls
  to a cluster name typed in full. The pod's resolver first asks the name
  with each search domain added. The last search domains come from the
  node, for example a cloud provider's internal domain. Not measured.
  Admission can't tell such a domain from a partner's.
- **A `ServiceEntry` with the IP address of a `Service` or a pod.** ztunnel
  keeps, for each IP address, one service per namespace. For a pod of
  another namespace, it may pick the `ServiceEntry` and send the call to
  its endpoints (read in the ztunnel 1.30.8 source; not measured). So a
  `ServiceEntry` with the cluster IP of a gateway's `Service`, or of a
  backend's, may take the calls of ambient pods to that IP. Admission
  does not check it in any mode: it can't know cluster IPs or pod IPs.
  `hack/test-cluster/tenant-precheck.sh` lists a `ServiceEntry` whose
  address is, or may hold, such an IP.
- **A `VirtualService` for the mesh with the full name of a backend's
  `Service`.** In a tenant that is not listed, a `VirtualService` for the
  mesh with the host `orders.<listed tenant's namespace>.svc.cluster.local`
  passes. One with the short name `orders.<listed tenant's namespace>`
  passes too. Sidecar pods that call that `Service` follow it. Ambient
  pods do not: ztunnel does not take `VirtualService`s, and a waypoint
  takes one only from its own namespace or the `Service`'s. Admission
  refuses sidecars in a listed tenant's namespaces. So such a
  `VirtualService` changes only the calls of other tenants' own sidecar
  pods, and admission lets it pass. Not measured.
- **A `WorkloadEntry` with the IP address of a gateway pod.** istiod takes
  the Services of a pod from a `WorkloadEntry` with the pod's IP address,
  in any namespace (read in the Istio 1.30.8 source; not measured). The
  tenant's `Gateway` then no longer applies to its gateway pod, and the
  API stops. With `tenants.mode: list`, a team that is not listed may also
  make its own `Gateway` apply to that pod. The pod's token check, rules
  and certificate stay, so calls with a valid token are still checked.
  Admission does not check `WorkloadEntry` objects in any mode (story
  G.23), and it can't know pod IP addresses. `tenant-precheck.sh` lists a
  `WorkloadEntry` whose address is the IP of a pod. Grant tenants no right
  on `workloadentries` and `workloadgroups` unless they run virtual
  machines in the mesh.
- **A `ServiceEntry` or a `VirtualService` for the mesh with an API's
  host.** Admission does not refuse, in any mode, a `ServiceEntry` or a
  `VirtualService` for the mesh with a host the gateway serves (for example
  `orders.team-y.apis.example.com`). Sidecar pods that call the API by that
  host then go elsewhere. With a `ServiceEntry`, ambient pods do too:
  ztunnel answers its hosts in every ambient pod's DNS. They do not reach
  the API. A caller that checks the server's certificate sends its token
  to no other server. Not measured.
- **Kubernetes `Ingress` and the mesh.** istiod serves an `Ingress` of its
  class (`istio` by default) on the platform's Istio ingress, and calls
  from there skip the backend lock. Admission refuses a team's `Ingress`
  whose class is in `admission.ingressClasses` (with `tenants.mode: list`,
  only in the listed tenants' namespaces). An `Ingress` with no class
  passes: istiod ignores it in its default mode, `STRICT`. The guard does
  not cover `DEFAULT` mode: there istiod also serves an `Ingress` with no
  class, or of a class that does not exist, and admission can't see which
  classes exist. Keep the mode `STRICT`, or set
  `meshConfig.ingressControllerMode: OFF` if the platform uses no `Ingress`
  through Istio. The lab tests the refusal, not istiod serving such an
  `Ingress`.
- **A shared ingress for teams' `VirtualService`s.** A gateway's calls
  skip the backends' waypoint. A gateway in
  `admission.virtualServiceGateways` therefore lets every team publish
  any Service of the cluster through it, past the backend locks, other
  tenants' too. The label `istio.io/ingress-use-waypoint=true` on every
  tenant namespace (Istio 1.25 or later reads it there) sends the gateway's
  calls through the waypoint, but it does not close the path: a team can
  bind its `VirtualService` to a Service of its own, and route that
  Service on to another backend from its own waypoint. A lock's open paths
  stay open too. List a gateway only if the platform accepts this. Not
  tested on the lab.
- **A waypoint the extension did not make.** For a namespace in
  `backendLock.existingWaypoints`, the waypoint keeps its own name. The
  exec, token and workload checks guard only pods and service accounts
  named `mto-api-*`, so they do not protect that waypoint. With
  `tenants.mode: list`, put such a waypoint in a namespace of a listed
  tenant. In the namespace of a tenant that is not listed,
  `mto-api-gateway-tenant-kinds` and `mto-api-gateway-tenant-policies` do
  not check it. That tenant's Argo CD could then change the waypoint's
  `Gateway`, or add an `EnvoyFilter` that removes the backend lock from
  it.
- **Custom roles and pods outside capture.** A role that may update
  `pods/status`, `services/status` or `ingresses/status` can change the
  object's labels and annotations, and the policies do not check it. A pod with `hostNetwork: true` is never captured by the
  mesh; OpenShift's `restricted` SCC and Kubernetes' Pod Security
  `baseline` level refuse it. Kubernetes' and OpenShift's default tenant
  roles grant neither.
- **Endpoints of the gateway's Service.** A role that may write
  `EndpointSlice` objects in a tenant namespace could add an address to the
  gateway's Service. Kubernetes' default roles do not grant this. On
  OpenShift, check a tenant role:
  `oc auth can-i create endpointslices.discovery.k8s.io -n <tenant namespace> --as <tenant user>`.
- **Tokens on OpenShift.** Admission refuses a token for a service account
  named `mto-api-*`, except from a node's kubelet. If an OpenShift
  controller (for example the one that makes image pull secrets) asks for
  one, it is refused and logs errors. Not tested on OpenShift yet: look for
  these errors on the first run.
- **Labels on every pod.** The admission policy knows the label keys of
  the gateway pods, and the labels istiod adds to every proxy before it
  matches a selector (the cluster, the node, and the region, zone and
  subzone; drop 5 added these to both modes). If the cluster puts a label
  on every pod (for example a
  mutating policy that adds a cost centre), a team's policy that selects
  pods by that label alone selects the gateway too. List such keys in
  `admission.extraGatewayPodLabelKeys`. To see the keys of a gateway's pods:
  `oc get pods -n <gateway namespace> -l gateway.networking.k8s.io/gateway-name=mto-api-gateway -o jsonpath='{.items[0].metadata.labels}'`.
- **Rollback to drop 2.** Drop 2 knows only the version `1.0.0`. Before a
  rollback to drop 2, move every tenant back to `1.0.0`: a tenant on
  `1.1.0` loses its gateway otherwise. The preflight checks a rollback only
  to drop 3 or later.
- **Rollback to drop 3.** Drop 3 knows only `1.0.0` and `1.1.0`. Before a
  rollback to drop 3, move every tenant on `1.2.0` back to `1.1.0`.
- **Rollback to drop 5.** Drop 5 does not know `1.3.0` or
  `gateway.automaticInternalHosts`. Before a rollback to drop 5, move every
  tenant on `1.3.0` back to `1.2.0`, and remove the value.
- **Hosts on the router.** A tenant user who may make `Route`s with a host
  of their choice can make one for another tenant's API host before that
  API is published. The router keeps the oldest `Route` for a host, so the
  extension's `Route` for that API is not admitted. The admission policy
  `mto-api-gateway-tenant-routes` (drop 4) refuses such a `Route` for a host
  under the base domain, an extra host name, a shared host or an internal
  host, in every namespace, if OpenShift applies admission policies to
  `Route`s (next item). `mto-api-gateway-auto-hosts` (drop 6) does the same
  for an automatic internal host. A `Route` made before the API got its
  automatic host keeps it until it is deleted; then only a cluster admin can make it
  again, and the entry `Route` takes the host (story G.36 will refuse such a
  host). The smoke test names the entry `Route` that the router did not
  admit, every other `Route` on that host, also one the router admits
  beside the entry `Route` on its own path, and every `Route` that the
  extension did not make on a host of `mto-api-gateway-auto-hosts`. A router
  `routeSelector` on the extension's label does not help there: the same
  kind of policy guards that label.
- **Admission and `Route`s.** OpenShift serves `Route`s from its own API
  server (openshift-apiserver), not from the Kubernetes API server. The Red
  Hat bug reports OCPBUGS-61056, OCPBUGS-65848 and OCPBUGS-66920 say that
  `ValidatingAdmissionPolicy`s did not apply to resources that
  openshift-apiserver serves (they name `BuildConfig`; OCPBUGS-61056 gives
  the fix version 4.21). The reports do not name `Route`s, and nobody has
  tested this on a real OpenShift cluster. On such a version, the policy
  `mto-api-gateway-tenant-routes` stops only `Ingress`es (the Kubernetes API
  server serves them), not a tenant's own `Route`. A tenant could then claim
  a longer path on a shared host, for example `/orders/admin` under another
  tenant's `/orders`, and the router would send those calls to it. Check
  your version on the test cluster first: as a tenant user, create a `Route`
  for a granted host; it must be refused. The render tests run the policy's
  cases with the Kubernetes API server's own CEL code; they can't show what
  openshift-apiserver does. Until the check passes, grant shared hosts only
  to tenants that trust each other, and only on a router where no other
  namespace can make `Route`s it would admit; the chart ships no validating
  webhook that openshift-apiserver would call.
- **An entry `Route` the router does not admit is not reported.** When an
  older `Route` already holds the host and path (from before the policy, or
  made by a cluster admin), the router keeps it and the extension's `Route`
  waits (`HostAlreadyClaimed`). The request's status still says `ok`.
  Check the `Route`s' `status.ingress` after a grant; story G.6 adds this to
  the status.
- **The router facts are measured on kind only.** The router behaviour that
  drop 4 relies on was measured on the kind lab with the OpenShift 4.18
  router image (one replica, amd64 emulated), with test backends: a path
  matches by segments (`/orders` takes `/orders` and `/orders/...`, not
  `/ordersx`, which gets the router's own `503`); `Route`s of one host in
  two namespaces split it by path with the ownership check off; the
  reencrypted connection carries no TLS server name; the router checks the
  backend's certificate for `<Service>.<namespace>.svc`. On the kind lab,
  calls also went through the router to the tenant gateways' `entry`
  listeners (`hack/lab/lab.sh chart-test --only entry`): two tenants on one
  host by path, an internal host, and an old `Route` whose longer path wins
  over a tenant's prefix. Not yet tested on a real OpenShift cluster: these
  facts with its router replicas, the service CA's certificate for the
  `entry` listener (the lab makes it with its own CA), and
  `InterNamespaceAllowed` set on an IngressController.
- **A `Route` with no host, on another router's domain.** The admission
  policy checks the host such a `Route` gets only on
  `gateway.internalDomain`, checks its label against the first label of
  each extra, shared and internal host, and refuses a generated label with
  a dot and a wildcard `Route` with no host. With `tenants.mode: list`, it
  refuses a generated label with a dot only when the label holds a listed
  tenant's name after its first part, or when an extra host name is a
  wildcard. A router whose domain is the parent of a granted host (for
  example `wild.example.org`, for the extra host name `*.wild.example.org`)
  would serve a one-label subdomain there: give no router such a domain.
- **A `Route` that a tenant made before the platform gave its host.** Such a
  `Route` keeps working until it is deleted: an update that keeps its host,
  path, subdomain and wildcard policy passes admission (its backend may
  change), and a new one for that host is refused. The router gives a host
  and path to the oldest `Route`, so the extension's `Route` waits behind
  it, not admitted (`HostAlreadyClaimed`). When the old `Route` is deleted,
  the router admits the extension's `Route`: on the kind lab, at once, and
  the calls reached the new backend within about 1 s, with no `503` seen
  (one router replica). Before you grant a host, list the `Route`s that
  already use it:
  `oc get routes -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{" "}{.spec.host}{.spec.path}{"\n"}{end}' | grep <host>`.
- **Certificates for API hosts.** A cluster-wide issuer (the default
  `gateway.tls.certManager.issuerRef` is a `ClusterIssuer`) signs a
  `Certificate` in any namespace. A tenant that may make `Certificate`s can
  then get one for another tenant's API host. Use an issuer that signs only
  each tenant's own names (for example with cert-manager's approver policy),
  or the certificates the platform provides as Secrets.
- **The backend lock.** Only callers in the ambient mesh that use the
  Service pass the waypoint. A pod outside the mesh, or a call to a pod's
  IP address, reaches the backend directly. So does a pod with a sidecar,
  in any namespace: a sidecar sends a call straight to the backend's pods,
  with a valid mesh identity, so STRICT mTLS lets it in too. Keep sidecars
  out of the mesh where locked backends run. With `tenants.mode: list`,
  admission does not refuse a sidecar, or a team's own ingress gateway with
  a `VirtualService`, in the namespace of a tenant that is not listed (story
  G.32). Such a pod can call a listed tenant's backend past its lock, as a
  pod outside the mesh can. Where that matters, keep sidecar injection off
  in those namespaces too, or list the tenant. The platform can refuse callers outside the
  mesh with STRICT mTLS for a tenant (`backendLock.strictMtlsTenants`), but
  then a scraper outside the mesh can't read the backend's `/metrics`
  either. Admission refuses the waypoint labels on a team's Service or pod
  (story G.8), and `gateway.istio.io/managed` too: Istio sends no call to a
  Service with that label through a waypoint. An API whose Service carried
  one before the install is not served, and the tenant's status lists it
  under `lockBypass`. The lock is on the API's Service by name: a second
  Service of the team that selects the same pods has no lock. A waypoint
  also sends a call straight to the pods of the Service it routes to: a
  team's `VirtualService` that routes its own Service to another
  backend, at its own waypoint, skips that backend's lock. Callers that
  use these paths reach the backend past the lock, as a call to a pod's
  address does: the backend must not trust a call that did not come
  through the gateway.
  The lock also does not hold while a new waypoint starts: Istio then sends
  the calls straight to the Service, and the tenant's status lists it in
  `lockNotReady` until the waypoint is ready. Admission refuses a waypoint
  scaled to 0 or paused, but a team can still keep a new waypoint from
  getting ready in other ways, for example with a `NetworkPolicy` that
  stops it from reaching istiod, or with a finalizer of its own on the
  waypoint's Deployment and then a foreground delete; then the lock stays
  off, and `lockNotReady` keeps listing it. A waypoint that is down (no
  ready pod) is the other way round: other pods' calls to the namespace's
  Services fail, and calls through the gateway still work (unless the
  namespace has the label `istio.io/ingress-use-waypoint=true`). Turn on
  `monitoring.waypointAlert` to get an alert for it. An
  API on a headless Service (`clusterIP: None`) is not served, because its
  callers go to the pods' addresses and skip the waypoint; the tenant's
  status lists it in `lockBypass`.
- **The lock lives in the tenant's policy.** When the tenant has no
  gateway, there is no policy: the request is deleted or refused, or none of
  the tenant's issuers is valid. Then the locks and waypoints go too, and the
  backends are open to callers in the cluster again, as before the
  extension. The APIs serve nothing then. A team that removes its gateway
  request must know this.
- **Backends outside the cluster.** The chart refuses some `externalHost`
  names that point into the cluster: a name without a top-level domain (for
  example `catalog.team-b-dev`), a name in the cluster's domain, and a name
  that holds an IP address (as nip.io names do). It can't see where other
  names point. These pass the check: `vault.vault` (a Service in a namespace
  whose name has letters only), a public name that points to a private or
  local address, and a DNS name of the company that points into the
  cluster. The gateway's proxy also looks up an `externalHost` with the
  pod's search domains first. So a host of three labels `a.b.c` may reach
  the pod `a` of a headless Service `b` in a namespace `c`, such as `dev`
  (read in the Istio source; not measured). The gateway calls such a host from outside the mesh, past the
  backend lock. Check each `externalHost` until the platform has a list of
  allowed hosts and an egress policy on the gateway pods.
- **Claim headers a team stops using.** When a team stops mapping a claim
  to a header, the gateway no longer removes a caller's own copy of that
  header. A backend that still trusts the header must stop at the same
  time, or the platform adds the name to `headers.removed`.
- **The preflight on OpenShift.** The preflight `Job` ran on the kind lab
  with a public image that has `kubectl`. Its default image, the cluster's
  `cli` image, was not run yet. When the image can't be pulled, the install
  stops; set `preflight.image`, or `preflight.enabled: false` for a test.
- **A move to another Istio revision.** `gateway.meshRevision` puts the
  label `istio.io/rev` on the tenant's `Gateway`. The render is tested; a
  move between two control planes was not run, because the kind lab has one.
- **Number of requests.** All tenants share one `api` Template, and the
  refusals of every tenant's requests are in it. Very many refused requests
  of one tenant (more than about 1,000) can make it too large, and then no
  tenant's change is published. Limit the requests per tenant namespace with
  a ResourceQuota, for example
  `count/templateinstances.templates.v2.stakater.com: "50"`.
- **500 objects per render.** Template Operator renders at most 500 objects
  per `TemplateInstance`. The parent makes one child per tenant with a
  gateway, so a cluster has a little under 500 such tenants. A tenant's child
  makes about one object per API, so a tenant has a few hundred APIs. Over
  the limit, the new tenant or API is not served (design §12).
- **A gateway's `Programmed` status after a slow start.** When a tenant's
  gateway comes back (its request deleted and made again) and its pods start
  late, for example because a quota webhook is slow, Istio 1.30.8 can keep
  `Programmed=False` (`AddressNotAssigned`, "no instances found") after the
  pods run. The gateway serves all the same. Check that its pods are ready and
  call an API; do not wait on `Programmed` alone.

## 7. Remove it

Remove in this order, so Template Operator removes what it made while it
still has the rights to. First the team's requests:

```sh
oc delete templateinstances.templates.v2.stakater.com <api name> -n <backend namespace>
oc delete templateinstances.templates.v2.stakater.com api-gateway -n <gateway namespace>
oc get gateways.gateway.networking.k8s.io -A -l api-gateway.stakater.com/managed=true   # must be empty
```

Never remove the chart while teams still have requests. Template Operator
then deletes the published Templates, but a Template in use waits for its
requests to go. Until then it stays "being deleted", and a new install can't
publish it again: the parent is not Ready and says so. To recover, delete
the requests that use it, wait until
`oc get templates.templates.v2.stakater.com -n mto-api-gateways` shows no
deleting Template, then install again.

Then the parent, which removes the published Templates and each tenant's
policy, and then the chart:

```sh
oc delete templateinstances.templates.v2.stakater.com mto-extension-api-gateway-parent -n mto-api-gateways
oc wait --for=delete templateinstances.templates.v2.stakater.com --all -n mto-api-gateways --timeout=180s
helm uninstall mto-api-gateway -n mto-api-gateways
```

Helm keeps the token floor and the default deny in the Istio root namespace.
When the chart goes first, Template Operator keeps a team's Gateway and routes
(their Template is gone, so it can't remove them). The two kept policies make
such a gateway refuse every call. When no gateway of the extension is left,
delete them:

```sh
oc delete authorizationpolicies.security.istio.io -n <istio root namespace> \
  mto-api-gateway-token-floor mto-api-gateway-default-deny
```
