# Team guide: publish your API on your tenant's gateway

This guide is for an API team in a Multi-Tenant Operator tenant. It shows,
scenario by scenario, how you ask for your tenant's API gateway, publish an
API on it, call it, and read what the gateway did. Each scenario has a
picture from a live test cluster.

The platform team installs the extension once per cluster
([charts/README.md](../charts/README.md)). After that, you need nothing from
them for a normal API: you write one small YAML file per API, in your own
namespace, with your own login.

## Before you start

You need:

- the role of a tenant owner or editor in your tenant's namespaces, and the
  right to create `TemplateInstance`s there. The chart grants that right to
  those roles only when the platform team turns it on
  (`teamAccess.templateInstances`). If `oc apply` answers "forbidden", ask
  your platform team;
- `oc` (or `kubectl`) logged in as yourself;
- a backend `Service` in one of your tenant's namespaces;
- a client in your identity provider that can get tokens, and someone who can
  give it roles.

Ask your platform team for three values:

| Value | In this guide | What it is |
|---|---|---|
| The extension's namespace | `mto-api-gateways` | where the platform's Templates are |
| The base domain | `apis.example.com` | your APIs are at `<api>.<tenant>.<base domain>` |
| The gateway versions | `1.0.0` | the versions your gateway request may ask for |

### About the pictures

The pictures come from a test cluster on a laptop (kind) with Istio in
ambient mode and Template Operator, set up like an OpenShift cluster. The
tenant is `team-y`. Its gateway runs in `team-y-gw`, its backends in
`team-y-api`, and a test pod in `team-y-dev`.

On that cluster, `oc` is `kubectl`, and the calls go to the gateway through a
port forward with a certificate that the cluster made itself. So `curl` was
told to accept that certificate. On your cluster, you call the real host
name, and the platform's certificate is trusted.

Always use the full resource name `templateinstances.templates.v2.stakater.com`
with `oc get` and `oc delete`. On OpenShift, the short name `templateinstance`
also names other kinds, and your login can be refused for those.

## Contents

1. [Ask for your tenant's gateway](#1-ask-for-your-tenants-gateway)
1. [Publish an API](#2-publish-an-api)
1. [Read the status of your API](#3-read-the-status-of-your-api)
1. [Get a token for your API](#4-get-a-token-for-your-api)
1. [Call your API](#5-call-your-api)
1. [See what the gateway refuses](#6-see-what-the-gateway-refuses)
1. [Allow only some methods and paths](#7-allow-only-some-methods-and-paths)
1. [See all the APIs of your tenant](#8-see-all-the-apis-of-your-tenant)
1. [Know that only the gateway reaches your backend](#9-know-that-only-the-gateway-reaches-your-backend)
1. [Tune your gateway](#10-tune-your-gateway)
1. [When a change is refused](#11-when-a-change-is-refused)
1. [Publish a backend outside the cluster](#12-publish-a-backend-outside-the-cluster)
1. [Work with the rate limit](#13-work-with-the-rate-limit)
1. [Remove an API](#14-remove-an-api)
1. [A second gateway for the same tenant](#15-a-second-gateway-for-the-same-tenant)
1. [Use a shared host or an internal host](#16-use-a-shared-host-or-an-internal-host)
1. [When something does not work](#when-something-does-not-work)

## 1. Ask for your tenant's gateway

Your tenant has one API gateway. One member of the team asks for it once, in
one of the tenant's namespaces. Every API of the tenant then uses it.

Write `gateway.yaml`:

```yaml
apiVersion: templates.v2.stakater.com/v2alpha1
kind: TemplateInstance
metadata:
  name: api-gateway
  namespace: team-y-gw          # a namespace of your tenant
spec:
  templateRef: { name: api-gateway, namespace: mto-api-gateways }
  parameters:
    - { name: version, value: "1.0.0" }
```

Apply it with `oc apply -f gateway.yaml`. Then read its status: the
ConfigMap `mto-api-gateway-status.<request name>`, in the same namespace.

![The gateway request, its status, and the gateway pods](images/team-guide/01-gateway-status.png)

`status: ok` means the gateway runs. It serves the host names
`<name>.team-y.apis.example.com`, for any one label `<name>`. The two pods `mto-api-gateway-istio-…` are the
gateway. The platform sets the number of pods and scales them.

The request has no security setting. The token check and the API rule are
always on, and you can't turn them off. The headers set from the token are on
by default. You can turn them off with `callerHeaders` (section 10).

## 2. Publish an API

An API is one more `TemplateInstance`, of the Template `api`. Put it in the
namespace of the backend `Service`. Its name is the name of the API.

![The API request and how it is applied](images/team-guide/02-api-create.png)

This API is at `https://catalog.team-y.apis.example.com/catalog/v1`. The
gateway sends its calls to the Service `catalog`, port `80`, and changes the
path `/catalog/v1` to `/anything/catalog`, the path the backend expects.

| Parameter | Needed | What it does |
|---|---|---|
| `path` | yes | the public path. The API gets this path and every path under it. |
| `service` | yes, or `externalHost` | the backend `Service`, in the same namespace |
| `port` | yes | the port of the Service |
| `rewrite` | no | the path the backend gets in place of `path` |
| `operations` | no | only these methods and paths, for example `GET /catalog/v1/items, POST /catalog/v1/orders` ([7](#7-allow-only-some-methods-and-paths)) |
| `host` | no | another host name of your tenant. Default: `<api>.<tenant>.<base domain>`. From version `1.2.0`, also a shared host, or `"-"` for no public host ([16](#16-use-a-shared-host-or-an-internal-host)). |
| `internalHost` | no | from version `1.2.0`: an internal host that the platform gave your tenant. The API also answers there ([16](#16-use-a-shared-host-or-an-internal-host)). |
| `issuers` | no | the token issuers for this API, from the ones the platform gives your tenant |
| `rateLimit` | no | `off`: no rate limit for this API, when the platform lets you ([13](#13-work-with-the-rate-limit)) |
| `backendLock` | no | `off`: other callers in the cluster can reach the Service ([9](#9-know-that-only-the-gateway-reaches-your-backend)) |
| `externalHost` | no | a backend outside the cluster, in place of `service` ([12](#12-publish-a-backend-outside-the-cluster)) |

The name of the API is a DNS label: lowercase letters, digits and `-`, at most
46 characters. Every value is a plain `value`. The cluster refuses a request
that reads a value from a Secret or a ConfigMap (`valueFrom`).

## 3. Read the status of your API

The gateway writes the result for each API in the ConfigMap `api.<api>`, next
to the request.

![The status of the API catalog](images/team-guide/03-api-status.png)

| Field | What it tells you |
|---|---|
| `status` | `ok`: the API is served. `refused`: it is not, and `reason` tells why. |
| `url` | the address callers use |
| `rule` | the role a caller's token must have: `api.<tenant>.<api>` |
| `issuers` | the token issuers the API accepts |
| `backend` | where the calls go |
| `backendLock` | `on`: only your gateway can reach the backend |
| `rateLimit` | `on`, or `off` with the reason |

## 4. Get a token for your API

A caller needs a token from one of the API's issuers. The token must name the
API's rule in its list of APIs. In this cluster, the list is the claim
`allowed_apis`. Your platform can use another claim name. Ask your identity
provider's admin to give your client the role `api.team-y.catalog`.

![The claims of a token that can call catalog and inventory](images/team-guide/04-token.png)

The token must also have `azp`: the client that asked for it. The gateway
counts the rate limit per `azp`.

## 5. Call your API

Send the token in the `Authorization` header.

![A call with the token: 200, and the headers the backend gets](images/team-guide/05-call-ok.png)

The backend gets the call on `/anything/catalog`, the `rewrite` path. The
gateway also sets two headers from the token:

- `x-sub`: the caller (`azp`);
- `x-roles`: the caller's API roles, as a JSON list in base64. The last
  command in the picture decodes it.

The gateway writes these headers itself. A caller can't send its own
`x-sub` or `x-roles` to the backend: the gateway removes them first. If you
set `callerHeaders: "off"` (section 10), the gateway sets neither header, and
it still removes the caller's copies.

## 6. See what the gateway refuses

![Calls that the gateway refuses](images/team-guide/06-call-refused.png)

| The call | The answer |
|---|---|
| no token | `403 RBAC: access denied` |
| a token that is not valid (bad form, bad signature, expired) | `401` with the reason |
| a valid token without the role `api.team-y.catalog` | `403 RBAC: access denied` |
| a path that is not the API's | `403 RBAC: access denied` |

The backend never sees these calls.

## 7. Allow only some methods and paths

To publish only some operations of a backend, list them in `operations`, as
`METHOD /path`, with a comma between them. Each path is exact.

![Operations: the listed calls pass, the others are refused](images/team-guide/07-operations.png)

`GET …/items` and `POST …/orders` pass. `DELETE …/items` and the path
`/anything/inventory` itself are refused: they are not in the list.

You can't use `operations` and `rewrite` in one API. The public path and the
backend path must then be the same. See [11](#11-when-a-change-is-refused).

## 8. See all the APIs of your tenant

The ConfigMap `mto-api-gateway-apis`, in the gateway's namespace, lists every
API of the tenant and everything that is not served.

![The list of the tenant's APIs](images/team-guide/08-apis.png)

| Key | What is in it |
|---|---|
| `apis` | every API that is served: its URL, its rule, its rate limit and backend lock |
| `refused` | APIs that are not served, with the reason |
| `invalid` | APIs whose Service or port is missing |
| `unattached` | APIs whose route the gateway did not take, with the reason from Istio |
| `outsideMesh` | APIs whose namespace is not set up for the backend lock |
| `lockBypass` | APIs whose Service could let calls skip the backend lock |
| `lockNotReady` | Services whose lock does not work yet, because their waypoint is still starting. The line goes when it is ready. |
| `notApis` | routes on your gateway that no API request made. They serve nothing. |
| `settings`, `refusedSettings` | your gateway settings, and the ones that were refused ([10](#10-tune-your-gateway)) |
| `unlocked`, `idleWaypoints` | APIs with the backend lock off, and namespaces with a lock that no API uses |

In this picture, the rate limit was not yet on. The platform turned it on
later, for [13](#13-work-with-the-rate-limit).

## 9. Know that only the gateway reaches your backend

The extension locks each API's backend `Service` to your tenant's gateway.
Another pod in the cluster, also a pod of your own tenant, can't call the
Service directly. So no caller can skip the token check.

![A direct call is refused; the call through the gateway passes](images/team-guide/09-lock.png)

The platform keeps some paths open for health checks and metrics. The lock
needs two labels on the backend's namespace. The platform sets them through
the `Tenant`. If they are missing, the API is in `outsideMesh` and is not
served.

Use a Service with a cluster IP. A headless Service (`clusterIP: None`) sends
calls straight to the pods, past the lock. So an API on a headless Service is
not served:

![An API on a headless Service is held back](images/team-guide/17-headless.png)

The lock works through a waypoint: an Istio proxy that the extension runs
in your backend's namespace. When a namespace gets its first locked API, the
waypoint needs some time to start. Until it is ready, other pods can still
call the Service directly, and `lockNotReady` in `mto-api-gateway-apis`
lists the Service. The line goes when the waypoint is ready. If the waypoint
stops later, other pods' calls to the Services of that namespace fail, but
calls through the gateway still work.

If your backend checks every caller itself, you can set
`backendLock: "off"` on the API, when the platform lets your tenant do so.
`api.<api>` then says `backendLock: off`.

## 10. Tune your gateway

The gateway request takes five optional settings. None of them changes the
security of the gateway.

| Setting | Value | What it does |
|---|---|---|
| `claimHeaders` | `claim=header,…`, at most 5 | sets each header from a claim of the token |
| `correlationId` | `on` or `off` | sets a correlation header when the caller sent none |
| `accessLog` | a log provider the platform offers, or `off` | writes an access log line per call. With no value, a gateway on version `1.4.0` or later uses the platform's default access log, when the platform sets one; `off` turns it off |
| `traceHeaders` | `header,…`, at most 5 | records these headers on traces, when the platform has tracing |
| `callerHeaders` | `on` (default) or `off` | `off`: the gateway sets neither `x-sub` nor `x-roles` from the token. Needs version `1.4.0` or later |

Add them to the gateway request and apply it again:

![Four settings added to the gateway request](images/team-guide/10-settings-apply.png)

The gateway uses the valid settings. It lists each refused one, with the
reason, in `refusedSettings`. Here, the cluster has no tracing, so
`traceHeaders` was refused and the other three were used:

![The settings in use, the headers the backend gets, and the access log](images/team-guide/10-settings.png)

A claim header works like `x-sub`: a caller can't set it. In the picture, the
caller sends `x-client-id: admin`, and the backend still gets the value from
the token, `shop-web`.

A claim header can't replace `x-sub` or `x-roles`, or a header the platform
keeps for itself. This is also true with `callerHeaders: "off"`: the two
names stay reserved.

### Turn the caller headers off

Some backends do not need `x-sub` and `x-roles`. Set `callerHeaders: "off"` and
the gateway sets neither header. Your claim headers stay as they are. The
gateway still removes any `x-sub` or `x-roles` that a caller sends, so the
backend never gets a copy that a caller made. The token check, the API rule and
the rate limit do not change. In the status, `settings` shows
`callerHeaders: off`.

This needs version `1.4.0` or later. On an older version the setting is
refused, with this reason in `refusedSettings`, and the headers stay on:

```text
off needs version 1.4.0 or later of the gateway; it uses 1.3.0, so the gateway still sets the caller and roles headers
```

Any value but `on` or `off` is refused: `"<value>" is not on or off`.

### The platform's default access log

The platform can set a default access log. A gateway on version `1.4.0` or
later then writes it when your request has no `accessLog`, or when your
`accessLog` is refused. `settings` then shows
`accessLog: envoy (platform default)`, with the name of the provider in place
of `envoy`. Set `accessLog` to another provider of the platform's list to
choose that one. Set `accessLog: "off"` for no access log. Below `1.4.0` the
gateway has no default: with no `accessLog`, it writes no access log.

When the platform has tracing, the default access log also gives your gateway
the platform's trace sampling rate, as one telemetry switch does in today's
per-API charts. `accessLog: "off"` then turns off both, unless you set
`traceHeaders`. With no sampling rate of its own, the gateway uses the mesh's.

### Version `1.4.0`

Set `version: "1.4.0"` to use `callerHeaders: "off"` and the platform's default
access log. When your request has no `callerHeaders: "off"` and the platform
sets no `telemetry.defaultAccessLog`, `1.4.0` works as `1.3.0`. A team moves
when it sets the version, as in ADR-0015.

### Version `1.5.0`

Set `version: "1.5.0"` if your backend closes idle connections after a few
seconds. Node.js, uvicorn and Apache do this after 5 s. On older versions, the
gateway keeps an idle connection to your backend for up to 1 hour. When a call
comes in the same moment as your backend closes that connection, the caller
gets `503` (`upstream connect error or disconnect/reset before headers`). This
does not occur often, but it can occur on any day.

On `1.5.0`, the gateway closes an idle connection after the platform's
`gateway.backendIdleTimeout` (`4s` by default), before your backend does.
Keep your backend's keep-alive timeout longer than that value. Ask your
platform team for the value.

On `1.5.0`, the gateway has its own `DestinationRule` for each backend
Service of your APIs, in the gateway's namespace. For the gateway's calls,
Istio uses that rule, not a `DestinationRule` that you have for your Service.
Your rule still applies to your other callers. If your rule sets something the
gateway's calls need, ask your platform team before you move.

## 11. When a change is refused

The gateway checks each change of an API before it uses it. Here, the team
adds `operations` to an API that has a `rewrite`:

![A change: operations added to catalog](images/team-guide/11-change-apply.png)

`oc apply` accepts the file, but the API is now refused:

![The refused API and its reason](images/team-guide/12-refused.png)

> **Important.** A refused change stops the API. It serves nothing until you
> fix the request. It does not keep its last good version. Read `api.<api>`
> after each change.

To fix it, correct the request and apply it again. Here: remove
`operations`, or remove `rewrite` and use the backend's own path.

Some changes are refused at once by the cluster, and the message says why.
The gateway runs in your namespace, so in your tenant's namespaces you
can't:

- make a `Gateway` (a Gateway API one or an Istio one), a route, an
  `EnvoyFilter` or a `WasmPlugin`. The extension makes your gateway and your
  routes;
- bind a `VirtualService` to a gateway. A `VirtualService` for the mesh is
  fine, and so is one for a shared ingress that your platform team allows.
  It may not name the gateway's Services (`mto-api-*`), or use a wildcard
  host such as `*.<namespace>.svc.cluster.local`;
- make an `Ingress` of the mesh's class (`istio`). An `Ingress` for your
  platform's router is fine;
- make an Istio policy or `ProxyConfig` that applies to every pod of a
  namespace. The gateway is one of these pods. Select your own pods with a
  label of theirs, or target your Service. A `DENY` policy, and an `ALLOW`
  with no rules ("allow-nothing"), may apply to every pod. Only such a
  policy, or an `AUDIT` one, may target the gateway's Services
  (`mto-api-*`);
- run a pod as the gateway's service account, give a pod the gateway's
  label `gateway.networking.k8s.io/gateway-name`, make or change a Service
  named `mto-api-*`, make a Deployment of that name, remove the label
  `gateway.istio.io/managed` from one, scale the waypoint
  `mto-api-gateway-waypoint` to 0 or pause it, or open a shell in a
  gateway pod;
- label a pod `istio.io/dataplane-mode=none`, label or annotate it
  `sidecar.istio.io/inject=true`, add or change its label `istio.io/rev`,
  annotate it
  `ambient.istio.io/bypass-inbound-capture`,
  `istio.io/reroute-virtual-interfaces` or `sidecar.istio.io/status`,
  or add the label `istio.io/use-waypoint` or `gateway.istio.io/managed` to
  a pod or a Service: then your backend skips its lock. The same goes for
  the label `istio.io/ingress-use-waypoint` with any value but `true`;
- when your tenant has STRICT mTLS, make a `PeerAuthentication` for your
  pods that is not `STRICT` on every port;
- make an OpenShift `Route` or an `Ingress` for a host that the platform
  gave to an API gateway: a host under the base domain, an extra host name,
  a shared host (on any path) or an internal host. This also applies to a
  wildcard `Route` that covers such a host, to a `Route` with no host
  whose generated name may be one, to a `Route` with no host whose
  subdomain or name has a dot (use a host, or a subdomain of one label),
  and to a wildcard `Route` with no host. A `Route` that you made before the
  platform gave the host keeps working until you delete it, if you keep its
  host and path.

## 12. Publish a backend outside the cluster

Set `externalHost` in place of `service`, with `port`.

![An API with a backend outside the cluster](images/team-guide/13-external.png)

The gateway calls the host over TLS and checks its certificate. These
settings change that:

| Parameter | What it does |
|---|---|
| `tls` | `SIMPLE` (the default), `MUTUAL` (the gateway also shows a client certificate), or `DISABLE` (plain HTTP) |
| `tlsSni` | the name the gateway sends in TLS. Default: `externalHost`. |
| `tlsSecret` | a Secret in the gateway's namespace: `ca.crt` for a private CA; for `MUTUAL`, also `tls.crt` and `tls.key` |

The external host gets the headers set from the token, never the token
itself. The last line of the picture shows this: `Authorization` is `null`.
No backend lock applies to a host outside the cluster.

For `MUTUAL`, also let the gateway read Secrets in its namespace:

```sh
oc create role gateway-reads-secrets -n team-y-gw --verb=list --resource=secrets
oc create rolebinding gateway-reads-secrets -n team-y-gw --role=gateway-reads-secrets \
  --serviceaccount=team-y-gw:mto-api-gateway-istio
```

## 13. Work with the rate limit

When the platform turns the rate limit on, every API has a limit per caller.
The platform sets the tiers, for example `gold`, `silver` and `bronze`, with a
number of calls per second, minute or hour.

The caller's tier for an API comes from its roles:

- the role `api.<tenant>.<api>.<tier>` gives that tier, and also opens the
  API;
- a caller with only `api.<tenant>.<api>` gets the last tier.

On this cluster, `silver` is 10 calls a minute and `bronze`, the last tier, 4.

![Calls over the limit get 429](images/team-guide/14-ratelimit.png)

A call over the limit gets `429`. The count starts again in the next minute.
Each caller (`azp`) has its own count for each API.

If an API must have no limit, set `rateLimit: "off"` on it, when the platform
lets your tenant do so. The platform can also turn the limit off for a whole
tenant or for one API.

## 14. Remove an API

Delete its request:

```sh
oc delete templateinstances.templates.v2.stakater.com partner -n team-y-api
```

The route, the API's rule and its status go away. Calls to the API then get
`403`:

![The API is removed](images/team-guide/15-remove.png)

To remove the gateway, delete the gateway request. Without a gateway, the
tenant's APIs are not served, and each `api.<api>` says so.

## 15. A second gateway for the same tenant

A tenant has one gateway. A second gateway request, in another namespace of
the same tenant, is refused. Its status names the request that has the
gateway:

![A second gateway request is refused](images/team-guide/16-second-request.png)

Delete the second request. All the tenant's APIs use the first gateway, in
whatever namespace their backend is.

## 16. Use a shared host or an internal host

On OpenShift, the platform can give your tenant two more kinds of host
(ADR-0009):

- **path prefixes on a shared host**, for example `/billing` on
  `front.example.com`. Other tenants have other prefixes on the same host.
  The router sends each path to the gateway of the tenant that has it;
- **internal hosts** on the cluster router's own domain, for example
  `billing-team-b.apps.cluster.example.com`, as today's internal host of an
  API.

Ask your platform team for them. Then set `version: "1.2.0"` (or later) in
your gateway request. Before `1.2.0`, the gateway does not get them. Read
`mto-api-gateway-status.<request name>`: `sharedHosts` lists your prefixes
(`<host><prefix>`), and `internalHosts` lists your internal hosts.

An API on the shared host sets `host` to the shared host, and a `path` under
one of your prefixes there (the prefix itself, or the prefix and `/` and
more):

```yaml
  parameters:
    - { name: host,    value: front.example.com }
    - { name: path,    value: /billing/v1 }      # under your prefix /billing
    - { name: service, value: billing }
    - { name: port,    value: "8080" }
```

An API also answers on an internal host when it names it in `internalHost`.
`api.<api>` then gives `url` and `internalUrl`. With `host: "-"`, the API
answers only on the internal host:

```yaml
  parameters:
    - { name: host,         value: "-" }
    - { name: internalHost, value: billing-team-b.apps.cluster.example.com }
    - { name: path,         value: /reports/v1 }
    - { name: service,      value: reports }
    - { name: port,         value: "8080" }
```

The API is refused, with the reason in `api.<api>`, when:

- its path on the shared host is not under one of your prefixes there;
- its `internalHost` is not one of your internal hosts;
- it names an internal host in `host`: name it in `internalHost`;
- it sets `host: "-"` without `internalHost`, and has no automatic internal
  host (below).

A call to a path that no tenant has on the shared host, for example
`/billingx`, gets `503` "Application is not available" from the router. It
never reaches a gateway. A path under your prefix that no API serves gets
`403` from your gateway.

If you move your gateway back to a version before `1.2.0`, the router no
longer reaches it on these hosts. Every API that uses them is refused: one
with `internalHost` or `host: "-"` because that version does not support
it, and one on the shared host because it is not one of your host names.

### Automatic internal hosts

The platform can also give each API an internal host with no grant
(`gateway.automaticInternalHosts`, G.35). Then set `version: "1.3.0"` (or
later) in your gateway request. Each API gets the internal host
`<api>-<namespace>.<router domain>`, the form of today's per-API gateway
charts. For example, the API `orders` in `team-a-dev` gets
`orders-team-a-dev.apps.cluster.example.com`. With `host: "-"`, the API
answers only there, with no `internalHost`.

The API answers on its hosts in this order: its `host` (none with
`host: "-"`), its `internalHost`, its automatic host. `api.<api>` gives
these URLs, each with the API's path:

- `url`: the first host;
- `internalUrl`: the second host, when there is one;
- `automaticUrl`: the automatic host.

For example, with `host: "-"`, an `internalHost` and an automatic host,
`url` is the `internalHost`, and `internalUrl` and `automaticUrl` are the
automatic host.

The API gets no automatic host, and `api.<api>` gives the reason as
`internalHostNote`, when:

- `<api>-<namespace>` is longer than 63 characters: "... is not one DNS
  label of at most 63 characters";
- the platform also granted that host to a tenant, or made it a shared host,
  or an extra host name covers it: "the platform has given this host to
  another use";
- another, older API has the same host, for example `a-b` in the namespace
  `c` and `a` in `b-c`: "another, older API already has this automatic
  internal host". The older API keeps it. Rename yours, or ask your platform
  team which API has it.

Your API keeps its automatic host while it lives, also while it is refused
for another reason: a newer API can't take it. Only the APIs of tenants on
`1.3.0` or later that have a gateway count as older. So an older API can
take your host when its tenant moves to `1.3.0` or makes its gateway later,
if its name and namespace give the same host: for example `zz-team-b` in
`dev` and `zz` in `team-b-dev`. Before `1.3.0`, your APIs get no automatic
host. Nobody else can make a `Route` or an `Ingress` for an
automatic host. But a `Route` that had the host before your API got it keeps
it, and the router does not admit your gateway's `Route`. Ask your platform
team to remove the old `Route`.

This section has no picture yet. The kind lab checks it through the
OpenShift router (`hack/lab/lab.sh chart-test --only entry`), and
[the drop 4 report](validation/drop-4.md) shows the results.

## When something does not work

| What you see | Where to look | What to do |
|---|---|---|
| The gateway request has no status ConfigMap | `oc get templateinstances.templates.v2.stakater.com <name> -n <ns> -o yaml` and its conditions | check the Template name and namespace in `templateRef` |
| `oc apply` is refused with a message | the message | it names the parameter or rule. Fix it and apply again. |
| `api.<api>` says `status: refused` | `reason` in `api.<api>` | fix the request; the API serves nothing until then |
| The API is missing from `apis` | `mto-api-gateway-apis`: `refused`, `invalid`, `unattached`, `outsideMesh`, `lockBypass` | the line for your API gives the reason |
| `401` | the text of the answer | get a new token from an issuer of the API |
| `403 RBAC: access denied` | the token's roles, the URL and the method | the token needs `api.<tenant>.<api>` (or a tier role); the path must be the API's |
| `403` from inside the cluster | the backend lock ([9](#9-know-that-only-the-gateway-reaches-your-backend)) | call through the gateway |
| `429` | the caller's tier ([13](#13-work-with-the-rate-limit)) | wait for the next period, or ask for a higher tier |
| `404` or `503` | `invalid` and `unattached` in `mto-api-gateway-apis` | check the Service name and port |
| `503` "Application is not available" on a shared host | the path | the router answers it: the path is not under a prefix that a tenant has there ([16](#16-use-a-shared-host-or-an-internal-host)) |
| A setting has no effect | `refusedSettings` in `mto-api-gateway-apis` | use a value the platform allows |

## More

- [charts/README.md](../charts/README.md): every parameter and every status
  key in detail, and the platform's values.
- [docs/design.md](design.md): what the extension renders and why.
- [Multi-Tenant Operator documentation](https://docs.stakater.com/mto/):
  tenants, namespaces and Template Operator.
