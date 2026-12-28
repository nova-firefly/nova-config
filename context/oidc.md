# App logins through Authelia (OIDC)

Most services sit behind the `authelia@file` middleware. Apps that can't (their mobile app breaks
on a redirect) can sign in through Authelia themselves, over OpenID Connect. Clients are in
`authelia/configuration.yml`; each one is left out until its `AUTHELIA_OIDC_<APP>_SECRET_HASH` is
set in `.env`. The Claude connectors use the same provider (`context/mcp.md`).

| App | Client ID | Who gets in |
|---|---|---|
| Immich | `immich` | Any Authelia user with 2FA whose email matches an Immich account |

## Immich setup

Needs `AUTHELIA_OIDC_HMAC_SECRET` and `AUTHELIA_OIDC_JWKS_KEY_B64` in `.env` (see `.env.example`).

1. **Make the secret:**
   ```bash
   docker exec authelia authelia crypto hash generate pbkdf2 --variant sha512 --random --random.length 72 --random.charset rfc3986
   ```
   "Random Password" goes into Immich in step 4. "Digest" goes into `.env`, in **single quotes**:
   ```
   AUTHELIA_OIDC_IMMICH_SECRET_HASH='$pbkdf2-sha512$...'
   ```
2. **Check the config, then recreate Authelia.** A mistake here would lock you out of everything
   behind it:
   ```bash
   docker compose -f authelia/compose.yaml run --rm --no-deps -l traefik.enable=false authelia authelia config validate
   ./nova.sh recreate authelia authelia     # only if the line above reported no errors
   ```
3. **Check that emails match.** The `email` in `authelia/users_database.yml` must be the email of the
   Immich account. Immich links the two on first sign-in; no photos move.
4. **Immich:** Administration → Settings → Authentication → OAuth:

   | Setting | Value |
   |---|---|
   | Enable | on |
   | Issuer URL | `https://auth.<NOVA_DOMAIN>` |
   | Client ID | `immich` |
   | Client Secret | the "Random Password" from step 1 |
   | Scope | `openid email profile` |
   | Token Endpoint Auth Method | `client_secret_post` (default) |
   | Button Text | `Login with Authelia` |
   | Auto Register | **off** |
   | Auto Launch | off |

   Leave the rest at its default, including Mobile Redirect URI Override.
5. **Test** in a private window, then in the mobile app (log out, server URL
   `https://immich.<NOVA_DOMAIN>`).

Keep Immich's password login on: it is the way in while Authelia is down.

## Good to know

- **Auto Register off** means an Authelia user without an Immich account is refused, not given one.
- **Email is trusted.** Whoever has an Authelia account with someone's email gets that person's Immich
  account, so only set addresses you have checked.
- **Only `https://immich.<NOVA_DOMAIN>` works.** The LAN port (2283) isn't a registered redirect
  address; use the password there.
- **Immich must reach `auth.<NOVA_DOMAIN>`** from its container. It does, through the AdGuard rewrite.
- **Turn it off:** switch OAuth off in Immich, empty `AUTHELIA_OIDC_IMMICH_SECRET_HASH`, then
  `./nova.sh recreate authelia authelia`.

## Adding another app

1. Copy the Immich client in `authelia/configuration.yml`, with its own `{{- if env ... }}`, and add
   its variable to the `or` at the top of the OIDC block.
2. Pass `NOVA_OIDC_<APP>_SECRET_HASH` in `authelia/compose.yaml` (the name must not start with
   `AUTHELIA_`) and document it in `.env.example`.
3. Keep a local admin login in the app.
