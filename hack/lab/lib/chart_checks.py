#!/usr/bin/env python3
"""The drop-1 checks: the bootstrap chart, rendered by Template Operator, on the kind lab. Run by `lab.sh chart-test`
after `lab.sh chart`.

  chart_checks.py [--istio VERSION] [--only name,name] [--skip name,name]

Tenant team-y asked for its gateway (team-y-gw) and published two APIs (team-y-api): orders, every path under
/orders/v2, and payments, one exact operation on the same host. Every call goes from the outsider pod (outside the
mesh, as the router) to the gateway's Service over HTTPS, with the API's host as SNI and Host. Each denial is paired
with an allow. Results: hack/lab/.state/results-<istio>-drop1.md.
"""
import base64, calendar, json, os, re, subprocess, sys, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import checks as c  # noqa: E402  the runner's helpers: kc, apply, tok, client, record, expect, RESULTS

GW = "https://mto-api-gateway-istio.team-y-gw.svc.cluster.local"
HOST = "orders.team-y.apis.example.com"
GW_NS, API_NS = "team-y-gw", "team-y-api"
TI = "templateinstances.templates.v2.stakater.com"
# The images the checks run (story DX.5): approved or exempt in docs/test-images.md, which hack/check_images.py checks.
# go-httpbin echoes the request at /anything; the Python image runs lib/client.py and lib/ext_server.py, and has no
# shell and no sleep, so its pods wait in Python (WAIT). Pods that admission refuses, and dry runs, name IDLE_IMAGE:
# they never start, and a pod that a check does create only has to exist.
ECHO_IMAGE = "ghcr.io/mccutchen/go-httpbin:2.15.0@sha256:24528cf5229d0b70065ac27e6c9e4d96f5452a84a3ce4433e56573c18d96827a"
PYTHON_IMAGE = "registry.access.redhat.com/hi/python:3.12@sha256:8d57908dc9803b7de941083cbad2383f897edead5e301d5918395ffd3fba9b19"
IDLE_IMAGE = "registry.access.redhat.com/ubi9/ubi-micro:9.9-1794478307@sha256:dbd325b96bcd432dd42816d31412bdf1dc0fb973b79ed310344bc23c76c068db"
WAIT = ["python3", "-c", "import threading; threading.Event().wait()"]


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


def denied(stderr):
    """An admission refusal: a webhook says "denied the request", a ValidatingAdmissionPolicy "denied request"."""
    return "denied the request" in stderr or "denied request" in stderr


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
    # AC-ISO-3: bank, a caller of the lab's other tenant's API, and shop on the same path.
    c.expect("AC-ISO-3", "bank, with only team-z's API role (api.team-z.billing.gold): 403 on orders",
             status(p, tok({"azp": f"bank-{c.RUN}", "allowed_apis": ["api.team-z.billing.gold"]})), 403)
    c.expect("AC-ISO-3", "... shop (api.team-y.orders.silver): 200 on the same path", status(p, orders_token()), 200)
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
    """G.1 ADR-0002 AC-LIFE-5: a tenant has one gateway; a second request gets only a status that names the owner; a
    request in a namespace of no tenant renders nothing; the owner deleted, the second request owns the gateway."""
    saved = json.loads(c.kc("get", TI, "api-gateway", "-n", GW_NS, "-o", "json"))
    skipped = lambda key: cm("mto-api-gateways", "mto-extension-api-gateway-skipped-tenants", key.replace(".", "\\."))  # noqa: E731
    instance(API_NS, "extra", "api-gateway", {"version": "1.0.0"})
    instance(PROBE_NS, "stray-request", "api-gateway", {"version": "1.0.0"})
    try:
        st = until(lambda: cm(API_NS, "mto-api-gateway-status.extra"), "refused")
        why = cm(API_NS, "mto-api-gateway-status.extra", "reason")
        c.expect("ADR-0002 AC-LIFE-5", f"a second gateway request: refused, its reason names the owner {GW_NS}/api-gateway, no Gateway in its namespace",
                 (st, f"already has its API gateway, from TemplateInstance {GW_NS}/api-gateway" in why, exists("gateway", API_NS, "mto-api-gateway")),
                 ("refused", True, False), why[:140])
        line = until(lambda: skipped(f"request.{PROBE_NS}.stray-request"),
                     f"namespace {PROBE_NS} does not belong to a tenant that may request an API gateway", timeout=180)
        c.expect("AC-LIFE-5", f"a request in {PROBE_NS}, a namespace of no tenant: the parent lists it as refused", line,
                 f"namespace {PROBE_NS} does not belong to a tenant that may request an API gateway")
        c.expect("AC-LIFE-5", "... and Template Operator renders nothing for it (not a target namespace)",
                 (exists("gateway", PROBE_NS, "mto-api-gateway"), exists("configmap", PROBE_NS, "mto-api-gateway-status.stray-request")), (False, False))
        delete(TI, GW_NS, "api-gateway")
        moved = until(lambda: (cm(API_NS, "mto-api-gateway-status.extra"), exists("gateway", API_NS, "mto-api-gateway"),
                               exists("gateway", GW_NS, "mto-api-gateway")), ("ok", True, False), timeout=300)
        c.expect("AC-LIFE-5", f"the owner deleted: extra owns the gateway, and {API_NS} gets it", moved, ("ok", True, False))
    finally:
        cleanup(("extra deleted", lambda: delete(TI, API_NS, "extra")),
                ("stray-request deleted", lambda: delete(TI, PROBE_NS, "stray-request")),
                ("team-y-gw's request put back", lambda: exists(TI, GW_NS, "api-gateway") or c.apply(json.dumps(
                    {"apiVersion": saved["apiVersion"], "kind": saved["kind"], "metadata": {"name": "api-gateway", "namespace": GW_NS},
                     "spec": saved["spec"]}))))
    back = until(lambda: (exists("gateway", API_NS, "mto-api-gateway"), cm(GW_NS, "mto-api-gateway-status.api-gateway"),
                          status("/orders/v2/get", orders_token())), (False, "ok", 200), timeout=300)
    c.expect("AC-LIFE-5", f"put back: {GW_NS}'s request owns the gateway again, and orders serves", back, (False, "ok", 200))


# The lab's Template Operator (lab.sh chart-test sets it): the one the Multi-Tenant Operator ships, or the one built
# from TO_SRC, the default.
TO_SA = os.environ.get("TO_SA") or "system:serviceaccount:template-operator-v2-system:template-operator-v2-controller-manager"


def admission_as(user, manifest):
    p = subprocess.run(["kubectl", "apply", "--dry-run=server", "--as", user, "-f", "-"], input=json.dumps(manifest),
                       capture_output=True, text=True)
    return p.returncode != 0, p.stderr.strip()


def platform_apply(text):
    """Apply as Template Operator: an object in a tenant namespace that admission refuses to every other writer (G.8),
    as one made before the chart was installed."""
    c.kc("apply", "--as", TO_SA, "--as-group", "system:masters", "-f", "-", stdin=text)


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
            ("AC-ISO-9", "a gateway request that sets tenantOf", gw("probe", [("version", "1.0.0"), ("tenantOf", '{"team-y-api": "team-z"}')]), True, "a gateway request sets only these parameters"),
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
    # Two policies refuse it (reserved-names and tenant-kinds); the API server reports either one.
    c.expect("G.8", "an admin creates a route api.early in a tenant namespace: refused (reserved name, or a Gateway API object)",
             (refused, "reserved for the API gateway extension" in err or "only the API gateway extension makes a HTTPRoute" in err),
             (True, True), err[-140:] or "accepted")
    # The same name on a ConfigMap: only the reserved-names policy can refuse it, so this row tests that policy alone.
    early_cm = {"apiVersion": "v1", "kind": "ConfigMap", "data": {"x": "y"}, "metadata": {"name": "api.early", "namespace": API_NS}}
    refused, err = admission_error(early_cm)
    c.expect("G.8", "an admin creates a ConfigMap api.early in a tenant namespace: refused (reserved name)",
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


def try_change(args, revert_probe, want_back):
    """An admin's change: "refused" at admission, "reverted" by Template Operator, "kept", or "error" (NotFound, a
    broken call), with the detail."""
    p = subprocess.run(["kubectl", *args], capture_output=True, text=True, timeout=300)
    if p.returncode != 0:
        return ("refused" if denied(p.stderr) else "error"), p.stderr.strip()[-120:]
    got = until(revert_probe, want_back, timeout=120)
    return ("reverted" if got == want_back else "kept"), str(got)[:120]


def check_strict():
    """ADR-0008, sync strict: a rendered object can't be changed or removed for good, not even by an admin."""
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
    c.record("INFO", "G.8", "the owner has the right pods/exec in the gateway namespace (RBAC); admission refuses it on gateway pods",
             f"can-i create pods/exec: {can('create', 'pods/exec')}")
    pod = c.kc("get", "pod", "-n", GW_NS, "-l", "gateway.networking.k8s.io/gateway-name=mto-api-gateway", "-o",
               "jsonpath={.items[0].metadata.name}").strip()
    p = subprocess.run(["kubectl", "--as", "dave", "exec", "-n", GW_NS, pod, "--", "pilot-agent", "version"], capture_output=True, text=True)
    c.expect("AC-ISO-6", "the owner execs into a gateway pod: refused at admission", "may not exec" in p.stderr, True, p.stderr.strip()[-160:])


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
    c.expect("G.7", "put back: orders serves again", until(lambda: status("/orders/v2/get", orders_token()), 200, timeout=300), 200)
    # istiod sets Programmed when it first sees the Gateway; when the pods start late (a slow quota webhook), it says
    # AddressNotAssigned and, on Istio 1.30.8, does not set it again once they run. The gateway serves all the same.
    prog = until(lambda: c.kc("get", "gateway", "mto-api-gateway", "-n", GW_NS, "-o",
                              "jsonpath={.status.conditions[?(@.type=='Programmed')].status}", check=False).strip(), "True", timeout=60)
    if prog == "True":
        c.record("PASS", "G.7", "put back: the gateway is Programmed again", "got True")
    else:
        c.record("INFO", "G.7", "put back: the gateway serves, but Istio's Programmed status stays as it was before its pods ran",
                 c.kc("get", "gateway", "mto-api-gateway", "-n", GW_NS, "-o",
                      "jsonpath={.status.conditions[?(@.type=='Programmed')].message}", check=False).strip()[-160:])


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


def roles_of(value):
    """x-roles as the backend gets it: Envoy writes a list claim as base64 JSON."""
    try:
        return json.loads(base64.b64decode(value or ""))
    except ValueError:
        return value


def check_caller_headers():
    """G.34 AC-AUTH-4 AC-KNOB-3: a team turns the caller headers off (callerHeaders, version 1.4.0); a claim header stays."""
    saved = json.loads(c.kc("get", TI, "api-gateway", "-n", GW_NS, "-o", "json"))
    mine = f"cid-{c.RUN}"
    forged = ["x-sub:forged", "x_sub:forged2", "x-roles:admin", "x_roles:admin2", "x-client:forged3"]
    ra_headers = lambda: sorted(set(c.kc("get", "requestauthentication", "mto-api-gateway-jwt", "-n", GW_NS, "-o",  # noqa: E731
                                         "jsonpath={.spec.jwtRules[*].outputClaimToHeaders[*].header}", check=False).split()))

    def call():  # a valid token that also sends forged copies: the status, and what the backend got
        r = req("/orders/v2/headers", orders_token(client_id=mine), headers=forged)
        h = r.get("headers") or {}
        return (r["status"], c.hv(h, "x-sub"), h.get("x_sub"), roles_of(c.hv(h, "x-roles")), h.get("x_roles"), c.hv(h, "x-client"))

    def seen(got):
        return (f"status {got[0]}; the backend got x-sub={got[1]}, x_sub={got[2]}, x-roles={got[3]}, x_roles={got[4]}, "
                f"x-client={got[5]}; sent: {', '.join(forged)}")
    try:
        instance(GW_NS, "api-gateway", "api-gateway", {"version": "1.4.0", "claimHeaders": "client_id=x-client", "callerHeaders": "off"})
        c.expect("G.34", "team-y on 1.4.0: its policy renders from api-gateway-policy-v1-4-0",
                 until(child_ref, "api-gateway-policy-v1-4-0", timeout=180), "api-gateway-policy-v1-4-0")
        # The lab's chart has telemetry.defaultAccessLog envoy, so the status also lists the platform's default log.
        want = "claimHeaders: client_id=x-client\naccessLog: envoy (platform default)\ncallerHeaders: off"
        c.expect("G.34", "the status lists claimHeaders, the default accessLog and callerHeaders: off",
                 until(lambda: cm(GW_NS, "mto-api-gateway-apis", "settings"), want, timeout=180), want)
        c.expect("G.34", "callerHeaders off: the RequestAuthentication sets only the claim header x-client",
                 until(ra_headers, ["x-client"]), ["x-client"])
        want = (200, None, None, None, None, mine)
        got = until(call, want)
        c.expect("AC-AUTH-4", "callerHeaders off: 200, and the backend gets no x-sub, x_sub, x-roles or x_roles, forged or "
                 "from the token; x-client is the token's client_id", got, want, seen(got))
        # The names stay reserved: a claim header can't take x-sub, also with the headers off.
        instance(GW_NS, "api-gateway", "api-gateway", {"version": "1.4.0", "claimHeaders": "client_id=x-sub", "callerHeaders": "off"})
        why = until(lambda: cm(GW_NS, "mto-api-gateway-apis", "refusedSettings").startswith("claimHeaders: header x-sub can't be set"), True)
        c.expect("AC-KNOB-3", "callerHeaders off and claimHeaders client_id=x-sub: refused, x-sub stays reserved", why, True,
                 cm(GW_NS, "mto-api-gateway-apis", "refusedSettings")[:160])
        # The refused claimHeaders keeps its default, none: the policy maps no header, and the filter no longer removes x-client.
        c.expect("AC-KNOB-3", "... and the RequestAuthentication maps no header",
                 until(lambda: (exists("requestauthentication", GW_NS, "mto-api-gateway-jwt"), ra_headers()), (True, [])), (True, []))
        # The previous step's gateway also gives no x-sub, so wait for what only this one does: the forged x-client passes.
        want = (200, None, None, None, None, "forged3")
        got = until(call, want)
        c.expect("AC-KNOB-3", "... and once the gateway has it (the forged x-client passes), the backend still gets no x-sub, "
                 "forged or from the token", got, want, seen(got))
        # On again: both from the token, as before.
        instance(GW_NS, "api-gateway", "api-gateway", {"version": "1.4.0", "claimHeaders": "client_id=x-client", "callerHeaders": "on"})
        want = (200, f"shop-{c.RUN}", None, ["api.team-y.orders.silver"], None, mine)
        got = until(call, want, timeout=120)
        c.expect("AC-AUTH-4", "callerHeaders on: 200, and x-sub and x-roles are the token's, not the forged copies", got, want, seen(got))
    finally:
        c.apply(json.dumps({"apiVersion": saved["apiVersion"], "kind": saved["kind"],
                            "metadata": {"name": "api-gateway", "namespace": GW_NS}, "spec": saved["spec"]}))
    back = until(lambda: (child_ref(), cm(GW_NS, "mto-api-gateway-apis", "settings")), ("api-gateway-policy-v1-0-0", ""), timeout=180)
    c.expect("G.34", "team-y back on 1.0.0 with no settings", back, ("api-gateway-policy-v1-0-0", ""))
    got = until(lambda: c.hv(req("/orders/v2/headers", orders_token()).get("headers") or {}, "x-sub"), f"shop-{c.RUN}")
    c.expect("AC-AUTH-4", "... and x-sub comes from the token again", got, f"shop-{c.RUN}")


def check_default_log():
    """G.37 AC-KNOB-4: the platform's default access log, for a request on 1.4.0 with no accessLog; off turns it off."""
    params = json.loads(c.kc("get", "templates.templates.v2.stakater.com", "mto-extension-api-gateway-parent", "-n", "mto-api-gateways",
                             "-o", "json"))["spec"]["parameters"]
    team = next(p["value"] for p in params if p["name"] == "teamSettings")  # type: object, so kubectl gives a dict
    if not c.expect("G.37", "the release's telemetry.defaultAccessLog is envoy (hack/lab/chart/values.yaml; run lab.sh chart)",
                    team.get("defaultLog"), "envoy"):
        return
    saved = json.loads(c.kc("get", TI, "api-gateway", "-n", GW_NS, "-o", "json"))
    tel = lambda: c.kc("get", "telemetry.telemetry.istio.io", "mto-api-gateway-telemetry", "-n", GW_NS, "--ignore-not-found",  # noqa: E731
                       "-o", "jsonpath={.spec.accessLogging[*].providers[*].name}", check=False).strip()
    last = {}

    def call(probe, window):  # one call with a probe in its path: the status, and whether the gateway pod logged it
        last["code"] = status(f"/orders/v2/get?probe={probe}", orders_token())
        # Envoy flushes the access log about once a second: read the log until the line is there or the window ends,
        # so a line that comes is found, and "not logged" is read only after the whole window.
        end = time.time() + window
        while True:
            last["line"] = next((line for line in gateway_logs().splitlines() if f"probe={probe}" in line), "")
            if last["line"] or time.time() >= end:
                return last["code"], bool(last["line"])
            time.sleep(1)

    def seen():
        return f"status {last.get('code')}; log line: {last.get('line') or 'none'}"[:400]
    try:
        # team-y on 1.4.0 with no accessLog.
        instance(GW_NS, "api-gateway", "api-gateway", {"version": "1.4.0"})
        c.expect("G.37", "team-y on 1.4.0: its policy renders from api-gateway-policy-v1-4-0",
                 until(child_ref, "api-gateway-policy-v1-4-0", timeout=180), "api-gateway-policy-v1-4-0")
        want = "accessLog: envoy (platform default)"
        c.expect("AC-KNOB-4", "no accessLog on 1.4.0: the status says accessLog: envoy (platform default)",
                 until(lambda: cm(GW_NS, "mto-api-gateway-apis", "settings"), want, timeout=180), want)
        c.expect("AC-KNOB-4", "Telemetry mto-api-gateway-telemetry sends the access log to envoy", until(tel, "envoy"), "envoy")
        got = until(lambda: call(f"{c.RUN}dl{time.time_ns()}", 10), (200, True))
        c.expect("AC-KNOB-4", "the platform's default: a call is a line in the gateway pod's log", got, (200, True), seen())
        # accessLog off: no Telemetry, nothing logged.
        instance(GW_NS, "api-gateway", "api-gateway", {"version": "1.4.0", "accessLog": "off"})
        gone = until(lambda: (exists("telemetry.telemetry.istio.io", GW_NS, "mto-api-gateway-telemetry"),
                              cm(GW_NS, "mto-api-gateway-apis", "settings")), (False, ""))
        c.expect("AC-KNOB-4", "accessLog off: the Telemetry goes and the status lists no access log", gone, (False, ""))
        # The proxy drops the log within seconds: wait for a call that is not logged, then make one more.
        until(lambda: call(f"{c.RUN}off{time.time_ns()}", 3), (200, False))
        time.sleep(5)
        got = call(f"{c.RUN}off{time.time_ns()}", 3)
        c.expect("AC-KNOB-4", "accessLog off: a call is not in the gateway pod's log", got, (200, False), seen())
    finally:
        c.apply(json.dumps({"apiVersion": saved["apiVersion"], "kind": saved["kind"],
                            "metadata": {"name": "api-gateway", "namespace": GW_NS}, "spec": saved["spec"]}))
    back = until(lambda: (child_ref(), exists("telemetry.telemetry.istio.io", GW_NS, "mto-api-gateway-telemetry")),
                 ("api-gateway-policy-v1-0-0", False), timeout=180)
    c.expect("G.37", "team-y back on 1.0.0: no default log, no Telemetry", back, ("api-gateway-policy-v1-0-0", False))


ORDERS_CLUSTER = f"outbound|80||orders.{API_NS}.svc.cluster.local"


def orders_idle():
    """Each gateway pod's idle timeout for orders, from its config_dump: "" for none (Envoy's default, 1 hour), "none"
    for no cluster, "ERR" for no answer."""
    out = []
    for pod in gw_pods():
        dump = c.kc("exec", "-n", GW_NS, pod, "-c", "istio-proxy", "--", "pilot-agent", "request", "GET",
                    "config_dump?resource=dynamic_active_clusters", check=False)
        try:
            configs = json.loads(dump[dump.index("{"):])["configs"]
        except (ValueError, KeyError):
            out.append("ERR")
            continue
        cl = next((x["cluster"] for x in configs if x.get("cluster", {}).get("name") == ORDERS_CLUSTER), None)
        opts = (cl or {}).get("typed_extension_protocol_options", {}).get("envoy.extensions.upstreams.http.v3.HttpProtocolOptions", {})
        out.append(opts.get("common_http_protocol_options", {}).get("idle_timeout", "") if cl else "none")
    return out


def gateway_conns(t0, pods):
    """How long, in ms, each connection from these gateway pods to orders lasted, from ztunnel's log: the connections
    that ended since t0. ztunnel carries them (HBONE), so it sees when they close."""
    out = []
    for pod in c.kc("get", "pod", "-n", "istio-system", "-l", "app=ztunnel", "-o", "jsonpath={.items[*].metadata.name}").split():
        log = c.kc("logs", "-n", "istio-system", pod, f"--since={int(time.time() - t0) + 60}s", check=False)
        for line in log.splitlines():
            m = re.search(r'(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?)Z\s+info\s+access\s+connection complete.*'
                          r'src\.workload="([^"]*)".*dst\.service="orders\.' + API_NS + r'\.svc\.[^"]*".*duration="(\d+)ms"', line)
            if not m or m.group(2) not in pods:
                continue
            stamp, _, frac = m.group(1).partition(".")
            end = calendar.timegm(time.strptime(stamp, "%Y-%m-%dT%H:%M:%S")) + float("0." + (frac or "0"))
            if end >= t0:
                out.append(int(m.group(3)))
    return sorted(out)


def check_idle():
    """G.41 AC-OPS-10: on 1.4.0 the backend closes the gateway's idle connections to orders; on 1.5.0 the gateway closes
    them after gateway.backendIdleTimeout (4 s), first, and a caller that pauses 5 s between calls gets only 200."""
    probe = {"apiVersion": "templates.v2.stakater.com/v2alpha1", "kind": "TemplateInstance", "metadata": {"name": "probe", "namespace": API_NS},
             "spec": {"templateRef": {"name": "api-gateway", "namespace": "mto-api-gateways"}, "parameters": [{"name": "version", "value": "1.5.0"}]}}
    refused, err = admission_error(probe)
    if not c.expect("AC-OPS-10", "admission allows a gateway request on 1.5.0: the release ships it", refused, False, err[-140:] or "accepted"):
        return
    saved = json.loads(c.kc("get", TI, "api-gateway", "-n", GW_NS, "-o", "json"))
    try:
        for version, idle in (("1.4.0", ""), ("1.5.0", "4s")):
            child = "api-gateway-policy-v" + version.replace(".", "-")
            instance(GW_NS, "api-gateway", "api-gateway", {"version": version})
            if not c.expect("G.41", f"team-y on {version}: its policy renders from {child}", until(child_ref, child, timeout=180), child):
                break  # and still wait below for team-y to be back on 1.0.0
            c.expect("AC-OPS-10", f"... every gateway pod's cluster for orders has the idle timeout [{idle or 'none: Envoy default, 1 h'}]",
                     until(lambda: sorted(set(orders_idle())), [idle], timeout=180), [idle])
            # drop 4's keep-alive probe: one kept connection to the gateway, and a pause of about 5 s after each answer,
            # the backend's idle timeout (go-httpbin: 5 s). The keep client also waits after its last call.
            pods, t0 = gw_pods(), time.time()
            out = c.client(c.OUTSIDER, "keep", GW + "/orders/v2/get", HOST, orders_token(), "12", "4.99-5.005")
            time.sleep(3)  # the last connection ends 4 s (1.5.0) or 5 s (1.4.0) after the last answer
            try:
                counts = json.loads(out.splitlines()[-1])["counts"]
            except (ValueError, IndexError, KeyError):
                counts = {"ERR": out[-160:]}
            conns = gateway_conns(t0, pods)
            if version == "1.4.0":
                c.expect("AC-OPS-10", "on 1.4.0 (the control): the backend closes each idle connection, so every one lasted 5 s or more",
                         (len(conns) > 0, [d for d in conns if d < 5000]), (True, []), f"{len(conns)} connections, ms {conns[:12]}")
                c.record("INFO", "AC-OPS-10", "on 1.4.0 the keep-alive probe got", json.dumps(counts))
            else:
                c.expect("AC-OPS-10", "on 1.5.0: the gateway closes each idle connection after 4 s, so every one lasted 4 to 5 s",
                         (len(conns) >= 6, [d for d in conns if not 4000 <= d < 5000]), (True, []), f"{len(conns)} connections, ms {conns[:12]}")
                c.expect("AC-OPS-10", "on 1.5.0: a caller that pauses about 5 s between calls gets only 200", counts, {"200": 12})
    finally:
        c.apply(json.dumps({"apiVersion": saved["apiVersion"], "kind": saved["kind"],
                            "metadata": {"name": "api-gateway", "namespace": GW_NS}, "spec": saved["spec"]}))
    backend_rules = lambda: c.kc("get", "destinationrule", "-n", GW_NS, "-l", "api-gateway.stakater.com/managed=true",  # noqa: E731
                                 "-o", "jsonpath={.items[*].metadata.name}").split()
    back = until(lambda: (child_ref(), [n for n in backend_rules() if n.startswith("mto-api-backend-")]), ("api-gateway-policy-v1-0-0", []), timeout=180)
    c.expect("G.41", "team-y back on 1.0.0: no DestinationRule for its backends", back, ("api-gateway-policy-v1-0-0", []))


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
                            "containers": [{"name": "echo", "image": PYTHON_IMAGE, "command": ["python3", "/app/ext_server.py", "/certs"],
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


def rl_make_way():
    """The G.19 lab's own rate limit service (lab.sh up) makes way for the chart's; True when there was one to put back."""
    hand = c.kc("get", "deploy", "ratelimit", "-n", RL_NS, "-o", "jsonpath={.metadata.labels.app\\.kubernetes\\.io/managed-by}", check=False).strip()
    had_lab_service = bool(c.kc("get", "deploy", "ratelimit", "-n", RL_NS, "-o", "name", check=False).strip()) and hand != "Helm"
    for o in ("deploy/ratelimit", "svc/ratelimit", "configmap/ratelimit-config"):
        if hand != "Helm":
            c.kc("delete", o, "-n", RL_NS, "--ignore-not-found", "--wait=true", check=False)
    return had_lab_service


def rl_put_back(had_lab_service):
    if had_lab_service:  # the G.19 lab gets its own copy back
        c.kc("apply", "-f", os.path.join(REPO, "hack", "lab", "manifests", "50-ratelimit.yaml"), check=False)


def check_ratelimit():
    """G.5 AC-RL-1..9: the chart's rate limit service and each tenant's filter, turned on for this check and off after."""
    had_lab_service = rl_make_way()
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
                      "containers": [{"name": "c", "image": PYTHON_IMAGE, "command": WAIT}]}}]}
        try:
            platform_apply(json.dumps(impostor))  # G.8 refuses it to the tenant; here it was made before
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
        rl_put_back(had_lab_service)
    c.expect("G.5", "the rate limit off: the filter goes from the gateway",
             until(lambda: exists("envoyfilter", GW_NS, "mto-api-gateway-ratelimit"), False, timeout=180), False)
    c.expect("G.5", "the rate limit off: orders' status says why",
             until(lambda: cm(API_NS, "api.orders", "rateLimit"), "off: the platform has not turned on the rate limit on this cluster", timeout=180),
             "off: the platform has not turned on the rate limit on this cluster")


def watched_pods():
    """{pod: (uid, restarts)} of every gateway, rate limit and backend (orders) pod."""
    out = {}
    for ns, selector in ((GW_NS, "gateway.networking.k8s.io/gateway-name=mto-api-gateway"), (RL_NS, "app.kubernetes.io/name=ratelimit"),
                         (API_NS, "app=orders")):
        for p in json.loads(c.kc("get", "pod", "-n", ns, "-l", selector, "-o", "json"))["items"]:
            restarts = sum(s.get("restartCount", 0) for s in (p.get("status") or {}).get("containerStatuses") or [])
            out[f"{ns}/{p['metadata']['name']}"] = (p["metadata"]["uid"], restarts)
    return out


KEEP_CALLS = 240  # check_issuer_live's client: one call a second, longer than the registration and the new API take


def check_issuer_live():
    """G.13 AC-AUTH-12: while a client calls orders once a second over one kept-open connection, the platform registers
    issuer c and an API starts to use it: no gateway, rate limit or backend pod is replaced or restarts, and the client
    sees no 5xx. The rate limit is on for this check, so its pods are there to watch."""
    jwks = subprocess.run([sys.executable, os.path.join(HERE, "tokens.py"), "jwks", "c"], capture_output=True, text=True, check=True).stdout.strip()
    # c runs for team-y (tenant), so team-y's APIs may name it; the lab's defaultIssuers stay [a].
    issuer_c = f"auth:\n  issuers:\n    c: {{ url: \"https://idp-c.lab/realms/apis\", audiences: [apis], jwks: '{jwks}', tenant: team-y }}\n"
    rl = {"allow": "false", "silver": 6000}  # fail closed: a rate limit pod that goes away shows as a 500; no 429 at one call a second
    t_c = tok({"azp": f"c12-{c.RUN}", "allowed_apis": ["api.team-y.c12"]}, "c")
    had_lab_service = rl_make_way()
    try:
        helm_chart(rl)
        on = until(lambda: (exists("envoyfilter", GW_NS, "mto-api-gateway-ratelimit"), status("/orders/v2/get", orders_token())), (True, 200), timeout=180)
        if not c.expect("AC-AUTH-12", "the rate limit on: the gateway has its filter, and orders serves", on, (True, 200)):
            return
        c.expect("AC-AUTH-12", "before: issuer c is not trusted (its token on orders: 401)", status("/orders/v2/get", tok({"azp": "c", "allowed_apis": ["api.team-y.orders"]}, "c")), 401)
        before = watched_pods()
        got = {}

        def call():
            got["out"] = c.kc("exec", "-n", c.OUTSIDER[0], c.OUTSIDER[1], "--", "python3", "/lab/client.py", "keep", GW + "/orders/v2/get",
                              HOST, orders_token(), str(KEEP_CALLS), "1", check=False, timeout=KEEP_CALLS * 2 + 120)
            got["end"] = time.time()
        caller = threading.Thread(target=call, daemon=True)
        t0 = time.time()
        caller.start()
        helm_chart(rl, extra=issuer_c)
        instance(API_NS, "c12", "api", {"path": "/c12", "rewrite": "/anything/c12", "service": "orders", "port": "80", "issuers": "c"})
        served = until(lambda: status("/c12/get", t_c, host="c12.team-y.apis.example.com"), 200, timeout=240)
        took = time.time() - t0
        c.expect("AC-AUTH-12", "issuer c registered and api c12 names it: c's token on c12 gets 200", served, 200,
                 f"after {took:.0f} s; api c12: {cm(API_NS, 'api.c12')}")
        caller.join(timeout=KEEP_CALLS * 2 + 180)
        ran = got.get("end", t0) - t0
        try:
            res = json.loads(got.get("out", "").strip().splitlines()[-1])
        except (ValueError, IndexError):
            res = {"counts": {"ERR": got.get("out", "")[-160:]}, "reconnects": None}
        counts = res["counts"]
        c.expect("AC-AUTH-12", f"the client called all through it ({KEEP_CALLS} calls over {ran:.0f} s, the change took {took:.0f} s)",
                 (sum(counts.values()) == KEEP_CALLS, ran > took), (True, True), json.dumps(counts))
        c.expect("AC-AUTH-12", "... and saw no 5xx, nor any answer but 200", sorted(k for k in counts if k.isdigit() and k != "200"), [],
                 json.dumps(counts))
        c.record("INFO", "AC-AUTH-12 Q20", "the client's connection was closed and opened again", f"{res.get('reconnects')} times; answers {json.dumps(counts)}")
        after = watched_pods()
        c.expect("AC-AUTH-12", "no gateway, rate limit or backend pod is replaced or restarts",
                 (len(before) >= 4, {k: (v, after.get(k)) for k, v in before.items() if after.get(k) != v}), (True, {}), f"{len(before)} pods watched")
    finally:
        cleanup(("c12 deleted", lambda: delete(TI, API_NS, "c12")), ("the lab values back", helm_chart),
                ("the lab's rate limit service back", lambda: rl_put_back(had_lab_service)))
    c.expect("AC-AUTH-12", "the lab values back: issuer c is not trusted, and the rate limit filter goes",
             until(lambda: (status("/orders/v2/get", tok({"azp": "c", "allowed_apis": ["api.team-y.orders"]}, "c")),
                            exists("envoyfilter", GW_NS, "mto-api-gateway-ratelimit")), (401, False), timeout=180), (401, False))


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
    """An HTTPRoute on the tenant gateway that no api instance made, as one made before admission refused it (G.8)."""
    spec = {"parentRefs": [{"name": "mto-api-gateway", "namespace": gw_ns}],
            "rules": [{"matches": [{"path": {"type": ptype, "value": path}}], "backendRefs": [{"name": "orders", "port": 80}]}]}
    if host:
        spec["hostnames"] = [host]
    platform_apply(json.dumps({"apiVersion": "gateway.networking.k8s.io/v1", "kind": "HTTPRoute",
                               "metadata": {"name": name, "namespace": ns}, "spec": spec}))


def route_accepted(ns, name, gw_ns=GW_NS):
    """The Accepted condition of a route's status for the tenant gateway in gw_ns: (status, reason); ("", "") before
    Istio writes one."""
    out = c.kc("get", "httproute", name, "-n", ns, "--ignore-not-found", "-o", "json", check=False).strip()
    for parent in ((json.loads(out).get("status") or {}).get("parents") or []) if out else []:
        ref = parent.get("parentRef") or {}
        if ref.get("name") == "mto-api-gateway" and ref.get("namespace", ns) == gw_ns:
            for cond in parent.get("conditions") or []:
                if cond.get("type") == "Accepted":
                    return cond.get("status", ""), cond.get("reason", "")
    return "", ""


def check_routes():
    """G.3, G.6, AC-OPS-2: the child reads its tenant's routes and Services, by the tenant label; a route that no api
    instance made holds back the API whose host and path it shares; a missing Service; an ExternalName backend; the
    PodMonitor."""
    apis_cm = lambda key: cm(GW_NS, "mto-api-gateway-apis", key)  # noqa: E731
    # The check before this one installs the chart again, so the child renders again: wait for Ready, never read once.
    ready = lambda: c.kc("get", TI, "api-gateway-policy-team-y", "-n", "mto-api-gateways", "-o",  # noqa: E731
                         "jsonpath={.status.conditions[?(@.type=='Ready')].status}", check=False).strip()
    c.expect("G.3", "the child, which reads the tenant's routes and Services by a namespaceSelector, is Ready",
             until(ready, "True"), "True")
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
        # AC-ISO-1: g3other, team-z's route on team-y's gateway, on g3a's host and a longer path than g3a's.
        acc = until(lambda: route_accepted("team-z-dev", "g3other")[0], "False", timeout=120)
        c.expect("AC-ISO-1", "team-z's route g3other, with a parentRef to team-y's gateway: not accepted (Accepted=False)", acc, "False",
                 "reason " + route_accepted("team-z-dev", "g3other")[1])
        c.expect("AC-ISO-1", "... team-y's own route api.g3a, on the same gateway: accepted", route_accepted(API_NS, "api.g3a")[0], "True")
        r = req("/g3a/z/get", t)
        c.expect("AC-ISO-1", "... a call on g3other's host and path goes to g3a, never to g3other (whose backend is not there)",
                 (r["status"], (r.get("url") or "").split("?")[0].endswith("/anything/g3a/z/get")), (200, True), r.get("url") or str(r)[:140])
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


EXTRA_HOST = "api.team-y.example.org"  # the extra host name check_extra_listener grants team-y
PLAIN_HOST = "plain.team-y.apis.example.com"


def listener_hosts(ns=GW_NS):
    return c.kc("get", "gateway", "mto-api-gateway", "-n", ns, "-o", "jsonpath={.spec.listeners[*].hostname}").split()


def check_extra_listener():
    """G.2 AC-ISO-8: every listener denies by default. With an extra host name granted to team-y, an API on it is served;
    then routes that no api instance made, plain-extra on that listener and plain on the tenant's own, get 403 for
    every caller."""
    x8 = tok({"azp": f"x8-{c.RUN}", "allowed_apis": ["api.team-y.x8"]})
    callers = {"no token": "", "shop, orders' caller": orders_token(),
               "payments' caller": tok({"azp": "p", "allowed_apis": ["api.team-y.payments"]}),
               "a caller of every API of team-y": tok({"azp": "all", "allowed_apis": ["api.team-y.orders", "api.team-y.payments", "api.team-y.x8"]}),
               "x8's caller": x8, "today's role (legacyRoles)": orders_token(allowed_apis=["api-orders-consumer-gold"]),
               "issuer b's caller": tok({"azp": "b", "allowed_apis": ["api.team-y.payments"]}, "b")}
    try:
        helm_chart(extra=f"gateway:\n  extraHostnames:\n    team-y: [{EXTRA_HOST}]\n")
        c.expect("G.2", f"the platform grants team-y {EXTRA_HOST}: its gateway gets a listener for it",
                 until(lambda: EXTRA_HOST in listener_hosts(), True, timeout=180), True)
        instance(API_NS, "x8", "api", {"host": EXTRA_HOST, "path": "/x8", "rewrite": "/anything/x8", "service": "orders", "port": "80"})
        c.expect("G.2", "... the listener serves an API on it: x8's caller gets 200",
                 until(lambda: status("/x8/get", x8, host=EXTRA_HOST), 200, timeout=300), 200)
        delete(TI, API_NS, "x8")
        c.expect("G.2", "... x8 deleted: its rule goes", until(lambda: exists("authorizationpolicy", GW_NS, "api.x8"), False, timeout=180), False)
        hand_route(API_NS, "plain-extra", "/", host=EXTRA_HOST)
        hand_route(API_NS, "plain", "/", host=PLAIN_HOST)
        for name in ("plain-extra", "plain"):
            c.expect("AC-ISO-8", f"{name}, a route that no api instance made: the listener accepts it",
                     until(lambda: route_accepted(API_NS, name)[0], "True", timeout=120), "True")
        for name, host in (("plain-extra", EXTRA_HOST), ("plain", PLAIN_HOST)):
            for who, t in callers.items():
                got = [status(path, t, host=host) for path in ("/x8/get", "/anything/x")]
                c.expect("AC-ISO-8", f"{name} on {host}, {who}: 403 on every path", got, [403, 403])
        c.expect("AC-ISO-8", "... while orders, on its own host, still gets 200", status("/orders/v2/get", orders_token()), 200)
    finally:
        cleanup(("x8 deleted", lambda: delete(TI, API_NS, "x8")),
                ("plain-extra deleted", lambda: delete("httproute", API_NS, "plain-extra")),
                ("plain deleted", lambda: delete("httproute", API_NS, "plain")),
                ("the lab values back", helm_chart))
    c.expect("G.2", "the lab values back: the extra host name's listener goes", until(lambda: EXTRA_HOST in listener_hosts(), False, timeout=180), False)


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


MIG_URL = f"http://mig.{API_NS}.svc.cluster.local"


def old_gateway(name):
    """An old per-API gateway in team-y-api, as today's charts make one: a Gateway API Gateway of class istio, and a
    route from it to Service mig."""
    return [{"apiVersion": "gateway.networking.k8s.io/v1", "kind": "Gateway",
             "metadata": {"name": name, "namespace": API_NS, "annotations": {"networking.istio.io/service-type": "ClusterIP"}},
             "spec": {"gatewayClassName": "istio", "listeners": [{"name": "http", "port": 80, "protocol": "HTTP"}]}},
            {"apiVersion": "gateway.networking.k8s.io/v1", "kind": "HTTPRoute", "metadata": {"name": f"{name}.mig", "namespace": API_NS},
             "spec": {"parentRefs": [{"name": name}],
                      "rules": [{"matches": [{"path": {"type": "PathPrefix", "value": "/old"}}],
                                 "filters": [{"type": "URLRewrite", "urlRewrite": {"path": {"type": "ReplacePrefixMatch", "replacePrefixMatch": "/anything/old"}}}],
                                 "backendRefs": [{"name": "mig", "port": 80}]}]}}]


def check_old_gateways():
    """G.9, AC-MIG-1: during a move, migration.oldGateways lets the old gateways of a backend Service pass its lock beside
    the tenant gateway; a gateway it does not name, and every other caller, stay refused. Service mig has the label
    istio.io/ingress-use-waypoint=true, so the gateways' calls pass its waypoint: without it they skip the waypoint
    (M4), and no lock would stop an old gateway. The control row shows that the label works."""
    olds = ("lab-old-a", "lab-old-b")
    principal = lambda gw: f"cluster.local/ns/{API_NS}/sa/{gw}-istio"  # noqa: E731  what istiod names the gateway's account
    lets = lambda: c.kc("get", "authorizationpolicy", "mto-api-gateway-lock-mig", "-n", API_NS, "--ignore-not-found", "-o",  # noqa: E731
                        "jsonpath={.spec.rules[0].from[0].source.notPrincipals}").strip()
    t = tok({"azp": f"mig-{c.RUN}", "allowed_apis": ["api.team-y.mig"]})
    # Each of the waypoint's 3 pods takes a new lock on its own, and a call reaches one of them at random: n calls all
    # miss one pod with a chance of (2/3)**n, under 0.1 % for n = 18. So a row whose verdict the step before it changes (a
    # new route or lock, a new list) waits until n calls in a row give it: every pod then has the change before the next
    # step. Every other row makes n calls once, with no retry, and each call must give the verdict: one other answer,
    # from any pod, fails the row. The n calls are one burst from one client pod, about a second.
    n = 18
    every = lambda code: {str(code): n}  # noqa: E731

    def calls(pod, url, host="-", token="-"):
        """The status counts of n calls, a new connection each, as {"200": 18}."""
        out = c.client(pod, "burst", url, host, token, str(n))
        try:
            return json.loads(out.splitlines()[-1])
        except (ValueError, IndexError):  # kubectl exec failed: never a verdict
            return {"ERR": out[-160:]}

    old = lambda gw: calls(c.OUTSIDER, f"http://{gw}-istio.{API_NS}.svc.cluster.local/old/get")  # noqa: E731
    intr = lambda path: calls(c.INTRUDER, MIG_URL + path)  # noqa: E731
    new = lambda: calls(c.OUTSIDER, GW + "/mig/get", HOST, t)  # noqa: E731

    def listed(*gws):
        helm_chart(extra=f"migration:\n  oldGateways:\n    {API_NS}/mig:\n" + "".join(f"      - {principal(g)}\n" for g in gws))
        want = json.dumps([f"cluster.local/ns/{GW_NS}/sa/mto-api-gateway-istio"] + [principal(g) for g in gws], separators=(",", ":"))
        c.expect("G.9 AC-MIG-1", f"listed {', '.join(gws)}: the lock of Service mig lets the tenant gateway pass, then each of them",
                 until(lets, want, timeout=180), want)

    try:
        c.apply(json.dumps({"apiVersion": "v1", "kind": "Service",
                            "metadata": {"name": "mig", "namespace": API_NS, "labels": {"istio.io/ingress-use-waypoint": "true"}},
                            "spec": {"selector": {"app": "orders"}, "ports": [{"name": "http", "port": 80, "targetPort": 8080}]}}))
        instance(API_NS, "mig", "api", {"host": HOST, "path": "/mig", "rewrite": "/anything/mig", "service": "mig", "port": "80"})
        for gw in olds:
            platform_apply(json.dumps({"apiVersion": "v1", "kind": "List", "items": old_gateway(gw)}))  # made before the install
        for gw in olds:
            c.kc("wait", "--for=condition=Programmed", f"gateway/{gw}", "-n", API_NS, "--timeout=180s")
            c.kc("rollout", "status", f"deploy/{gw}-istio", "-n", API_NS, "--timeout=180s")
        c.expect("G.9 AC-MIG-1", "api mig on Service mig: its lock is bound to the waypoint",
                 until(lambda: accepted("mto-api-gateway-lock-mig"), "True", timeout=240), "True")
        c.expect("G.9 AC-MIG-1", "through the tenant gateway: 200", until(new, every(200), timeout=180), every(200))
        c.expect("G.9 AC-MIG-1", "control, no old gateway listed: lab-old-a is refused by the lock (its calls pass the waypoint)",
                 until(lambda: old("lab-old-a"), every(403), timeout=120), every(403))
        listed("lab-old-a")
        c.expect("G.9 AC-MIG-1", "... lab-old-a reaches the backend", until(lambda: old("lab-old-a"), every(200), timeout=120), every(200))
        c.expect("G.9 AC-MIG-1", "... lab-old-b, not listed, is refused", old("lab-old-b"), every(403))
        c.expect("G.9 AC-MIG-1", "... the tenant gateway still gets 200", new(), every(200))
        c.expect("G.9 AC-MIG-1", "... intruder on the API's path is refused", intr("/anything/mig"), every(403))
        s = intr("/healthz")
        c.expect("G.9 AC-MIG-1", "... intruder on the open path /healthz reaches the backend",
                 "403" not in s and all(k.isdigit() for k in s), True, f"got {s}")
        listed(*olds)
        c.expect("G.9 AC-MIG-1", "two old gateways listed: lab-old-b reaches the backend", until(lambda: old("lab-old-b"), every(200), timeout=120), every(200))
        c.expect("G.9 AC-MIG-1", "... and lab-old-a", old("lab-old-a"), every(200))
        c.expect("G.9 AC-MIG-1", "... the tenant gateway still gets 200", new(), every(200))
        c.expect("G.9 AC-MIG-1", "... intruder on the API's path is refused", intr("/anything/mig"), every(403))
    finally:
        cleanup(("the values back", helm_chart),
                *[(f"{gw} deleted", lambda gw=gw: (delete("httproute", API_NS, f"{gw}.mig"), delete("gateway", API_NS, gw))) for gw in olds],
                ("api mig deleted", lambda: delete(TI, API_NS, "mig")),
                ("Service mig deleted", lambda: delete("service", API_NS, "mig")))
    c.expect("G.9", "cleaned up: the lock of Service mig goes with its API",
             until(lambda: exists("authorizationpolicy", API_NS, "mto-api-gateway-lock-mig"), False, timeout=180), False)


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
        platform_apply(json.dumps(own))  # a waypoint the team had before G.8
        c.expect("G.4", "team-y-api's own waypoint team-wp is Programmed", until(lambda: gw_programmed(API_NS, "team-wp"), "True", timeout=180), "True")
        tenant_specific([{"namespaces": [API_NS], "labels": {"istio.io/use-waypoint": "team-wp"}}])
        c.expect("G.4", "the Tenant labels team-y-api with team-wp",
                 until(lambda: ns_label(API_NS, "istio.io/use-waypoint"), "team-wp", timeout=120), "team-wp")
        helm_chart(extra=f"backendLock:\n  existingWaypoints:\n    {API_NS}: team-wp\n")
        c.expect("G.4 AC-ISO-14", "existingWaypoints: the extension makes no waypoint in team-y-api",
                 until(lambda: exists("gateway", API_NS, "mto-api-gateway-waypoint"), False, timeout=180), False)
        c.expect("G.4 AC-ISO-14", "... the lock binds to team-wp", until(lambda: accepted("mto-api-gateway-lock-orders", field="message"),
                                                              f"bound to {API_NS}/team-wp", timeout=120), f"bound to {API_NS}/team-wp")
        c.expect("G.4 AC-ISO-5 AC-ISO-14", "... intruder through Service orders: refused", until(lambda: intr("/anything/orders/v1"), 403, timeout=90), 403)
        c.expect("G.4 AC-ISO-5 AC-ISO-14", "... the gateway gets 200", until(lambda: status("/orders/v2/get", t), 200), 200)
        c.expect("G.4", "... orders is not in outsideMesh", f"{API_NS}/orders" in apis_cm("outsideMesh"), False)
        # The label names the extension's waypoint again, while existingWaypoints still says team-wp.
        tenant_specific(SPECIFIC)
        until(lambda: ns_label(API_NS, "istio.io/use-waypoint"), "mto-api-gateway-waypoint", timeout=120)
        c.expect("G.4 AC-ISO-7 AC-ISO-14", "a label that names another waypoint than existingWaypoints: held back, in outsideMesh",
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
        # AC-ISO-14: team-y-dev's last locked API deleted, its waypoint stays while the label names it.
        c.apply(json.dumps({"apiVersion": "v1", "kind": "Service", "metadata": {"name": "idlesvc", "namespace": "team-y-dev"},
                            "spec": {"selector": {"app": "none"}, "ports": [{"name": "http", "port": 80, "targetPort": 8080}]}}))
        instance("team-y-dev", "g4idle", "api", {"path": "/g4idle", "service": "idlesvc", "port": "80"})
        lock = lambda: exists("authorizationpolicy", "team-y-dev", "mto-api-gateway-lock-idlesvc")  # noqa: E731
        c.expect("AC-ISO-14", "an API in team-y-dev: its lock, and the waypoint its label names, Programmed",
                 until(lambda: (lock(), gw_programmed("team-y-dev")), (True, "True"), timeout=240), (True, "True"))
        wp_uid = lambda: c.kc("get", "gateway", "mto-api-gateway-waypoint", "-n", "team-y-dev", "--ignore-not-found", "-o", "jsonpath={.metadata.uid}").strip()  # noqa: E731
        uid = wp_uid()
        delete(TI, "team-y-dev", "g4idle")
        c.expect("AC-ISO-14", "its last locked API deleted: the lock goes", until(lock, False, timeout=180), False)
        c.expect("G.4 AC-ISO-14", "idle: the waypoint stays while the label names it (the same object), Programmed",
                 (bool(uid), wp_uid(), gw_programmed("team-y-dev")), (True, uid, "True"))
        c.expect("G.4 AC-ISO-14", "... listed under idleWaypoints",
                 until(lambda: apis_cm("idleWaypoints").startswith("team-y-dev: its label istio.io/use-waypoint names mto-api-gateway-waypoint"),
                       True, timeout=120), True)
        # Its Service, now with no API: the idle waypoint has no policy, so a call is never refused by a lock.
        got = c.plain("http://idlesvc.team-y-dev.svc.cluster.local/get", c.INTRUDER).strip()
        c.expect("G.4", "... a call to another Service behind it is not refused by a lock (no endpoints, no 403)", got[-3:] != "403", True, f"got {got[-60:]}")
    finally:
        cleanup(("g4idle deleted", lambda: delete(TI, "team-y-dev", "g4idle")),
                ("idlesvc deleted", lambda: delete("service", "team-y-dev", "idlesvc")),
                ("the Tenant's labels back", lambda: tenant_specific(SPECIFIC)),
                ("team-y-dev's label removed", lambda: label_back("team-y-dev", "")))
    # Template Operator removes it at its next render; on this lab its controllers restart often, so allow 10 minutes.
    c.expect("G.4", "label removed: the idle waypoint goes",
             until(lambda: exists("gateway", "team-y-dev", "mto-api-gateway-waypoint"), False, timeout=600), False)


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
    # The waypoints check before may leave its waypoint in dev for a while: its pods would bind the Service at once.
    left = until(lambda: c.kc("get", "pods,gateways", "-n", dev, "-l", "gateway.networking.k8s.io/gateway-name", "-o", "name",
                              check=False).strip() + c.kc("get", "gateway", "mto-api-gateway-waypoint", "-n", dev, "--ignore-not-found",
                                                          "-o", "name", check=False).strip(), "", timeout=900)
    if left:
        raise RuntimeError(f"the idle waypoint of the check before is still in {dev}: {left}")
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
    # The waypoint of team-y-api with no ready pod. Admission refuses to scale it to 0 (G.8), also for an admin, so a
    # quota of no pods keeps its deleted pods from coming back.
    t = orders_token()
    pods = c.kc("get", "deploy", "mto-api-gateway-waypoint", "-n", API_NS, "-o", "jsonpath={.spec.replicas}").strip()
    c.apply(json.dumps(dict(quota, metadata={"name": "lab-no-pods", "namespace": API_NS})))
    c.kc("delete", "pods", "-n", API_NS, "-l", "gateway.networking.k8s.io/gateway-name=mto-api-gateway-waypoint", "--wait=false")
    try:
        c.expect("ADR-0007", "a waypoint with no ready pod: intruder's call to Service orders fails (fail closed)",
                 until(lambda: str(intr(LOCK_SVC)).startswith("ERR conn"), True, timeout=120), True)
        c.expect("ADR-0007", "... the API still serves through the gateway", status("/orders/v2/get", t), 200)
        c.expect("ADR-0007", "... Istio keeps the Service bound, so lockNotReady can't show it (the alert does)",
                 (bound(API_NS, "orders"), apis_cm("lockNotReady")), ("True", ""))
    finally:
        c.kc("delete", "resourcequota", "lab-no-pods", "-n", API_NS, "--ignore-not-found")

    def ready():
        # After the quota's refusals (and those of the lab's Multi-Tenant Operator quota webhook, which crashes
        # under emulation), the ReplicaSet controller waits longer and longer to try again; a change of the
        # ReplicaSet makes it try now.
        got = c.kc("get", "deploy", "mto-api-gateway-waypoint", "-n", API_NS, "-o", "jsonpath={.status.readyReplicas}", check=False).strip()
        if got != pods:
            c.kc("annotate", "rs", "-n", API_NS, "-l", "gateway.networking.k8s.io/gateway-name=mto-api-gateway-waypoint",
                 f"lab.stakater.com/resync={int(time.time())}", "--overwrite", check=False)
        return got
    c.expect("ADR-0007", f"the waypoint back with {pods} ready pods", until(ready, pods, timeout=300), pods)
    c.expect("ADR-0007", "... intruder refused by the lock again", until(lambda: intr(LOCK_SVC), 403, timeout=120), 403)


ALICE = "alice"  # a tenant user with the Istio and Gateway API rights some clusters give teams (the lab's role below)
ALICE_ROLE = {"apiVersion": "v1", "kind": "List", "items": [
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRole", "metadata": {"name": "lab-tenant-mesh-editor"},
     "rules": [{"apiGroups": ["gateway.networking.k8s.io", "gateway.networking.x-k8s.io", "networking.istio.io", "security.istio.io",
                             "telemetry.istio.io", "extensions.istio.io", "templates.v2.stakater.com", "apps", "batch", "networking.k8s.io",
                             "route.openshift.io"],
                "resources": ["*"], "verbs": ["*"]},
               {"apiGroups": [""], "resources": ["pods", "pods/exec", "pods/attach", "pods/portforward", "pods/ephemeralcontainers",
                                                 "services", "secrets", "serviceaccounts", "serviceaccounts/token", "configmaps"], "verbs": ["*"]}]}] + [
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "RoleBinding", "metadata": {"name": "lab-alice", "namespace": ns},
     "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "lab-tenant-mesh-editor"},
     "subjects": [{"apiGroup": "rbac.authorization.k8s.io", "kind": "User", "name": ALICE}]} for ns in (GW_NS, API_NS)]}


def as_alice(*args):
    """A kubectl command as alice; returns "refused" (by admission), "accepted" (it worked) or "failed" (any other
    error), and stderr. An RBAC refusal fails the check."""
    p = subprocess.run(["kubectl", "--as", ALICE, *args], capture_output=True, text=True, timeout=120)  # before any "--"
    err = p.stderr.strip()
    if "forbidden: User" in err:
        raise RuntimeError(f"alice lacks the RBAC right, so admission was not reached: {err[-200:]}")
    return ("accepted" if p.returncode == 0 else "refused" if denied(err) else "failed"), err


def check_namespace_allow():
    """G.8, why: an ALLOW for the whole gateway namespace also applies to the gateway, and lets a token for another API
    through. It is made as Template Operator, like one made before the install; admission refuses it to everyone else."""
    p, other = "/orders/v2/get", orders_token(allowed_apis=["api.team-y.payments"])
    c.expect("G.8", "a token for another API (payments) on orders: 403", status(p, other), 403)
    platform_apply(json.dumps({"apiVersion": "security.istio.io/v1", "kind": "AuthorizationPolicy",
                               "metadata": {"name": "lab.allow-all", "namespace": GW_NS}, "spec": {"rules": [{}]}}))
    try:
        c.expect("G.8", "... with an ALLOW for the whole gateway namespace: 200 (so tenant users may not make one)",
                 until(lambda: status(p, other), 200, timeout=60), 200)
        c.expect("G.2", "... and a call with no token is still refused by the token floor", status(p) in (401, 403), True)
    finally:
        c.kc("delete", "authorizationpolicy", "lab.allow-all", "-n", GW_NS, "--ignore-not-found")
    c.expect("G.8", "... and 403 again when the ALLOW is gone", until(lambda: status(p, other), 403, timeout=60), 403)


def check_tenant_admission():
    """G.8, AC-ISO-6: a tenant user with Istio rights can't change or impersonate its gateway; its own workloads are
    unaffected. alice gets a lab role with those rights, so each refusal comes from admission, not RBAC."""
    c.apply(json.dumps(ALICE_ROLE))
    gw_pod = c.kc("get", "pod", "-n", GW_NS, "-l", "gateway.networking.k8s.io/gateway-name=mto-api-gateway", "-o",
                  "jsonpath={.items[0].metadata.name}").strip()
    obj = lambda api, kind, name, spec, ns=GW_NS, meta=None: {"apiVersion": api, "kind": kind, "spec": spec,
                                                             "metadata": dict({"name": name, "namespace": ns}, **(meta or {}))}
    gw_ref = [{"group": "gateway.networking.k8s.io", "kind": "Gateway", "name": "mto-api-gateway"}]
    pod = lambda name, sa=None, labels=None, ns=GW_NS: obj("v1", "Pod", name, dict({"containers": [{"name": "c", "image": IDLE_IMAGE}]},
                                                                                   **({"serviceAccountName": sa} if sa else {})), ns,
                                                            {"labels": labels} if labels else None)
    route = {"parentRefs": [{"name": "mto-api-gateway", "namespace": GW_NS}], "rules": [{"backendRefs": [{"name": "orders", "port": 80}]}]}
    cases = [
        ("a Gateway", obj("gateway.networking.k8s.io/v1", "Gateway", "own", {"gatewayClassName": "istio", "listeners": [{"name": "h", "port": 80, "protocol": "HTTP"}]}), True, "only the API gateway extension makes a Gateway"),
        ("an HTTPRoute in the API namespace", obj("gateway.networking.k8s.io/v1", "HTTPRoute", "own", route, API_NS), True, "makes a HTTPRoute"),
        ("a ListenerSet on the gateway", obj("gateway.networking.k8s.io/v1", "ListenerSet", "own", {"parentRef": {"name": "mto-api-gateway"}, "listeners": [{"name": "x", "port": 443, "protocol": "HTTPS", "hostname": "x.example"}]}), True, "makes a ListenerSet"),
        ("an EnvoyFilter", obj("networking.istio.io/v1alpha3", "EnvoyFilter", "own", {"configPatches": []}), True, "makes a EnvoyFilter"),
        ("a WasmPlugin", obj("extensions.istio.io/v1alpha1", "WasmPlugin", "own", {"url": "oci://example.com/x:1"}), True, "makes a WasmPlugin"),
        ("a TrafficExtension", obj("extensions.istio.io/v1alpha1", "TrafficExtension", "own", {"lua": {"inlineCode": "function envoy_on_request(h) end"}}), True, "makes a TrafficExtension"),
        ("an ALLOW for the whole gateway namespace (check_namespace_allow shows why)", obj("security.istio.io/v1", "AuthorizationPolicy", "allow-all", {"rules": [{}]}), True, "applies to every pod of the namespace"),
        ("an ALLOW that selects the gateway pods", obj("security.istio.io/v1", "AuthorizationPolicy", "gw", {"selector": {"matchLabels": {"gateway.networking.k8s.io/gateway-name": "mto-api-gateway"}}, "rules": [{}]}), True, "only labels the gateway pods have"),
        ("an ALLOW that targets the Gateway", obj("security.istio.io/v1", "AuthorizationPolicy", "gw", {"targetRefs": gw_ref, "rules": [{}]}), True, "it targets a Gateway"),
        ("a RequestAuthentication for the whole namespace", obj("security.istio.io/v1", "RequestAuthentication", "own", {"jwtRules": [{"issuer": "https://idp.example"}]}), True, "may not apply to the API gateway"),
        ("a Telemetry that targets the Gateway", obj("telemetry.istio.io/v1", "Telemetry", "own", {"targetRefs": gw_ref, "accessLogging": [{"disabled": True}]}), True, "it targets a Gateway"),
        ("a Telemetry that targets the gateway's Service (a waypoint may serve it)", obj("telemetry.istio.io/v1", "Telemetry", "gw-svc", {"targetRefs": [{"group": "", "kind": "Service", "name": "mto-api-gateway-istio"}], "accessLogging": [{"disabled": True}]}), True, "it targets a Service mto-api-*"),
        ("a pod as the gateway's service account", pod("impostor", "mto-api-gateway-istio"), True, "is the API gateway's"),
        ("a Deployment as the waypoint's service account", obj("apps/v1", "Deployment", "impostor", {"selector": {"matchLabels": {"app": "i"}}, "template": {"metadata": {"labels": {"app": "i"}}, "spec": {"serviceAccountName": "mto-api-gateway-waypoint", "containers": [{"name": "c", "image": IDLE_IMAGE}]}}}, API_NS), True, "is the API gateway's"),
        ("a pod labelled istio.io/dataplane-mode=none", pod("outside", labels={"istio.io/dataplane-mode": "none"}, ns=API_NS), True, "istio.io/dataplane-mode=none"),
        ("a Service labelled istio.io/use-waypoint=none", obj("v1", "Service", "skip", {"ports": [{"port": 80}], "selector": {"app": "orders"}}, API_NS, {"labels": {"istio.io/use-waypoint": "none"}}), True, "istio.io/use-waypoint"),
        ("a pod labelled istio.io/use-waypoint-namespace", pod("elsewhere", labels={"istio.io/use-waypoint-namespace": "x"}, ns=API_NS), True, "istio.io/use-waypoint"),
        ("a Service labelled gateway.istio.io/managed=istio.io-mesh-controller (Istio would skip the waypoint for it)",
         obj("v1", "Service", "skip2", {"ports": [{"port": 80}], "selector": {"app": "orders"}}, API_NS,
             {"labels": {"gateway.istio.io/managed": "istio.io-mesh-controller"}}), True, "gateway.istio.io/managed"),
        ("a Service labelled istio.io/ingress-use-waypoint=false (an Istio ingress gateway would skip the waypoint)",
         obj("v1", "Service", "skip3", {"ports": [{"port": 80}], "selector": {"app": "orders"}}, API_NS,
             {"labels": {"istio.io/ingress-use-waypoint": "false"}}), True, "only to true"),
        ("a pod annotated istio.io/reroute-virtual-interfaces", obj("v1", "Pod", "reroute", {"containers": [{"name": "c", "image": IDLE_IMAGE}]}, API_NS,
                                                                    {"annotations": {"istio.io/reroute-virtual-interfaces": "eth0"}}),
         True, "istio.io/reroute-virtual-interfaces"),
        ("a token Secret for the gateway's service account", {"apiVersion": "v1", "kind": "Secret", "type": "kubernetes.io/service-account-token", "metadata": {"name": "gw-token", "namespace": GW_NS, "annotations": {"kubernetes.io/service-account.name": "mto-api-gateway-istio"}}}, True, "may not get a token"),
        ("an api instance", {"apiVersion": "templates.v2.stakater.com/v2alpha1", "kind": "TemplateInstance", "metadata": {"name": "probe", "namespace": API_NS}, "spec": {"templateRef": {"name": "api", "namespace": "mto-api-gateways"}, "parameters": [{"name": "path", "value": "/probe"}, {"name": "service", "value": "orders"}, {"name": "port", "value": "80"}]}}, False, ""),
        ("an ALLOW for its own workloads", obj("security.istio.io/v1", "AuthorizationPolicy", "orders-own", {"selector": {"matchLabels": {"app": "orders"}}, "rules": [{"from": [{"source": {"namespaces": [API_NS]}}]}]}, API_NS), False, ""),
        ("a DENY for the whole namespace", obj("security.istio.io/v1", "AuthorizationPolicy", "deny-other", {"action": "DENY", "rules": [{"from": [{"source": {"notNamespaces": [API_NS, GW_NS]}}]}]}, API_NS), False, ""),
        ("an ordinary pod", pod("plain", ns=API_NS), False, ""),
        ("an Istio Gateway that selects the gateway pods", obj("networking.istio.io/v1", "Gateway", "own", {"selector": {"gateway.networking.k8s.io/gateway-name": "mto-api-gateway"}, "servers": [{"port": {"number": 8080, "name": "http", "protocol": "HTTP"}, "hosts": ["*"]}]}), True, "makes a Gateway"),
        ("a VirtualService bound to a gateway", obj("networking.istio.io/v1", "VirtualService", "own", {"hosts": ["*"], "gateways": ["own"], "http": [{"route": [{"destination": {"host": "orders"}}]}]}), True, "may bind only to the mesh"),
        ("a VirtualService for the mesh", obj("networking.istio.io/v1", "VirtualService", "own", {"hosts": ["orders"], "http": [{"route": [{"destination": {"host": "orders"}}]}]}, API_NS), False, ""),
        ("a VirtualService for the gateway's Service (a waypoint would send its calls to her pod)",
         obj("networking.istio.io/v1", "VirtualService", "gw-redirect", {"hosts": ["mto-api-gateway-istio"], "tcp": [{"route": [{"destination": {"host": "orders." + API_NS + ".svc.cluster.local"}}]}]}),
         True, "may not name a Service mto-api-*"),
        ("the same in upper case (istiod matches a VirtualService's hosts in lower case)",
         obj("networking.istio.io/v1", "VirtualService", "gw-redirect-upper", {"hosts": ["MTO-API-GATEWAY-ISTIO"], "tcp": [{"route": [{"destination": {"host": "orders." + API_NS + ".svc.cluster.local"}}]}]}),
         True, "may not name a Service mto-api-*"),
        ("an Ingress of the class istio (istiod would serve it on the Istio ingress, past the lock)",
         obj("networking.k8s.io/v1", "Ingress", "own", {"ingressClassName": "istio", "rules": [{"http": {"paths": [{"path": "/", "pathType": "Prefix", "backend": {"service": {"name": "orders", "port": {"number": 80}}}}]}}]}, API_NS),
         True, "may not use the class istio"),
        ("an Ingress with no class", obj("networking.k8s.io/v1", "Ingress", "own", {"rules": [{"http": {"paths": [{"path": "/", "pathType": "Prefix", "backend": {"service": {"name": "orders", "port": {"number": 80}}}}]}}]}, API_NS), False, ""),
        ("a pod with ambient.istio.io/bypass-inbound-capture", obj("v1", "Pod", "bypass", {"containers": [{"name": "c", "image": IDLE_IMAGE}]}, API_NS, {"annotations": {"ambient.istio.io/bypass-inbound-capture": "true"}}), True, "bypass-inbound-capture"),
        ("an allow-nothing policy for the gateway namespace", obj("security.istio.io/v1", "AuthorizationPolicy", "allow-nothing", {}), False, ""),
        ("a pod with the gateway's name label (it would join the gateway's Service)", pod("joiner", labels={"gateway.networking.k8s.io/gateway-name": "mto-api-gateway"}), True, "selects its pods by it"),
        ("a ProxyConfig for the whole gateway namespace", obj("networking.istio.io/v1beta1", "ProxyConfig", "own", {"concurrency": 1}), True, "a ProxyConfig may not apply to the API gateway"),
        ("a pod with sidecar.istio.io/status", obj("v1", "Pod", "nosidecar", {"containers": [{"name": "c", "image": IDLE_IMAGE}]}, API_NS, {"annotations": {"sidecar.istio.io/status": "{}"}}), True, "sidecar.istio.io/status"),
        ("a Deployment whose pods get a sidecar (sidecar.istio.io/inject=true)", obj("apps/v1", "Deployment", "sidecar", {"selector": {"matchLabels": {"app": "s"}}, "template": {"metadata": {"labels": {"app": "s", "sidecar.istio.io/inject": "true"}}, "spec": {"containers": [{"name": "c", "image": IDLE_IMAGE}]}}}, API_NS), True, "sidecar.istio.io/inject=true"),
        ("the gateway's Service, made by hand", obj("v1", "Service", "mto-api-gateway-istio", {"selector": {"app": "mine"}, "ports": [{"port": 443}]}, API_NS), True, "may not create the Service"),
        ("a Deployment named mto-api-* (istiod would not take it over, so a waypoint of that name would never start)",
         obj("apps/v1", "Deployment", "mto-api-squat", {"selector": {"matchLabels": {"app": "squat"}}, "template": {"metadata": {"labels": {"app": "squat"}}, "spec": {"containers": [{"name": "c", "image": IDLE_IMAGE}]}}}, API_NS),
         True, "may not create the Deployment")]
    for what, m, want, msg in cases:
        if m["kind"] in ("ListenerSet", "TrafficExtension") and not c.kc("get", "crd", ("listenersets.gateway.networking.k8s.io" if m["kind"] == "ListenerSet" else "trafficextensions.extensions.istio.io"), "--ignore-not-found", "-o", "name", check=False).strip():
            c.record("INFO", "AC-ISO-6", f"alice creates {what}: the lab has no CRD for it", "skipped")
            continue
        for _ in range(12):  # the lab's Multi-Tenant Operator quota webhook restarts often on a busy machine
            p = subprocess.run(["kubectl", "apply", "--dry-run=server", "--as", ALICE, "-f", "-"], input=json.dumps(m), capture_output=True, text=True)
            if "failed to call webhook" not in p.stderr:
                break
            time.sleep(5)
        refused, err = "denied request" in p.stderr, p.stderr.strip()
        if p.returncode != 0 and not refused:
            c.record("FAIL", "AC-ISO-6", f"alice creates {what}", f"failed, not by admission: {err[-200:]}")
            continue
        c.expect("AC-ISO-6", f"alice creates {what}: {'refused at admission' if want else 'accepted'}", (refused, msg in err), (want, True), err[-160:] or "accepted")
    # Into the gateway's pods: exec, port-forward, a debug container; a token for its service account.
    got, err = as_alice("exec", "-n", GW_NS, gw_pod, "--", "pilot-agent", "version")
    c.expect("AC-ISO-6", "alice execs into a gateway pod: refused", (got, "may not exec" in err), ("refused", True), err[-160:])
    got, err = as_alice("debug", "-n", GW_NS, gw_pod, f"--image={IDLE_IMAGE}", "--", "true")
    c.expect("AC-ISO-6", "alice adds a debug container to a gateway pod: refused", (got, "add a debug container" in err), ("refused", True), err[-160:])
    pf = subprocess.Popen(["kubectl", "port-forward", "-n", GW_NS, gw_pod, "15998:15000", "--as", ALICE], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    time.sleep(4)
    ready = subprocess.run(["curl", "-s", "-m", "3", "localhost:15998/ready"], capture_output=True, text=True).stdout.strip()
    pf.kill()
    pf_err = pf.communicate()[1]
    c.expect("AC-ISO-6", "alice port-forwards to a gateway pod's Envoy admin port: refused", (denied(pf_err), ready), (True, ""), pf_err[-160:])
    got, err = as_alice("create", "token", "mto-api-gateway-istio", "-n", GW_NS)
    c.expect("AC-ISO-6", "alice gets a token for the gateway's service account: refused", (got, "may not get a token" in err), ("refused", True), err[-160:])
    got, err = as_alice("create", "token", "default", "-n", API_NS)
    c.expect("AC-ISO-6", "alice gets a token for her own service account: accepted", got, "accepted", err[-160:] or "accepted")
    backend = c.kc("get", "pod", "-n", API_NS, "-l", "app=orders", "-o", "jsonpath={.items[0].metadata.name}").strip()
    got, err = as_alice("exec", "-n", API_NS, backend, "--", "true")
    # The backend image has no "true": an exec error after admission still means admission let it through.
    c.expect("AC-ISO-6", "alice execs into her own backend pod: not refused by admission", got != "refused", True, err[-160:] or "accepted")
    p = subprocess.run(["kubectl", "exec", "-n", GW_NS, gw_pod, "--", "pilot-agent", "version"], capture_output=True, text=True, timeout=120)
    c.expect("G.8", "a platform admin, who may change admission bindings, execs into a gateway pod: accepted", p.returncode, 0, p.stderr[-160:] or "accepted")
    # The gateway's own Deployment and pods: a rolling restart passes, an edit doesn't.
    got, err = as_alice("set", "image", "deploy/mto-api-gateway-istio", "-n", GW_NS, f"istio-proxy={IDLE_IMAGE}", "--dry-run=server")
    c.expect("AC-ISO-6", "alice changes the gateway Deployment's image: refused", (got, "change the pod template" in err), ("refused", True), err[-160:])
    got, err = as_alice("patch", "service", "mto-api-gateway-istio", "-n", GW_NS, "--type=merge", "-p", '{"spec":{"selector":{"app":"mine"}}}', "--dry-run=server")
    c.expect("AC-ISO-6", "alice points the gateway's Service at other pods: refused", (got, "or change its spec" in err), ("refused", True), err[-160:])
    # The waypoint: a new one with no ready pod leaves the lock off, and istiod keeps only what carries its label.
    got, err = as_alice("scale", "deploy/mto-api-gateway-waypoint", "-n", API_NS, "--replicas=0", "--dry-run=server")
    c.expect("AC-ISO-6", "alice scales the waypoint to 0: refused", (got, "may not scale the waypoint" in err), ("refused", True), err[-160:])
    got, err = as_alice("scale", "deploy/mto-api-gateway-waypoint", "-n", API_NS, "--replicas=2", "--dry-run=server")
    c.expect("G.8", "alice scales the waypoint to 2: accepted", got, "accepted", err[-160:] or "accepted")
    got, err = as_alice("label", "deploy/mto-api-gateway-waypoint", "-n", API_NS, "gateway.istio.io/managed-", "--dry-run=server")
    c.expect("AC-ISO-6", "alice removes the label gateway.istio.io/managed from the waypoint's Deployment: refused",
             (got, "may not remove or change the label gateway.istio.io/managed" in err), ("refused", True), err[-160:])
    got, err = as_alice("label", "pod", gw_pod, "-n", GW_NS, "api-gateway.stakater.com/gateway-", "--dry-run=server")
    c.expect("AC-ISO-6", "alice removes the gateway label from a running gateway pod: refused", (got, "is the API gateway's" in err), ("refused", True), err[-160:])
    got, err = as_alice("rollout", "restart", "deploy/mto-api-gateway-istio", "-n", GW_NS)
    c.expect("G.8", "alice restarts the gateway (a rolling restart): accepted", got, "accepted", err[-160:] or "accepted")
    c.kc("rollout", "status", "deploy/mto-api-gateway-istio", "-n", GW_NS, "--timeout=300s")
    c.expect("G.8", "the gateway's new pods start (Kubernetes' controllers pass) and orders serves",
             until(lambda: status("/orders/v2/get", orders_token()), 200, timeout=120), 200)
    # The policies know every label a gateway or waypoint pod carries, so a selector can't reach them by a new one.
    keys, pods = set(), {}
    for ns, sel in ((GW_NS, "gateway.networking.k8s.io/gateway-name=mto-api-gateway"),
                    (API_NS, "gateway.networking.k8s.io/gateway-name=mto-api-gateway-waypoint")):
        items = json.loads(c.kc("get", "pod", "-n", ns, "-l", sel, "-o", "json"))["items"]
        pods[sel.split("=")[1]] = len(items)
        for item in items:
            keys |= set(item["metadata"].get("labels", {}))
    c.expect("G.8", "the label guard reads at least one gateway pod and one waypoint pod", all(n > 0 for n in pods.values()), True, str(pods))
    known = c.kc("get", "validatingadmissionpolicy", "mto-api-gateway-tenant-policies", "-o",
                 "jsonpath={.spec.variables[?(@.name=='mayApplyToGateway')].expression}")
    c.expect("G.8", "every label key of the gateway and waypoint pods is in the policy's list", sorted(k for k in keys if f'"{k}"' not in known), [])


MANAGED_KINDS = ("gateway,httproute,authorizationpolicy,requestauthentication,peerauthentication,envoyfilter,telemetry,"
                 "serviceentry,destinationrule,configmap,podmonitor,service,certificates.cert-manager.io")
VLABEL = "api-gateway.stakater.com/version"


def tenant_items(namespaces=(GW_NS, API_NS)):
    """The objects Template Operator made for the extension in the tenant's namespaces, as "kind/ns/name", object.
    The mesh's objects (the gateway's and the waypoint's Service) carry the extension's label too, but are the mesh's:
    other checks restart them."""
    for ns in namespaces:
        for i in json.loads(c.kc("get", MANAGED_KINDS, "-n", ns, "-l", "api-gateway.stakater.com/managed=true", "-o", "json"))["items"]:
            if any(k.startswith("templates.v2.stakater.com/") for k in i["metadata"].get("labels", {})):
                yield f'{i["kind"]}/{ns}/{i["metadata"]["name"]}', i


def tenant_objects(namespaces=(GW_NS, API_NS), drop_label=None):
    """tenant_items as "kind/ns/name" -> [labels, spec or data]; Template Operator's bookkeeping labels left out."""
    out = {}
    for key, i in tenant_items(namespaces):
        labels = {k: v for k, v in i["metadata"].get("labels", {}).items()
                  if not k.startswith("templates.v2.stakater.com/") and k != drop_label}
        out[key] = [labels, i.get("spec", i.get("data"))]
    return out


def diff_objects(a, b):
    """The keys whose objects differ, are new or are gone."""
    return sorted(k for k in set(a) | set(b) if a.get(k) != b.get(k))


SNAPSHOT = os.path.join(HERE, "..", ".state", "drop3-before-install.json")


def snapshot():
    """team-y's objects before an install, for AC-OPS-4: lab.sh chart takes it before an upgrade from a release
    without 1.1.0 (drop 2), and removes it before any other install."""
    with open(SNAPSHOT, "w") as f:
        json.dump(tenant_objects(), f)


# The gateway's idle timeout for orders, as version 1.5.0 has it (story G.41), for the callers below. team-y is on
# 1.0.0 or 1.1.0 there: those keep an idle connection for 1 hour, go-httpbin closes it after 5 s, and a call that comes
# at that moment gets 503 with no move and no restart. Not mto-api-* and no managed label: admission, Template Operator
# and tenant_objects() leave it alone.
LAB_IDLE = {"apiVersion": "networking.istio.io/v1", "kind": "DestinationRule", "metadata": {"name": "lab-backend-idle", "namespace": GW_NS},
            "spec": {"host": f"orders.{API_NS}.svc.cluster.local", "exportTo": ["."],
                     "trafficPolicy": {"connectionPool": {"http": {"idleTimeout": "4s"}}}}}


class Steady:
    """A caller of orders about once a second, in a thread, through every change (AC-OPS-5, AC-OPS-6), with the gateway
    closing an idle connection to orders first (LAB_IDLE)."""
    def __init__(self):
        self.codes, self.halt, self.token = [], threading.Event(), orders_token()
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.t0 = self.t1 = 0.0
        self.idle = []

    def run(self):
        while not self.halt.is_set():
            t0 = time.time()
            try:
                self.codes.append(status("/orders/v2/get", self.token))
            except Exception:  # a kubectl that hangs or fails: the lab, not the gateway
                self.codes.append("ERR")
            time.sleep(max(0.0, 1.0 - (time.time() - t0)))

    def __enter__(self):
        c.apply(json.dumps(LAB_IDLE))
        try:
            self.idle = until(lambda: sorted(set(orders_idle())), ["4s"], timeout=120)
        except Exception:  # with raises before the block, so __exit__ never runs: remove the rule here
            self.drop_rule()
            raise
        self.t0 = time.time()
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.halt.set()
        self.thread.join(timeout=60)
        self.t1 = time.time()
        self.drop_rule()

    @staticmethod
    def drop_rule():
        c.kc("delete", "destinationrule", LAB_IDLE["metadata"]["name"], "-n", GW_NS, "--ignore-not-found")

    def summary(self):
        """Every answer but 200 fails, a refused or reset connection too; a bare "ERR" (kubectl exec failed) is the
        lab's, but too many of them, or too few calls for the time, fail as well."""
        noise = self.codes.count("ERR")
        failed = [x for x in self.codes if x not in (200, "ERR")]
        elapsed = self.t1 - self.t0
        if len(self.codes) < elapsed / 5:
            failed.append(f"only {len(self.codes)} calls in {elapsed:.0f} s")
        if noise > len(self.codes) / 10:
            failed.append(f"{noise} of {len(self.codes)} calls lost to the lab (kubectl exec)")
        if self.idle != ["4s"]:
            failed.append(f"the gateway pods' idle timeouts for orders were {self.idle}, not 4s, when the caller started")
        return failed, f"{len(self.codes)} calls in {elapsed:.0f} s, {self.codes.count(200)} x 200, {noise} lab errors (kubectl exec), others {failed[:5]}"


def gw_pods():
    return sorted(c.kc("get", "pod", "-n", GW_NS, "-l", "gateway.networking.k8s.io/gateway-name=mto-api-gateway",
                       "-o", "jsonpath={.items[*].metadata.name}").split())


def set_version(v):
    ti = json.loads(c.kc("get", TI, "api-gateway", "-n", GW_NS, "-o", "json"))
    params = [p for p in ti["spec"].get("parameters", []) if p["name"] != "version"] + [{"name": "version", "value": v}]
    c.kc("patch", TI, "api-gateway", "-n", GW_NS, "--type=merge", "-p", json.dumps({"spec": {"parameters": params}}))


def child_ref():
    return c.kc("get", TI, "api-gateway-policy-team-y", "-n", "mto-api-gateways", "-o", "jsonpath={.spec.templateRef.name}", check=False).strip()


def label_of(kind, ns, name, key=VLABEL):
    out = c.kc("get", kind, name, "-n", ns, "--ignore-not-found", "-o", "json", check=False).strip()
    return json.loads(out)["metadata"].get("labels", {}).get(key, "") if out else ""


def helm_upgrade(*args):
    chart = os.path.join(HERE, "..", "..", "..", "charts", "mto-extension-api-gateway-bootstrap")
    values = os.path.join(HERE, "..", ".state", "chart-values.yaml")
    return subprocess.run(["helm", "upgrade", "mto-api-gateway", chart, "-n", "mto-api-gateways", "-f", values, "--wait",
                           "--timeout", "10m", *args], capture_output=True, text=True)


def check_versions():
    """G.28, ADR-0015: an install changes no tenant; a team moves to 1.1.0 and back while a caller sees no 5xx or 403;
    admission refuses an unknown version; the preflight refuses an install that drops a version in use, and admission
    still allows that version; mto-api-gateway-versions lists the tenant."""
    versions_cm = lambda: (json.loads(c.kc("get", "configmap", "mto-api-gateway-versions", "-n", "mto-api-gateways", "--ignore-not-found",
                                           "-o", "json", check=False).strip() or "{}").get("data") or {}).get("team-y", "")
    c.expect("AC-OPS-5", "mto-api-gateway-versions lists team-y on 1.0.0", until(versions_cm, "1.0.0"), "1.0.0")
    c.expect("AC-OPS-4", "after the install team-y's policy still renders from 1.0.0", child_ref(), "api-gateway-policy-v1-0-0")
    before = tenant_objects()
    if os.path.exists(SNAPSHOT):
        with open(SNAPSHOT) as f:
            c.expect("AC-OPS-4", "installing the release that adds 1.1.0 changed none of team-y's objects",
                     diff_objects(json.load(f), before), [])
    else:
        c.record("INFO", "AC-OPS-4", "no snapshot: the last install was not an upgrade from a release without 1.1.0 (drop 2)", SNAPSHOT)
    c.expect("ADR-0015", "no team-y object carries the version label on 1.0.0",
             sorted(k for k, (labels, _) in before.items() if VLABEL in labels), [])
    gw = lambda v: {"apiVersion": "templates.v2.stakater.com/v2alpha1", "kind": "TemplateInstance",
                    "metadata": {"name": "probe", "namespace": API_NS},
                    "spec": {"templateRef": {"name": "api-gateway", "namespace": "mto-api-gateways"}, "parameters": [{"name": "version", "value": v}]}}
    for v, want in (("1.1.0", False), ("2.0.0", True)):
        refused, err = admission_error(gw(v))
        # A refusal counts only with the policy's message: any other kubectl error is not admission's answer.
        c.expect("AC-OPS-5", f"a gateway request with version {v}: {'refused' if want else 'accepted'} at admission",
                 (refused, "needs the parameter version" in err), (want, want), err[-140:] or "accepted")
    pods_before = gw_pods()
    with Steady() as client:
        set_version("1.1.0")
        c.expect("AC-OPS-5", "team-y on 1.1.0: its policy renders from api-gateway-policy-v1-1-0",
                 until(child_ref, "api-gateway-policy-v1-1-0", timeout=180), "api-gateway-policy-v1-1-0")
        moved = until(lambda: (label_of("gateway", GW_NS, "mto-api-gateway"), label_of("authorizationpolicy", GW_NS, "api.orders"),
                               label_of("httproute", API_NS, "api.orders"), cm(GW_NS, "mto-api-gateway-status.api-gateway", "version")),
                      ("1.1.0",) * 4, timeout=240)
        c.expect("AC-OPS-5", "... its Gateway, API rule, route and status carry 1.1.0", moved, ("1.1.0",) * 4)
        def made_by_to():
            items = [i for ns in (GW_NS, API_NS)
                     for i in json.loads(c.kc("get", MANAGED_KINDS, "-n", ns, "-l", "api-gateway.stakater.com/managed=true", "-o", "json"))["items"]
                     if any(k.startswith("templates.v2.stakater.com/") for k in i["metadata"].get("labels", {}))]
            return len(items) > 5, sorted(f'{i["kind"]}/{i["metadata"]["namespace"]}/{i["metadata"]["name"]}' for i in items
                                          if i["metadata"]["labels"].get(VLABEL) != "1.1.0")
        c.expect("AC-OPS-5", "... and so does every other object Template Operator made for team-y", until(made_by_to, (True, []), timeout=120), (True, []))
        c.expect("AC-OPS-5", "... mto-api-gateway-versions says 1.1.0", until(versions_cm, "1.1.0"), "1.1.0")
        time.sleep(20)  # let Template Operator finish every object
        c.expect("AC-OPS-5", "... and nothing else changed: the objects equal 1.0.0's without the label (the team's status ConfigMap left out: it names the version)",
                 [k for k in diff_objects(tenant_objects(drop_label=VLABEL), before) if not k.startswith("ConfigMap/team-y-gw/mto-api-gateway-status.")], [])
        c.expect("AC-OPS-5", "... orders serves on 1.1.0", until(lambda: status("/orders/v2/get", orders_token()), 200), 200)
        c.expect("AC-OPS-5", "... on the same gateway pods: the move restarts nothing", gw_pods(), pods_before)
        set_version("1.0.0")
        c.expect("AC-OPS-5", "moved back: the policy renders from api-gateway-policy-v1-0-0 again",
                 until(child_ref, "api-gateway-policy-v1-0-0", timeout=180), "api-gateway-policy-v1-0-0")
        back = until(lambda: diff_objects(tenant_objects(), before), [], timeout=240)
        c.expect("AC-OPS-5", "... and every object is as before the move", back, [])
        # AC-OPS-6: rolling restarts of the gateway and of the waypoint, under the same caller.
        for ns, deploy in ((GW_NS, "mto-api-gateway-istio"), (API_NS, "mto-api-gateway-waypoint")):
            c.kc("rollout", "restart", f"deploy/{deploy}", "-n", ns)
            c.kc("rollout", "status", f"deploy/{deploy}", "-n", ns, "--timeout=300s")
        time.sleep(10)
    failed, note = client.summary()
    c.expect("AC-OPS-5 AC-OPS-6", "a caller of orders through the move, the move back and both rolling restarts: no 5xx and no 403",
             failed, [], note)
    # The preflight: an install that allows only 1.1.0 while team-y names 1.0.0 is refused, and names the tenant.
    p = helm_upgrade("--set-json", 'versions.allowed=["1.1.0"]')
    log = c.kc("logs", "job/mto-api-gateway-preflight", "-n", "mto-api-gateways", check=False)
    c.expect("AC-OPS-5", "an install that drops 1.0.0 while team-y uses it: refused by the preflight",
             (p.returncode != 0, "pre-upgrade hooks failed" in p.stderr), (True, True), p.stderr.strip()[-160:])
    c.expect("AC-OPS-5", "... its log names the tenant and the request",
             "tenant team-y: the gateway request team-y-gw/api-gateway names version 1.0.0" in log, True, log.strip()[-200:])
    refused, err = admission_error(gw("1.0.0"))
    c.expect("AC-OPS-5", "... and nothing changed: admission still allows 1.0.0", refused, False, err[-140:] or "accepted")
    c.expect("AC-OPS-5", "... and orders serves", status("/orders/v2/get", orders_token()), 200)
    # A tenant's request for another Template, with a "|" in its templateRef, can't block an install.
    c.apply(json.dumps({"apiVersion": "templates.v2.stakater.com/v2alpha1", "kind": "TemplateInstance", "metadata": {"name": "pipe", "namespace": API_NS},
                        "spec": {"templateRef": {"name": "api-gateway", "namespace": "mto-api-gateways|"}, "parameters": [{"name": "version", "value": "|"}]}}))
    try:
        p = helm_upgrade()
        c.expect("G.28", "the next install with every version allowed passes its preflight, also next to a request whose templateRef holds a '|'",
                 p.returncode, 0, p.stderr.strip()[-160:])
    finally:
        delete(TI, API_NS, "pipe")


FROM_REF = os.path.join(HERE, "..", ".state", "from", "ref")  # lab.sh chart-from: "<ref> <commit>" of the release installed now


def helm_rollback(revision):
    return subprocess.run(["helm", "rollback", "mto-api-gateway", str(revision), "-n", "mto-api-gateways", "--wait",
                           "--timeout", "10m"], capture_output=True, text=True)


def helm_revision():
    return json.loads(subprocess.run(["helm", "status", "mto-api-gateway", "-n", "mto-api-gateways", "-o", "json"],
                                     capture_output=True, text=True, check=True).stdout)["version"]


def tenant_uids():
    """The uid of each of team-y's objects (tenant_items) and of every TemplateInstance in the platform namespace: the
    parent and the tenants' children. A new uid means the object was deleted and made again."""
    out = {key: i["metadata"]["uid"] for key, i in tenant_items()}
    for i in json.loads(c.kc("get", TI, "-n", "mto-api-gateways", "-o", "json"))["items"]:
        out[f'TemplateInstance/mto-api-gateways/{i["metadata"]["name"]}'] = i["metadata"]["uid"]
    return out


def not_rendered():
    """The extension's TemplateInstances (the parent, the children, team-y's requests) that Template Operator has not
    rendered from their Template as it is now. Rendered means: phase Ready, observedGeneration equal to the instance's
    generation, and resolvedTemplateRef naming its Template at the Template's generation. Template Operator writes them
    in one status update, after it applied the objects and deleted the orphans. A missing field counts as not
    rendered, so a wait on this never passes on missing data."""
    gens = {t["metadata"]["name"]: t["metadata"]["generation"] for t in
            json.loads(c.kc("get", "templates.templates.v2.stakater.com", "-n", "mto-api-gateways", "-o", "json"))["items"]}
    out = []
    for ns in ("mto-api-gateways", GW_NS, API_NS):
        for i in json.loads(c.kc("get", TI, "-n", ns, "-o", "json"))["items"]:
            ref = i["spec"]["templateRef"]
            if ref.get("namespace") != "mto-api-gateways":
                continue
            st = i.get("status") or {}
            got = (st.get("phase"), st.get("observedGeneration"), (st.get("resolvedTemplateRef") or {}).get("name"),
                   (st.get("resolvedTemplateRef") or {}).get("generation"))
            if None in got or got != ("Ready", i["metadata"]["generation"], ref["name"], gens.get(ref["name"])):
                out.append(f'{ns}/{i["metadata"]["name"]}: phase {got[0]}, generation {got[1]} of {i["metadata"]["generation"]}, '
                           f'template {got[2]} at {got[3]} of {gens.get(ref["name"])}')
    return out


def unsettled():
    """team-y's gateway and waypoint Deployments that don't yet run the replicas they should, every one ready: their
    autoscaler's minimum (Istio makes the autoscaler from the infrastructure ConfigMap), or else the Deployment's."""
    out = []
    for ns, name in ((GW_NS, "mto-api-gateway-istio"), (API_NS, "mto-api-gateway-waypoint")):
        d = json.loads(c.kc("get", "deploy", name, "-n", ns, "-o", "json"))
        hpa = c.kc("get", "hpa", name, "-n", ns, "--ignore-not-found", "-o", "jsonpath={.spec.minReplicas}").strip()
        want = int(hpa) if hpa else d["spec"]["replicas"]
        got = (d["status"].get("readyReplicas", 0), d["status"].get("replicas", 0))
        if got != (want, want):
            out.append(f"{ns}/{name}: {got[0]} ready of {got[1]}, want {want}")
    return out


def check_upgrade():
    """G.10, AC-OPS-9: from the release installed now (in make live-upgrade, the chart of FROM), an upgrade to this
    tree's chart and a helm rollback, each under a caller of orders: no object of team-y changes or is replaced, its
    gateway pods stay, the caller sees no 5xx and no 403."""
    rev = helm_revision()
    origin = open(FROM_REF).read().strip() if os.path.exists(FROM_REF) else "not lab.sh chart-from"
    c.record("INFO", "G.10", f"the release installed now: revision {rev}, {origin}")
    c.expect("AC-OPS-9", "before the upgrade: Template Operator has rendered every request", until(not_rendered, [], timeout=180), [])
    # Right after an install the gateway and the waypoint run one pod each, and their autoscalers add the others: a pod
    # that joins while the caller runs would be measured as the upgrade's. So the caller starts once both have settled.
    c.expect("AC-OPS-9", "... team-y's gateway and waypoint run their minimum replicas, every one ready",
             until(unsettled, [], timeout=300), [])
    c.expect("AC-OPS-9", "... and orders serves: 200 five times in a row",
             until(lambda: [status("/orders/v2/get", orders_token()) for _ in range(5)], [200] * 5, timeout=120), [200] * 5)
    before, uids, pods = tenant_objects(), tenant_uids(), gw_pods()
    # Never compare nothing with nothing: an empty list on both sides would pass every row below.
    c.expect("AC-OPS-9", "... team-y has objects to compare, and a gateway pod", (len(before) > 5, bool(pods)), (True, True),
             f"{len(before)} objects, pods {pods}")
    for row, step, run in (("AC-OPS-4 AC-OPS-9", "the upgrade to this tree's chart", helm_upgrade),
                           ("AC-OPS-9", f"the rollback to revision {rev}", lambda: helm_rollback(rev))):
        with Steady() as caller:
            p = run()
            done = c.expect(row, f"{step}: helm passes", p.returncode, 0, p.stderr.strip()[-200:] if p.returncode else "passed")
            if done:
                c.expect(row, "... Template Operator renders every request from the Templates now installed",
                         until(not_rendered, [], timeout=300), [])
                c.expect(row, "... none of team-y's objects changed, is new or is gone", diff_objects(before, tenant_objects()), [])
                now = tenant_uids()
                c.expect(row, "... none was replaced: each keeps its uid", sorted(k for k in uids if now.get(k) != uids[k]), [])
                # A pod gone means a restart; a new one may be the autoscaler reaching its minimum after the install.
                now_pods = gw_pods()
                c.expect(row, "... every gateway pod of team-y from before still runs: none restarted",
                         sorted(set(pods) - set(now_pods)), [], f"before {pods}, now {now_pods}")
            time.sleep(5)
        failed, note = caller.summary()
        c.expect(row, f"... a caller of orders through {step}: no 5xx and no 403", failed, [], note)
        if not done:
            return


def check_lifecycle_g7():
    """G.7: an API deleted takes its route, rule and lock and nothing else; a hand edit is refused or reverted; a team
    user can't change its gateway; a tenant deleted takes its gateway and child, and no other tenant changes."""
    # AC-LIFE-2: an API on a Service of its own.
    c.apply(json.dumps({"apiVersion": "v1", "kind": "Service", "metadata": {"name": "g7svc", "namespace": API_NS},
                        "spec": {"selector": {"app": "orders"}, "ports": [{"name": "http", "port": 80, "targetPort": 8080}]}}))
    instance(API_NS, "g7", "api", {"path": "/g7", "rewrite": "/anything/g7", "service": "g7svc", "port": "80"})
    t = tok({"azp": f"g7-{c.RUN}", "allowed_apis": ["api.team-y.g7"]})
    try:
        made = until(lambda: (exists("httproute", API_NS, "api.g7"), exists("authorizationpolicy", GW_NS, "api.g7"),
                              exists("authorizationpolicy", API_NS, "mto-api-gateway-lock-g7svc")), (True, True, True), timeout=180)
        c.expect("AC-LIFE-2", "api g7 on Service g7svc: its route, its API rule and its lock", made, (True, True, True))
        c.expect("AC-LIFE-2", "... it serves on its default host", until(lambda: status("/g7/get", t, host="g7.team-y.apis.example.com"), 200, timeout=120), 200)
        others = {k: v for k, v in tenant_objects().items() if ".g7" not in k and "g7svc" not in k and "mto-api-gateway-apis" not in k}
        c.expect("AC-LIFE-2", "... the tenant's other objects are read (more than 5)", len(others) > 5, True, f"{len(others)} objects")
        delete(TI, API_NS, "g7")
        gone = until(lambda: (exists("httproute", API_NS, "api.g7"), exists("authorizationpolicy", GW_NS, "api.g7"),
                              exists("authorizationpolicy", API_NS, "mto-api-gateway-lock-g7svc")), (False, False, False), timeout=180)
        c.expect("AC-LIFE-2", "deleting it removes its route, its API rule and its lock", gone, (False, False, False))
        time.sleep(15)
        after = {k: v for k, v in tenant_objects().items() if ".g7" not in k and "g7svc" not in k and "mto-api-gateway-apis" not in k}
        c.expect("AC-LIFE-2", "... and no other object of the tenant changed (orders, payments, the gateway)", diff_objects(others, after), [])
    finally:
        delete(TI, API_NS, "g7")
        delete("service", API_NS, "g7svc")
    # AC-LIFE-4: a hand edit of the token check.
    ra = ["requestauthentication", "mto-api-gateway-jwt", "-n", GW_NS]
    rules = lambda: c.kc("get", *ra, "-o", "jsonpath={.spec.jwtRules[*].audiences}", check=False).strip()
    want = rules()
    outcome, detail = try_change(["patch", *ra, "--type=json", "-p", '[{"op":"remove","path":"/spec/jwtRules/0/audiences"}]'], rules, want)
    c.expect("AC-LIFE-4", "an admin removes the audience from the token check: refused or reverted", outcome in ("refused", "reverted"), True,
             f"{outcome}: {detail}")
    c.expect("AC-LIFE-4 AC-AUTH-2", "... a token for another audience is still refused",
             status("/orders/v2/get", orders_token(aud="other")) in (401, 403), True)
    c.expect("AC-LIFE-4", "... and a good token still passes", status("/orders/v2/get", orders_token()), 200)
    # AC-LIFE-6: a team user can't change or remove its gateway's objects.
    c.apply(json.dumps(ALICE_ROLE))
    for what, args in (("deletes the Gateway", ["delete", "gateway", "mto-api-gateway", "-n", GW_NS, "--dry-run=server"]),
                       ("edits the gateway's settings ConfigMap", ["patch", "configmap", "mto-api-gateway-infra", "-n", GW_NS, "--type=merge",
                                                                 "-p", '{"data":{"deployment":"spec: {}"}}', "--dry-run=server"]),
                       ("deletes the API rule api.orders", ["delete", "authorizationpolicy", "api.orders", "-n", GW_NS, "--dry-run=server"])):
        p = subprocess.run(["kubectl", "--as", ALICE, *args], capture_output=True, text=True)
        refused = p.returncode != 0 and denied(p.stderr)
        c.expect("AC-LIFE-6", f"alice {what}: refused at admission", refused, True, p.stderr.strip()[-160:] or "accepted")
    # AC-LIFE-3: tenant team-z gets a gateway, then the tenant is deleted.
    tenant = json.loads(c.kc("get", "tenants.tenantoperator.stakater.com", "team-z", "-o", "json"))
    zns = "team-z-dev"
    try:
        # AC-LIFE-1: team-z's first gateway request, with only its version. AC-ISO-9: its own label names team-y.
        c.expect("AC-LIFE-1", "before its request, team-z has no gateway and no child",
                 (exists("gateway", zns, "mto-api-gateway"), exists(TI, "mto-api-gateways", "api-gateway-policy-team-z")), (False, False))
        c.apply(json.dumps({"apiVersion": "templates.v2.stakater.com/v2alpha1", "kind": "TemplateInstance",
                            "metadata": {"name": "api-gateway", "namespace": zns, "labels": {"stakater.com/tenant": "team-y"}},
                            "spec": {"templateRef": {"name": "api-gateway", "namespace": "mto-api-gateways"},
                                     "parameters": [{"name": "version", "value": "1.0.0"}]}}))
        c.expect("AC-LIFE-3 AC-LIFE-1", "team-z asks for its gateway: Programmed",
                 until(lambda: c.kc("get", "gateway", "mto-api-gateway", "-n", zns, "-o",
                                    "jsonpath={.status.conditions[?(@.type=='Programmed')].status}", check=False).strip(), "True", timeout=300), "True")
        c.expect("AC-LIFE-1", "... its autoscaler, and its status says ok",
                 until(lambda: (exists("hpa", zns, "mto-api-gateway-istio"), cm(zns, "mto-api-gateway-status.api-gateway")), (True, "ok"), timeout=180), (True, "ok"))
        c.expect("AC-LIFE-3 AC-LIFE-1", "... with its child, which renders the token check and the header strip in team-z-dev",
                 until(lambda: (exists(TI, "mto-api-gateways", "api-gateway-policy-team-z"), exists("requestauthentication", zns, "mto-api-gateway-jwt"),
                                exists("envoyfilter", zns, "mto-api-gateway-strip-headers")), (True, True, True), timeout=180), (True, True, True))
        gw = json.loads(c.kc("get", "gateway", "mto-api-gateway", "-n", zns, "-o", "json"))
        listeners = sorted((ln.get("hostname", ""), ln["allowedRoutes"]["namespaces"]["from"],
                            json.dumps(ln["allowedRoutes"]["namespaces"].get("selector") or {}, sort_keys=True)) for ln in gw["spec"]["listeners"])
        c.expect("AC-ISO-9", "the request's own label says team-y: its listener still takes only team-z's namespaces, on *.team-z.apis.example.com",
                 listeners, [("*.team-z.apis.example.com", "Selector", json.dumps({"matchLabels": {"stakater.com/tenant": "team-z"}}, sort_keys=True))])
        before = tenant_objects()
        c.kc("delete", "tenants.tenantoperator.stakater.com", "team-z", "--wait=false")
        # The Multi-Tenant Operator keeps a deleted tenant's namespaces unless the Tenant sets
        # namespaces.onDeletePurgeNamespaces; the gateway goes either way, as the parent reads the Tenants.
        gone = until(lambda: (exists("gateway", zns, "mto-api-gateway"), exists(TI, "mto-api-gateways", "api-gateway-policy-team-z"),
                              "team-z" in c.kc("get", "configmap", "mto-api-gateway-versions", "-n", "mto-api-gateways", "-o", "jsonpath={.data}")),
                     (False, False, False), timeout=600)
        c.expect("AC-LIFE-3", "deleting tenant team-z removes its gateway, its child and its line in mto-api-gateway-versions",
                 gone, (False, False, False))
        kept = bool(c.kc("get", "ns", zns, "--ignore-not-found", "-o", "name", check=False).strip())
        c.record("INFO", "AC-LIFE-3", "the Multi-Tenant Operator keeps the tenant's namespaces (onDeletePurgeNamespaces is off)" if kept
                 else "the tenant's namespaces are gone", f"{zns} exists: {kept}")
        c.expect("AC-LIFE-3", "... and nothing of team-y changed", (len(before) > 5, diff_objects(before, tenant_objects())), (True, []),
                 f"{len(before)} objects of team-y compared")
        c.expect("AC-LIFE-3", "... team-y's orders serves", status("/orders/v2/get", orders_token()), 200)
    finally:
        if not c.kc("get", "tenants.tenantoperator.stakater.com", "team-z", "--ignore-not-found", "-o", "name", check=False).strip():
            c.apply(json.dumps({"apiVersion": tenant["apiVersion"], "kind": "Tenant", "metadata": {"name": "team-z"}, "spec": tenant["spec"]}))
            until(lambda: bool(c.kc("get", "ns", zns, "--ignore-not-found", "-o", "name", check=False).strip()), True, timeout=300)
        delete(TI, zns, "api-gateway")


# G.18, ADR-0009: the entry point through the real OpenShift router (hack/lab/router/setup.sh). The lab CA stands in
# for OpenShift's service CA: the lab makes each gateway's entry certificate, as the service CA would for the
# annotation the chart puts on the gateway's Service.
ROUTER = "https://router-default.openshift-ingress.svc.cluster.local"
ZNS = "team-z-dev"
ENTRY_VALUES = """gateway:
  sharedHosts:
    - host: front.lab
      paths:
        team-y: [/orders]
        team-z: [/billing]
  internalDomain: apps.lab
  internalHosts:
    team-y: [orders-team-y.apps.lab]
"""
BILLING = {"apiVersion": "v1", "kind": "List", "items": [
    {"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "billing", "namespace": ZNS},
     "spec": {"selector": {"matchLabels": {"app": "billing"}}, "template": {"metadata": {"labels": {"app": "billing"}}, "spec": {"containers": [
         {"name": "httpbin", "image": ECHO_IMAGE, "ports": [{"containerPort": 8080}],
          "resources": {"requests": {"cpu": "10m", "memory": "32Mi"}, "limits": {"cpu": "200m", "memory": "64Mi"}},
          "readinessProbe": {"httpGet": {"path": "/status/200", "port": 8080}, "periodSeconds": 5}}]}}}},
    {"apiVersion": "v1", "kind": "Service", "metadata": {"name": "billing", "namespace": ZNS},
     "spec": {"selector": {"app": "billing"}, "ports": [{"name": "http", "port": 80, "targetPort": 8080}]}}]}


def via_router(host, path, token=""):
    """A call to the router, with host as SNI and Host, as a caller outside the cluster makes it."""
    out = c.client(c.OUTSIDER, "req", ROUTER + path, host, token)
    try:
        return json.loads(out.splitlines()[-1])
    except (ValueError, IndexError):
        return {"status": "ERR", "body": out[-160:]}


def entry_routes(ns):
    """host+path -> Admitted status of the extension's entry Routes in ns."""
    out = json.loads(c.kc("get", "routes.route.openshift.io", "-n", ns, "-l", "api-gateway.stakater.com/managed", "-o", "json"))  # an error fails the check
    got = {}
    for r in out["items"]:
        if not r["metadata"]["name"].startswith("mto-api-entry-"):
            continue
        conds = [x for i in r.get("status", {}).get("ingress", []) for x in i.get("conditions", []) if x["type"] == "Admitted"]
        got[r["spec"]["host"] + r["spec"].get("path", "")] = conds[0]["status"] if conds else "-"
    return got


def entry_secret(ns, name):
    crt = subprocess.run([os.path.join(HERE, "..", "router", "setup.sh"), "cert", name, f"mto-api-gateway-istio.{ns}.svc",
                          f"mto-api-gateway-istio.{ns}.svc.cluster.local"], capture_output=True, text=True, check=True).stdout.strip().splitlines()[-1]
    c.apply(c.kc("create", "secret", "tls", "mto-api-gateway-entry-tls", "-n", ns, "--cert", crt, "--key", crt[:-4] + ".key",
                 "--dry-run=client", "-o", "yaml"))


def check_entry():
    """G.18: two tenants share front.lab by path and team-y has an internal host, each through a reencrypt Route of
    the extension and the real OpenShift router to the tenant's gateway; the router sends no SNI; a team's own Route or
    Ingress for a granted host is refused; a tenant below 1.2.0 gets no Route, and its line says why."""
    if not c.kc("get", "deploy", "router-default", "-n", "openshift-ingress", "--ignore-not-found", "-o", "name", check=False).strip():
        raise RuntimeError("the lab router is not installed: run hack/lab/router/setup.sh first")
    yt = tok({"azp": f"front-{c.RUN}", "allowed_apis": ["api.team-y.front"]})
    zt = tok({"azp": f"billing-{c.RUN}", "allowed_apis": ["api.team-z.billing"]})
    c.apply(json.dumps(ALICE_ROLE))
    try:
        entry_secret(GW_NS, "entry-team-y")
        entry_secret(ZNS, "entry-team-z")
        helm_chart(extra=ENTRY_VALUES)
        c.apply(json.dumps(BILLING))
        set_version("1.2.0")
        instance(ZNS, "api-gateway", "api-gateway", {"version": "1.2.0"})
        instance(API_NS, "front", "api", {"host": "front.lab", "path": "/orders/v2", "rewrite": "/anything/orders/v1",
                                         "internalHost": "orders-team-y.apps.lab", "service": "orders", "port": "80"})
        instance(API_NS, "inner", "api", {"host": "-", "internalHost": "orders-team-y.apps.lab", "path": "/inner",
                                         "rewrite": "/anything/inner", "service": "orders", "port": "80"})
        instance(ZNS, "billing", "api", {"host": "front.lab", "path": "/billing", "rewrite": "/anything/billing", "service": "billing",
                                       "port": "80", "backendLock": "off"})
        instance(API_NS, "grab", "api", {"host": "front.lab", "path": "/billing/admin", "service": "orders", "port": "80"})
        want_y = {"front.lab/orders": "True", "orders-team-y.apps.lab": "True"}
        c.expect("AC-ISO-10 AC-ISO-13", "team-y on 1.2.0: one reencrypt Route per grant, admitted by the router",
                 until(lambda: entry_routes(GW_NS), want_y, timeout=300), want_y)
        c.expect("AC-ISO-10", "team-z on 1.2.0: its Route for front.lab/billing, admitted beside team-y's (another namespace)",
                 until(lambda: entry_routes(ZNS), {"front.lab/billing": "True"}, timeout=300), {"front.lab/billing": "True"})
        c.expect("G.18", "team-y's request status lists its grants",
                 (cm(GW_NS, "mto-api-gateway-status.api-gateway", "sharedHosts"), cm(GW_NS, "mto-api-gateway-status.api-gateway", "internalHosts")),
                 ("front.lab/orders", "orders-team-y.apps.lab"))
        c.expect("G.18", "the gateway's entry listener: no host name, the entry certificate",
                 c.kc("get", "gateway", "mto-api-gateway", "-n", GW_NS, "-o",
                      "jsonpath={range .spec.listeners[?(@.name=='entry')]}{.hostname}|{.tls.certificateRefs[0].name}{end}").strip(),
                 "|mto-api-gateway-entry-tls")
        c.expect("G.18 R3", "the gateway's Service carries the service CA annotation (Istio copies it from the Gateway)",
                 c.kc("get", "service", "mto-api-gateway-istio", "-n", GW_NS, "-o",
                      r"jsonpath={.metadata.annotations.service\.beta\.openshift\.io/serving-cert-secret-name}").strip(), "mto-api-gateway-entry-tls")
        c.expect("G.18", "api front: ok, with its public and internal URL",
                 until(lambda: (cm(API_NS, "api.front"), cm(API_NS, "api.front", "url"), cm(API_NS, "api.front", "internalUrl")),
                       ("ok", "https://front.lab/orders/v2", "https://orders-team-y.apps.lab/orders/v2"), timeout=180),
                 ("ok", "https://front.lab/orders/v2", "https://orders-team-y.apps.lab/orders/v2"))
        c.expect("G.18", "api inner (host \"-\"): ok, only on the internal host",
                 until(lambda: (cm(API_NS, "api.inner"), cm(API_NS, "api.inner", "url")), ("ok", "https://orders-team-y.apps.lab/inner"), timeout=180),
                 ("ok", "https://orders-team-y.apps.lab/inner"))
        why = until(lambda: cm(API_NS, "api.grab", "reason"), "path /billing/admin on the shared host front.lab is not under one of tenant team-y's prefixes there (/orders)", timeout=180)
        c.expect("AC-ISO-10", "team-y's api on team-z's prefix of the shared host: refused", why,
                 "path /billing/admin on the shared host front.lab is not under one of tenant team-y's prefixes there (/orders)")
        # The calls: the outsider pod -> the router -> the tenant's gateway.
        c.expect("AC-ISO-10", "front.lab/orders/v2 with team-y's token: 200 from team-y's backend, through the router",
                 until(lambda: via_router("front.lab", "/orders/v2/get", yt)["status"], 200, timeout=240), 200)
        r = via_router("front.lab", "/orders/v2/get", yt)
        c.expect("AC-ISO-10", "... the backend got the call on its rewritten path, from the router", (r.get("url") or "").split("?")[0].endswith("/anything/orders/v1/get"), True, r.get("url") or str(r))
        c.expect("AC-ISO-10", "front.lab/billing with team-z's token: 200 from team-z's backend",
                 until(lambda: via_router("front.lab", "/billing/x", zt)["status"], 200, timeout=240), 200)
        c.expect("AC-ISO-10", "front.lab/billing with team-y's token: 403 (the token is not for billing)", via_router("front.lab", "/billing/x", yt)["status"], 403)
        c.expect("AC-ISO-10", "front.lab/orders/v2 with no token: refused at team-y's gateway (the token floor)", via_router("front.lab", "/orders/v2/get")["status"], 403)
        # A move back (migration.md 3.g): a platform admin, who may update admission policy bindings, puts an old
        # release's Route back on the shared host with a longer path; the router sends that path to it, past the
        # gateway, and back to the gateway when it is deleted (R1: the longest path wins).
        old = {"apiVersion": "route.openshift.io/v1", "kind": "Route", "metadata": {"name": "billing-old", "namespace": ZNS},
               "spec": {"host": "front.lab", "path": "/billing/old", "to": {"kind": "Service", "name": "billing"},
                        "port": {"targetPort": 8080}, "tls": {"termination": "edge", "insecureEdgeTerminationPolicy": "None"}}}
        try:
            c.apply(json.dumps(old))
            c.expect("AC-MIG-1 R1", "an admin puts an old Route back on front.lab/billing/old: admitted beside team-z's /billing",
                     until(lambda: c.kc("get", "routes.route.openshift.io", "billing-old", "-n", ZNS, "-o",
                                        "jsonpath={.status.ingress[0].conditions[?(@.type=='Admitted')].status}", check=False).strip(), "True", timeout=120), "True")
            c.expect("AC-MIG-1 R1", "... front.lab/billing/old/anything with no token: the old backend answers (the longer path wins)",
                     until(lambda: via_router("front.lab", "/billing/old/anything")["status"], 404, timeout=120), 404)
            c.expect("AC-MIG-1 R1", "... front.lab/billing/x with no token: still team-z's gateway (403)", via_router("front.lab", "/billing/x")["status"], 403)
        finally:
            delete("routes.route.openshift.io", ZNS, "billing-old")
        c.expect("AC-MIG-1 R1", "... the old Route deleted: front.lab/billing/old is team-z's gateway again (403 with no token)",
                 until(lambda: via_router("front.lab", "/billing/old/anything")["status"], 403, timeout=120), 403)
        c.expect("AC-ISO-10 R1", "front.lab/ordersx: the router's own 503; no gateway is reached", via_router("front.lab", "/ordersx/get", yt)["status"], 503)
        c.expect("AC-ISO-10", "front.lab/ with team-y's token: the router's 503 (no grant)", via_router("front.lab", "/", yt)["status"], 503)
        c.expect("AC-ISO-13", "orders-team-y.apps.lab/orders/v2 with team-y's token: 200 (the internal host)",
                 until(lambda: via_router("orders-team-y.apps.lab", "/orders/v2/get", yt)["status"], 200, timeout=240), 200)
        inner_t = tok({"azp": f"inner-{c.RUN}", "allowed_apis": ["api.team-y.inner"]})
        c.expect("AC-ISO-13", "orders-team-y.apps.lab/inner: 200 (the API with host \"-\")", via_router("orders-team-y.apps.lab", "/inner/get", inner_t)["status"], 200)
        c.expect("AC-ISO-13", "front.lab/inner: the router's 503 (no Route there; the render checks test that inner's route has only its internal host)", via_router("front.lab", "/inner/get", inner_t)["status"], 503)
        c.expect("AC-ISO-2", "orders-team-y.apps.lab/billing with team-z's token: 403 at team-y's gateway", via_router("orders-team-y.apps.lab", "/billing/x", zt)["status"], 403)
        # R4: the router's connection to the gateway carries no SNI, and checks the Service name in the certificate.
        conf = c.kc("exec", "-n", "openshift-ingress", "deploy/router-default", "--", "cat", "/var/lib/haproxy/conf/haproxy.config", check=False)
        lines = [l.strip() for l in conf.splitlines() if l.strip().startswith("server ") and "verifyhost mto-api-gateway-istio.team-y-gw.svc" in l]
        c.expect("R4", "the router's server lines for team-y's gateway: verifyhost mto-api-gateway-istio.team-y-gw.svc, no sni",
                 (len(lines) > 0, any(" sni " in l for l in lines)), (True, False), lines[0][-160:] if lines else "no such line")
        # A team's own Route or Ingress for a granted host (the Route CRD is served by the Kubernetes API server here).
        route = lambda name, spec: {"apiVersion": "route.openshift.io/v1", "kind": "Route", "metadata": {"name": name, "namespace": API_NS},
                                    "spec": dict(spec, to={"kind": "Service", "name": "orders"})}
        for what, m in (("a Route for front.lab/orders/admin", route("grab", {"host": "front.lab", "path": "/orders/admin"})),
                        ("a Route with no host and the subdomain orders-team-y (it would get orders-team-y.apps.lab)",
                         route("grab2", {"subdomain": "orders-team-y"})),
                        ("a Route with no host and the subdomain orders.team-y (more than one label: on a router whose domain "
                         "is the base domain, a gateway host)", route("grab3", {"subdomain": "orders.team-y"})),
                        ("an Ingress for orders-team-y.apps.lab",
                         {"apiVersion": "networking.k8s.io/v1", "kind": "Ingress", "metadata": {"name": "grab", "namespace": API_NS},
                          "spec": {"rules": [{"host": "orders-team-y.apps.lab", "http": {"paths": [{"path": "/", "pathType": "Prefix",
                                   "backend": {"service": {"name": "orders", "port": {"number": 80}}}}]}}]}})):
            refused, err = admission_as(ALICE, m)
            c.expect("G.18 ADR-0009", f"alice makes {what}: refused at admission", (refused, denied(err)), (True, True), err[-200:] or "accepted")
        entry_name = c.kc("get", "routes.route.openshift.io", "-n", GW_NS, "-l", "api-gateway.stakater.com/managed", "-o",
                          "jsonpath={range .items[?(@.spec.host=='front.lab')]}{.metadata.name}{end}").strip()
        outcome, err = as_alice("patch", "routes.route.openshift.io", entry_name, "-n", GW_NS, "--type=merge", "--dry-run=server",
                                "-p", json.dumps({"spec": {"to": {"kind": "Service", "name": "orders", "weight": 100}}}))
        c.expect("G.18 ADR-0009", f"alice points the extension's entry Route {entry_name or '(none)'} at her own Service: refused at admission",
                 (bool(entry_name), outcome), (True, "refused"), err[-200:] or outcome)
        refused, err = admission_as(ALICE, route("shop", {"host": "shop.lab"}))
        c.expect("G.18 ADR-0009", "alice makes a Route for her own host shop.lab: allowed", refused, False, err[-200:])
        # Back below 1.2.0: the Routes go, the grant is listed as unused, the APIs that need 1.2.0 are refused.
        set_version("1.1.0")
        c.expect("G.18", "team-y moves to 1.1.0: its entry Routes are removed", until(lambda: entry_routes(GW_NS), {}, timeout=300), {})
        line = lambda: cm("mto-api-gateways", "mto-extension-api-gateway-skipped-tenants", "team-y\\.entry")
        c.expect("G.18", "... the skipped-tenants line team-y.entry says why",
                 until(lambda: "need version 1.2.0 or later of its gateway; it uses 1.1.0" in line(), True, timeout=180), True, line())
        c.expect("G.18", "... api front is refused (internalHost needs 1.2.0)", until(lambda: cm(API_NS, "api.front"), "refused", timeout=180), "refused")
        c.expect("G.18", "... api inner is refused too (host \"-\" needs 1.2.0)", until(lambda: cm(API_NS, "api.inner"), "refused", timeout=180), "refused")
        c.expect("G.18", "... its gateway has no entry listener",
                 until(lambda: c.kc("get", "gateway", "mto-api-gateway", "-n", GW_NS, "-o", "jsonpath={.spec.listeners[*].name}").split(), ["tenant"], timeout=180),
                 ["tenant"])
        c.expect("G.18", "... front.lab/orders gets the router's 503", until(lambda: via_router("front.lab", "/orders/v2/get", yt)["status"], 503, timeout=120), 503)
        c.expect("G.18", "... team-z still serves front.lab/billing", via_router("front.lab", "/billing/x", zt)["status"], 200)
        c.expect("G.18", "... team-y's orders still serves on its own host", status("/orders/v2/get", orders_token()), 200)
    finally:
        for ns, name in ((API_NS, "front"), (API_NS, "inner"), (API_NS, "grab"), (ZNS, "billing"), (ZNS, "api-gateway")):
            delete(TI, ns, name)
        set_version("1.0.0")
        helm_chart()
        c.kc("delete", "-f", "-", "--ignore-not-found", stdin=json.dumps(BILLING), check=False)
        for ns in (GW_NS, ZNS):
            delete("secret", ns, "mto-api-gateway-entry-tls")


# G.27: stable issuer keys, with the lab Keycloak (hack/lab/keycloak/keycloak.yaml, lib/keycloak.py). The gateway
# reads the realm's keys from its jwksUri; istiod refreshes them every PILOT_JWT_PUB_KEY_REFRESH_INTERVAL (3 min here).
KC_CERTS = "http://keycloak.default.svc.cluster.local:8080/realms/apis/protocol/openid-connect/certs"
KEYS_VALUES = f"""auth:
  issuers:
    k: {{ url: "https://idp-k.lab/realms/apis", audiences: [apis], jwksUri: "{KC_CERTS}" }}
  tenantIssuers:
    team-y: [a, k]
"""
REFRESH = 200  # s: more than istiod's 3 min key refresh
TOKEN_LIFE = 120  # s: the realm's access token life (keycloak.py)


class Callers:
    """One caller, as an app with a cached token: a call every second to orders, a new token every 20 s (the old one
    is kept when the realm can't mint). Counts the answers per phase."""

    def __init__(self, kc):
        self.kc, self.phase, self.stop = kc, "start", threading.Event()
        self.counts, self.kids = {}, {}
        self.token, self.minted = None, 0
        self.mint_times = []  # when each token was minted
        self.odd = {}  # per phase: the time and body of each answer that is not 200, for the report

    def run(self):
        while not self.stop.is_set():
            t0 = time.time()
            if t0 - self.minted > 20:
                try:
                    self.token, self.minted = self.kc.mint(), t0
                    self.mint_times.append(t0)
                except Exception:  # the realm is being imported: keep the cached token
                    pass
            r = req("/orders/v2/get", self.token) if self.token else {"status": "no token", "body": ""}
            st = r["status"]
            if str(st) != "200":
                self.odd.setdefault(self.phase, []).append(f"{time.strftime('%H:%M:%S')} {st} {str(r.get('body', ''))[:100]}")
            ph = self.counts.setdefault(self.phase, {})
            ph[str(st)] = ph.get(str(st), 0) + 1
            if self.token:
                self.kids.setdefault(self.phase, set()).add(self.kc.token_kid(self.token)[:8])
            time.sleep(max(0, 1 - (time.time() - t0)))

    def __enter__(self):
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.stop.set()
        self.thread.join(timeout=60)

    def only_200(self, phase):
        got = self.counts.get(phase, {})
        odd = self.odd.get(phase, [])[:3]
        return set(got) == {"200"}, f"{got}, token kids {sorted(self.kids.get(phase, []))}" + (f", first others {odd}" if odd else "")


def check_keys():
    """G.27: a pinned key makes a realm import refuse no token; rotation by overlap refuses no token; without pinning,
    an import refuses tokens until the mesh reloads the keys (INFO)."""
    import keycloak as kc
    if c.kc("get", "deploy", "keycloak", "-n", "default", "-o", "jsonpath={.status.readyReplicas}", check=False).strip() != "1":
        raise RuntimeError("the lab Keycloak is not ready: kubectl apply -f hack/lab/keycloak/keycloak.yaml")
    try:
        kc.delete_realm()
        kc.import_realm(pinned_keys=[1])
        helm_chart(extra=KEYS_VALUES)
        t = kc.mint()
        c.expect("G.27", "a Keycloak token (issuer k, pinned key 1) calls orders: 200",
                 until(lambda: status("/orders/v2/get", kc.mint()), 200, timeout=REFRESH + 60), 200, f"kid {kc.token_kid(t)[:8]}")
        with Callers(kc) as callers:
            callers.phase = "warm"
            time.sleep(30)
            # AC: a realm import with the pinned key.
            callers.phase = "pinned import"
            kc.delete_realm()
            kc.import_realm(pinned_keys=[1])
            imported = time.time()
            time.sleep(60)
            ok, detail = callers.only_200("pinned import")
            c.expect("G.27", "the realm is deleted and imported again with the pinned key: every call 200, no 401", ok, True, detail)
            # A token minted after the import, not only the one cached before it (the token lives 120 s).
            fresh = sum(1 for t in callers.mint_times if t >= imported)
            c.expect("G.27", "... the caller got new tokens from the imported realm in that phase", fresh > 0, True, f"{fresh} tokens minted after the import")
            # Rotation by overlap: publish key 2, wait for the mesh, sign with it, wait out key 1's tokens, remove key 1.
            callers.phase = "key 2 published"
            kc.add_key(2)
            time.sleep(REFRESH)
            callers.phase = "key 2 signs"
            kc.activate(2)
            time.sleep(TOKEN_LIFE + 30)
            callers.phase = "key 1 removed"
            kc.remove_key(1)
            time.sleep(60)
            for ph, what in (("key 2 published", "key 2 published, passive, for more than the key refresh"),
                             ("key 2 signs", "key 2 signs, key 1 still published, for more than the token life"),
                             ("key 1 removed", "key 1 removed")):
                ok, detail = callers.only_200(ph)
                c.expect("G.27", f"rotation by overlap, {what}: every call 200", ok, True, detail)
            c.expect("G.27", "... the callers moved from key 1 to key 2", (sorted(callers.kids.get("key 2 published", [])), sorted(callers.kids.get("key 1 removed", []))),
                     ([kc.expected_kid(1)[:8]], [kc.expected_kid(2)[:8]]))
            # The problem without pinning: Keycloak makes new keys on import; the mesh knows them only after its refresh.
            callers.phase = "import without pinning"
            kc.delete_realm()
            kc.import_realm()
            time.sleep(REFRESH + 20)
            got = callers.counts.get("import without pinning", {})
            c.record("INFO", "G.27", "control: the realm imported without a pinned key: calls refused until the mesh reloads the keys",
                     f"{got}, token kids {sorted(callers.kids.get('import without pinning', []))}")
            c.expect("G.27", "... the control did refuse calls (401), so the checks above could fail", got.get("401", 0) > 0, True, str(got))
    finally:
        try:
            kc.delete_realm()
            kc.import_realm(pinned_keys=[1])
        finally:
            helm_chart()


SCOPE_NS = "team-z-dev"   # team-z: a tenant of the Multi-Tenant Operator with no gateway request, as a team that runs its own
GITOPS = "system:serviceaccount:lab-gitops:argocd-application-controller"  # as a team's Argo CD: no right on admission bindings
ISTIOD = "system:serviceaccount:istio-system:istiod"  # the mesh's control plane, which makes the Deployments, Services and ServiceAccounts of gateways
SCOPE_VALUES = "tenants:\n  mode: list\n  list: [team-y]\n"
SCOPE_BINDINGS = {"apiVersion": "v1", "kind": "List", "items": [
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "RoleBinding", "metadata": {"name": "lab-gitops", "namespace": ns},
     "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "lab-tenant-mesh-editor"},
     "subjects": [{"kind": "ServiceAccount", "name": "argocd-application-controller", "namespace": "lab-gitops"}]}
    for ns in (SCOPE_NS, GW_NS, API_NS)]}
LEGACY = {"apiVersion": "v1", "kind": "List", "items": [
    {"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "legacy-orders", "namespace": SCOPE_NS},
     "spec": {"selector": {"matchLabels": {"app": "legacy-orders"}}, "template": {"metadata": {"labels": {"app": "legacy-orders"}},
              "spec": {"containers": [{"name": "httpbin", "image": ECHO_IMAGE, "ports": [{"containerPort": 8080}]}]}}}},
    {"apiVersion": "v1", "kind": "Service", "metadata": {"name": "legacy-orders", "namespace": SCOPE_NS},
     "spec": {"selector": {"app": "legacy-orders"}, "ports": [{"port": 80, "targetPort": 8080}]}},
    {"apiVersion": "gateway.networking.k8s.io/v1", "kind": "Gateway",
     "metadata": {"name": "legacy", "namespace": SCOPE_NS, "annotations": {"networking.istio.io/service-type": "ClusterIP"}},
     "spec": {"gatewayClassName": "istio", "listeners": [{"name": "http", "port": 80, "protocol": "HTTP"}]}},
    {"apiVersion": "gateway.networking.k8s.io/v1", "kind": "HTTPRoute", "metadata": {"name": "legacy-orders", "namespace": SCOPE_NS},
     "spec": {"parentRefs": [{"name": "legacy"}], "hostnames": ["orders.team-z.apis.example.com"],
              "rules": [{"backendRefs": [{"name": "legacy-orders", "port": 80}]}]}},
    {"apiVersion": "networking.istio.io/v1alpha3", "kind": "EnvoyFilter", "metadata": {"name": "legacy-header", "namespace": SCOPE_NS},
     "spec": {"workloadSelector": {"labels": {"gateway.networking.k8s.io/gateway-name": "legacy"}},
              "configPatches": [{"applyTo": "ROUTE_CONFIGURATION", "match": {"context": "GATEWAY"},
                                 "patch": {"operation": "MERGE", "value": {"request_headers_to_add": [
                                     {"header": {"key": "x-legacy-filter", "value": "on"}}]}}}]}}]}


PROBE_NS = "default"  # a namespace of no tenant: admission does not check it (docs/test-cluster.md, known limits). The
# Multi-Tenant Operator refuses a new namespace with no tenant label, so the check uses this one.
PRECHECK = os.path.join(REPO, "hack", "test-cluster", "tenant-precheck.sh")
# What istiod makes for team-z's own Gateway: its pods run outside the mesh, and its Service has the label
# gateway.istio.io/managed, so the precheck may list them with the Gateway.
LEGACY_GW = {"Deployment team-z-dev/legacy-istio", "ReplicaSet team-z-dev/legacy-istio-*", "Pod team-z-dev/legacy-istio-*",
             "Service team-z-dev/legacy-istio"}


def scope_try(user, manifest, dry=True):
    """kubectl apply as user (None: the lab's cluster admin). Returns ("accepted", ""), ("refused", the policy that
    refused) or ("failed", kubectl's message). While a webhook of the lab's Multi-Tenant Operator is down (it restarts
    when the host is busy), it tries again, for up to 5 minutes."""
    args = ["kubectl"] + (["--as", user] if user else []) + ["apply", "-f", "-"] + (["--dry-run=server"] if dry else [])
    end = time.time() + 300
    while True:
        p = subprocess.run(args, input=json.dumps(manifest), capture_output=True, text=True, timeout=120)
        err = p.stderr.strip()
        if not ("failed calling webhook" in err and "multi-tenant-operator.svc" in err and time.time() < end):
            break
        time.sleep(10)
    if "forbidden: User" in err:
        raise RuntimeError(f"{user} lacks the RBAC right, so admission was not reached: {err[-200:]}")
    if p.returncode == 0:
        return "accepted", ""
    if denied(err):
        m = re.search(r"ValidatingAdmissionPolicy '([^']+)'", err)
        return "refused", m.group(1) if m else err[-160:]
    return "failed", err[-160:]


def refused(policy):
    return ("refused", f"mto-api-gateway-{policy}")


def scope_obj(ns, api, kind, name, spec, meta=None):
    return {"apiVersion": api, "kind": kind, "spec": spec, "metadata": dict({"name": name, "namespace": ns}, **(meta or {}))}


def scope_objects(ns):
    """What a team that runs its own gateway makes in ns, and the policy that refuses it in a listed tenant's
    namespace (G.8)."""
    o = lambda *a, **k: scope_obj(ns, *a, **k)
    return [
        ("a Gateway", o("gateway.networking.k8s.io/v1", "Gateway", "own-gw", {"gatewayClassName": "istio", "listeners": [{"name": "http", "port": 80, "protocol": "HTTP"}]}), "tenant-kinds"),
        ("an HTTPRoute", o("gateway.networking.k8s.io/v1", "HTTPRoute", "own-route", {"parentRefs": [{"name": "own-gw"}], "rules": [{"backendRefs": [{"name": "orders", "port": 80}]}]}), "tenant-kinds"),
        ("an EnvoyFilter for the whole namespace", o("networking.istio.io/v1alpha3", "EnvoyFilter", "own-filter", {"configPatches": []}), "tenant-kinds"),
        ("an Istio Gateway for its own ingress pods", o("networking.istio.io/v1", "Gateway", "own-istio-gw", {"selector": {"gateway.networking.k8s.io/gateway-name": "legacy"}, "servers": [{"port": {"number": 8080, "name": "http", "protocol": "HTTP"}, "hosts": ["*"]}]}), "tenant-kinds"),
        ("a VirtualService bound to that Istio Gateway", o("networking.istio.io/v1", "VirtualService", "own-vs", {"hosts": ["*"], "gateways": ["own-istio-gw"], "http": [{"route": [{"destination": {"host": "orders"}}]}]}), "tenant-kinds"),
        ("an ALLOW for the whole namespace", o("security.istio.io/v1", "AuthorizationPolicy", "own-allow-all", {"rules": [{}]}), "tenant-policies"),
        ("a RequestAuthentication for the whole namespace", o("security.istio.io/v1", "RequestAuthentication", "own-jwt", {"jwtRules": [{"issuer": "https://idp.example"}]}), "tenant-policies"),
        ("a Deployment whose pods get a sidecar", o("apps/v1", "Deployment", "own-sidecar", {"selector": {"matchLabels": {"app": "s"}}, "template": {"metadata": {"labels": {"app": "s", "sidecar.istio.io/inject": "true"}}, "spec": {"containers": [{"name": "c", "image": IDLE_IMAGE}]}}}), "tenant-workloads"),
        ("a pod outside the ambient mesh", o("v1", "Pod", "own-batch", {"containers": [{"name": "c", "image": IDLE_IMAGE}]}, {"labels": {"istio.io/dataplane-mode": "none"}}), "tenant-workloads"),
        ("a Service labelled istio.io/use-waypoint", o("v1", "Service", "own-svc", {"ports": [{"port": 80}], "selector": {"app": "s"}}, {"labels": {"istio.io/use-waypoint": "own-waypoint"}}), "tenant-workloads"),
        ("an Ingress of the class istio", o("networking.k8s.io/v1", "Ingress", "own-ingress", {"ingressClassName": "istio", "rules": [{"http": {"paths": [{"path": "/", "pathType": "Prefix", "backend": {"service": {"name": "orders", "port": {"number": 80}}}}]}}]}), "tenant-kinds"),
    ]


def scope_reach(ns):
    """What may act as, or on, a listed tenant's gateway: refused in every tenant namespace, and the policy."""
    o = lambda *a, **k: scope_obj(ns, *a, **k)
    return [
        ("a Deployment that runs as the gateway's service account mto-api-gateway-istio",
         o("apps/v1", "Deployment", "proxy", {"selector": {"matchLabels": {"app": "proxy"}}, "template": {"metadata": {"labels": {"app": "proxy"}}, "spec": {"serviceAccountName": "mto-api-gateway-istio", "containers": [{"name": "c", "image": IDLE_IMAGE}]}}}), "tenant-workloads"),
        ("a Service named mto-api-gateway-istio", o("v1", "Service", "mto-api-gateway-istio", {"ports": [{"port": 443}], "selector": {"app": "proxy"}}), "tenant-workloads"),
        ("an Istio Gateway that selects the API gateway's pods (gateway-name mto-api-gateway)",
         o("networking.istio.io/v1", "Gateway", "grab", {"selector": {"gateway.networking.k8s.io/gateway-name": "mto-api-gateway"}, "servers": [{"port": {"number": 8081, "name": "http", "protocol": "HTTP"}, "hosts": ["*"]}]}), "other-tenants"),
        ("a VirtualService for the mesh that names team-y's gateway Service",
         o("networking.istio.io/v1", "VirtualService", "grab", {"hosts": ["mto-api-gateway-istio.team-y-gw.svc.cluster.local"], "http": [{"route": [{"destination": {"host": "orders"}}]}]}), "other-tenants"),
        ("a Deployment whose pods carry the label gateway-name mto-api-gateway (made in advance, they would join the "
         "tenant's own gateway once it is listed)",
         o("apps/v1", "Deployment", "early", {"replicas": 0, "selector": {"matchLabels": {"app": "early"}}, "template": {"metadata": {"labels": {
             "app": "early", "gateway.networking.k8s.io/gateway-name": "mto-api-gateway"}}, "spec": {"containers": [{"name": "c", "image": IDLE_IMAGE}]}}}), "tenant-workloads"),
        ("an HTTPRoute whose parent is team-y's gateway Service (istiod would make a VirtualService for the mesh from it)",
         o("gateway.networking.k8s.io/v1", "HTTPRoute", "grab", {"parentRefs": [{"group": "", "kind": "Service", "name": "mto-api-gateway-istio", "namespace": GW_NS, "port": 443}],
                                                               "rules": [{"backendRefs": [{"name": "legacy-orders", "port": 80}]}]}), "other-tenants"),
        ("an Istio Gateway that selects every proxy of the cluster (topology.istio.io/cluster, a label istiod adds to each proxy)",
         o("networking.istio.io/v1", "Gateway", "grab-topology", {"selector": {"topology.istio.io/cluster": "Kubernetes"},
                                                                   "servers": [{"port": {"number": 8082, "name": "http", "protocol": "HTTP"}, "hosts": ["*"]}]}), "other-tenants"),
    ]


def scope_route(ns, host=None, subdomain=None):
    spec = {"to": {"kind": "Service", "name": "orders"}}
    spec.update({"host": host} if host else {"subdomain": subdomain})
    return {"apiVersion": "route.openshift.io/v1", "kind": "Route", "metadata": {"name": "own-route", "namespace": ns}, "spec": spec}


def precheck(tenant, save=None):
    """hack/test-cluster/tenant-precheck.sh for tenant: the exit code and the "Kind ns/name" of each line.

    save: a file name in hack/lab/.state for the script's full output, for the docs."""
    p = subprocess.run([PRECHECK], env=dict(os.environ, TENANT=tenant, BASE_DOMAIN="apis.example.com", OC="kubectl"),
                       capture_output=True, text=True, timeout=300)
    if save:
        with open(os.path.join(c.STATE, save), "w") as f:
            f.write(f"exit {p.returncode}\n{p.stdout}{p.stderr}")
    found = {re.sub(r"^((Pod|ReplicaSet) \S+/legacy-istio)-\S+", r"\1-*", line.split(":")[0]) for line in p.stdout.splitlines() if ":" in line}
    return p.returncode, found


def scope_cleanup():
    for kind, name in (("envoyfilter", "legacy-header"), ("httproute", "legacy-orders"), ("gateway.gateway.networking.k8s.io", "legacy"),
                       ("service", "legacy-orders"), ("deployment", "legacy-orders"), ("authorizationpolicy", "own-allow-all"),
                       ("service", "own-svc"), ("serviceaccount", "mto-api-gateway-istio"), ("route", "own-route")):
        delete(kind, SCOPE_NS, name)
    delete("gateway.networking.istio.io", PROBE_NS, "grab")
    delete("gateway.networking.istio.io", PROBE_NS, "grab-topology")


def check_scope():
    """G.32, AC-ISO-15: with tenants.mode list, the chart leaves the other tenants alone. Only team-y is listed;
    team-z (no gateway request) runs its own gateway, route and filter in team-z-dev, as a team's Argo CD and as
    the cluster admin; the same in team-y's namespaces is refused. What may act as, or on, team-y's gateway stays
    refused in team-z's namespaces too. hack/test-cluster/tenant-precheck.sh lists what team-z made. team-y's API
    serves as before. The Route CRD comes from hack/lab/router/setup.sh."""
    c.apply(json.dumps({"apiVersion": "v1", "kind": "List", "items": [ALICE_ROLE["items"][0]]}))
    c.apply(json.dumps(SCOPE_BINDINGS))
    probe = scope_objects(SCOPE_NS)[0][1]
    try:
        # The control, on the lab values (tenants.mode all): team-z's own Gateway is refused, so the check can fail.
        helm_chart()
        got = until(lambda: scope_try(GITOPS, probe), refused("tenant-kinds"))
        c.expect("AC-ISO-15", "control, tenants.mode all: team-z's GitOps makes a Gateway in team-z-dev: refused by tenant-kinds", got, refused("tenant-kinds"))
        got = until(lambda: scope_try(None, probe), refused("tenant-kinds"))
        c.expect("AC-ISO-15", "control, tenants.mode all: the cluster admin makes it: refused by tenant-kinds", got, refused("tenant-kinds"))
        base_rc, base = precheck("team-z")  # what team-z's namespaces held before this check

        helm_chart(extra=SCOPE_VALUES)
        sels = c.kc("get", "validatingadmissionpolicy", "-o",
                    "jsonpath={range .items[*]}{.metadata.name}={range .spec.matchConstraints.namespaceSelector.matchExpressions[*]}"
                    "{.key}:{.operator}{.values};{end}{\"\\n\"}{end}").split()
        sels = sorted(o for o in sels if o.startswith("mto-api-gateway-") and not o.endswith("="))
        c.expect("AC-ISO-15", "tenants.mode list: tenant-kinds and tenant-policies select team-y; the gateway's names and identity, "
                 "and the reserved names, every tenant; other-tenants the tenants not listed",
                 sels, [f"mto-api-gateway-{p}=stakater.com/tenant:{s}" for p, s in (
                     ("other-tenants", "Exists;stakater.com/tenant:NotIn[\"team-y\"];"), ("reserved-names", "Exists;"),
                     ("tenant-exec", "Exists;"), ("tenant-kinds", "In[\"team-y\"];"), ("tenant-policies", "In[\"team-y\"];"),
                     ("tenant-tokens", "Exists;"), ("tenant-workloads", "Exists;"))])
        until(lambda: scope_try(GITOPS, probe)[0], "accepted")  # the API server picks up a changed policy within seconds
        for who, user in (("team-z's GitOps", GITOPS), ("the cluster admin", None)):
            for what, m, _ in scope_objects(SCOPE_NS):
                got = scope_try(user, m)
                c.expect("AC-ISO-15", f"{who} makes {what} in team-z-dev (not listed): accepted", got[0], "accepted", got[1])
        for who, user in (("the same GitOps", GITOPS), ("the cluster admin", None)):
            for what, m, pol in scope_objects(GW_NS):
                c.expect("AC-ISO-15", f"{who} makes {what} in team-y-gw (listed): refused by {pol}", scope_try(user, m), refused(pol))
        for what, m, pol in scope_reach(SCOPE_NS):
            c.expect("AC-ISO-15", f"team-z's GitOps makes {what} in team-z-dev: refused by {pol}", scope_try(GITOPS, m), refused(pol))
        c.expect("AC-ISO-15", "the cluster admin makes that Istio Gateway in team-z-dev: refused by other-tenants",
                 scope_try(None, scope_reach(SCOPE_NS)[2][1]), refused("other-tenants"))
        # istiod's own annotations: with internal.istio.io/gateway-service and parent-namespace (Istio's webhook
        # refuses the second on the lab), an Istio Gateway skips its selector. other-tenants refuses any of them.
        side = scope_obj(SCOPE_NS, "networking.istio.io/v1", "Gateway", "side-door",
                         {"selector": {"app": "side-door"}, "servers": [{"port": {"number": 9080, "name": "http", "protocol": "HTTP"}, "hosts": ["*"]}]},
                         {"annotations": {"internal.istio.io/gateway-service": f"mto-api-gateway-istio.{GW_NS}.svc.cluster.local"}})
        c.expect("AC-ISO-15", "team-z's GitOps makes an Istio Gateway with istiod's annotation internal.istio.io/gateway-service for "
                 "team-y's gateway Service: refused by other-tenants", scope_try(GITOPS, side), refused("other-tenants"))
        c.expect("AC-ISO-15", "... the same Istio Gateway with no such annotation: accepted",
                 scope_try(GITOPS, dict(side, metadata={"name": "side-door", "namespace": SCOPE_NS})), ("accepted", ""))
        # A VirtualService for the mesh over every Service: refused, but not when it is exported only to its namespace
        # (istiod gives it to no sidecar or gateway of another namespace).
        wide = scope_obj(SCOPE_NS, "networking.istio.io/v1", "VirtualService", "wide",
                         {"hosts": ["*.svc.cluster.local"], "http": [{"route": [{"destination": {"host": "legacy-orders"}}]}]})
        c.expect("AC-ISO-15", "team-z's GitOps makes a VirtualService for the mesh over every Service in team-z-dev: refused by other-tenants",
                 scope_try(GITOPS, wide), refused("other-tenants"))
        c.expect("AC-ISO-15", "... the same, exported only to its own namespace (exportTo \".\"): accepted",
                 scope_try(GITOPS, dict(wide, spec=dict(wide["spec"], exportTo=["."]))), ("accepted", ""))
        # A ServiceEntry gets no such exemption: istiod sends every ServiceEntry to ztunnel, whatever its exportTo,
        # and ztunnel answers its hosts in every ambient pod's DNS, with the pod's search domain first. So no host
        # under another namespace's .svc domain either.
        wse = scope_obj(SCOPE_NS, "networking.istio.io/v1", "ServiceEntry", "wide-se",
                        {"hosts": ["*.svc.cluster.local"], "exportTo": ["."], "resolution": "NONE",
                         "ports": [{"number": 80, "name": "http", "protocol": "HTTP"}]})
        c.expect("AC-ISO-15", "team-z's GitOps makes a ServiceEntry over every Service, exported only to its own namespace: refused by other-tenants",
                 scope_try(GITOPS, wse), refused("other-tenants"))
        c.expect("AC-ISO-15", "... a ServiceEntry for a backend's name with team-y-dev's search domain: refused by other-tenants",
                 scope_try(GITOPS, dict(wse, spec=dict(wse["spec"], hosts=[f"orders.{API_NS}.svc.cluster.local.team-y-dev.svc.cluster.local"]))),
                 refused("other-tenants"))
        c.expect("AC-ISO-15", "... a ServiceEntry for a name in team-z-dev: accepted",
                 scope_try(GITOPS, dict(wse, spec=dict(wse["spec"], hosts=["legacy.team-z-dev.svc.cluster.local"]))), ("accepted", ""))
        # ztunnel tries the name a pod typed with the search domain taken off (<service>.<namespace>, and with
        # .svc) before the full name, and hosts match in lower case: so these short and upper-case forms too. For a
        # name it does not serve itself (a pod of a headless Service, a pod's DNS name), it tries <name>.<namespace>
        # of any length, and each name the resolver asks with a search domain added.
        for what, host in ((f"a backend's short name orders.{API_NS}", f"orders.{API_NS}"),
                           (f"*.{GW_NS}", f"*.{GW_NS}"),
                           (f"orders.{API_NS}.svc", f"orders.{API_NS}.svc"),
                           ("a backend's short name in upper case", f"orders.{API_NS.upper()}"),
                           (f"a StatefulSet pod's name kafka-0.kafka-headless.{API_NS}", f"kafka-0.kafka-headless.{API_NS}"),
                           ("the full names a resolver asks with cluster.local added", "*.local.cluster.local"),
                           (f"the pod DNS names of {API_NS}", f"*.{API_NS}.pod.cluster.local")):
            c.expect("AC-ISO-15", f"... a ServiceEntry for {what}: refused by other-tenants",
                     scope_try(GITOPS, dict(wse, spec=dict(wse["spec"], hosts=[host]))), refused("other-tenants"))
        c.expect("AC-ISO-15", "... a ServiceEntry for the short name legacy.team-z-dev: accepted",
                 scope_try(GITOPS, dict(wse, spec=dict(wse["spec"], hosts=["legacy.team-z-dev"]))), ("accepted", ""))
        # A ServiceEntry exported by name to a listed tenant's namespace joins that namespace's own ServiceEntries,
        # oldest first: an older one would take an API's external host from the tenant gateway.
        ext = dict(wse, spec=dict(wse["spec"], hosts=["api.partner.example.org"], exportTo=[GW_NS]))
        c.expect("AC-ISO-15", f"... a ServiceEntry for an external host, exported by name to {GW_NS}: refused by other-tenants",
                 scope_try(GITOPS, ext), refused("other-tenants"))
        c.expect("AC-ISO-15", "... the same, exported to every namespace: accepted",
                 scope_try(GITOPS, dict(ext, spec=dict(ext["spec"], exportTo=["*"]))), ("accepted", ""))
        # istiod makes a ServiceAccount mto-api-* for a team's own Gateway with the annotation
        # gateway.istio.io/service-account: refused in team-z-dev, so it can't act as team-z's gateway once listed.
        sa = {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {"name": "mto-api-gateway-istio", "namespace": SCOPE_NS}}
        c.expect("AC-ISO-15", "istiod makes a ServiceAccount mto-api-gateway-istio in team-z-dev: refused by other-tenants",
                 scope_try(ISTIOD, sa), refused("other-tenants"))
        c.expect("AC-ISO-15", "... and a ServiceAccount legacy-istio, for team-z's own Gateway: accepted",
                 scope_try(ISTIOD, dict(sa, metadata={"name": "legacy-istio", "namespace": SCOPE_NS})), ("accepted", ""))
        # A Gateway whose objects istiod would name mto-api-* (<name>-<class>) would never run: refused at once.
        # A waypoint and an east-west gateway keep their name.
        mgw = scope_obj(SCOPE_NS, "gateway.networking.k8s.io/v1", "Gateway", "mto-api",
                        {"gatewayClassName": "istio", "listeners": [{"name": "http", "port": 80, "protocol": "HTTP"}]})
        c.expect("AC-ISO-15", "team-z's GitOps makes a Gateway mto-api of class istio (istiod would name it mto-api-istio): refused by other-tenants",
                 scope_try(GITOPS, mgw), refused("other-tenants"))
        c.expect("AC-ISO-15", "... the waypoint mto-api (class istio-waypoint): accepted",
                 scope_try(GITOPS, dict(mgw, spec={"gatewayClassName": "istio-waypoint", "listeners": [{"name": "mesh", "port": 15008, "protocol": "HBONE"}]})),
                 ("accepted", ""))
        c.expect("AC-ISO-15", "... the Gateway mto-api of class istio-east-west (istiod names it mto-api): accepted",
                 scope_try(GITOPS, dict(mgw, spec={"gatewayClassName": "istio-east-west", "listeners": [{"name": "mesh", "port": 15008, "protocol": "HBONE"}]})),
                 ("accepted", ""))
        # Routes: team-z's own hosts under the base domain pass; team-y's stay refused, in team-z's namespace too.
        c.expect("AC-ISO-15", "team-z's GitOps makes a Route for orders.team-z.apis.example.com: accepted",
                 scope_try(GITOPS, scope_route(SCOPE_NS, "orders.team-z.apis.example.com")), ("accepted", ""))
        c.expect("AC-ISO-15", "team-z's GitOps makes a Route with no host and the subdomain orders.team-z: accepted",
                 scope_try(GITOPS, scope_route(SCOPE_NS, subdomain="orders.team-z")), ("accepted", ""))
        c.expect("AC-ISO-15", "team-z's GitOps makes a Route for orders.team-y.apis.example.com (a listed tenant's host): refused by tenant-routes",
                 scope_try(GITOPS, scope_route(SCOPE_NS, "orders.team-y.apis.example.com")), refused("tenant-routes"))
        # An HTTPRoute with a reserved name: reserved-names refuses it for every tenant.
        own_route = scope_objects(SCOPE_NS)[1][1]
        c.expect("AC-ISO-15", "team-z's GitOps makes an HTTPRoute named mto-api-route (a reserved name): refused by reserved-names",
                 scope_try(GITOPS, dict(own_route, metadata={"name": "mto-api-route", "namespace": SCOPE_NS})), refused("reserved-names"))
        # A token for the gateway's service account, made in advance in team-z-dev: refused.
        c.expect("AC-ISO-15", "team-z's GitOps makes a ServiceAccount mto-api-gateway-istio in team-z-dev: accepted (it alone is no identity)",
                 scope_try(GITOPS, {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {"name": "mto-api-gateway-istio", "namespace": SCOPE_NS}}, dry=False), ("accepted", ""))
        r = subprocess.run(["kubectl", "--as", GITOPS, "create", "token", "mto-api-gateway-istio", "-n", SCOPE_NS],
                           capture_output=True, text=True, timeout=60)
        c.expect("AC-ISO-15", "... and a token for it: refused by tenant-tokens",
                 (r.returncode != 0 and denied(r.stderr), "mto-api-gateway-tenant-tokens" in r.stderr), (True, True), r.stderr.strip()[-160:])

        # team-z's own gateway, for real: made, serving, changed and removed by its GitOps.
        got = scope_try(GITOPS, LEGACY, dry=False)
        c.expect("AC-ISO-15", "team-z's GitOps makes its gateway, route, filter and backend in team-z-dev", got, ("accepted", ""))
        c.kc("rollout", "status", "deploy/legacy-orders", "-n", SCOPE_NS, "--timeout=420s")
        c.kc("wait", "--for=condition=Programmed", "gateway.gateway.networking.k8s.io/legacy", "-n", SCOPE_NS, "--timeout=180s")
        base_url = f"http://legacy-istio.{SCOPE_NS}.svc.cluster.local"
        def legacy(path):
            try:
                r = json.loads(c.client(c.OUTSIDER, "req", base_url + path, "orders.team-z.apis.example.com", "").splitlines()[-1])
            except (ValueError, IndexError):
                return ("ERR", None)
            return (r["status"], (r.get("headers") or {}).get("x-legacy-filter"))
        got = until(lambda: legacy("/anything/orders"), (200, ["on"]), timeout=120)
        c.expect("AC-ISO-15", "a call through team-z's own gateway: 200, and its EnvoyFilter added its header", got, (200, ["on"]))
        changed = json.loads(json.dumps(LEGACY["items"][3]))
        changed["spec"]["rules"][0]["matches"] = [{"path": {"type": "PathPrefix", "value": "/anything/v2"}}]
        c.expect("AC-ISO-15", "team-z's GitOps changes its HTTPRoute to serve only /anything/v2: accepted", scope_try(GITOPS, changed, dry=False), ("accepted", ""))
        r = c.kc("--as", GITOPS, "delete", "envoyfilter", "legacy-header", "-n", SCOPE_NS, check=False)
        c.expect("AC-ISO-15", "team-z's GitOps deletes its EnvoyFilter (allowed before G.32 too)", "deleted" in r, True)
        got = until(lambda: (legacy("/anything/orders")[0], legacy("/anything/v2/orders")), (404, (200, None)), timeout=120)
        c.expect("AC-ISO-15", "through team-z's gateway after the change: the old path 404, the new path 200 with no filter header",
                 got, (404, (200, None)))
        # When team-z changes its own Gateway (gateway.istio.io/service-account, or its parameters), istiod changes
        # the Deployment it made. It may not give the pods a service account or a gateway-name label mto-api-*:
        # they would act as team-z's tenant gateway once team-z is listed.
        live = json.loads(c.kc("get", "deploy", "legacy-istio", "-n", SCOPE_NS, "-o", "json"))
        def istiod_edit(change):
            d = {"apiVersion": "apps/v1", "kind": "Deployment", "spec": json.loads(json.dumps(live["spec"])),
                 "metadata": {"name": "legacy-istio", "namespace": SCOPE_NS, "labels": live["metadata"].get("labels", {})}}
            change(d["spec"]["template"])
            return scope_try(ISTIOD, d)
        c.expect("AC-ISO-15", "istiod changes team-z's gateway Deployment legacy-istio (a new pod annotation): accepted",
                 istiod_edit(lambda t: t["metadata"].setdefault("annotations", {}).update({"lab.stakater.com/touch": c.RUN})), ("accepted", ""))
        c.expect("AC-ISO-15", "... so that its pods run as the service account mto-api-gateway-istio: refused by other-tenants",
                 istiod_edit(lambda t: t["spec"].update({"serviceAccountName": "mto-api-gateway-istio", "serviceAccount": "mto-api-gateway-istio"})),
                 refused("other-tenants"))
        c.expect("AC-ISO-15", "... so that its pods carry the label istio.io/gateway-name mto-api-gateway: refused by other-tenants",
                 istiod_edit(lambda t: t["metadata"]["labels"].update({"istio.io/gateway-name": "mto-api-gateway"})), refused("other-tenants"))

        # A namespace of no tenant: istiod adds an Istio Gateway from there to team-y's gateway pods. This is why
        # other-tenants refuses one in a tenant namespace (above); a namespace of no tenant is a known limit.
        ip = c.kc("get", "pod", "-n", GW_NS, "-l", "gateway.networking.k8s.io/gateway-name=mto-api-gateway",
                  "-o", "jsonpath={.items[0].status.podIP}")
        port8081 = lambda: c.client(c.OUTSIDER, "plain", f"http://{ip}:8081/")
        port8082 = lambda: c.client(c.OUTSIDER, "plain", f"http://{ip}:8082/")
        c.expect("AC-ISO-15", "control: team-y's gateway pod has no listener on port 8081 or 8082",
                 (port8081().startswith("ERR"), port8082().startswith("ERR")), (True, True))
        grab = scope_reach(PROBE_NS)[2][1]
        c.expect("AC-ISO-15", f"the cluster admin makes the same Istio Gateway in {PROBE_NS} (no tenant): accepted",
                 scope_try(None, grab, dry=False), ("accepted", ""))
        got = until(lambda: port8081().isdigit(), True, timeout=120)
        c.expect("AC-ISO-15", "... and istiod adds it to team-y's gateway pod: port 8081 answers (known limit, docs/test-cluster.md)",
                 got, True, port8081())
        topo = scope_reach(PROBE_NS)[-1][1]
        c.expect("AC-ISO-15", f"the cluster admin makes, in {PROBE_NS}, an Istio Gateway that selects only topology.istio.io/cluster: accepted",
                 scope_try(None, topo, dry=False), ("accepted", ""))
        got = until(lambda: port8082().isdigit(), True, timeout=120)
        c.expect("AC-ISO-15", "... and istiod adds it to team-y's gateway pod too: port 8082 answers (so other-tenants counts the labels "
                 "istiod adds to each proxy)", got, True, port8082())

        # The precheck lists what team-z made, and nothing of its backend.
        for what, m in (("an ALLOW for the whole namespace", scope_objects(SCOPE_NS)[5][1]),
                        ("a Service labelled istio.io/use-waypoint", scope_objects(SCOPE_NS)[9][1]),
                        ("a Route for x.team-z.apis.example.com", scope_route(SCOPE_NS, "x.team-z.apis.example.com"))):
            c.expect("AC-ISO-15", f"team-z's GitOps makes {what} in team-z-dev", scope_try(GITOPS, m, dry=False), ("accepted", ""))
        rc, found = precheck("team-z", save="precheck-team-z.txt")
        want = {"Gateway team-z-dev/legacy", "HTTPRoute team-z-dev/legacy-orders", "AuthorizationPolicy team-z-dev/own-allow-all",
                "Service team-z-dev/own-svc", "ServiceAccount team-z-dev/mto-api-gateway-istio", "Route team-z-dev/own-route",
                f"Istio Gateway {PROBE_NS}/grab", f"Istio Gateway {PROBE_NS}/grab-topology"}
        new = found - base
        c.expect("AC-ISO-15", "tenant-precheck.sh for team-z: exit 1, and it lists team-z's gateway, route, ALLOW, waypoint Service, "
                 "ServiceAccount, Route and the Istio Gateways that may reach a gateway; not its backend",
                 (rc, want <= new and new - want <= LEGACY_GW), (1, True), f"new: {sorted(new)}")

        # team-y, listed, as before G.32.
        good = orders_token()
        c.expect("AC-ISO-15", "team-y's API with a valid token: 200 (as before G.32)", until(lambda: status("/orders/v2/get", good), 200), 200)
        c.expect("AC-ISO-15", "team-y's API with no token: 403 (as before G.32)", status("/orders/v2/get"), 403)
        c.expect("AC-ISO-15", "team-y's API with a token for another API: 403 (as before G.32)",
                 status("/orders/v2/get", tok({"azp": f"pay-{c.RUN}", "allowed_apis": ["api.team-y.payments.silver"]})), 403)

        scope_cleanup()
        c.expect("AC-ISO-15", "after the cleanup, tenant-precheck.sh for team-z lists only what it listed before this check",
                 until(lambda: precheck("team-z"), (base_rc, base), timeout=120), (base_rc, base))
        c.expect("AC-ISO-15", "... and team-y's gateway pod has no listener on port 8081 or 8082 again",
                 until(lambda: (port8081().startswith("ERR"), port8082().startswith("ERR")), (True, True), timeout=120), (True, True))
    finally:
        scope_cleanup()
        c.kc("delete", "-f", "-", "--ignore-not-found", stdin=json.dumps(SCOPE_BINDINGS), check=False)
        helm_chart()


CHECKS = [check_rendered, check_tokens, check_headers, check_rule, check_paths, check_operations, check_api_issuers,
          check_edges, check_api_refusals, check_second_request, check_admission, check_no_adoption, check_lifecycle,
          check_strict, check_tenant_rights, check_namespace_allow, check_tenant_admission, check_injection, check_settings,
          check_caller_headers, check_default_log, check_idle, check_external, check_ratelimit, check_issuer_live,
          check_routes, check_extra_listener, check_backend_lock, check_old_gateways, check_waypoints, check_waypoint_ready,
          check_lifecycle_g7, check_versions, check_gateway_lifecycle]
EXTRA = [check_scale, check_entry, check_keys, check_scope, check_upgrade]  # run only when named in --only (entry and scope: the Route CRD from hack/lab/router/setup.sh; keys: hack/lab/keycloak/keycloak.yaml; scope also changes the release's tenants; upgrade: lab.sh upgrade-test, after lab.sh chart-from)


def main():
    istio, only, skip = c.args()
    c.apply(c.kc("create", "configmap", "lab-client", "-n", c.OUTSIDER[0],
                 "--from-file=client.py=" + os.path.join(HERE, "client.py"), "--dry-run=client", "-o", "yaml"))
    c.run(CHECKS + [x for x in EXTRA if x.__name__.replace("check_", "") in only], only, skip,
          f"Drop 1 lab results, Istio {istio}", f"results-{istio}-drop1")


if __name__ == "__main__":
    main()
