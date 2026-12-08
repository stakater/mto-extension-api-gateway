# Stable issuer keys (story G.27)

For the platform team that runs the token issuers. It says how to keep a
Keycloak realm's signing key the same across realm imports, and how to change
the key without a refused call.

## Why

Each tenant gateway checks a token with the keys that Istio's control plane
last read from the issuer's `jwksUri`. The control plane reads them again every
3 minutes (the mesh setting this platform uses, M19). A token whose key the
gateway does not have gets `401`.

Keycloak makes new signing keys when a realm is imported and the realm brings
none. After such an import, every new token has a new key id (`kid`), and the
gateways refuse those tokens until their next key reload: up to 3 minutes of
`401` for every caller of every API that trusts the issuer. The lab measured
it (the control in [What was tested](#what-was-tested)).

The answer has two parts: the realm brings its own signing key, so an import
changes nothing, and a new key comes in by overlap, never by a swap.

## Pin the signing key

The realm import has one `rsa` key provider with the private key and its
certificate, both in PEM:

```json
"components": {
  "org.keycloak.keys.KeyProvider": [
    {
      "name": "signing-key-1",
      "providerId": "rsa",
      "config": {
        "privateKey": ["<the private key, PEM, from a Secret>"],
        "certificate": ["<its certificate, PEM>"],
        "algorithm": ["RS256"],
        "active": ["true"],
        "enabled": ["true"],
        "priority": ["200"]
      }
    }
  ]
}
```

- Keep the private key in a Secret, never in Git. How the import reads it
  depends on the tool that imports the realm.
- Keycloak adds its own generated keys on import only when the realm brings
  no key provider at all. With the provider above, the realm has that key and
  no other: nothing to turn off.
- The `kid` is the SHA-256 thumbprint of the public key (base64url). The same
  key gives the same `kid` in any import, any Keycloak and any database. To
  see it before the import:

  ```sh
  openssl pkey -in key.pem -pubout -outform DER | openssl dgst -sha256 -binary | openssl base64 -A | tr '+/' '-_' | tr -d '='
  ```

- After the import, the realm's key set (`.../protocol/openid-connect/certs`)
  must list that `kid` and no other signing key.

## Change the key by overlap

Three steps. Each waits for something, so no caller ever holds a token that
the gateways can't check.

1. **Publish the new key, passive.** Add a second `rsa` provider with the new
   key, `enabled: true` and `active: false`. The key set lists both keys; the
   old key still signs. Wait longer than the mesh's key reload (more than
   3 minutes), so every gateway has the new key.
1. **Sign with the new key.** Make the new key active and the old key passive
   (still enabled). Set the new key active first, then the old one passive:
   never leave the realm with no active RS256 key. Wait longer than the access
   token life, so no caller still holds a token from the old key.
1. **Remove the old key** (or set `enabled: false`). The key set lists only
   the new key.

Keycloak's rules for the steps, as the lab measured them on Keycloak 26.4.7
(`hack/lab/lib/keycloak.py proof` checks the first three on each run; the
lab's first spike measured the fourth):

- The key set lists every enabled key, active or passive, and never a
  disabled one.
- The active key signs. A passive key never signs. (The lab tests one
  active key at a time; Keycloak's rule for several active keys is the
  highest priority, not measured here.)
- With no active RS256 key, Keycloak makes a new fallback key at the next
  token, signs with it and publishes it. The gateways refuse those tokens
  until their next key reload.
- An update of a key provider through the admin API replaces its whole
  configuration: send every field, the key included, not only the changed one.

Sources (Keycloak 26.4.7):
[realm keys](https://www.keycloak.org/docs/latest/server_admin/index.html#realm_keys),
[no generated keys when the import brings a key provider](https://github.com/keycloak/keycloak/blob/26.4.7/model/storage-private/src/main/java/org/keycloak/storage/datastore/DefaultExportImportManager.java#L504),
[the `kid`](https://github.com/keycloak/keycloak/blob/26.4.7/common/src/main/java/org/keycloak/common/util/KeyUtils.java#L76),
[the key set lists enabled keys](https://github.com/keycloak/keycloak/blob/26.4.7/services/src/main/java/org/keycloak/protocol/oidc/utils/JWKSServerUtils.java#L38),
[the fallback key](https://github.com/keycloak/keycloak/blob/26.4.7/services/src/main/java/org/keycloak/keys/DefaultKeyManager.java#L59-L85).

## What was tested

On the kind lab (`hack/lab/lab.sh chart-test --only keys`), with upstream
Keycloak 26.4.7, Istio 1.30.8 and a key reload of 3 minutes, a caller calls an
API every second through a tenant gateway that trusts the realm, and gets a new
token every 20 seconds:

| Phase | Calls | Answers |
|---|---|---|
| the realm deleted and imported again, key 1 pinned (60 s) | 64 | all `200` |
| key 2 published, passive (200 s, more than the key reload) | 197 | all `200` |
| key 2 signs, key 1 still published (150 s, more than the token life) | 150 | all `200`; the tokens moved from key 1 to key 2 |
| key 1 removed (60 s) | 60 | all `200` |
| control: the realm imported with Keycloak's own keys (220 s) | 219 | 78 `401`, then `200` after the key reload |

The control shows the problem the pinned key removes: without it, every
caller got `401` for more than a minute.

The table is one run. In 2 of 4 runs, one call in the phase "key 2
published" got `503`, not `200`: "upstream connect error or
disconnect/reset before headers. reset reason: connection termination". It
is not a refused token, and the key change did not cause it. The lab's
backend closes a connection after 5 s with no call, and the gateway keeps
an idle connection open longer. A call that comes in the same moment as the
close gets `503`. The same `503` comes with no key change
([drop 4 validation, The keep-alive race](validation/drop-4.md#the-keep-alive-race)).
A key change by overlap refuses no token.

Not tested: the Red Hat build of Keycloak (it uses the same realm format, but
the lab runs upstream Keycloak), a Keycloak with several pods and a shared
database, and an import through the Red Hat build of Keycloak operator.
