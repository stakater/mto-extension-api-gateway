#!/usr/bin/env python3
"""The drop-1 checks: the bootstrap chart, rendered by Template Operator, on the kind lab. Run by `lab.sh chart-test`
after `lab.sh chart`.

  chart_checks.py [--istio VERSION] [--only name,name] [--skip name,name]

Tenant team-y asked for its gateway (team-y-gw) and published two APIs (team-y-api): orders, every path under
/orders/v2, and payments, one exact operation on the same host. Every call goes from the outsider pod (outside the
mesh, as the router) to the gateway's Service over HTTPS, with the API's host as SNI and Host. Each denial is paired
with an allow. Results: hack/lab/.state/results-<istio>-drop1.md.
"""
import base64, json, os, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import checks as c  # noqa: E402  the runner's helpers: kc, apply, tok, client, record, expect, RESULTS

GW = "https://mto-api-gateway-istio.team-y-gw.svc.cluster.local"
HOST = "orders.team-y.apis.example.com"
GW_NS, API_NS = "team-y-gw", "team-y-api"
TI = "templateinstances.templates.v2.stakater.com"


def req(path, token="", host=HOST, headers=()):
    out = c.client(c.OUTSIDER, "req", GW + path, host, token, *headers)
    try:
        return json.loads(out.splitlines()[-1])
    except (ValueError, IndexError):
        return {"status": "ERR", "body": out[-160:]}


def status(path, token="", **kw):
    r = req(path, token, **kw)
    return r["status"]


def tok(claims, issuer="a", **override):
    return c.tok(issuer, claims, **override)


def orders_token(**claims):
    return tok(dict({"azp": f"shop-{c.RUN}", "allowed_apis": ["api.team-y.orders.silver"]}, **claims))


def until(fn, want, timeout=90):
    """Poll fn until it returns want; Template Operator and Istio apply changes within seconds, not at once."""
    got = None
    end = time.time() + timeout
    while time.time() < end:
        got = fn()
        if got == want:
            return got
        time.sleep(3)
    return got


def cm(ns, name, key="status"):
    """The key's value; "" when the ConfigMap or the key is missing. Any other kubectl error raises (a FAIL)."""
    return c.kc("get", "configmap", name, "-n", ns, "--ignore-not-found", "-o", f"jsonpath={{.data.{key}}}").strip()


def exists(kind, ns, name):
    """Only NotFound means False; any other kubectl error raises, so a check never passes on an error."""
    return bool(c.kc("get", kind, name, "-n", ns, "--ignore-not-found", "-o", "name").strip())


def instance(ns, name, template, params):
    c.apply(json.dumps({"apiVersion": "templates.v2.stakater.com/v2alpha1", "kind": "TemplateInstance",
                        "metadata": {"name": name, "namespace": ns},
                        "spec": {"templateRef": {"name": template, "namespace": "mto-api-gateways"},
                                 "parameters": [{"name": k, "value": v} for k, v in params.items()]}}))


def delete(kind, ns, name):
    c.kc("delete", kind, name, "-n", ns, "--ignore-not-found", "--wait=true", "--timeout=90s", check=False)


def admission_error(manifest):
    p = subprocess.run(["kubectl", "apply", "--dry-run=server", "-f", "-"], input=json.dumps(manifest),
                       capture_output=True, text=True)
    return p.returncode != 0, p.stderr.strip()


# ---------------------------------------------------------------- checks

def check_rendered():
    """G.1, G.21, G.26, ADR-0013: what the requests rendered, and their status."""
    c.expect("G.1", "the gateway request's status is ok", cm(GW_NS, "mto-api-gateway-status.api-gateway"), "ok")
    c.expect("G.26", "api orders: status ok, rule api.team-y.orders", (cm(API_NS, "api.orders"), cm(API_NS, "api.orders", "rule")),
             ("ok", "api.team-y.orders"))
    c.expect("G.26", "api payments: status ok, issuers a, b", (cm(API_NS, "api.payments"), cm(API_NS, "api.payments", "issuers")),
             ("ok", "a, b"))
    svc = c.kc("get", "svc", "mto-api-gateway-istio", "-n", GW_NS, "-o", "jsonpath={.spec.type}").strip()
    c.expect("G.21 AC-R-7", "the gateway's Service is ClusterIP: no load balancer per tenant", svc, "ClusterIP")
    labels = json.loads(c.kc("get", "deploy", "mto-api-gateway-istio", "-n", GW_NS, "-o", "jsonpath={.spec.template.metadata.labels}"))
    c.expect("G.21", "gateway pods carry the gateway label the floor selects", labels.get("api-gateway.stakater.com/gateway"), "true")
    child = c.kc("get", TI, "api-gateway-policy-team-y", "-n", "mto-api-gateways", "-o",
                 "jsonpath={.status.conditions[?(@.type=='Ready')].status}", check=False).strip()
    c.expect("ADR-0013", "the tenant's child request is Ready", child, "True")
    parent = c.kc("get", TI, "mto-extension-api-gateway-parent", "-n", "mto-api-gateways", "-o",
                  "jsonpath={.status.conditions[?(@.type=='Ready')].status}", check=False).strip()
    c.expect("G.1", "the parent is Ready", parent, "True")
    deleting = c.kc("get", "templates.templates.v2.stakater.com", "-n", "mto-api-gateways", "-o",
                    "jsonpath={range .items[?(@.metadata.deletionTimestamp)]}{.metadata.name} {end}").strip()
    c.expect("G.7", "no Template of the extension is stuck in deletion", deleting, "")
    for kind, name in [("requestauthentication", "mto-api-gateway-jwt"), ("envoyfilter", "mto-api-gateway-strip-headers"),
                       ("authorizationpolicy", "api.orders"), ("authorizationpolicy", "api.payments")]:
        c.expect("ADR-0013", f"the child rendered {kind} {name} in {GW_NS}", exists(kind, GW_NS, name), True)
    floor = c.kc("get", "authorizationpolicy", "mto-api-gateway-token-floor", "-n", "istio-system", "-o",
                 "jsonpath={.metadata.labels.app\\.kubernetes\\.io/managed-by}", check=False).strip()
    c.expect("G.2", "the token floor comes from the chart", floor, "Helm")


def check_tokens():
    """G.2 AC-AUTH-1/2/3/6: no token, a bad token, an untrusted issuer, a token in the query, a valid token."""
    good = orders_token()
    r = until(lambda: req("/orders/v2/get", good)["status"], 200)
    r = req("/orders/v2/get", good)
    c.expect("AC-AUTH-3", "valid token for orders: 200, path rewritten", (r["status"], (r.get("url") or "").endswith("/anything/orders/v1/get")), (200, True))
    c.expect("AC-AUTH-1", "no token: 403 (the token floor)", status("/orders/v2/get"), 403)
    c.expect("AC-AUTH-2", "a token with a broken signature: 401", status("/orders/v2/get", good[:-4] + "AAAA"), 401)
    c.expect("AC-AUTH-2", "an expired token: 401", status("/orders/v2/get", orders_token(exp=int(time.time()) - 600)), 401)
    r = req("/orders/v2/get", orders_token(aud="other"))
    c.expect("AC-AUTH-2", "a token for another audience: 403 'Audiences in Jwt are not allowed' (Envoy's code for it)",
             (r["status"], "Audiences" in (r.get("body") or "")), (403, True))
    c.expect("AC-AUTH-2", "a token of an issuer the platform doesn't trust (c): 401",
             status("/orders/v2/get", tok({"azp": "x", "allowed_apis": ["api.team-y.orders"]}, "c")), 401)
    c.expect("AC-AUTH-6", "the token only in the query string: 403",
             status(f"/orders/v2/get?access_token={good}"), 403)


def check_headers():
    """G.2 AC-AUTH-7: x-sub and x-roles come from the token; the caller's copies never reach the backend."""
    good = orders_token()
    r = req("/orders/v2/headers", good, headers=["x-sub:forged", "x_sub:forged2", "x-roles:admin"])
    h = r.get("headers") or {}
    c.expect("AC-AUTH-7", "x-sub is the token's azp, not the caller's copy", c.hv(h, "x-sub"), f"shop-{c.RUN}")
    c.expect("AC-AUTH-7", "x_sub from the caller is removed", h.get("x_sub"), None)
    # Envoy writes a list claim as base64 JSON, as today's gateways do (the same RequestAuthentication field).
    roles = c.hv(h, "x-roles") or ""
    try:
        roles = json.loads(base64.b64decode(roles))
    except ValueError:
        pass
    c.expect("AC-AUTH-7", "x-roles is the token's allowed_apis (base64 JSON), not the caller's copy", roles, ["api.team-y.orders.silver"])


def check_rule():
    """G.24 ADR-0006: the closed rule api.<tenant>.<api>, azp required, today's role names through legacyRoles."""
    p = "/orders/v2/get"
    c.expect("ADR-0006", "role api.team-y.orders (exact): 200", status(p, orders_token(allowed_apis=["api.team-y.orders"])), 200)
    c.expect("ADR-0006", "role of another API (api.team-y.payments): 403", status(p, orders_token(allowed_apis=["api.team-y.payments"])), 403)
    c.expect("ADR-0006", "a longer name (api.team-y.orders2): 403", status(p, orders_token(allowed_apis=["api.team-y.orders2"])), 403)
    c.expect("ADR-0006", "another tenant's API (api.team-a.orders): 403", status(p, orders_token(allowed_apis=["api.team-a.orders"])), 403)
    c.expect("ADR-0006", "no roles at all: 403", status(p, tok({"azp": "x"})), 403)
    c.expect("AC-AUTH-5", "no azp: 403", status(p, tok({"allowed_apis": ["api.team-y.orders"]})), 403)
    c.expect("ADR-0006", "today's role api-orders-consumer-bronze (legacyRoles): 200",
             status(p, orders_token(allowed_apis=["api-orders-consumer-bronze"])), 200)
    c.expect("ADR-0006", "today's role with a tier the platform doesn't define: 403",
             status(p, orders_token(allowed_apis=["api-orders-consumer-platinum"])), 403)
    c.expect("ADR-0006", "today's role of payments, which has no legacyRoles entry: 403",
             status("/anything/payments/fetch", tok({"azp": "x", "allowed_apis": ["api-payments-consumer-gold"]})), 403)


def check_paths():
    """G.24 ADR-0005: the API's host and path, segment by segment; nothing else is served."""
    good = orders_token()
    c.expect("ADR-0005", "/orders/v2 itself: 200", status("/orders/v2", good), 200)
    c.expect("ADR-0005", "/orders/v2x (not a segment of /orders/v2): 403", status("/orders/v2x", good), 403)
    c.expect("ADR-0005", "/orders (above the API's path): 403", status("/orders", good), 403)
    c.expect("ADR-0005", "/orders/v2/../v3 (path traversal): 403", status("/orders/v2/../v3", good), 403)
    c.expect("ADR-0005", "a path no API serves: 403", status("/other", good), 403)
    c.expect("ADR-0005", "the right path on another host of the tenant: 403",
             status("/orders/v2/get", good, host="shop.team-y.apis.example.com"), 403)


def check_operations():
    """G.26 ADR-0005: an API with exact operations serves only those calls."""
    pay = tok({"azp": f"pay-{c.RUN}", "allowed_apis": ["api.team-y.payments"]})

    def call(method, path):
        out = c.kc("exec", "-n", c.OUTSIDER[0], c.OUTSIDER[1], "--", "python3", "-c",
                   "import sys; sys.path.insert(0, '/lab'); import client as k; "
                   f"cn, p = k.conn('{GW}{path}', '{HOST}'); "
                   f"cn.request('{method}', p, body=b'{{}}', headers={{'Host': '{HOST}', 'Authorization': 'Bearer {pay}', 'Content-Type': 'application/json'}}); "
                   "print(cn.getresponse().status)", check=False).strip()
        return out.splitlines()[-1] if out else "ERR"
    c.expect("ADR-0005", "POST /anything/payments/fetch (the operation): 200", until(lambda: call("POST", "/anything/payments/fetch"), "200"), "200")
    c.expect("ADR-0005", "GET on the same path: 403", call("GET", "/anything/payments/fetch"), "403")
    c.expect("ADR-0005", "POST on another path under the API's path: 403", call("POST", "/anything/payments/other"), "403")


def check_api_issuers():
    """G.13 ADR-0004: an issuer run for the tenant is trusted only by the API that names it."""
    b_pay = tok({"azp": "pb", "allowed_apis": ["api.team-y.payments"]}, "b")
    b_orders = tok({"azp": "ob", "allowed_apis": ["api.team-y.orders"]}, "b")
    out = c.kc("exec", "-n", c.OUTSIDER[0], c.OUTSIDER[1], "--", "python3", "-c",
               "import sys; sys.path.insert(0, '/lab'); import client as k; "
               f"cn, p = k.conn('{GW}/anything/payments/fetch', '{HOST}'); "
               f"cn.request('POST', p, body=b'{{}}', headers={{'Host': '{HOST}', 'Authorization': 'Bearer {b_pay}'}}); "
               "print(cn.getresponse().status)", check=False).strip()
    c.expect("AC-AUTH-11", "issuer b's token on payments, which names b: 200", out.splitlines()[-1] if out else "ERR", "200")
    c.expect("AC-AUTH-11", "issuer b's token on orders, which trusts only a: 403", status("/orders/v2/get", b_orders), 403)


def check_api_refusals():
    """G.26 ADR-0005: an invalid api request renders only its status, with the reason, and no route."""
    cases = {
        "stolen": ({"host": "orders.team-a.apis.example.com", "path": "/x", "service": "orders", "port": "80"}, "not one of tenant team-y's host names"),
        "badpath": ({"path": "/x/../y", "service": "orders", "port": "80"}, "is not a path"),
        "badport": ({"path": "/x", "service": "orders", "port": "99999"}, "not a port number"),
        "clash": ({"host": HOST, "path": "/orders", "service": "orders", "port": "80"}, "overlaps"),
        "noissuer": ({"path": "/x", "service": "orders", "port": "80", "issuers": "c"}, "not one this tenant may use"),
    }
    for name, (params, _) in cases.items():
        instance(API_NS, name, "api", params)
    try:
        for name, (_, reason) in cases.items():
            # Five new requests at once: each makes the parent render again, so
            # Template Operator can need more than 90 seconds on a busy node.
            st = until(lambda: cm(API_NS, f"api.{name}"), "refused", timeout=240)
            why = cm(API_NS, f"api.{name}", "reason")
            c.expect("ADR-0005", f"api {name}: refused, with the reason, and no route",
                     (st, reason in why, exists("httproute", API_NS, f"api.{name}")), ("refused", True, False), f"reason: {why[:110]}")
        # The clash refuses both sides: orders stops being served until clash goes.
        c.expect("ADR-0005", "an overlapping path closes the API it overlaps too (fail closed)",
                 until(lambda: status("/orders/v2/get", orders_token()), 403), 403)
    finally:
        for name in cases:
            delete(TI, API_NS, name)
    c.expect("ADR-0005", "with the overlapping API gone, orders serves again", until(lambda: status("/orders/v2/get", orders_token()), 200), 200)


def check_second_request():
    """G.1 ADR-0002: a tenant has one gateway; a second request gets only a status that says why."""
    instance(API_NS, "extra", "api-gateway", {"version": "1.0.0"})
    try:
        st = until(lambda: cm(API_NS, "mto-api-gateway-status.extra"), "refused")
        why = cm(API_NS, "mto-api-gateway-status.extra", "reason")
        c.expect("ADR-0002", "a second gateway request: refused, no Gateway in its namespace",
                 (st, "already has its API gateway" in why, exists("gateway", API_NS, "mto-api-gateway")), ("refused", True, False), why[:110])
    finally:
        delete(TI, API_NS, "extra")


TO_SA = "system:serviceaccount:template-operator-v2-system:template-operator-v2-controller-manager"


def admission_as(user, manifest):
    p = subprocess.run(["kubectl", "apply", "--dry-run=server", "--as", user, "-f", "-"], input=json.dumps(manifest),
                       capture_output=True, text=True)
    return p.returncode != 0, p.stderr.strip()


def check_admission():
    """ADR-0015, T9: admission refuses a gateway request without an allowed version, and valueFrom on either request."""
    base = {"apiVersion": "templates.v2.stakater.com/v2alpha1", "kind": "TemplateInstance",
            "metadata": {"name": "probe", "namespace": API_NS}}
    no_version = dict(base, spec={"templateRef": {"name": "api-gateway", "namespace": "mto-api-gateways"}})
    bad_version = dict(base, spec={"templateRef": {"name": "api-gateway", "namespace": "mto-api-gateways"},
                                   "parameters": [{"name": "version", "value": "9.9.9"}]})
    ok_version = dict(base, spec={"templateRef": {"name": "api-gateway", "namespace": "mto-api-gateways"},
                                  "parameters": [{"name": "version", "value": "1.0.0"}]})
    value_from = dict(base, spec={"templateRef": {"name": "api", "namespace": "mto-api-gateways"},
                                  "parameters": [{"name": "path", "value": "/x"},
                                                 {"name": "host", "valueFrom": {"secretKeyRef": {"name": "s", "key": "k"}}}]})
    api = lambda name, params: dict(base, metadata={"name": name, "namespace": API_NS},
                                    spec={"templateRef": {"name": "api", "namespace": "mto-api-gateways"},
                                          "parameters": [{"name": k, "value": v} for k, v in params]})
    gw = lambda name, params: dict(base, metadata={"name": name, "namespace": API_NS},
                                   spec={"templateRef": {"name": "api-gateway", "namespace": "mto-api-gateways"},
                                         "parameters": [{"name": k, "value": v} for k, v in params]})
    ok_api = [("path", "/x"), ("service", "orders"), ("port", "80")]
    for row, what, m, want, msg in [
            ("ADR-0015", "no version", no_version, True, "needs the parameter version"),
            ("ADR-0015", "version 9.9.9", bad_version, True, "needs the parameter version"),
            ("ADR-0015", "version 1.0.0", ok_version, False, ""),
            ("T9", "an api request with valueFrom", value_from, True, "valueFrom is not allowed"),
            ("ADR-0015", "a gateway request with a second parameter", gw("probe", [("version", "1.0.0"), ("baseDomain", "evil.example")]), True, "a gateway request sets only these parameters"),
            ("ADR-0005", "an api request with a parameter the Template doesn't offer", api("probe", ok_api + [("tenantOf", "{}")]), True, "sets only these parameters"),
            ("ADR-0005", "an api request with an empty value", api("probe", ok_api + [("host", "")]), True, "1 to 4096 characters"),
            ("ADR-0005", "an api request with a 5000-character value", api("probe", ok_api + [("operations", "GET /x," * 700)]), True, "1 to 4096 characters"),
            ("ADR-0005", "an api request named with 47 characters", api("a" * 47, ok_api), True, "at most 46"),
            ("ADR-0005", "an api request named with 46 characters", api("a" * 46, ok_api), False, ""),
            ("ADR-0005", "an api request with a dot in its name", api("a.b", ok_api), True, "DNS label")]:
        refused, err = admission_error(m)
        c.expect(row, f"{what}: {'refused' if want else 'accepted'} at admission", (refused, msg in err), (want, True), err[-140:] or "accepted")
    # Only Template Operator makes an object with the extension's label, and never Istio policy in the root namespace.
    labelled = {"apiVersion": "v1", "kind": "ConfigMap", "data": {"x": "y"},
                "metadata": {"name": "mto-api-gateway-apis-early", "namespace": GW_NS, "labels": {"api-gateway.stakater.com/managed": "true"}}}
    refused, err = admission_error(labelled)
    c.expect("G.8", "an admin creates a ConfigMap with the extension's label: refused", (refused, "only Template Operator" in err), (True, True), err[-140:])
    refused, err = admission_as("dave", labelled)
    c.expect("G.8", "the tenant's owner creates one: refused by admission (not by RBAC)",
             (refused, "only Template Operator" in err), (True, True), err[-140:])
    refused, err = admission_as(TO_SA, labelled)
    c.expect("G.8", "Template Operator creates one: accepted", refused, False, err[-140:] or "accepted")
    # A name the extension renders, made in advance without the label, would stay in its place (no-adoption): an
    # infrastructure ConfigMap that changes the gateway's Deployment, for example. Only Template Operator makes one.
    infra = {"apiVersion": "v1", "kind": "ConfigMap", "data": {"deployment": "spec: {}"},
             "metadata": {"name": "mto-api-gateway-waypoint-infra", "namespace": "team-y-dev"}}
    for who, user in (("an admin", None), ("the tenant's owner", "dave")):
        refused, err = admission_error(infra) if user is None else admission_as(user, infra)
        c.expect("G.8", f"{who} creates a waypoint infrastructure ConfigMap without the label: refused (reserved name)",
                 (refused, "reserved for the API gateway extension" in err), (True, True), err[-140:] or "accepted")
    route = {"apiVersion": "gateway.networking.k8s.io/v1", "kind": "HTTPRoute",
             "metadata": {"name": "api.early", "namespace": API_NS},
             "spec": {"parentRefs": [{"name": "mto-api-gateway", "namespace": GW_NS}], "rules": [{"backendRefs": [{"name": "orders", "port": 80}]}]}}
    refused, err = admission_error(route)  # the lab's owner may not create routes at all (RBAC); an admin may
    c.expect("G.8", "an admin creates a route api.early in a tenant namespace: refused (reserved name)",
             (refused, "reserved for the API gateway extension" in err), (True, True), err[-140:] or "accepted")
    ours = {"api-gateway.stakater.com/managed": "true"}
    root_ap = {"apiVersion": "security.istio.io/v1", "kind": "AuthorizationPolicy",
               "metadata": {"name": "probe-mesh-wide", "namespace": "istio-system", "labels": ours}, "spec": {"action": "ALLOW", "rules": [{}]}}
    refused, err = admission_as(TO_SA, root_ap)
    c.expect("G.8", "Template Operator writes the extension's ALLOW in the Istio root namespace: refused",
             (refused, "root namespace" in err), (True, True), err[-140:])
    other = {"apiVersion": "security.istio.io/v1", "kind": "AuthorizationPolicy",
             "metadata": {"name": "probe-other-product", "namespace": "istio-system"}, "spec": {"action": "ALLOW", "rules": [{}]}}
    refused, err = admission_as(TO_SA, other)
    c.expect("G.8", "Template Operator writes another product's policy in the root namespace: accepted", refused, False, err[-140:] or "accepted")
    refused, err = admission_as(TO_SA, dict(root_ap, metadata={"name": "probe", "namespace": API_NS, "labels": ours}))
    c.expect("G.8", "Template Operator writes one in a tenant namespace: accepted (its role allows it)", refused, False, err[-140:] or "accepted")
    # No one but Template Operator gives an object the label, with any value (review HIGH 2).
    c.apply(json.dumps({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "probe-plain", "namespace": GW_NS}, "data": {"x": "y"}}))
    try:
        for value in ("false", "true"):
            p = subprocess.run(["kubectl", "label", "--dry-run=server", "configmap", "probe-plain", "-n", GW_NS,
                                f"api-gateway.stakater.com/managed={value}"], capture_output=True, text=True)
            c.expect("G.8", f"an admin labels a live ConfigMap with managed={value}: refused",
                     (p.returncode != 0, "only Template Operator adds, changes or removes" in p.stderr), (True, True), p.stderr.strip()[-140:])
    finally:
        c.kc("delete", "configmap", "probe-plain", "-n", GW_NS, "--ignore-not-found", check=False)
    # Only Template Operator removes its finalizer from a request (review HIGH 1).
    patch = '[{"op": "remove", "path": "/metadata/finalizers"}]'
    for user, want in (("dave", True), (TO_SA, False)):
        p = subprocess.run(["kubectl", "patch", TI, "api-gateway", "-n", GW_NS, "--as", user, "--dry-run=server",
                            "--type=json", "-p", patch], capture_output=True, text=True)
        c.expect("G.8", f"{'the tenant owner' if user == 'dave' else 'Template Operator'} removes the request's finalizer: "
                 f"{'refused' if want else 'accepted'}",
                 (p.returncode != 0, want == ("only Template Operator removes its finalizer" in p.stderr)), (want, True),
                 p.stderr.strip()[-140:] or "accepted")


def check_no_adoption():
    """G.29 AC-LIFE-7: a name that a live object holds is never taken over; deleting the request leaves the object."""
    # A name an api request renders, held by an object from before the install: admission now refuses such a name to
    # anyone but Template Operator, so the lab makes it as Template Operator, without the extension's label.
    p = subprocess.run(["kubectl", "apply", "--as", TO_SA, "-f", "-"], capture_output=True, text=True,
                       input=json.dumps({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "api.taken", "namespace": API_NS},
                                         "data": {"owner": "someone-else"}}))
    if p.returncode:
        raise RuntimeError("could not make the ConfigMap api.taken as Template Operator: " + p.stderr.strip()[-200:])
    instance(API_NS, "taken", "api", {"path": "/taken", "service": "orders", "port": "80"})
    try:
        ready = lambda: c.kc("get", TI, "taken", "-n", API_NS, "-o", "jsonpath={.status.conditions[?(@.type=='Ready')].status}").strip()  # noqa: E731
        c.expect("AC-LIFE-7", "Template Operator processed the request", until(lambda: ready() in ("True", "False"), True, timeout=120), True)
        owner = cm(API_NS, "api.taken", "owner")
        cond = c.kc("get", TI, "taken", "-n", API_NS, "-o", "jsonpath={.status.conditions[?(@.type=='Ready')].message}", check=False)
        c.expect("AC-LIFE-7", "the live ConfigMap api.taken is unchanged", owner, "someone-else", cond[:120])
    finally:
        delete(TI, API_NS, "taken")
    time.sleep(10)
    c.expect("AC-LIFE-7", "deleting the request leaves the live ConfigMap", cm(API_NS, "api.taken", "owner"), "someone-else")
    c.kc("delete", "configmap", "api.taken", "-n", API_NS, "--ignore-not-found", check=False)


def check_lifecycle():
    """G.7 (part): a new api request is served within a minute; deleting it removes its route and its rule."""
    t = tok({"azp": "tmp", "allowed_apis": ["api.team-y.temp"]})
    instance(API_NS, "temp", "api", {"path": "/temp", "rewrite": "/anything/temp", "service": "orders", "port": "80"})
    host = "temp.team-y.apis.example.com"
    c.expect("AC-LIFE-2", "a new API on its default host <api>.<tenant>.<base>: 200 within 90 s",
             until(lambda: status("/temp/get", t, host=host), 200), 200)
    delete(TI, API_NS, "temp")
    gone = until(lambda: (exists("httproute", API_NS, "api.temp"), exists("authorizationpolicy", GW_NS, "api.temp")), (False, False))
    c.expect("AC-LIFE-2", "deleting it removes its route and its API rule", gone, (False, False))
    c.expect("AC-LIFE-2", "and the API is no longer served", status("/temp/get", t, host=host) in (403, 404), True)


def raw(method, path, headers, sni=HOST):
    """One request with the path exactly as given and a header list (duplicates kept); returns (status, the
    backend's echoed path, or "")."""
    code = ("import sys, json, urllib.parse; sys.path.insert(0, '/lab'); import client as k\n"
            f"cn, _ = k.conn({GW + '/'!r}, {sni!r})\n"
            f"cn.putrequest({method!r}, {path!r}, skip_host=True, skip_accept_encoding=True)\n"
            f"for a, b in {list(headers)!r}: cn.putheader(a, b)\n"
            "cn.endheaders(); r = cn.getresponse(); b = r.read().decode(errors='replace'); u = ''\n"
            "try: u = urllib.parse.urlsplit(json.loads(b).get('url') or '').path\n"
            "except Exception: pass\n"
            "print(json.dumps([r.status, u]))")
    out = c.kc("exec", "-n", c.OUTSIDER[0], c.OUTSIDER[1], "--", "python3", "-c", code, check=False).strip()
    try:
        st, u = json.loads(out.splitlines()[-1])
        return st, u
    except (ValueError, IndexError):
        return "ERR", out[-120:]


def check_edges():
    """G.2, G.24 (extra): odd tokens, headers, hosts and paths never reach a backend outside the API's rule."""
    good = orders_token()
    auth = [("Host", HOST), ("Authorization", "Bearer " + good)]
    p = "/orders/v2/get"
    # Claim forms a realm can send.
    c.expect("ADR-0006", "roles claim as one string, not a list: 200",
             status(p, tok({"azp": "x", "allowed_apis": "api.team-y.orders"})), 200)
    c.expect("ADR-0006", "the API's value among others: 200", status(p, orders_token(allowed_apis=["x", "api.team-y.orders"])), 200)
    c.expect("ADR-0006", "roles claim '*': 403", status(p, orders_token(allowed_apis=["*"])), 403)
    c.expect("ADR-0006", "roles claim 'api.team-y' (a prefix of the rule): 403", status(p, orders_token(allowed_apis=["api.team-y"])), 403)
    c.expect("ADR-0006", "roles claim 'api.team-y.orders.gold.x' (under api.team-y.orders.*): 200",
             status(p, orders_token(allowed_apis=["api.team-y.orders.gold.x"])), 200)
    st = status(p, orders_token(azp=""))
    c.expect("AC-AUTH-5", "an empty azp: refused (403)", st, 403, f"got {st}")
    # Where the token is, and how it is written.
    c.expect("AC-AUTH-6", "no Authorization, a forged x-sub: 403", raw("GET", p, [("Host", HOST), ("x-sub", "admin")])[0], 403)
    c.expect("AC-AUTH-6", "'Authorization: Bearer ' with no token: 403 or 401",
             raw("GET", p, [("Host", HOST), ("Authorization", "Bearer ")])[0] in (401, 403), True)
    c.expect("AC-AUTH-6", "the token in a cookie: 403", raw("GET", p, [("Host", HOST), ("Cookie", "access_token=" + good)])[0], 403)
    c.expect("AC-AUTH-6", "the token in x-jwt-assertion: 403", raw("GET", p, [("Host", HOST), ("x-jwt-assertion", good)])[0], 403)
    st, _ = raw("GET", p, [("Host", HOST), ("Authorization", "bearer " + good)])
    c.expect("AC-AUTH-6", "lowercase 'bearer': not a bypass (200 with the valid token, or refused)", st in (200, 401, 403), True, f"got {st}")
    st, _ = raw("GET", p, [("Host", HOST), ("Authorization", "Bearer " + good[:-4] + "AAAA"), ("Authorization", "Bearer " + good)])
    c.expect("AC-AUTH-2", "a broken token next to a valid one: refused", st in (401, 403), True, f"got {st}")
    # Hosts.
    c.expect("ADR-0005", "Host with the port (:443): 200", raw("GET", p, [("Host", HOST + ":443"), auth[1]])[0], 200)
    for h in [HOST.upper(), HOST + "."]:
        st, u = raw("GET", p, [("Host", h), auth[1]])
        c.expect("ADR-0005", f"Host {h!r}: 200 inside the API, or refused", st in (400, 403, 404) or (st == 200 and u.startswith("/anything/orders/v1")),
                 True, f"got {st} {u}")
    st, u = raw("GET", p, [("Host", "payments.team-y.apis.example.com"), auth[1]])
    c.expect("ADR-0005", "SNI of orders, Host of another name of the tenant: refused", st in (403, 404), True, f"got {st} {u}")
    # Paths: a 200 must come from inside the API's backend path, /anything/orders/v1.
    tricks = ["/orders/v2/../../anything/payments/fetch", "/orders/v2/%2e%2e/%2e%2e/anything/payments/fetch",
              "/orders/v2/..%2f..%2fanything/x", "/orders/v2/%2E%2E/x", "//orders/v2/get", "/orders/v2//get",
              "/orders/v2/./get", "/orders/v2%2fget", "/orders/v2;x/get", "/ORDERS/v2/get", "/orders/v2/get?x=/../../",
              "/orders/v2/get%00", "/orders/v2/%252e%252e/x", "/orders/v2\\..\\..\\anything/x", "/./orders/v2/get"]
    for t in tricks:
        st, u = raw("GET", t, auth)
        inside = u.startswith("/anything/orders/v1/") or u == "/anything/orders/v1"
        c.expect("ADR-0005", f"path {t}: inside the API, or refused", st != 200 or inside, True, f"got {st} {u}")
    # The API with exact operations.
    pay = tok({"azp": "p", "allowed_apis": ["api.team-y.payments"]})
    pa = [("Host", HOST), ("Authorization", "Bearer " + pay), ("Content-Type", "application/json"), ("Content-Length", "0")]
    for m, t in [("POST", "/anything/payments/fetch/"), ("POST", "/anything/payments/fetch/x"), ("HEAD", "/anything/payments/fetch"),
                 ("PUT", "/anything/payments/fetch"), ("POST", "/anything/payments/../payments/fetch")]:
        st, u = raw(m, t, pa)
        ok = st != 200 or u == "/anything/payments/fetch"
        c.expect("ADR-0005", f"{m} {t} on the operations API: only the exact operation is served", ok, True, f"got {st} {u}")
    c.expect("ADR-0005", "POST /anything/payments/fetch?x=1 (a query): 200",
             raw("POST", "/anything/payments/fetch?x=1", pa)[0], 200)
    c.expect("ADR-0006", "orders' token on payments' operation: 403",
             raw("POST", "/anything/payments/fetch", [("Host", HOST), ("Authorization", "Bearer " + good), ("Content-Length", "0")])[0], 403)


def check_strict():
    """ADR-0008, sync strict: a rendered object can't be changed or removed for good, not even by an admin."""
    def try_change(args, revert_probe, want_back):
        p = subprocess.run(["kubectl", *args], capture_output=True, text=True, timeout=300)
        if p.returncode != 0:
            # Only an admission webhook's no is a refusal; NotFound or a broken call is not.
            return ("refused" if "denied the request" in p.stderr else "error"), p.stderr.strip()[-120:]
        got = until(revert_probe, want_back, timeout=120)
        return ("reverted" if got == want_back else "kept"), str(got)[:120]
    ap = ["authorizationpolicy", "api.orders", "-n", GW_NS]
    rules = lambda: c.kc("get", *ap, "-o", "jsonpath={.spec.rules}", check=False).strip()
    before = rules()
    r, d = try_change(["patch", *ap, "--type=json", "-p", '[{"op":"add","path":"/spec/rules/-","value":{}}]'], rules, before)
    c.expect("ADR-0008", "an admin adds an allow-all rule to api.orders: refused or reverted", r in ("refused", "reverted"), True, f"{r}: {d}")
    r, d = try_change(["delete", "httproute", "api.orders", "-n", API_NS, "--wait=false"],
                      lambda: exists("httproute", API_NS, "api.orders"), True)
    c.expect("ADR-0008", "an admin deletes the route api.orders: refused or put back", r in ("refused", "reverted"), True, f"{r}: {d}")
    floor = ["authorizationpolicy", "mto-api-gateway-token-floor", "-n", "istio-system"]
    action = lambda: c.kc("get", *floor, "-o", "jsonpath={.spec.action}", check=False).strip()
    c.expect("G.2", "the token floor is still a DENY", action(), "DENY")
    c.expect("G.24", "orders still serves after the attempts", until(lambda: status("/orders/v2/get", orders_token()), 200), 200)


def check_tenant_rights():
    """G.8 (part): what the tenant's owner may do next to its gateway, with the Multi-Tenant Operator's roles."""
    def can(verb, res):
        return c.kc("auth", "can-i", verb, res, "-n", GW_NS, "--as", "dave", check=False).strip()
    for res in ["authorizationpolicies.security.istio.io", "requestauthentications.security.istio.io",
                "envoyfilters.networking.istio.io", "gateways.gateway.networking.k8s.io", "httproutes.gateway.networking.k8s.io"]:
        c.expect("G.8", f"the owner can't create {res} in the gateway namespace", can("create", res), "no")
    c.expect("G.8", "the owner can't edit the rendered API rule", can("patch", "authorizationpolicies.security.istio.io/api.orders"), "no")
    c.record("INFO", "G.8", "the owner may exec into the gateway pods (pods/exec); admission closes this in G.8",
             f"can-i create pods/exec: {can('create', 'pods/exec')}")


def check_gateway_lifecycle():
    """G.7 (part): the gateway request removed takes the gateway and its policy away; the APIs say why; put back, all serve."""
    gw = c.kc("get", TI, "api-gateway", "-n", GW_NS, "-o", "json")
    delete(TI, GW_NS, "api-gateway")
    gone = until(lambda: (exists("gateway", GW_NS, "mto-api-gateway"), exists(TI, "mto-api-gateways", "api-gateway-policy-team-y"),
                          exists("authorizationpolicy", GW_NS, "api.orders")), (False, False, False), timeout=180)
    c.expect("G.7", "the gateway, the tenant's policy and its API rules go with the request", gone, (False, False, False))
    st = until(lambda: cm(API_NS, "api.orders"), "refused", timeout=180)
    c.expect("G.7", "the API says it has no gateway", (st, "no API gateway" in cm(API_NS, "api.orders", "reason")), ("refused", True))
    c.expect("G.2", "the token floor stays in the root namespace", exists("authorizationpolicy", "istio-system", "mto-api-gateway-token-floor"), True)
    obj = json.loads(gw)
    c.apply(json.dumps({"apiVersion": obj["apiVersion"], "kind": obj["kind"],
                        "metadata": {"name": "api-gateway", "namespace": GW_NS}, "spec": obj["spec"]}))
    c.expect("G.7", "put back: the gateway is Programmed again",
             until(lambda: c.kc("get", "gateway", "mto-api-gateway", "-n", GW_NS, "-o",
                                "jsonpath={.status.conditions[?(@.type=='Programmed')].status}", check=False).strip(), "True", timeout=240), "True")
    c.expect("G.7", "put back: orders serves again", until(lambda: status("/orders/v2/get", orders_token()), 200, timeout=240), 200)


def gateway_logs():
    return c.kc("logs", "-n", GW_NS, "-l", "gateway.networking.k8s.io/gateway-name=mto-api-gateway", "--tail=-1",
                "--since=5m", "--prefix=false", check=False)


def check_settings():
    """G.25 ADR-0012: the team's settings on its gateway request: claim headers, correlation ID, access log; a refused one."""
    saved = json.loads(c.kc("get", TI, "api-gateway", "-n", GW_NS, "-o", "json"))
    generation = c.kc("get", "deploy", "mto-api-gateway-istio", "-n", GW_NS, "-o", "jsonpath={.metadata.generation}").strip()
    pre = f"/orders/v2/get?probe={c.RUN}pre"
    c.expect("ADR-0012", "before: a call is not in the gateway's log (the mesh logs nothing by itself)",
             (status(pre, orders_token()), f"probe={c.RUN}pre" in gateway_logs()), (200, False))
    try:
        instance(GW_NS, "api-gateway", "api-gateway", {"version": "1.0.0", "claimHeaders": "client_id=x-client",
                                                      "correlationId": "on", "accessLog": "envoy", "traceHeaders": "x-a"})
        st = until(lambda: cm(GW_NS, "mto-api-gateway-apis", "settings"),
                   "claimHeaders: client_id=x-client\ncorrelationId: on, header x-correlation-id\naccessLog: envoy")
        c.expect("ADR-0012", "the status lists the settings in use", st,
                 "claimHeaders: client_id=x-client\ncorrelationId: on, header x-correlation-id\naccessLog: envoy")
        why = cm(GW_NS, "mto-api-gateway-apis", "refusedSettings")
        c.expect("ADR-0012", "traceHeaders without the platform's tracing: refused, with the reason", why,
                 "traceHeaders: the platform has no tracing: traces are off on this cluster")
        mine = f"cid-{c.RUN}"
        r = until(lambda: c.hv(req("/orders/v2/headers", orders_token(client_id=mine), headers=["x-client:forged"]).get("headers") or {}, "x-client"),
                  mine)
        c.expect("AC-KNOB-1", "x-client is the token's client_id, not the caller's copy", r, mine)
        h = req("/orders/v2/headers", orders_token(), headers=["x-client:forged", "x_client:forged2", "x-old-client:forged3"]).get("headers") or {}
        c.expect("AC-KNOB-1", "a token without client_id: no x-client, the caller's copies removed (and headers.removed)",
                 (h.get("x-client"), h.get("x_client"), h.get("x-old-client")), (None, None, None))
        c.expect("AC-KNOB-1", "x-sub still comes from the token", c.hv(h, "x-sub"), f"shop-{c.RUN}")
        corr = until(lambda: c.hv(req("/orders/v2/headers", orders_token()).get("headers") or {}, "x-correlation-id") is not None, True)
        h = req("/orders/v2/headers", orders_token()).get("headers") or {}
        c.expect("AC-KNOB-2", "no correlation header sent: the gateway adds the request id",
                 (corr, c.hv(h, "x-correlation-id") == c.hv(h, "x-request-id") and c.hv(h, "x-request-id") is not None), (True, True),
                 f"x-correlation-id {c.hv(h, 'x-correlation-id')}, x-request-id {c.hv(h, 'x-request-id')}")
        h = req("/orders/v2/headers", orders_token(), headers=[f"x-correlation-id:mine-{c.RUN}"]).get("headers") or {}
        c.expect("AC-KNOB-2", "a correlation header sent: kept as it is", c.hv(h, "x-correlation-id"), f"mine-{c.RUN}")
        post = f"/orders/v2/get?probe={c.RUN}post"

        def call_then_look():  # Istio applies the Telemetry within seconds: call again until the log shows it
            status(post, orders_token())
            return f"probe={c.RUN}post" in gateway_logs()
        logged = until(call_then_look, True)
        c.expect("AC-KNOB-3", "accessLog envoy: the call is in the gateway's log", logged, True)
        tel = c.kc("get", "telemetry.telemetry.istio.io", "mto-api-gateway-telemetry", "-n", GW_NS, "-o",
                   "jsonpath={.spec.accessLogging[0].providers[0].name}", check=False).strip()
        c.expect("AC-KNOB-3", "Telemetry mto-api-gateway-telemetry names the provider", tel, "envoy")
        c.expect("ADR-0012", "a settings change leaves the gateway's Deployment as it was",
                 c.kc("get", "deploy", "mto-api-gateway-istio", "-n", GW_NS, "-o", "jsonpath={.metadata.generation}").strip(), generation)
        bad, err = admission_error({"apiVersion": "templates.v2.stakater.com/v2alpha1", "kind": "TemplateInstance",
                                    "metadata": {"name": "api-gateway", "namespace": GW_NS},
                                    "spec": {"templateRef": {"name": "api-gateway", "namespace": "mto-api-gateways"},
                                             "parameters": [{"name": "version", "value": "1.0.0"}, {"name": "claimheaders", "value": "a=x-a"}]}})
        c.expect("ADR-0012", "a misspelt setting name: admission refuses the request", (bad, "sets only these parameters" in err), (True, True), err[:110])
        # One bad pair refuses the whole value, but the backend may still trust x-client: the gateway keeps removing
        # the caller's copies of every header the refused value names.
        instance(GW_NS, "api-gateway", "api-gateway", {"version": "1.0.0", "claimHeaders": "client_id=x-client, org=X-Org"})
        strips = lambda: c.kc("get", "envoyfilter", "mto-api-gateway-strip-headers", "-n", GW_NS, "-o", "jsonpath={..remove}", check=False)  # noqa: E731
        seen = lambda: ("x-org" in strips().split(), cm(GW_NS, "mto-api-gateway-apis", "refusedSettings").startswith("claimHeaders:"))  # noqa: E731
        c.expect("ADR-0012", "a claimHeaders value with one bad pair: refused, and its headers still stripped",
                 until(seen, (True, True)), (True, True), strips()[:120])
        def forged():  # the call works (x-sub from the token), and which caller copies reach the backend
            h = req("/orders/v2/headers", orders_token(), headers=["x-client:forged", "x_client:forged2", "x-org:forged3"]).get("headers") or {}
            return (c.hv(h, "x-sub"), h.get("x-client"), h.get("x_client"), h.get("x-org"))
        want = (f"shop-{c.RUN}", None, None, None)
        c.expect("AC-KNOB-1", "after a refused claimHeaders change: no caller copy of x-client, x_client or x-org reaches the backend",
                 until(forged, want), want)
    finally:
        c.apply(json.dumps({"apiVersion": saved["apiVersion"], "kind": saved["kind"],
                            "metadata": {"name": "api-gateway", "namespace": GW_NS}, "spec": saved["spec"]}))
    gone = until(lambda: (exists("envoyfilter", GW_NS, "mto-api-gateway-correlation-id"),
                          exists("telemetry.telemetry.istio.io", GW_NS, "mto-api-gateway-telemetry"),
                          cm(GW_NS, "mto-api-gateway-apis", "settings")), (False, False, ""))
    c.expect("ADR-0012", "settings removed: the correlation filter and the Telemetry go, the status is empty", gone, (False, False, ""))
    h = until(lambda: c.hv(req("/orders/v2/headers", orders_token(), headers=["x-client:passed"]).get("headers") or {}, "x-client"), "passed")
    c.expect("ADR-0012", "mapping removed: the filter stops removing x-client (the ADR's consequence)", h, "passed")


EXT_NS = "team-a-outside"  # not in the mesh (the Multi-Tenant Operator refuses a namespace without a tenant)
EXT_HOSTS = ["ext.lab.test", "mtls.lab.test", "plain.lab.test", "noca.lab.test"]
OPENSSL_CNF = """[req]
distinguished_name = dn
[dn]
[ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
[server]
basicConstraints = CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = """ + ",".join("DNS:" + h for h in EXT_HOSTS) + """
[client]
basicConstraints = CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = clientAuth
"""


def ext_backend():
    """The lab's backend outside the mesh: a TLS echo server in team-a-outside (no mesh label), its certificates, and DNS
    names outside the cluster's domain (CoreDNS hosts) that point at its Service."""
    d = os.path.join(c.STATE, "ext")
    os.makedirs(d, exist_ok=True)

    def ssl_(*a):
        subprocess.run(["openssl", *a], check=True, capture_output=True, cwd=d)
    if not os.path.exists(os.path.join(d, "client.crt")):
        open(os.path.join(d, "openssl.cnf"), "w").write(OPENSSL_CNF)
        for ca in ("ca", "client-ca"):
            ssl_("req", "-x509", "-config", "openssl.cnf", "-extensions", "ca", "-newkey", "rsa:2048", "-nodes",
                 "-keyout", f"{ca}.key", "-out", f"{ca}.crt", "-days", "30", "-subj", f"/CN=lab {ca}")
        for name, ca, ext, cn in (("tls", "ca", "server", "ext.lab.test"), ("client", "client-ca", "client", "mto-gateway-lab")):
            ssl_("req", "-config", "openssl.cnf", "-newkey", "rsa:2048", "-nodes", "-keyout", f"{name}.key", "-out", f"{name}.csr", "-subj", f"/CN={cn}")
            ssl_("x509", "-req", "-in", f"{name}.csr", "-CA", f"{ca}.crt", "-CAkey", f"{ca}.key", "-CAcreateserial",
                 "-out", f"{name}.crt", "-days", "30", "-extfile", "openssl.cnf", "-extensions", ext)
    f = lambda n: os.path.join(d, n)  # noqa: E731
    c.apply(c.kc("create", "secret", "generic", "ext-certs", "-n", EXT_NS, f"--from-file=tls.crt={f('tls.crt')}",
                 f"--from-file=tls.key={f('tls.key')}", f"--from-file=client-ca.crt={f('client-ca.crt')}", "--dry-run=client", "-o", "yaml"))
    c.apply(c.kc("create", "configmap", "ext-server", "-n", EXT_NS, "--from-file=ext_server.py=" + os.path.join(HERE, "ext_server.py"),
                 "--dry-run=client", "-o", "yaml"))
    # The gateway's CA for the server (SIMPLE), and its client certificate (MUTUAL), in the gateway's namespace.
    c.apply(c.kc("create", "secret", "generic", "ext-ca", "-n", GW_NS, f"--from-file=ca.crt={f('ca.crt')}", "--dry-run=client", "-o", "yaml"))
    c.apply(c.kc("create", "secret", "generic", "ext-client", "-n", GW_NS, f"--from-file=tls.crt={f('client.crt')}",
                 f"--from-file=tls.key={f('client.key')}", f"--from-file=ca.crt={f('ca.crt')}", "--dry-run=client", "-o", "yaml"))
    # What the team does for MUTUAL (charts/README.md): istiod gives the gateway a private key only when the gateway's
    # ServiceAccount may list Secrets in its namespace (a SubjectAccessReview, Istio's credentials controller).
    c.apply(c.kc("create", "role", "gateway-reads-secrets", "-n", GW_NS, "--verb=list", "--resource=secrets", "--dry-run=client", "-o", "yaml"))
    c.apply(c.kc("create", "rolebinding", "gateway-reads-secrets", "-n", GW_NS, "--role=gateway-reads-secrets",
                 f"--serviceaccount={GW_NS}:mto-api-gateway-istio", "--dry-run=client", "-o", "yaml"))
    c.apply(json.dumps({"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "echo", "namespace": EXT_NS},
                        "spec": {"selector": {"matchLabels": {"app": "echo"}}, "template": {"metadata": {"labels": {"app": "echo"}}, "spec": {
                            "containers": [{"name": "echo", "image": "python:3.12.7-alpine", "command": ["python3", "/app/ext_server.py", "/certs"],
                                            "volumeMounts": [{"name": "app", "mountPath": "/app"}, {"name": "certs", "mountPath": "/certs"}]}],
                            "volumes": [{"name": "app", "configMap": {"name": "ext-server"}}, {"name": "certs", "secret": {"secretName": "ext-certs"}}]}}}}))
    c.apply(json.dumps({"apiVersion": "v1", "kind": "Service", "metadata": {"name": "echo", "namespace": EXT_NS},
                        "spec": {"selector": {"app": "echo"}, "ports": [{"name": n, "port": p} for n, p in (("http", 8080), ("https", 8443), ("mtls", 9443))]}}))
    c.kc("rollout", "status", "deploy/echo", "-n", EXT_NS, "--timeout=180s")
    ip = c.kc("get", "svc", "echo", "-n", EXT_NS, "-o", "jsonpath={.spec.clusterIP}").strip()
    core = c.kc("get", "configmap", "coredns", "-n", "kube-system", "-o", "jsonpath={.data.Corefile}")
    if f"{ip} {' '.join(EXT_HOSTS)}" not in core:
        lines = [x for x in core.splitlines() if "lab.test" not in x]
        core = "\n".join(lines).replace("    kubernetes cluster.local", f"    hosts {{\n       {ip} {' '.join(EXT_HOSTS)}\n       fallthrough\n    }}\n    kubernetes cluster.local", 1)
        if "hosts {\n       \n" in core or core.count("hosts {") != 1:
            raise RuntimeError("could not add the lab hosts to the CoreDNS Corefile")
        c.apply(c.kc("create", "configmap", "coredns", "-n", "kube-system", "--from-literal=Corefile=" + core, "--dry-run=client", "-o", "yaml"))
        c.kc("rollout", "restart", "deploy/coredns", "-n", "kube-system")
        c.kc("rollout", "status", "deploy/coredns", "-n", "kube-system", "--timeout=120s")


def check_external():
    """G.16 ADR-0014: an API whose backend is outside the cluster: SIMPLE with the platform's CA, MUTUAL, DISABLE."""
    ext_backend()
    apis = {"ext-simple": {"path": "/ext/simple", "rewrite": "/simple", "externalHost": "ext.lab.test", "port": "8443", "tlsSecret": "ext-ca"},
            "ext-mtls": {"path": "/ext/mtls", "externalHost": "mtls.lab.test", "port": "9443", "tls": "MUTUAL", "tlsSecret": "ext-client"},
            "ext-plain": {"path": "/ext/plain", "externalHost": "plain.lab.test", "port": "8080", "tls": "DISABLE"},
            "ext-noca": {"path": "/ext/noca", "externalHost": "noca.lab.test", "port": "8443"}}
    try:
        for name, params in apis.items():
            instance(API_NS, name, "api", params)
        token = lambda api: tok({"azp": f"shop-{c.RUN}", "allowed_apis": [f"api.team-y.{api}"]})  # noqa: E731
        host = lambda api: f"{api}.team-y.apis.example.com"  # noqa: E731
        c.expect("ADR-0014", "the API's status: ok, backend outside the cluster",
                 until(lambda: cm(API_NS, "api.ext-simple", "backend"), "external ext.lab.test:8443, tls SIMPLE"), "external ext.lab.test:8443, tls SIMPLE")
        for kind in ("serviceentry", "destinationrule"):
            c.expect("ADR-0014", f"the child rendered {kind} api.ext-simple.external in the gateway's namespace, for it only",
                     until(lambda: c.kc("get", kind, "api.ext-simple.external", "-n", GW_NS, "-o", "jsonpath={.spec.exportTo}", check=False).strip(), '["."]'),
                     '["."]')
        svc = c.kc("get", "svc", "mto-api-ext-simple-external", "-n", API_NS, "-o", "jsonpath={.spec.type} {.spec.externalName}", check=False).strip()
        c.expect("ADR-0014", "the api request rendered the ExternalName Service in its namespace", svc, "ExternalName ext.lab.test")
        ok = until(lambda: status("/ext/simple/x", token("ext-simple"), host=host("ext-simple")), 200, timeout=180)
        r = req("/ext/simple/x", token("ext-simple"), host=host("ext-simple"), headers=["x-sub:forged"])
        h = r.get("headers") or {}
        c.expect("AC-EXT-1", "SIMPLE, the platform's CA: 200; the Host is the external host, the path rewritten",
                 (ok, r.get("url"), h.get("host"), r.get("client")), (200, "/simple/x", "ext.lab.test", None))
        c.expect("AC-EXT-1", "the external host gets x-sub from the token, never the token", (h.get("x-sub"), h.get("authorization")), (f"shop-{c.RUN}", None))
        c.expect("AC-AUTH-1", "an external API without a token: 403", status("/ext/simple/x", host=host("ext-simple")), 403)
        c.expect("ADR-0006", "an external API with another API's token: 403", status("/ext/simple/x", token("ext-plain"), host=host("ext-simple")), 403)
        r = until(lambda: req("/ext/mtls/y", token("ext-mtls"), host=host("ext-mtls")).get("status"), 200, timeout=240)
        r = req("/ext/mtls/y", token("ext-mtls"), host=host("ext-mtls"))
        c.expect("AC-EXT-2", "MUTUAL: 200, the host saw the gateway's client certificate",
                 (r.get("status"), (r.get("client") or {}).get("commonName")), (200, "mto-gateway-lab"))
        r = until(lambda: req("/ext/plain/z", token("ext-plain"), host=host("ext-plain")).get("status"), 200, timeout=120)
        r = req("/ext/plain/z", token("ext-plain"), host=host("ext-plain"))
        c.expect("AC-EXT-1", "DISABLE: 200 over plain HTTP", (r.get("status"), (r.get("headers") or {}).get("host")), (200, "plain.lab.test"))
        c.expect("AC-EXT-3", "SIMPLE without the host's CA: the gateway refuses the certificate (503), never skips the check",
                 until(lambda: status("/ext/noca/z", token("ext-noca"), host=host("ext-noca")), 503, timeout=120), 503)
    finally:
        for name in apis:
            delete(TI, API_NS, name)
    gone = until(lambda: (exists("svc", API_NS, "mto-api-ext-simple-external"), exists("serviceentry", GW_NS, "api.ext-simple.external"),
                          exists("destinationrule", GW_NS, "api.ext-simple.external")), (False, False, False))
    c.expect("G.7", "the request deleted: its ExternalName Service, ServiceEntry and DestinationRule go", gone, (False, False, False))


REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
# The rate limit as the check turns it on (story G.5): rates per minute, so a burst from one pod reaches them; two pods,
# so a rollout can keep one; fail closed, so a rate limit service that can't answer shows as a 500, never as a pass.
# The lab's rate limit pods ask for little CPU on a shared kind node, so a
# call to them can take more than the chart's 0.25s (measured: 1 to 3 of 900
# calls in a rollout, also after it, each a 500 with fail closed; none with
# 1s). The timeout is 1s here, so AC-RL-8 measures the rollout, not the node.
RL_VALUES = """rateLimit:
  enabled: true
  failureModeAllow: %(allow)s
  timeout: 1s
  tiers:
    - { name: gold, requestsPerUnit: 20, unit: minute }
    - { name: silver, requestsPerUnit: %(silver)d, unit: minute }
    - { name: bronze, requestsPerUnit: 4, unit: minute }
  unlimitedApis: [team-y.rlfree]
  service:
    autoscaling: { enabled: false, minReplicas: 2, maxReplicas: 2, targetCPUUtilizationPercentage: 70 }
    replicas: 2
    podDisruptionBudget: { minAvailable: 1 }
    resources: { requests: { cpu: 20m, memory: 32Mi }, limits: { cpu: 500m, memory: 256Mi } }
  redis:
    type: single
    address: redis.mto-api-gateways.svc.cluster.local:6379
migration:
  legacyRoles:
    team-y.orders: api-orders-consumer
    team-y.rl1: api-rl1-consumer
"""
RL_NS = "mto-api-gateways"


def helm_chart(rate_limit=None, extra=""):
    """helm upgrade the lab's release: the lab values, with rate_limit (a dict for RL_VALUES) the rate limit on, and
    extra: more values, as YAML text."""
    args = ["helm", "upgrade", "mto-api-gateway", os.path.join(REPO, "charts", "mto-extension-api-gateway-bootstrap"),
            "-n", RL_NS, "-f", os.path.join(c.STATE, "chart-values.yaml"), "--wait", "--timeout", "5m"]
    if rate_limit:
        path = os.path.join(c.STATE, "rl-values.yaml")
        with open(path, "w") as f:
            f.write(RL_VALUES % rate_limit)
        args += ["-f", path]
    if extra:
        path = os.path.join(c.STATE, "extra-values.yaml")
        with open(path, "w") as f:
            f.write(extra)
        args += ["-f", path]
    p = subprocess.run(args, capture_output=True, text=True)
    if p.returncode:
        raise RuntimeError("helm upgrade: " + p.stderr.strip()[-300:])


def rl_entries():
    out = c.kc("get", "envoyfilter", "mto-api-gateway-ratelimit", "-n", GW_NS, "-o",
               "jsonpath={range .spec.configPatches[1].patch.value.rate_limits[*]}{.actions[1].header_value_match.descriptor_value}{\",\"}{end}",
               check=False).strip()
    return ",".join(sorted(filter(None, out.split(","))))


def rl_burst(path, claims, n, issuer="a", wait=12):
    """n calls at once from the outsider; wait: the seconds the burst needs in one minute (0: no wait)."""
    if wait:
        c.wait_minute_start(budget=wait)
    return json.loads(c.client(c.OUTSIDER, "burst", GW + path, HOST, tok(claims, issuer), str(n)).splitlines()[-1])


def h2_answers(pod, url_host, port):
    """A raw HTTP/2 connection: True when a gRPC server answers with its SETTINGS frame, False when the connection is
    refused or closed first (the mesh's policy), so a refusal is never mistaken for a server that does not speak."""
    code = ("import socket,sys\ns=socket.create_connection((sys.argv[1],int(sys.argv[2])),timeout=5)\n"
            "s.sendall(b'PRI * HTTP/2.0\\r\\n\\r\\nSM\\r\\n\\r\\n'+bytes([0,0,0,4,0,0,0,0,0]))\n"
            "try:\n d=s.recv(9)\nexcept Exception:\n d=b''\nprint('yes' if len(d)==9 and d[3]==4 else 'no')")
    return c.kc("exec", "-n", pod[0], pod[1], "--", "python3", "-c", code, url_host, str(port), check=False).strip().endswith("yes")


IMPOSTOR = ("team-a-test", "rl-impostor")  # in the mesh, a namespace with no gateway


def check_ratelimit():
    """G.5 AC-RL-1..9: the chart's rate limit service and each tenant's filter, turned on for this check and off after."""
    hand = c.kc("get", "deploy", "ratelimit", "-n", RL_NS, "-o", "jsonpath={.metadata.labels.app\\.kubernetes\\.io/managed-by}", check=False).strip()
    had_lab_service = bool(c.kc("get", "deploy", "ratelimit", "-n", RL_NS, "-o", "name", check=False).strip()) and hand != "Helm"
    for o in ("deploy/ratelimit", "svc/ratelimit", "configmap/ratelimit-config"):  # the G.19 lab's own copy makes way
        if hand != "Helm":
            c.kc("delete", o, "-n", RL_NS, "--ignore-not-found", "--wait=true", check=False)
    apis = {"rl1": {"host": HOST, "path": "/rl1", "rewrite": "/anything/rl1", "service": "orders", "port": "80", "issuers": "a,b"},
            "rl2": {"host": HOST, "path": "/rl2", "rewrite": "/anything/rl2", "service": "orders", "port": "80"},
            "rloff": {"host": HOST, "path": "/rloff", "rewrite": "/anything/rloff", "service": "orders", "port": "80", "rateLimit": "off"},
            "rlfree": {"host": HOST, "path": "/rlfree", "rewrite": "/anything/rlfree", "service": "orders", "port": "80"}}
    try:
        helm_chart({"allow": "false", "silver": 10})
        objs = c.kc("get", "deploy,svc,authorizationpolicy,configmap", "-n", RL_NS, "-l", "app.kubernetes.io/name=ratelimit",
                    "-o", "jsonpath={range .items[*]}{.kind}/{.metadata.name} {end}", check=False).split()
        c.expect("AC-RL-9 AC-RL-8", "the chart's rate limit service: Deployment, Service, policy, a hashed ConfigMap",
                 sorted(o.split("/")[0] + ("/ratelimit-config-*" if o.startswith("ConfigMap/ratelimit-config-") else "/" + o.split("/")[1]) for o in objs),
                 ["AuthorizationPolicy/ratelimit", "ConfigMap/ratelimit-config-*", "Deployment/ratelimit", "Service/ratelimit"])
        ports = c.kc("get", "svc", "ratelimit", "-n", RL_NS, "-o", "jsonpath={.spec.ports[*].port}", check=False).strip()
        c.expect("AC-RL-9", "the Service has the gRPC port only, never the debug port", ports, "8081")
        for name, params in apis.items():
            instance(API_NS, name, "api", params)
        c.expect("G.5", "the filter has one entry per API with a limit: not the one the team turned off, not the exempt one",
                 until(lambda: ",".join(x for x in rl_entries().split(",") if x.startswith("rl")), "rl1,rl2", timeout=180), "rl1,rl2")
        poll = lambda api: status(f"/{api}/get", tok({"azp": f"poll-{api}-{c.RUN}", "allowed_apis": [f"api.team-y.{api}.gold"]}))  # noqa: E731
        c.expect("G.5", "the four APIs serve", [until(lambda a=a: poll(a), 200, timeout=180) for a in apis], [200] * 4)
        c.expect("AC-RL-7", "rloff's status: off, the team turned it off", cm(API_NS, "api.rloff", "rateLimit"), "off: the team turned it off (rateLimit: off)")
        c.expect("AC-RL-5", "rlfree's status: off, the platform exempts it", cm(API_NS, "api.rlfree", "rateLimit"), "off: the platform exempts this API from the rate limit")
        c.expect("G.5", "rl1's status: on", cm(API_NS, "api.rl1", "rateLimit"), "on")
        cases = [("gold", ["api.team-y.rl1.gold"], 20), ("silver", ["api.team-y.rl1.silver"], 10),
                 ("no tier role", ["api.team-y.rl1"], 4), ("an unknown tier", ["api.team-y.rl1.platinum"], 4),
                 ("bronze and gold", ["api.team-y.rl1.bronze", "api.team-y.rl1.gold"], 20),
                 ("the claim as one string", "api.team-y.rl1.gold", 20), ("an old role name", ["api-rl1-consumer-silver"], 10),
                 ("another API's gold role", ["api.team-y.rl1", "api.team-y.rl2.gold"], 4)]
        for i, (name, roles, limit) in enumerate(cases):
            got = rl_burst("/rl1/get", {"azp": f"rl{i}-{c.RUN}", "allowed_apis": roles}, limit + 3)
            c.expect("AC-RL-1 AC-RL-2", f"{name}: {limit} pass, then 429", (got.get("200", 0), got.get("429", 0)), (limit, 3), f"got {got}")
        got = rl_burst("/rl1/get", {"azp": f"rlb-{c.RUN}", "allowed_apis": ["api.team-y.rl1.silver"]}, 13, issuer="b")
        c.expect("AC-RL-1", "a token of the tenant's second issuer is counted too: 10, then 429", (got.get("200", 0), got.get("429", 0)), (10, 3), f"got {got}")
        two = {"azp": f"two-{c.RUN}", "allowed_apis": ["api.team-y.rl1.silver", "api.team-y.rl2.silver"]}
        # One window for the three bursts: a shared counter would then show as fewer 200s.
        a = rl_burst("/rl1/get", two, 13, wait=40)
        b = rl_burst("/rl2/get", two, 13, wait=0)
        c.expect("AC-RL-3", "one caller, two APIs on one host: two counters", (a.get("200"), b.get("200")), (10, 10), f"rl1 {a}, rl2 {b}")
        other = rl_burst("/rl1/get", {"azp": f"rl1-{c.RUN}-b", "allowed_apis": ["api.team-y.rl1.silver"]}, 13, wait=0)
        c.expect("AC-RL-3", "a second caller of the same tier, in the same minute: its own counter, 10 then 429",
                 (other.get("200", 0), other.get("429", 0)), (10, 3), f"got {other}")
        c.expect("AC-RL-4", "no caller claim: refused before the limit", rl_burst("/rl1/get", {"allowed_apis": ["api.team-y.rl1.gold"]}, 3), {"403": 3})
        for api, row in (("rloff", "AC-RL-7"), ("rlfree", "AC-RL-5")):
            got = rl_burst(f"/{api}/get", {"azp": f"{api}-{c.RUN}", "allowed_apis": [f"api.team-y.{api}"]}, 12)
            c.expect(row, f"{api}: 12 calls at the lowest tier, never 429", got, {"200": 12})
        ip = c.kc("get", "pod", "-n", RL_NS, "-l", "app.kubernetes.io/name=ratelimit", "-o", "jsonpath={.items[0].status.podIP}").strip()
        c.expect("AC-RL-9", "the probe works: a raw HTTP/2 connection to istiod's plaintext gRPC port gets its answer",
                 h2_answers(c.INTRUDER, "istiod.istio-system.svc.cluster.local", 15010), True)
        c.expect("AC-RL-9", "a pod in the mesh, not a gateway, calling the rate limit service: refused",
                 h2_answers(c.INTRUDER, "ratelimit.mto-api-gateways.svc.cluster.local", 8081), False)
        c.expect("AC-RL-9", "a pod outside the mesh calling a rate limit pod: refused", h2_answers(c.OUTSIDER, ip, 8081), False)
        c.expect("AC-RL-9", "each tenant gateway's own ALLOW at the service, for its identity only",
                 c.kc("get", "authorizationpolicy", "mto-api-gateway-ratelimit-team-y", "-n", RL_NS, "-o",
                      "jsonpath={.spec.rules[*].from[*].source.principals}", check=False).strip(),
                 f'["cluster.local/ns/{GW_NS}/sa/mto-api-gateway-istio"]')
        # A tenant may make a service account with the gateway's name in another of its namespaces, and run a pod as it.
        impostor = {"apiVersion": "v1", "kind": "List", "items": [
            {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {"name": "mto-api-gateway-istio", "namespace": IMPOSTOR[0]}},
            {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": IMPOSTOR[1], "namespace": IMPOSTOR[0]},
             "spec": {"serviceAccountName": "mto-api-gateway-istio",
                      "containers": [{"name": "c", "image": "python:3.12.7-alpine", "command": ["sleep", "infinity"]}]}}]}
        try:
            c.apply(json.dumps(impostor))
            c.kc("wait", "--for=condition=Ready", "pod", IMPOSTOR[1], "-n", IMPOSTOR[0], "--timeout=120s")
            c.expect("AC-RL-9", "the impostor's probe works: it reaches istiod's plaintext gRPC port",
                     h2_answers(IMPOSTOR, "istiod.istio-system.svc.cluster.local", 15010), True)
            c.expect("AC-RL-9", f"a pod that runs as mto-api-gateway-istio in {IMPOSTOR[0]}, not a gateway, calling the rate limit service: refused",
                     h2_answers(IMPOSTOR, f"ratelimit.{RL_NS}.svc.cluster.local", 8081), False)
        finally:
            c.kc("delete", "pod", IMPOSTOR[1], "-n", IMPOSTOR[0], "--ignore-not-found", "--wait=false", check=False)
            c.kc("delete", "serviceaccount", "mto-api-gateway-istio", "-n", IMPOSTOR[0], "--ignore-not-found", check=False)
        # AC-RL-8: a change of the limits, under steady calls: a new ConfigMap, the pods one at a time, no 5xx.
        cm0 = c.kc("get", "deploy", "ratelimit", "-n", RL_NS, "-o", "jsonpath={.spec.template.spec.volumes[0].configMap.name}").strip()
        restarts0 = c.kc("get", "pod", "-n", RL_NS, "-l", "app.kubernetes.io/name=ratelimit", "-o", "jsonpath={.items[*].status.containerStatuses[0].restartCount}").split()
        load = subprocess.Popen(["kubectl", "exec", "-n", c.OUTSIDER[0], c.OUTSIDER[1], "--", "python3", "/lab/client.py", "keep",
                                 GW + "/rl1/get", HOST, tok({"azp": f"load-{c.RUN}", "allowed_apis": ["api.team-y.rl1.gold"]}), "900", "0.1"],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        time.sleep(5)
        helm_chart({"allow": "false", "silver": 11})
        out, _ = load.communicate(timeout=300)
        counts = json.loads(out.strip().splitlines()[-1])["counts"] if out.strip() else {"ERR": 1}
        cm1 = c.kc("get", "deploy", "ratelimit", "-n", RL_NS, "-o", "jsonpath={.spec.template.spec.volumes[0].configMap.name}").strip()
        c.expect("AC-RL-8", "a changed rate: a new ConfigMap, and the pods use it", (cm1 != cm0, cm1.startswith("ratelimit-config-")), (True, True), f"{cm0} -> {cm1}")
        c.expect("AC-RL-8", "under 10 calls a second during the rollout: no 5xx, no error",
                 sorted(k for k in counts if k not in ("200", "429")), [], f"got {counts}")
        restarts1 = c.kc("get", "pod", "-n", RL_NS, "-l", "app.kubernetes.io/name=ratelimit", "-o", "jsonpath={.items[*].status.containerStatuses[0].restartCount}").split()
        c.expect("AC-RL-8", "the new pods never restarted on their own", sorted(set(restarts1)), ["0"], f"before {restarts0}")
        got = rl_burst("/rl1/get", {"azp": f"rl11-{c.RUN}", "allowed_apis": ["api.team-y.rl1.silver"]}, 14)
        c.expect("AC-RL-8", "the new silver rate holds: 11, then 429", (got.get("200", 0), got.get("429", 0)), (11, 3), f"got {got}")
        # AC-RL-6: the service down. Fail closed refuses; fail open lets the call through; an exempt API never asks.
        c.kc("scale", "deploy/ratelimit", "-n", RL_NS, "--replicas=0")
        c.kc("wait", "--for=delete", "pod", "-l", "app.kubernetes.io/name=ratelimit", "-n", RL_NS, "--timeout=90s")
        t = tok({"azp": f"down-{c.RUN}", "allowed_apis": ["api.team-y.rl1.gold"]})
        c.expect("AC-RL-6", "the service down, fail closed: refused", status("/rl1/get", t), lambda s: isinstance(s, int) and s >= 500, f"got {status('/rl1/get', t)}")
        c.expect("AC-RL-6", "the service down: an exempt API still serves", status("/rlfree/get", tok({"azp": f"down-{c.RUN}", "allowed_apis": ["api.team-y.rlfree"]})), 200)
        helm_chart({"allow": "true", "silver": 11})  # --wait scales it back to 2 pods
        c.kc("scale", "deploy/ratelimit", "-n", RL_NS, "--replicas=0")
        c.kc("wait", "--for=delete", "pod", "-l", "app.kubernetes.io/name=ratelimit", "-n", RL_NS, "--timeout=90s")
        c.expect("AC-RL-6", "the service down, fail open: 200",
                 until(lambda: status("/rl1/get", t), 200, timeout=120), 200)
        # Bronze allows 4 a minute: 7 calls that all pass prove no service counted them.
        got = rl_burst("/rl1/get", {"azp": f"open-{c.RUN}", "allowed_apis": ["api.team-y.rl1"]}, 7)
        c.expect("AC-RL-6", "the service down, fail open: 7 bronze calls, all 200 (no service counts them)", got, {"200": 7})
        c.kc("scale", "deploy/ratelimit", "-n", RL_NS, "--replicas=2")
        c.kc("rollout", "status", "deploy/ratelimit", "-n", RL_NS, "--timeout=180s", check=False)
    finally:
        for name in apis:
            delete(TI, API_NS, name)
        try:
            helm_chart()
        except RuntimeError as e:
            c.record("FAIL", "G.5", "the rate limit turned off again", str(e))
        if had_lab_service:  # the G.19 lab gets its own copy back
            c.kc("apply", "-f", os.path.join(REPO, "hack", "lab", "manifests", "50-ratelimit.yaml"), check=False)
    c.expect("G.5", "the rate limit off: the filter goes from the gateway",
             until(lambda: exists("envoyfilter", GW_NS, "mto-api-gateway-ratelimit"), False, timeout=180), False)
    c.expect("G.5", "the rate limit off: orders' status says why",
             until(lambda: cm(API_NS, "api.orders", "rateLimit"), "off: the platform has not turned on the rate limit on this cluster", timeout=180),
             "off: the platform has not turned on the rate limit on this cluster")


def check_scale():
    """Scale (not in the default run): 20 API requests at once; how long until every one is served, and gone."""
    names = [f"s{i:02d}" for i in range(20)]
    t0 = time.time()
    for n in names:
        instance(API_NS, n, "api", {"path": f"/{n}", "rewrite": f"/anything/{n}", "service": "orders", "port": "80"})
    created = time.time() - t0
    ok = until(lambda: sum(1 for n in names if cm(API_NS, f"api.{n}") == "ok"), len(names), timeout=900)
    t_ok = time.time() - t0
    last = names[-1]
    served = until(lambda: status(f"/{last}/get", tok({"azp": "s", "allowed_apis": [f"api.team-y.{last}"]}), host=f"{last}.team-y.apis.example.com"),
                   200, timeout=600)
    t_served = time.time() - t0
    c.expect("scale", "20 new APIs: all ok", ok, len(names), f"applied in {created:.0f} s; all ok after {t_ok:.0f} s; the last served after {t_served:.0f} s")
    c.expect("scale", "the last of them is served", served, 200)
    still = c.expect("G.24", "orders keeps serving meanwhile", status("/orders/v2/get", orders_token()), 200)
    t1 = time.time()
    for n in names:
        c.kc("delete", TI, n, "-n", API_NS, "--wait=false", check=False)
    gone = until(lambda: sum(1 for n in names if exists("authorizationpolicy", GW_NS, f"api.{n}")), 0, timeout=900)
    c.expect("scale", "deleted: every rule gone", gone, 0, f"after {time.time() - t1:.0f} s")


def check_injection():
    """Security: a team's value with newlines never writes YAML of its own into a render (found by the fuzz, 2026-12-05)."""
    payload = ("/x\n---\napiVersion: security.istio.io/v1\nkind: AuthorizationPolicy\nmetadata:\n  name: injected\n"
               "  namespace: team-y-api\nspec:\n  action: ALLOW\n  rules: [{}]\n---\napiVersion: v1\nkind: ConfigMap\n"
               "metadata:\n  name: injected-tail\n  namespace: team-y-gw\ndata:\n  tail: >-\n   x")
    instance(API_NS, "inject", "api", {"path": payload, "service": "orders", "port": "80"})
    try:
        st = until(lambda: cm(API_NS, "api.inject"), "refused", timeout=240)
        c.expect("ADR-0005", "an api request whose path holds YAML: refused", st, "refused")
        refused = until(lambda: "team-y-api/inject" in cm(GW_NS, "mto-api-gateway-apis", "refused"), True, timeout=240)
        c.expect("ADR-0013", "the tenant's policy lists it as refused, as text", refused, True)
        time.sleep(10)
        c.expect("ADR-0013", "no object came from the injected YAML",
                 (exists("authorizationpolicy", API_NS, "injected"), exists("configmap", GW_NS, "injected-tail")), (False, False))
        ready = c.kc("get", TI, "api-gateway-policy-team-y", "-n", "mto-api-gateways", "-o",
                     "jsonpath={.status.conditions[?(@.type=='Ready')].status}", check=False).strip()
        c.expect("ADR-0013", "the tenant's policy stays Ready", ready, "True")
        c.expect("G.24", "orders still serves", status("/orders/v2/get", orders_token()), 200)
    finally:
        delete(TI, API_NS, "inject")


def hand_route(ns, name, path, host=HOST, ptype="PathPrefix", gw_ns=GW_NS):
    """An HTTPRoute on the tenant gateway that no api instance made, as an admin writes it."""
    spec = {"parentRefs": [{"name": "mto-api-gateway", "namespace": gw_ns}],
            "rules": [{"matches": [{"path": {"type": ptype, "value": path}}], "backendRefs": [{"name": "orders", "port": 80}]}]}
    if host:
        spec["hostnames"] = [host]
    c.apply(json.dumps({"apiVersion": "gateway.networking.k8s.io/v1", "kind": "HTTPRoute",
                        "metadata": {"name": name, "namespace": ns}, "spec": spec}))


def check_routes():
    """G.3, G.6, AC-OPS-2: the child reads its tenant's routes and Services, by the tenant label; a route that no api
    instance made holds back the API whose host and path it shares; a missing Service; an ExternalName backend; the
    PodMonitor."""
    apis_cm = lambda key: cm(GW_NS, "mto-api-gateway-apis", key)  # noqa: E731
    ready = c.kc("get", TI, "api-gateway-policy-team-y", "-n", "mto-api-gateways", "-o",
                 "jsonpath={.status.conditions[?(@.type=='Ready')].status}", check=False).strip()
    c.expect("G.3", "the child, which reads the tenant's routes and Services by a namespaceSelector, is Ready", ready, "True")
    c.expect("G.6", "the gateway's PodMonitor scrapes the metrics port",
             c.kc("get", "podmonitor", "mto-api-gateway", "-n", GW_NS, "-o", "jsonpath={.spec.podMetricsEndpoints[0].port}", check=False).strip(),
             "metrics")
    t = tok({"azp": f"g3-{c.RUN}", "allowed_apis": ["api.team-y.g3a", "api.team-y.g3x"]})
    try:
        instance(API_NS, "g3a", "api", {"host": HOST, "path": "/g3a", "rewrite": "/anything/g3a", "service": "orders", "port": "80"})
        c.expect("G.3", "api g3a serves", until(lambda: status("/g3a/get", t), 200, timeout=180), 200)
        hand_route(API_NS, "g3shadow", "/g3a/admin")
        c.expect("G.3 AC-OPS-2", "a route that no api instance made, on g3a's host and a longer path: g3a is held back",
                 until(lambda: status("/g3a/get", t), 403, timeout=180), 403)
        c.expect("G.3", "... and the shadowing route gets nothing either", status("/g3a/admin/get", t), 403)
        c.expect("G.3 AC-OPS-2", "the status lists the route as not an API",
                 until(lambda: f"{API_NS}/g3shadow: hosts {HOST}, paths /g3a/admin (prefix)" in apis_cm("notApis"), True), True)
        c.expect("G.3 AC-OPS-2", "the status says why g3a is held back",
                 f"{API_NS}/g3a: the route {API_NS}/g3shadow, which no api instance made, is on this API's host" in apis_cm("refused"), True)
        # Another tenant's route on this gateway: its listener refuses it, and this tenant's child never reads it.
        hand_route("team-z-dev", "g3other", "/g3a/z")
        hand_route(API_NS, "g3marker", "/g3marker")
        c.expect("G.3", "a marker route of the tenant, made after g3other, is listed (the child read the routes again)",
                 until(lambda: f"{API_NS}/g3marker" in apis_cm("notApis"), True), True)
        delete("httproute", API_NS, "g3marker")
        c.expect("G.3", "another tenant's route on this gateway: not read, not listed", "g3other" in apis_cm("notApis"), False)
        delete("httproute", API_NS, "g3shadow")
        c.expect("G.3", "the route gone: g3a serves again", until(lambda: status("/g3a/get", t), 200, timeout=180), 200)
        # A copy of g3a's request in the tenant's other namespace. The name is taken, so the parent refuses the copy,
        # but its route exists until the parent has checked it. That route has the extension's label: it is an api
        # instance's route, never a hand route, so g3a keeps serving all the time.
        instance(GW_NS, "g3a", "api", {"host": HOST, "path": "/g3a", "rewrite": "/anything/g3a", "service": "orders", "port": "80"})
        copy_route = lambda: c.kc("get", "httproute", "api.g3a", "-n", GW_NS, "--ignore-not-found", "-o", "name", check=False).strip()  # noqa: E731
        seen, bad, end = False, [], time.time() + 60
        while time.time() < end:
            seen = seen or bool(copy_route())
            s = status("/g3a/get", t)
            if s != 200:
                bad.append(s)
        c.expect("G.3", "a copy of g3a's request in another namespace of the tenant: g3a serves all the time", bad, [],
                 f"got {bad}; the copy's route was {'seen' if seen else 'never seen'} while the parent checked it")
        c.expect("G.3", "... the copy is refused, its name is taken",
                 until(lambda: "is already used in tenant team-y" in cm(GW_NS, "api.g3a", "reason"), True, timeout=180), True)
        c.expect("G.3", "... its route goes", until(copy_route, "", timeout=180), "")
        c.expect("G.3", "... and it is never listed as a route that no api instance made", "api.g3a" in apis_cm("notApis"), False)
        delete(TI, GW_NS, "g3a")
        # A backend that is not there, and one that is an ExternalName Service.
        instance(API_NS, "g3m", "api", {"host": HOST, "path": "/g3m", "service": "nope", "port": "80"})
        c.expect("G.3 AC-OPS-2", "a missing Service: listed as invalid",
                 until(lambda: f"{API_NS}/g3m: the Service nope does not exist in namespace {API_NS}" in apis_cm("invalid"), True, timeout=180), True)
        c.expect("G.6 AC-OPS-2", "... and Istio's own word on the route, from its status",
                 until(lambda: f"{API_NS}/g3m: ResolvedRefs is False (BackendNotFound)" in apis_cm("unattached"), True, timeout=180), True)
        c.apply(json.dumps({"apiVersion": "v1", "kind": "Service", "metadata": {"name": "g3ext", "namespace": API_NS},
                            "spec": {"type": "ExternalName", "externalName": f"orders.{API_NS}.svc.cluster.local"}}))
        instance(API_NS, "g3x", "api", {"host": HOST, "path": "/g3x", "rewrite": "/anything/g3x", "service": "g3ext", "port": "80"})
        c.expect("G.3 ADR-0014", "an ExternalName backend the extension did not make: the API is held back",
                 until(lambda: f"{API_NS}/g3x: the backend, Service g3ext, is an ExternalName Service" in apis_cm("refused"), True, timeout=180), True)
        c.expect("G.3 ADR-0014", "... and gets no rule", status("/g3x/get", t), 403)
    finally:
        for name in ("g3a", "g3m", "g3x"):
            delete(TI, API_NS, name)
        delete(TI, GW_NS, "g3a")
        delete("httproute", API_NS, "g3shadow")
        delete("httproute", "team-z-dev", "g3other")
        delete("service", API_NS, "g3ext")
    c.expect("G.3", "cleaned up: no G.3 line left in the status",
             until(lambda: any("g3" in apis_cm(k) for k in ("notApis", "invalid", "unattached", "refused")), False, timeout=180), False)


LOCK_SVC = f"http://orders.{API_NS}.svc.cluster.local"


def accepted(policy, ns=API_NS, field="status"):
    """The WaypointAccepted condition of an AuthorizationPolicy on a Service: its status, or its message."""
    return c.kc("get", "authorizationpolicy", policy, "-n", ns, "-o",
                "jsonpath={.status.conditions[?(@.type=='WaypointAccepted')]." + field + "}", check=False).strip()


def gw_programmed(ns, name="mto-api-gateway-waypoint"):
    return c.kc("get", "gateway", name, "-n", ns, "-o", "jsonpath={.status.conditions[?(@.type=='Programmed')].status}",
                check=False).strip()


TENANT = "tenants.tenantoperator.stakater.com"
SPECIFIC = [{"namespaces": [API_NS], "labels": {"istio.io/use-waypoint": "mto-api-gateway-waypoint"}}]  # as chart/fixture.yaml


def tenant_specific(specific):
    """Set the namespace labels as a platform team does: in team-y's Tenant, which the Multi-Tenant Operator applies.
    In the lab its amd64 image runs emulated on arm64 and its webhook restarts now and then: try for 3 minutes."""
    end = time.time() + 180
    while True:
        try:
            c.kc("patch", TENANT, "team-y", "--type=merge", "-p", json.dumps({"spec": {"namespaces": {"metadata": {"specific": specific}}}}))
            return
        except RuntimeError:
            if time.time() > end:
                raise
            time.sleep(15)


def ns_label(ns, key):
    return c.kc("get", "ns", ns, "-o", "jsonpath={.metadata.labels." + key.replace(".", "\\.") + "}", check=False).strip()


def cleanup(*steps):
    """Run every cleanup step, also after one fails; a failed step is a FAIL, never a silent leftover."""
    for label, fn in steps:
        try:
            fn()
        except Exception as e:  # noqa: BLE001
            c.record("FAIL", "cleanup", label, str(e)[:200])


def label_back(ns, value):
    """Wait for the Tenant's label on ns (value, or none); set it by hand when the Multi-Tenant Operator leaves it."""
    if until(lambda: ns_label(ns, "istio.io/use-waypoint"), value, timeout=120) != value:
        c.kc("label", "ns", ns, f"istio.io/use-waypoint={value}" if value else "istio.io/use-waypoint-", "--overwrite", check=False)


def check_backend_lock():
    """G.4, AC-ISO-5, AC-ISO-7, AC-ISO-11, AC-ISO-12: a backend Service answers only its tenant gateway, except on the
    open paths; the waypoint; an API whose namespace names no waypoint is held back; the team's off and the
    platform's lockedTenants; STRICT mTLS."""
    apis_cm = lambda key: cm(GW_NS, "mto-api-gateway-apis", key)  # noqa: E731
    intr = lambda path, base=LOCK_SVC: c.req(path, pod=c.INTRUDER, host="-", base=base)["status"]  # noqa: E731
    # The Tenant names the waypoint on team-y-api (chart/fixture.yaml); the Multi-Tenant Operator sets the label.
    with open(os.path.join(c.LAB, "chart", "fixture.yaml")) as f:
        c.apply(f.read())
    c.expect("G.4", "the Tenant labels team-y-api with the waypoint's name",
             until(lambda: c.kc("get", "ns", API_NS, "-o", "jsonpath={.metadata.labels.istio\\.io/use-waypoint}", check=False).strip(),
                   "mto-api-gateway-waypoint", timeout=120), "mto-api-gateway-waypoint")
    programmed = lambda ns: c.kc("get", "gateway", "mto-api-gateway-waypoint", "-n", ns, "-o",  # noqa: E731
                                 "jsonpath={.status.conditions[?(@.type=='Programmed')].status}", check=False).strip()
    c.expect("G.4", "the child renders the waypoint in team-y-api, and Istio programs it", until(lambda: programmed(API_NS), "True", timeout=300), "True")
    c.expect("G.4 G.6", "... with its PodMonitor", exists("podmonitor", API_NS, "mto-api-gateway-waypoint"), True)
    # Istio copies the Gateway's infrastructure labels onto what it makes. Template Operator's instance labels there
    # would make Template Operator's webhook refuse every change to them: no scaling, no rollout, no deletion.
    to_labels = lambda kind: sorted(k for k in json.loads(c.kc("get", kind, "mto-api-gateway-waypoint", "-n", API_NS, "-o",  # noqa: E731
                                                                 "jsonpath={.metadata.labels}", check=False).strip() or "{}")
                                    if k.startswith("templates.v2.stakater.com/"))
    c.expect("G.4", "the waypoint's Deployment, Service and ServiceAccount carry no Template Operator label",
             [to_labels(k) for k in ("deployment", "service", "serviceaccount")], [[], [], []])
    want = int(json.loads(c.kc("get", "configmap", "mto-api-gateway-waypoint-infra", "-n", API_NS, "-o", "json"))["data"]
               ["horizontalPodAutoscaler"].split("minReplicas:")[1].split()[0])
    c.expect("G.4", f"the waypoint scales to its minimum, {want} ready pods",
             until(lambda: c.kc("get", "deploy", "mto-api-gateway-waypoint", "-n", API_NS, "-o", "jsonpath={.status.readyReplicas}",
                                check=False).strip(), str(want), timeout=300), str(want))
    c.expect("G.4", "a DENY on Service orders",
             c.kc("get", "authorizationpolicy", "mto-api-gateway-lock-orders", "-n", API_NS, "-o", "jsonpath={.spec.action}", check=False).strip(), "DENY")
    t = orders_token()
    c.expect("G.4 AC-ISO-5", "through the gateway: 200", until(lambda: status("/orders/v2/get", t), 200), 200)
    c.expect("G.4 AC-ISO-5", "intruder, in the mesh, through Service orders: refused by the waypoint",
             until(lambda: intr("/anything/orders/v1"), 403, timeout=120), 403)
    for path in ("/healthz", "/metrics"):
        s = intr(path)
        c.expect("G.4 AC-ISO-5", f"intruder on the open path {path}: reaches the backend", isinstance(s, int) and s != 403, True, f"got {s}")
    c.apply(json.dumps({"apiVersion": "security.istio.io/v1", "kind": "AuthorizationPolicy",
                        "metadata": {"name": "lab-allow-all", "namespace": API_NS},
                        "spec": {"targetRefs": [{"group": "", "kind": "Service", "name": "orders"}], "action": "ALLOW", "rules": [{}]}}))
    try:
        c.expect("G.4 AC-ISO-5", "the admin's ALLOW is bound to the waypoint",
                 until(lambda: accepted("lab-allow-all"), "True", timeout=120), "True")
        c.expect("G.4 AC-ISO-5", "after an admin's ALLOW for every caller on Service orders, intruder is still refused", intr("/anything/orders/v1"), 403)
    finally:
        delete("authorizationpolicy", API_NS, "lab-allow-all")
    ip = c.pod_ip(API_NS, "app=orders")
    c.expect("G.4 AC-ISO-5 Q21", "intruder on an orders pod's IP: reaches the backend (the known limit, ADR-0007)",
             c.plain(f"http://{ip}:8080/anything/x", c.INTRUDER), "200")
    c.expect("G.4 AC-ISO-5 Q21", "outsider, outside the mesh, on Service orders: reaches the backend (the known limit)",
             c.plain(LOCK_SVC + "/anything/x", c.OUTSIDER), "200")
    t4 = tok({"azp": f"g4-{c.RUN}", "allowed_apis": ["api.team-y.g4off", "api.team-y.g4dev"]})
    open_svc = {"apiVersion": "v1", "kind": "Service", "metadata": {"name": "g4open", "namespace": API_NS},
                "spec": {"selector": {"app": "orders"}, "ports": [{"name": "http", "port": 80, "targetPort": 8080}]}}
    try:
        # The team's off: no lock on its Service; the status says so.
        c.apply(json.dumps(open_svc))
        instance(API_NS, "g4off", "api", {"host": HOST, "path": "/g4off", "rewrite": "/anything/g4off", "service": "g4open", "port": "80", "backendLock": "off"})
        c.expect("G.4 AC-ISO-11", "backendLock off: the API serves", until(lambda: status("/g4off/get", t4), 200, timeout=180), 200)
        c.expect("G.4 AC-ISO-11", "... is listed as unlocked",
                 until(lambda: f"{API_NS}/g4off: the team turned the backend lock off" in apis_cm("unlocked"), True), True)
        c.expect("G.4 AC-ISO-11", "... and its Service has no lock: intruder reaches it", intr("/anything/x", "http://g4open." + API_NS + ".svc.cluster.local"), 200)
        # The platform locks team-y: the off is refused, the lock comes back.
        helm_chart(extra="backendLock:\n  lockedTenants: [team-y]\n")
        try:
            c.expect("G.4 AC-ISO-11", "lockedTenants: the request's off is refused, with the reason",
                     until(lambda: cm(API_NS, "api.g4off", "backendLock"), "on: backendLock off is refused: the platform keeps the backend lock on for tenant team-y", timeout=180),
                     "on: backendLock off is refused: the platform keeps the backend lock on for tenant team-y")
            c.expect("G.4 AC-ISO-11", "... the lock is back: intruder refused",
                     until(lambda: intr("/anything/x", "http://g4open." + API_NS + ".svc.cluster.local"), 403, timeout=180), 403)
            c.expect("G.4 AC-ISO-11", "... and the API still serves through the gateway", status("/g4off/get", t4), 200)
        finally:
            helm_chart()
        # A namespace that names no waypoint: the lock can't work, so the API is held back.
        c.apply(json.dumps({"apiVersion": "v1", "kind": "Service", "metadata": {"name": "g4svc", "namespace": "team-y-dev"},
                            "spec": {"selector": {"app": "none"}, "ports": [{"name": "http", "port": 80}]}}))
        instance("team-y-dev", "g4dev", "api", {"host": HOST, "path": "/g4dev", "service": "g4svc", "port": "80"})
        c.expect("G.4 AC-ISO-7", "an API in team-y-dev, which has no waypoint label: held back, with the reason",
                 until(lambda: "team-y-dev/g4dev: the backend lock can't work: namespace team-y-dev has no label istio.io/use-waypoint" in apis_cm("refused"), True, timeout=180), True)
        c.expect("G.4 AC-ISO-7", "... listed under outsideMesh", "team-y-dev/g4dev: namespace team-y-dev has no label istio.io/use-waypoint" in apis_cm("outsideMesh"), True)
        c.expect("G.4 AC-ISO-7", "... and refused for every caller", status("/g4dev/get", t4), 403)
        # A headless Service: its callers get the pods' addresses and skip the waypoint, so the lock can't hold.
        # (A headless Service maps no port: a caller uses the pod's own port.)
        c.apply(json.dumps({"apiVersion": "v1", "kind": "Service", "metadata": {"name": "g4headless", "namespace": API_NS},
                            "spec": {"clusterIP": "None", "selector": {"app": "orders"}, "ports": [{"name": "http", "port": 8080}]}}))
        instance(API_NS, "g4headless", "api", {"host": HOST, "path": "/g4headless", "rewrite": "/anything/g4headless", "service": "g4headless", "port": "8080"})
        c.expect("G.4 ADR-0007", "an API on a headless Service: held back, with the reason",
                 until(lambda: f"{API_NS}/g4headless: the Service g4headless is headless" in apis_cm("refused"), True, timeout=180), True)
        c.expect("G.4 ADR-0007", "... listed under lockBypass", f"{API_NS}/g4headless: the Service g4headless is headless" in apis_cm("lockBypass"), True)
        th = tok({"azp": f"g4h-{c.RUN}", "allowed_apis": ["api.team-y.g4headless"]})
        c.expect("G.4 ADR-0007", "... and refused for a caller with its role", status("/g4headless/get", th), 403)
        c.expect("G.4 ADR-0007", "red control: intruder, in the mesh, through the headless Service reaches the backend (why it is held back)",
                 intr("/anything/x", "http://g4headless." + API_NS + ".svc.cluster.local:8080"), 200)
        # STRICT mTLS for team-y: callers outside the mesh refused on every path; the gateway and the probes pass.
        pod = c.kc("get", "pod", "-n", API_NS, "-l", "app=orders", "-o", "jsonpath={.items[0].metadata.name}")
        restarts = c.kc("get", "pod", pod, "-n", API_NS, "-o", "jsonpath={.status.containerStatuses[0].restartCount}")
        helm_chart(extra="backendLock:\n  strictMtlsTenants: [team-y]\n")
        try:
            c.expect("G.4 AC-ISO-12", "STRICT: a PeerAuthentication on the pods of Service orders",
                     until(lambda: exists("peerauthentication", API_NS, "mto-api-gateway-lock-orders"), True, timeout=180), True)
            time.sleep(8)
            for who, url in [("Service /metrics", LOCK_SVC + "/metrics"), ("Service API path", LOCK_SVC + "/anything/x"),
                             ("pod IP", f"http://{ip}:8080/anything/x")]:
                st = c.plain(url, c.OUTSIDER)
                c.expect("G.4 AC-ISO-12", f"STRICT: outsider on the {who}: refused", st.startswith("ERR"), True, f"got {st}")
            c.expect("G.4 AC-ISO-12", "STRICT: the gateway still gets 200", status("/orders/v2/get", t), 200)
            time.sleep(15)
            ready = c.kc("get", "pod", pod, "-n", API_NS, "-o", "jsonpath={.status.containerStatuses[0].ready}/{.status.containerStatuses[0].restartCount}")
            c.expect("G.4 AC-ISO-12", "STRICT: kubelet probes pass (ready, no restart)", ready, f"true/{restarts}")
        finally:
            helm_chart()
        c.expect("G.4 AC-ISO-12", "STRICT off again: no PeerAuthentication",
                 until(lambda: exists("peerauthentication", API_NS, "mto-api-gateway-lock-orders"), False, timeout=180), False)
    finally:
        delete(TI, API_NS, "g4off")
        delete(TI, "team-y-dev", "g4dev")
        delete(TI, API_NS, "g4headless")
        delete("service", API_NS, "g4open")
        delete("service", API_NS, "g4headless")
        delete("service", "team-y-dev", "g4svc")
    c.expect("G.4", "cleaned up: the waypoint of team-y-dev goes with its last lock",
             until(lambda: exists("gateway", "team-y-dev", "mto-api-gateway-waypoint"), False, timeout=180), False)
    c.expect("G.4", "... with the Deployment Istio made for it (garbage collection is not refused)",
             until(lambda: exists("deployment", "team-y-dev", "mto-api-gateway-waypoint"), False, timeout=180), False)
    c.expect("G.4", "... and the one of team-y-api stays", programmed(API_NS), "True")


def check_waypoints():
    """G.4, AC-ISO-7: a namespace that keeps a waypoint of its own (backendLock.existingWaypoints), and an idle waypoint
    (a namespace whose label names the extension's waypoint, with no locked API there)."""
    apis_cm = lambda key: cm(GW_NS, "mto-api-gateway-apis", key)  # noqa: E731
    intr = lambda path, base=LOCK_SVC: c.req(path, pod=c.INTRUDER, host="-", base=base)["status"]  # noqa: E731
    t = orders_token()
    own = {"apiVersion": "gateway.networking.k8s.io/v1", "kind": "Gateway",
           "metadata": {"name": "team-wp", "namespace": API_NS, "labels": {"istio.io/waypoint-for": "service"}},
           "spec": {"gatewayClassName": "istio-waypoint", "listeners": [{"name": "mesh", "port": 15008, "protocol": "HBONE"}]}}
    try:
        c.apply(json.dumps(own))
        c.expect("G.4", "team-y-api's own waypoint team-wp is Programmed", until(lambda: gw_programmed(API_NS, "team-wp"), "True", timeout=180), "True")
        tenant_specific([{"namespaces": [API_NS], "labels": {"istio.io/use-waypoint": "team-wp"}}])
        c.expect("G.4", "the Tenant labels team-y-api with team-wp",
                 until(lambda: ns_label(API_NS, "istio.io/use-waypoint"), "team-wp", timeout=120), "team-wp")
        helm_chart(extra=f"backendLock:\n  existingWaypoints:\n    {API_NS}: team-wp\n")
        c.expect("G.4", "existingWaypoints: the extension makes no waypoint in team-y-api",
                 until(lambda: exists("gateway", API_NS, "mto-api-gateway-waypoint"), False, timeout=180), False)
        c.expect("G.4", "... the lock binds to team-wp", until(lambda: accepted("mto-api-gateway-lock-orders", field="message"),
                                                              f"bound to {API_NS}/team-wp", timeout=120), f"bound to {API_NS}/team-wp")
        c.expect("G.4 AC-ISO-5", "... intruder through Service orders: refused", until(lambda: intr("/anything/orders/v1"), 403, timeout=90), 403)
        c.expect("G.4 AC-ISO-5", "... the gateway gets 200", until(lambda: status("/orders/v2/get", t), 200), 200)
        c.expect("G.4", "... orders is not in outsideMesh", f"{API_NS}/orders" in apis_cm("outsideMesh"), False)
        # The label names the extension's waypoint again, while existingWaypoints still says team-wp.
        tenant_specific(SPECIFIC)
        until(lambda: ns_label(API_NS, "istio.io/use-waypoint"), "mto-api-gateway-waypoint", timeout=120)
        c.expect("G.4 AC-ISO-7", "a label that names another waypoint than existingWaypoints: held back, in outsideMesh",
                 until(lambda: f"the labels of namespace {API_NS} name the waypoint" in apis_cm("outsideMesh"), True, timeout=180), True)
    finally:
        cleanup(("the Tenant's labels back", lambda: tenant_specific(SPECIFIC)),
                ("team-y-api's label back", lambda: label_back(API_NS, "mto-api-gateway-waypoint")),
                ("the lab values back", helm_chart),
                ("team-wp deleted", lambda: delete("gateway", API_NS, "team-wp")))
    c.expect("G.4", "restored: the extension's waypoint in team-y-api is Programmed", until(lambda: gw_programmed(API_NS), "True", timeout=240), "True")
    c.expect("G.4", "... and orders serves again", until(lambda: status("/orders/v2/get", t), 200, timeout=120), 200)
    # An idle waypoint: team-y-dev's label names the extension's waypoint, and no locked API is there.
    try:
        tenant_specific(SPECIFIC + [{"namespaces": ["team-y-dev"], "labels": {"istio.io/use-waypoint": "mto-api-gateway-waypoint"}}])
        c.expect("G.4", "the Tenant labels team-y-dev with the waypoint's name",
                 until(lambda: ns_label("team-y-dev", "istio.io/use-waypoint"), "mto-api-gateway-waypoint", timeout=120), "mto-api-gateway-waypoint")
        c.expect("G.4", "idle: a waypoint in team-y-dev, whose label names it, with no API there",
                 until(lambda: gw_programmed("team-y-dev"), "True", timeout=240), "True")
        c.expect("G.4", "... listed under idleWaypoints",
                 until(lambda: apis_cm("idleWaypoints").startswith("team-y-dev: its label istio.io/use-waypoint names mto-api-gateway-waypoint"),
                       True, timeout=120), True)
        # Another Service there: the idle waypoint has no policy, so a call is never refused by a lock.
        c.apply(json.dumps({"apiVersion": "v1", "kind": "Service", "metadata": {"name": "idlesvc", "namespace": "team-y-dev"},
                            "spec": {"selector": {"app": "none"}, "ports": [{"name": "http", "port": 80, "targetPort": 8080}]}}))
        got = c.plain("http://idlesvc.team-y-dev.svc.cluster.local/get", c.INTRUDER).strip()
        c.expect("G.4", "... a call to another Service behind it is not refused by a lock (no endpoints, no 403)", got[-3:] != "403", True, f"got {got[-60:]}")
    finally:
        cleanup(("idlesvc deleted", lambda: delete("service", "team-y-dev", "idlesvc")),
                ("the Tenant's labels back", lambda: tenant_specific(SPECIFIC)),
                ("team-y-dev's label removed", lambda: label_back("team-y-dev", "")))
    c.expect("G.4", "label removed: the idle waypoint goes",
             until(lambda: exists("gateway", "team-y-dev", "mto-api-gateway-waypoint"), False, timeout=240), False)


def check_waypoint_ready():
    """ADR-0007: the lock while a waypoint starts (Istio has not bound the Service: calls skip it, listed in
    lockNotReady) and while it has no ready pod (other callers fail, the gateway still serves, the Service stays bound)."""
    apis_cm = lambda key: cm(GW_NS, "mto-api-gateway-apis", key)  # noqa: E731
    bound = lambda ns, svc: c.kc("get", "svc", svc, "-n", ns, "-o",  # noqa: E731
                                 "jsonpath={.status.conditions[?(@.type=='istio.io/WaypointBound')].status}", check=False).strip()
    intr = lambda base: c.req("/anything/x", pod=c.INTRUDER, host="-", base=base)["status"]  # noqa: E731
    dev = "team-y-dev"
    # A waypoint that starts. A quota of no pods keeps it from starting, so the window lasts as long as the check needs.
    quota = {"apiVersion": "v1", "kind": "ResourceQuota", "metadata": {"name": "lab-no-pods", "namespace": dev}, "spec": {"hard": {"pods": "0"}}}
    try:
        c.apply(json.dumps(quota))
        c.apply(json.dumps({"apiVersion": "v1", "kind": "Service", "metadata": {"name": "wpsvc", "namespace": dev},
                            "spec": {"selector": {"app": "none"}, "ports": [{"name": "http", "port": 80, "targetPort": 8080}]}}))
        instance(dev, "wpnr", "api", {"host": HOST, "path": "/wpnr", "service": "wpsvc", "port": "80"})
        tenant_specific(SPECIFIC + [{"namespaces": [dev], "labels": {"istio.io/use-waypoint": "mto-api-gateway-waypoint"}}])
        c.expect("ADR-0007", "a new waypoint with no pod yet: Istio has not bound the Service to it",
                 until(lambda: bound(dev, "wpsvc"), "False", timeout=240), "False")
        line = f"{dev}/wpsvc (wpnr): Istio has not bound the Service to its waypoint (WaypointIsNotReady), so calls to it skip the backend lock until it does"
        c.expect("ADR-0007", "... the tenant's status lists it in lockNotReady", until(lambda: apis_cm("lockNotReady"), line, timeout=240), line)
        c.expect("ADR-0007", "... and the API is served all the same (holding it back would not stop direct calls)",
                 f"{dev}/wpnr:" in apis_cm("apis"), True)
        c.kc("delete", "resourcequota", "lab-no-pods", "-n", dev)
        c.expect("ADR-0007", "the waypoint starts: Istio binds the Service", until(lambda: bound(dev, "wpsvc"), "True", timeout=900), "True")
        c.expect("ADR-0007", "... and the line goes (Template Operator reads the Service's status again)",
                 until(lambda: apis_cm("lockNotReady"), "", timeout=240), "")
    finally:
        cleanup(("the quota deleted", lambda: c.kc("delete", "resourcequota", "lab-no-pods", "-n", dev, "--ignore-not-found")),
                ("wpnr deleted", lambda: delete(TI, dev, "wpnr")),
                ("wpsvc deleted", lambda: delete("service", dev, "wpsvc")),
                ("the Tenant's labels back", lambda: tenant_specific(SPECIFIC)),
                ("team-y-dev's label removed", lambda: label_back(dev, "")))
    # The waypoint of team-y-api with no ready pod.
    t = orders_token()
    pods = c.kc("get", "deploy", "mto-api-gateway-waypoint", "-n", API_NS, "-o", "jsonpath={.spec.replicas}").strip()
    c.kc("scale", "deploy", "mto-api-gateway-waypoint", "-n", API_NS, "--replicas=0")
    try:
        c.expect("ADR-0007", "a waypoint with no ready pod: intruder's call to Service orders fails (fail closed)",
                 until(lambda: str(intr(LOCK_SVC)).startswith("ERR"), True, timeout=120), True)
        c.expect("ADR-0007", "... the API still serves through the gateway", status("/orders/v2/get", t), 200)
        c.expect("ADR-0007", "... Istio keeps the Service bound, so lockNotReady can't show it (the alert does)",
                 (bound(API_NS, "orders"), apis_cm("lockNotReady")), ("True", ""))
    finally:
        c.kc("scale", "deploy", "mto-api-gateway-waypoint", "-n", API_NS, f"--replicas={pods}")
    c.expect("ADR-0007", f"the waypoint back with {pods} ready pods",
             until(lambda: c.kc("get", "deploy", "mto-api-gateway-waypoint", "-n", API_NS, "-o", "jsonpath={.status.readyReplicas}",
                                check=False).strip(), pods, timeout=300), pods)
    c.expect("ADR-0007", "... intruder refused by the lock again", until(lambda: intr(LOCK_SVC), 403, timeout=120), 403)


CHECKS = [check_rendered, check_tokens, check_headers, check_rule, check_paths, check_operations, check_api_issuers,
          check_edges, check_api_refusals, check_second_request, check_admission, check_no_adoption, check_lifecycle,
          check_strict, check_tenant_rights, check_injection, check_settings, check_external, check_ratelimit, check_routes,
          check_backend_lock, check_waypoints, check_waypoint_ready, check_gateway_lifecycle]
EXTRA = [check_scale]  # run only when named in --only


def main():
    istio, only, skip = c.args()
    c.apply(c.kc("create", "configmap", "lab-client", "-n", c.OUTSIDER[0],
                 "--from-file=client.py=" + os.path.join(HERE, "client.py"), "--dry-run=client", "-o", "yaml"))
    c.run(CHECKS + [x for x in EXTRA if x.__name__.replace("check_", "") in only], only, skip,
          f"Drop 1 lab results, Istio {istio}", f"results-{istio}-drop1")


if __name__ == "__main__":
    main()
