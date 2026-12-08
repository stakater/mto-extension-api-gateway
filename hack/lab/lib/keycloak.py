#!/usr/bin/env python3
"""The lab Keycloak (hack/lab/keycloak/keycloak.yaml), for story G.27: stable issuer keys.

  keycloak.py import [--pinned 1,2] [--active N] [--token-life S]
                             import the realm apis (default: Keycloak's own generated keys)
  keycloak.py delete         delete the realm apis
  keycloak.py mint [client]  print an access token (client credentials; default client shop)
  keycloak.py kids           print the kids that the realm's JWKS publishes
  keycloak.py keys           print the realm's key providers (status, priority, kid)
  keycloak.py token-kid <token> | claims <token> | verify <token>
  keycloak.py add-key <n>    publish key n: enabled, passive
  keycloak.py activate <n>   sign with key n; the other lab keys stay published, passive
  keycloak.py remove-key <n> stop publishing key n
  keycloak.py proof          run the G.27 proofs (pinned, not pinned, rotation by overlap,
                             a disabled key, no active key),
                             then leave the realm imported with key 1 pinned

The token issuer is https://idp-k.lab/realms/apis. The admin REST API is reached through a
`kubectl port-forward` that this module starts on first use and stops on exit. kubectl always
uses the lab's kubeconfig (hack/lab/.state/kubeconfig). LAB_IDP_NAMESPACE names the namespace
(default: default, as keycloak.yaml). Pinned keys are hack/lab/.state/kc-key-<n>.pem / .crt, made with openssl.
Lab-only credentials are written here in plain text. Standard library and openssl only.
"""
import atexit, base64, json, os, socket, subprocess, sys, tempfile, time
import urllib.error, urllib.parse, urllib.request

STATE = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".state"))
KUBECONFIG = os.path.join(STATE, "kubeconfig")
NAMESPACE = os.environ.get("LAB_IDP_NAMESPACE", "default")
REALM, ISSUER = "apis", "https://idp-k.lab/realms/apis"
ADMIN = ("admin", "lab-admin-not-secret")  # lab only, as in keycloak.yaml
CLIENTS = {"shop": "lab-shop-not-secret"}  # lab only
ROLES = ["api.team-y.orders.gold", "api.team-y.orders.bronze"]
KEY_PROVIDER = "org.keycloak.keys.KeyProvider"
ACTIVE_PRIORITY, PASSIVE_PRIORITY = "200", "100"

_pf = {"proc": None, "base": None}
_admin = {"token": None, "until": 0}


def say(msg):
    print(f"[kc] {msg}", flush=True)


# --- port-forward and HTTP -----------------------------------------------------------------

def base():
    """The local URL of the port-forward to the Keycloak Service; started on first use."""
    if _pf["base"]:
        return _pf["base"]
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    proc = subprocess.Popen(["kubectl", "--kubeconfig", KUBECONFIG, "-n", NAMESPACE, "port-forward",
                             "--address", "127.0.0.1", "svc/keycloak", f"{port}:8080"],
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    _pf.update(proc=proc, base=f"http://127.0.0.1:{port}")
    atexit.register(close)
    for _ in range(60):
        if proc.poll() is not None:
            raise RuntimeError(f"port-forward stopped: {proc.stderr.read().decode().strip()}")
        try:
            urllib.request.urlopen(f"{_pf['base']}/realms/master", timeout=2).close()
            return _pf["base"]
        except (urllib.error.URLError, OSError):
            time.sleep(0.5)
    raise RuntimeError("port-forward: Keycloak does not answer")


def close():
    if _pf["proc"] and _pf["proc"].poll() is None:
        _pf["proc"].terminate()
        _pf["proc"].wait(timeout=10)
    _pf.update(proc=None, base=None)


def http(method, path, body=None, token=None, form=None, ok=(200, 201, 204)):
    """One request; returns (status, parsed JSON or None). A status outside `ok` raises."""
    headers, data = {}, None
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    elif body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(base() + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            status, raw = r.status, r.read()
    except urllib.error.HTTPError as e:
        status, raw = e.code, e.read()
    if status not in ok:
        raise RuntimeError(f"{method} {path}: {status} {raw.decode()[:300]}")
    return status, (json.loads(raw) if raw.strip() else None)


def admin_token():
    if time.time() < _admin["until"]:
        return _admin["token"]
    _, t = http("POST", "/realms/master/protocol/openid-connect/token",
                form={"grant_type": "password", "client_id": "admin-cli", "username": ADMIN[0], "password": ADMIN[1]})
    _admin.update(token=t["access_token"], until=time.time() + t["expires_in"] - 15)
    return _admin["token"]


def adm(method, path, body=None, ok=(200, 201, 204)):
    return http(method, f"/admin/realms{path}", body=body, token=admin_token(), ok=ok)[1]


# --- keys ----------------------------------------------------------------------------------

def b64url(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def unb64url(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def key_files(n):
    """The pinned key n: a PKCS#8 RSA private key and a self-signed certificate, made once."""
    pem, crt = os.path.join(STATE, f"kc-key-{n}.pem"), os.path.join(STATE, f"kc-key-{n}.crt")
    if not os.path.exists(pem):
        os.makedirs(STATE, exist_ok=True)
        subprocess.run(["openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", pem],
                       check=True, capture_output=True)
        say(f"made {os.path.basename(pem)}")
    if not os.path.exists(crt):
        subprocess.run(["openssl", "req", "-x509", "-new", "-key", pem, "-sha256", "-days", "3650",
                        "-subj", f"/CN=apis-lab-key-{n}", "-out", crt], check=True, capture_output=True)
        say(f"made {os.path.basename(crt)}")
    return pem, crt


def expected_kid(n):
    """Keycloak's kid for an RSA key: base64url(SHA-256(the public key's DER, SubjectPublicKeyInfo))."""
    der = subprocess.run(["openssl", "pkey", "-in", key_files(n)[0], "-pubout", "-outform", "DER"],
                         check=True, capture_output=True).stdout
    return b64url(subprocess.run(["openssl", "dgst", "-sha256", "-binary"], input=der,
                                 check=True, capture_output=True).stdout)


def rsa_component(n, active):
    pem, crt = key_files(n)
    return {"name": f"lab-key-{n}", "providerId": "rsa", "providerType": KEY_PROVIDER,
            "config": {"privateKey": [open(pem).read()], "certificate": [open(crt).read()],
                       "priority": [ACTIVE_PRIORITY if active else PASSIVE_PRIORITY],
                       "enabled": ["true"], "active": ["true" if active else "false"], "algorithm": ["RS256"]}}


# --- realm ---------------------------------------------------------------------------------

def realm_json(pinned_keys=None, token_life=120, active=None):
    """The realm apis. With pinned_keys (key numbers), only those RSA keys; `active` (default: the
    first) signs. Without, Keycloak generates its own keys on import: the problem case."""
    mappers = [
        {"name": "aud-apis", "protocol": "openid-connect", "protocolMapper": "oidc-audience-mapper",
         "config": {"included.custom.audience": "apis", "access.token.claim": "true", "id.token.claim": "false",
                    "introspection.token.claim": "true"}},
        {"name": "allowed-apis", "protocol": "openid-connect", "protocolMapper": "oidc-usermodel-realm-role-mapper",
         "config": {"claim.name": "allowed_apis", "multivalued": "true", "jsonType.label": "String",
                    "access.token.claim": "true", "id.token.claim": "false", "userinfo.token.claim": "false",
                    "introspection.token.claim": "true"}},
    ]
    rep = {
        "realm": REALM, "enabled": True, "accessTokenLifespan": token_life,
        "roles": {"realm": [{"name": r} for r in ROLES]},
        "clients": [{"clientId": "shop", "enabled": True, "protocol": "openid-connect", "publicClient": False,
                     "clientAuthenticatorType": "client-secret", "secret": CLIENTS["shop"],
                     "serviceAccountsEnabled": True, "standardFlowEnabled": False, "implicitFlowEnabled": False,
                     "directAccessGrantsEnabled": False,
                     # Only the API roles reach the token, so allowed_apis lists nothing else.
                     "fullScopeAllowed": False, "protocolMappers": mappers}],
        "scopeMappings": [{"client": "shop", "roles": ROLES}],
        "users": [{"username": "service-account-shop", "enabled": True, "serviceAccountClientId": "shop",
                   "realmRoles": ["api.team-y.orders.gold"]}],
    }
    if pinned_keys:
        active = pinned_keys[0] if active is None else active
        rep["components"] = {KEY_PROVIDER: [{k: v for k, v in rsa_component(n, n == active).items() if k != "providerType"}
                                            for n in pinned_keys]}
    return rep


def key_components():
    rid = adm("GET", f"/{REALM}")["id"]
    return adm("GET", f"/{REALM}/components?parent={rid}&type={KEY_PROVIDER}")


def keys():
    """The realm's key providers: [(name, providerId, use, status, priority, kid)]."""
    comps = key_components()
    names = {c["id"]: (c["name"], c["providerId"]) for c in comps}
    found = adm("GET", f"/{REALM}/keys")["keys"]
    out = []
    for k in found:
        name, pid = names.get(k["providerId"], ("?", "?"))
        out.append((name, pid, k.get("use", ""), k["status"], k["providerPriority"], k["kid"]))
    for c in comps:  # a provider that failed to load its key is not in /keys
        if c["id"] not in {k["providerId"] for k in found}:
            out.append((c["name"], c["providerId"], "", "NO KEY", c["config"].get("priority", ["?"])[0], ""))
    return out


def print_keys():
    for name, pid, use, status, prio, kid in keys():
        say(f"  key provider {name:<22} {pid:<20} {use:<4} {status:<8} priority {prio:<4} kid {kid}")


GENERATED_ASYMMETRIC = ("rsa-generated", "rsa-enc-generated", "ecdsa-generated", "eddsa-generated")


def import_realm(pinned_keys=None, token_life=120, active=None):
    say(f"import realm {REALM}: " + (f"pinned keys {pinned_keys}" if pinned_keys else "Keycloak's generated keys")
        + f", access token life {token_life} s")
    adm("POST", "", realm_json(pinned_keys, token_life, active))
    if pinned_keys:
        # Keycloak adds its generated providers on import only when the realm brings no key
        # provider (26.4.7). The rule this lab depends on, so a generated key here is an error,
        # never cleaned up: it gets a new kid at each import and is published.
        gen = [c["name"] for c in key_components() if c["providerId"] in GENERATED_ASYMMETRIC]
        if gen:
            raise RuntimeError(f"the pinned import got Keycloak's generated key providers too: {gen}")
    print_keys()


def delete_realm():
    say(f"delete realm {REALM}")
    adm("DELETE", f"/{REALM}", ok=(204, 404))


# --- tokens and JWKS -----------------------------------------------------------------------

def mint(client="shop"):
    _, t = http("POST", f"/realms/{REALM}/protocol/openid-connect/token",
                form={"grant_type": "client_credentials", "client_id": client, "client_secret": CLIENTS[client]})
    return t["access_token"]


def jwks():
    return http("GET", f"/realms/{REALM}/protocol/openid-connect/certs")[1]["keys"]


def jwks_kids():
    return sorted(k["kid"] for k in jwks())


def token_kid(token):
    return json.loads(unb64url(token.split(".")[0]))["kid"]


def claims(token):
    return json.loads(unb64url(token.split(".")[1]))


def verify(token):
    """Is the token's RS256 signature valid for a key the JWKS publishes now? (openssl)"""
    head, payload, sig = token.split(".")
    key = next((k for k in jwks() if k["kid"] == token_kid(token)), None)
    if key is None or "x5c" not in key:
        return False
    with tempfile.TemporaryDirectory(dir=STATE) as d:
        cert, pub, sigf = (os.path.join(d, f) for f in ("c.pem", "p.pem", "s.bin"))
        with open(cert, "w") as f:
            f.write("-----BEGIN CERTIFICATE-----\n" + key["x5c"][0] + "\n-----END CERTIFICATE-----\n")
        subprocess.run(["openssl", "x509", "-in", cert, "-pubkey", "-noout", "-out", pub], check=True, capture_output=True)
        with open(sigf, "wb") as f:
            f.write(unb64url(sig))
        r = subprocess.run(["openssl", "dgst", "-sha256", "-verify", pub, "-signature", sigf],
                           input=f"{head}.{payload}".encode(), capture_output=True)
        return r.returncode == 0


# --- rotation by overlap -------------------------------------------------------------------

def _lab_component(n):
    return next((c for c in key_components() if c["name"] == f"lab-key-{n}"), None)


def add_key(n, active=False):
    """Publish key n (enabled). Passive by default: the JWKS lists it, it signs nothing yet."""
    say(f"add key {n}: enabled, {'active' if active else 'passive'}")
    rep = rsa_component(n, active)
    rep["parentId"] = adm("GET", f"/{REALM}")["id"]
    adm("POST", f"/{REALM}/components", rep)
    print_keys()


def activate(n):
    """Key n signs (active, highest priority); the other lab keys stay enabled and published, passive."""
    say(f"activate key {n}: the other lab keys passive, still enabled")
    for c in sorted(key_components(), key=lambda c: c["name"] != f"lab-key-{n}"):  # n first: never no active key
        if c["providerId"] != "rsa" or not c["name"].startswith("lab-key-"):
            continue
        m = int(c["name"].rsplit("-", 1)[1])
        rep = rsa_component(m, m == n)  # the full config: a PUT drops the keys it leaves out
        rep.update(id=c["id"], parentId=c["parentId"])
        adm("PUT", f"/{REALM}/components/{c['id']}", rep)
    print_keys()


def set_key(n, active, enabled=True):
    """Key n active or passive, enabled or not (a PUT with the full config)."""
    say(f"key {n}: {'active' if active else 'passive'}, {'enabled' if enabled else 'disabled'}")
    c = _lab_component(n)
    rep = rsa_component(n, active)
    rep["config"]["enabled"] = ["true" if enabled else "false"]
    rep.update(id=c["id"], parentId=c["parentId"])
    adm("PUT", f"/{REALM}/components/{c['id']}", rep)
    print_keys()


def remove_key(n):
    """Stop publishing key n: its tokens no longer verify."""
    say(f"remove key {n}")
    adm("DELETE", f"/{REALM}/components/{_lab_component(n)['id']}")
    print_keys()


# --- proof ---------------------------------------------------------------------------------

def check(label, cond):
    say(f"  {'PASS' if cond else 'FAIL'}  {label}")
    return cond


def proof():
    ok = True
    say(f"kid of key 1 from openssl: {expected_kid(1)}  key 2: {expected_kid(2)}")

    say("=== a. pinned: the realm deleted and imported again keeps its key")
    delete_realm()
    import_realm([1])
    before = jwks_kids()
    t1 = mint()
    say(f"  JWKS kids {before}; T1 kid {token_kid(t1)}")
    c = claims(t1)
    say(f"  T1 claims: iss={c['iss']} aud={c['aud']} azp={c['azp']} allowed_apis={c.get('allowed_apis')} "
        f"exp-iat={c['exp'] - c['iat']}")
    delete_realm()
    import_realm([1])
    after = jwks_kids()
    t2 = mint()
    say(f"  JWKS kids {after}; new token kid {token_kid(t2)}")
    ok &= check("JWKS kid set is the same before and after", before == after)
    ok &= check("a token minted after has the same kid", token_kid(t2) == token_kid(t1))
    ok &= check("T1's kid is still published", token_kid(t1) in after)
    ok &= check("T1's signature verifies against the JWKS after the import (openssl)", verify(t1))
    ok &= check("the kid is the key's SHA-256 thumbprint (openssl)", token_kid(t1) == expected_kid(1))

    say("=== b. not pinned: the problem")
    delete_realm()
    import_realm()
    gen1 = jwks_kids()
    tg = mint()
    say(f"  JWKS kids {gen1}; token kid {token_kid(tg)}")
    delete_realm()
    import_realm()
    gen2 = jwks_kids()
    say(f"  JWKS kids {gen2}")
    ok &= check("the kids change on each import (no kid in common)", not set(gen1) & set(gen2))
    ok &= check("the token minted before no longer verifies", not verify(tg))

    say("=== c. rotation by overlap on a pinned realm")
    delete_realm()
    import_realm([1])
    k1, k2 = expected_kid(1), expected_kid(2)
    t_old = mint()
    add_key(2)
    kids = jwks_kids()
    say(f"  JWKS kids {kids}; new token kid {token_kid(mint())}")
    ok &= check("key 2 passive: the JWKS lists both", set(kids) == {k1, k2})
    ok &= check("key 2 passive: new tokens still signed with key 1", token_kid(mint()) == k1)
    activate(2)
    kids, t_new = jwks_kids(), mint()
    say(f"  JWKS kids {kids}; new token kid {token_kid(t_new)}")
    ok &= check("key 2 active: new tokens signed with key 2", token_kid(t_new) == k2)
    ok &= check("key 2 active: the JWKS still lists key 1", k1 in kids)
    ok &= check("key 2 active: a token from key 1 still verifies", verify(t_old))
    remove_key(1)
    kids = jwks_kids()
    say(f"  JWKS kids {kids}")
    ok &= check("key 1 removed: the JWKS lists only key 2", kids == [k2])
    ok &= check("key 1 removed: a token from key 1 no longer verifies", not verify(t_old))
    ok &= check("key 1 removed: a token from key 2 verifies", verify(t_new))

    say("=== d. a disabled key is not published")
    delete_realm()
    import_realm([1, 2])
    set_key(2, active=False, enabled=False)
    kids = jwks_kids()
    say(f"  JWKS kids {kids}")
    ok &= check("key 2 disabled: the JWKS lists only key 1", kids == [k1])
    set_key(2, active=False, enabled=True)
    ok &= check("key 2 enabled again: the JWKS lists both", set(jwks_kids()) == {k1, k2})

    say("=== e. no active key: Keycloak makes a fallback key")
    set_key(2, active=False, enabled=False)
    set_key(1, active=False)
    t_fb = mint()
    kids = jwks_kids()
    say(f"  JWKS kids {kids}; new token kid {token_kid(t_fb)}")
    ok &= check("no active key: the new token is signed with neither key 1 nor key 2", token_kid(t_fb) not in (k1, k2))
    ok &= check("no active key: the JWKS publishes the fallback key", token_kid(t_fb) in kids)
    ok &= check("no active key: a generated provider now exists",
                any(c["providerId"] in GENERATED_ASYMMETRIC for c in key_components()))

    say("=== end state: the realm imported with key 1 pinned")
    delete_realm()
    import_realm([1])
    say(f"  JWKS kids {jwks_kids()}")
    say("ALL PASS" if ok else "SOME CHECKS FAILED")
    return ok


def main(argv):
    if not argv:
        sys.exit(__doc__)
    cmd, args = argv[0], argv[1:]
    if cmd == "import":
        opts = dict(zip(args[::2], args[1::2]))
        pinned = [int(n) for n in opts["--pinned"].split(",")] if "--pinned" in opts else None
        active = int(opts["--active"]) if "--active" in opts else None
        import_realm(pinned, int(opts.get("--token-life", 120)), active)
    elif cmd == "delete":
        delete_realm()
    elif cmd == "mint":
        print(mint(*args))
    elif cmd == "kids":
        print(" ".join(jwks_kids()))
    elif cmd == "keys":
        print_keys()
    elif cmd == "token-kid":
        print(token_kid(args[0]))
    elif cmd == "claims":
        print(json.dumps(claims(args[0]), indent=1))
    elif cmd == "verify":
        sys.exit(0 if verify(args[0]) else 1)
    elif cmd == "add-key":
        add_key(int(args[0]))
    elif cmd == "activate":
        activate(int(args[0]))
    elif cmd == "remove-key":
        remove_key(int(args[0]))
    elif cmd == "proof":
        sys.exit(0 if proof() else 1)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
