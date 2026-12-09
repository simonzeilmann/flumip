# Authentication

FLUMIP can require everyone to sign in through your organisation's existing
identity provider — Keycloak, Microsoft Entra ID, Google Workspace, Authentik,
or anything else that speaks OpenID Connect.

**It is off by default, and leaving it off is a supported configuration.** On a
trusted network you can ignore this whole document; nothing in FLUMIP nags you to
turn it on, and the admin Settings tab keeps working as it always has, gated by
its own password.

## What this does and does not do

It handles **authentication**: proving who you are, and keeping strangers out.

It also handles **project ownership**: with sign-in switched on, a project belongs
to whoever created it, and other users neither see it in their list nor can open
it. Administrators see everything. That is documented separately in
[authorization.md](authorization.md) — read it before switching sign-in on for an
install that already has projects in it, because it explains what happens to the
projects you already have.

What it still does not do is anything finer-grained than that: no roles beyond
administrator, no sharing a project with a named colleague, no per-project
permissions. Projects can also be shared by department, using a group claim
from your provider — see the authorization document.

## The redirect URI, which is where most setups go wrong

Your identity provider will only send someone back to an address you have
registered with it in advance, and it must match **character for character**. Get
it wrong and the error appears at the provider, on a page that does not tell you
what value FLUMIP actually sent.

So start here: **the Settings tab shows the redirect URI this server computes.**
Open Settings, tick "Require sign-in", and register exactly the URI shown in the
box at the top of that section.

It is `<public origin>/auth/callback`, and the public origin is worked out in this
order:

1. The `FLUMIP_PUBLIC_URL` environment variable, if set.
2. The "Public URL of this server" setting, if set.
3. Otherwise, the `webServer` scheme, host and port from
   `config/<mode>.yaml`.

If the server answers under more than one name, such as `mips.example.org`
beside `app.mips.example.org`, sign-in still always happens on the public
origin: a sign-in started under another name is moved there first, and the
browser ends up signed in there. The reverse proxy must pass the browser's host
on (`Host` or `X-Forwarded-Host`, see [security.md](security.md)) for the server
to tell the names apart.

Three ways this goes wrong:

- **A reverse proxy terminates TLS.** Your browser is at
  `https://flumip.example.org` but the server still thinks it is at
  `http://flumip.example.org:9082`, because that is what its config says. Fix it
  by setting `FLUMIP_PUBLIC_URL=https://flumip.example.org`. This is the common
  case: `setup-flumip.sh` generates a plain-HTTP config and tells you to add
  nginx afterwards, and the Docker image knows itself only as
  `http://localhost:9082`.
- **Plain HTTP at all.** Most providers refuse a non-HTTPS redirect URI unless
  the host is `localhost`. Put a reverse proxy with a certificate in front first.
- **A trailing slash on the issuer.** `https://idp.example.org/realms/staff/`
  becomes `https://idp.example.org/realms/staff//.well-known/openid-configuration`,
  which most providers answer with a 404. FLUMIP strips trailing slashes for you,
  but if you are testing the discovery URL by hand, that is why it 404s.

## Configuring your provider

FLUMIP needs a **confidential client** (one with a client secret) using the
**authorization code** flow with **PKCE**, and the `openid`, `email` and `profile`
scopes. It never asks for offline access and never stores a provider token. At
sign-in it exchanges the code and, when the ID token lacks the email or the
department claim, asks the userinfo endpoint for them. Apart from that it only
re-reads the discovery document, every 30 seconds.

The client secret never reaches the browser and is never sent back by the API.

### Keycloak

Clients → Create client → OpenID Connect. Then:

- Client authentication: **On** (this makes it confidential)
- Authentication flow: **Standard flow** only
- Valid redirect URIs: the URI from the Settings tab
- Credentials tab → copy the client secret

Issuer: `https://<keycloak>/realms/<realm>`

### Microsoft Entra ID

App registrations → New registration. Then:

- Redirect URI: platform **Web**, the URI from the Settings tab
- Certificates & secrets → New client secret
- Token configuration → add the **email** optional claim, otherwise Entra may
  return no email address and FLUMIP cannot identify the user

Issuer: `https://login.microsoftonline.com/<tenant-id>/v2.0`

### Google Workspace

Google Cloud console → APIs & Services → Credentials → Create OAuth client ID →
Web application. Add the URI from the Settings tab as an authorised redirect URI.

Issuer: `https://accounts.google.com`

Google will let anyone with a Google account through, so set the allowed email
domains (below) to your Workspace domain.

### Authentik

Applications → Providers → Create → OAuth2/OpenID Provider.

- Client type: **Confidential**
- Redirect URIs: the URI from the Settings tab

Issuer: `https://<authentik>/application/o/<slug>/`

### Pocket ID

The provider both installers can set up for you, for a server with no other one
to use; [pocket-id.md](pocket-id.md) covers installing and running it.

Administration → OIDC Clients → Add OIDC Client.

- Client type: **Confidential**
- Callback URL: the URI from the Settings tab
- Access tab: only the group of people who may sign in
- Mark each user's address as verified (Administration → Users, the envelope
  beside Email). Pocket ID reports addresses as unverified by default, and
  FLUMIP refuses those.

Issuer: Pocket ID's own address, e.g. `https://id.example.org`

### Shibboleth / SAML

FLUMIP speaks OpenID Connect only. A SAML-only identity provider needs an OIDC
bridge in front of it — Keycloak configured with a SAML identity provider is the
usual arrangement, and FLUMIP then points at Keycloak.

## Configuring FLUMIP

Two places, and the environment always wins.

### In the Settings tab

Open the Settings tab, enter the admin password, and fill in:

| Field | Notes |
| --- | --- |
| OIDC issuer | With or without a trailing slash; both are matched |
| Client ID | |
| Client secret | Write-only. Empty means "keep what is stored" |
| Public URL of this server | Needed behind a TLS-terminating proxy |
| Allowed email domains | Comma-separated. Empty allows everyone the provider authenticates |
| Administrator email addresses | Comma-separated. These can open Settings without the password |
| Department claim | The claim carrying group membership. Empty means no departments; see [authorization.md](authorization.md#departments) |
| Scopes | Defaults to `openid email profile` |
| Sign-in button label | |

Then, in this order:

1. **Save**, with **Require sign-in** still off.
2. Press **Test connection**. It fetches the discovery document for the
   **saved** settings and shows either the provider's authorization endpoint or
   the error — which is why it comes after saving: on a first setup it would
   otherwise report the configuration as incomplete, however complete the form
   is. Fix and save again until it succeeds.
3. Tick **Require sign-in** and save once more. From then on the settings
   password is no longer accepted, so sign in with an address on the
   administrator list to get back into Settings.

Domain matching is on the full domain or a subdomain of it, case-insensitively:
`uni.example` admits `a@uni.example` and `b@dept.uni.example`, and does **not**
admit `c@evil-uni.example`.

### In the environment

The systemd unit reads `/etc/flumip/flumip.env`, created by
`setup-flumip.sh` with every key present but commented out. A Docker install
reads the same keys from `.env` beside `compose.yaml`, where `init-env.sh` puts
them, commented out in the same way (see [docker.md](docker.md#configuration)).
Anything set there overrides the stored setting and shows read-only in the
Settings tab, so nobody saves a value that silently does nothing.

| Variable | Overrides |
| --- | --- |
| `FLUMIP_AUTH_ENABLED` | "Require sign-in". Works in **both** directions |
| `FLUMIP_OIDC_ISSUER` | OIDC issuer |
| `FLUMIP_OIDC_CLIENT_ID` | Client ID |
| `FLUMIP_OIDC_CLIENT_SECRET` | Client secret |
| `FLUMIP_OIDC_ALLOWED_DOMAINS` | Allowed email domains |
| `FLUMIP_OIDC_ADMIN_EMAILS` | Administrator addresses |
| `FLUMIP_OIDC_DEPARTMENT_CLAIM` | Department claim; see [authorization.md](authorization.md#departments) |
| `FLUMIP_PUBLIC_URL` | Public URL |
| `FLUMIP_AUTH_STRICT` | See "Why sign-in might not be enforced" |
| `FLUMIP_OIDC_ADMIN_REQUIRE_VERIFIED_EMAIL` | `false` grants the admin list without a verified address; see [email_verified](#email_verified). Environment only |
| `FLUMIP_PUBLIC_MODE` | "Public mode". Works in **both** directions; see [public-instance.md](public-instance.md) |

A blank value counts as unset, so uncommenting a key and leaving it empty means
"not filled in yet" rather than "blank out the stored value".

Apply changes with `sudo systemctl restart flumip`, or `docker compose up -d`
with Docker. Settings-tab changes take effect immediately, with no restart.

The client secret can also go in `config/passwords.yaml` as `oidcClientSecret`
under the shared section, if that fits your secret management better. It then
overrides the stored secret as the environment variable would, but unlike the
variable it is **not** shown as read-only in the Settings tab, so a secret typed
there is saved and silently ignored. `setup-flumip.sh` rewrites the installed
copy of that file from `/etc/flumip/passwords.yaml` on every run, so put it
there. The Docker image has no `passwords.yaml`; use `FLUMIP_OIDC_CLIENT_SECRET`
in `.env` there.

## On a public instance

[Public mode](public-instance.md) changes three things here. Visitors don't sign
in at all: they accept an entry notice and become guests. Signing in is how
administrators get in, so "Require sign-in" is locked on while public mode is on.
And **the settings password is refused**, the same way it is whenever sign-in is
enforced, because public mode always enforces.

## Why sign-in might not be enforced

FLUMIP only refuses requests when **all three** of these hold:

1. "Require sign-in" is on, and
2. the issuer, client ID and client secret are all set, and
3. the provider's discovery document has been fetched successfully.

If sign-in is on but the configuration is incomplete, or the provider cannot be
reached **and nobody has ever signed in with it here**, FLUMIP **stays reachable
without signing in** and logs a warning on every refresh. The Settings tab says
so in an orange banner.

That is deliberate. Enforcing a sign-in that has never succeeded locks everyone
out, including whoever needs to fix it. And it is not a security hole: turning
the flag on requires the admin password in the first place.

Once anybody has signed in through that issuer, an outage no longer opens the
door, **not even across a restart**. FLUMIP keeps enforcing and retries every 30
seconds. People already signed in carry on, because sessions live in the
database; new sign-ins work again as soon as the provider answers. Changing the
issuer starts this over: the new one has to answer once before it is enforced.

FLUMIP also never opens because it could not read its own settings. A failed
read keeps the last configuration. If the settings have not been read at all
since the server started, requests are refused until they can be; to run
regardless, set both `FLUMIP_AUTH_ENABLED=false` and `FLUMIP_PUBLIC_MODE=false`.
A brand-new install answers "not signed in" for a moment at its very first
start, before its database tables exist. That is expected.

If you would rather fail closed, set `FLUMIP_AUTH_STRICT=true`. Requests are then
refused whenever sign-in is on, configuration or no configuration. Make sure you
have console access before you do.

## Verifying it works

1. Open the app in a private window. You should get a sign-in screen with your
   button label.
2. Sign in. You should land back on the app at a clean URL with no `code=` or
   `state=` left in the address bar.
3. Your email appears at the top right.
4. Reload. You should stay signed in.
5. Sign out. You should be back at the sign-in screen.

## Troubleshooting

**`invalid_redirect_uri`, or the provider says the redirect URI does not match.**
Compare the URI in the Settings tab with what is registered at the provider, exactly
— scheme, host, port, path, no trailing slash. This is nearly always the problem.

**Sign-in appears to do nothing: you click the button, the provider flashes past,
and you are back at the sign-in screen with no error.** The session cookie was
dropped. Either the public scheme says `https` while you are actually on plain
HTTP (the cookie is then marked `Secure` and the browser discards it), or you are
running the app from `flutter run` — see below.

**Discovery fails with a 404.** Check the issuer for a trailing slash or an extra
path segment. Fetch `<issuer>/.well-known/openid-configuration` with curl from the
server itself; if that works but FLUMIP does not, the server cannot reach the
provider (firewall, proxy, DNS).

**`The identity provider did not tell this server your email address.`** The
`email` scope is not granted, or the provider does not include it. For Entra ID,
add the `email` optional claim.

**`The ID token expired` or clock complaints.** The server's clock and the
provider's disagree by more than five minutes. Install NTP.

**`This sign-in link has already been used.`** Expected if you reload the callback
URL or use the back button — the authorization code is single-use. Start again
from the app.

**A restart signed nobody out.** Correct, and intended: sessions live in
PostgreSQL, not in memory. A deploy or restart does not disturb anyone.

**`flutter run -d chrome` cannot sign in.** That serves the app on its own port,
so the app is no longer same-origin with the server and the session cookie is not
sent. Build into `flumip_server/web/app` and open the server's web port instead.

## What this server checks in an ID token

Everything OpenID Connect Core §3.1.3.7 asks of a client in the authorization
code flow, except the signature — and that exception is the spec's own:

| Check | Where |
| --- | --- |
| `iss` matches the configured issuer | §3.1.3.7 item 1 |
| `aud` contains this client id | items 3 |
| **`azp` equals this client id when present, and is required when `aud` names several** | items 4 and 5 |
| `exp` has not passed, with five minutes of clock skew | item 9 |
| `nonce` matches the one sent with the request | item 11 |
| `sub` is present and non-empty | §2 |

⚠️ **The signature is not verified, deliberately.** §3.1.3.7 item 6 allows it:
the token arrives by direct TLS-authenticated communication with the token
endpoint, so TLS already establishes that the bytes came from the provider. The
precondition is structural — `IdTokenClaims.parse` has exactly one caller, the
`/auth/callback` route, acting on a body it just received. **Never add an
endpoint that accepts an ID token from a client.**

### email_verified

`email` decides two things here: the domain allowlist, and who gets the
administrator scope. Core §5.7 warns that the claim is neither guaranteed unique
nor guaranteed verified, so:

- **`email_verified: false` is refused.** At a provider that lets an account
  assert an address it does not own, accepting it would hand out the admin scope
  for the price of typing somebody else's address.
- **An absent claim is accepted**, because it is optional and plenty of
  providers omit it. It is logged when this install decides access by address,
  which is the only case where it matters.
- **The administrator list needs `email_verified: true`.** An absent claim still
  signs you in, but not as an administrator. When the claim is missing from the
  ID token, FLUMIP asks the userinfo endpoint before deciding. If your provider
  never sends it (Microsoft Entra ID does not), set
  `FLUMIP_OIDC_ADMIN_REQUIRE_VERIFIED_EMAIL=false` in the environment, and only
  if your provider does not let users choose their own address. It can be set in
  the environment only, never in Settings.

Identity itself is keyed on `iss` + `sub`, never on the address — so a changed
email moves with the account rather than creating a second one.

## If you are locked out

In order of preference:

1. **Sign in as an administrator.** Any address on the admin list reaches the
   Settings tab with no password at all; untick "Require sign-in" there. This is
   the normal route, and it is why the admin list is worth keeping correct.
   Saving with sign-in switched off ends **every** session, yours included, so
   expect to be signed out the moment you save. An administrator whose provider
   does not send `email_verified` signs in without admin rights; see
   [email_verified](#email_verified).
2. **The settings password — but only if sign-in is not being enforced.**
   ⚠️ Once sign-in *is* enforced, the password is refused, deliberately: a user
   who knows the shared password must not be able to reach an administrator's
   configuration with it.

   In practice this still covers the most common mistake. If nobody has ever
   signed in through the configured issuer — a typo in the issuer, a firewall, a
   client ID that does not exist — FLUMIP does not enforce at all (it fails open
   rather than locking you out), so the password works and you can undo the
   change from the UI.

   What it does not cover is a provider that worked and then broke: FLUMIP keeps
   enforcing, even after a restart, nobody new can sign in, and the password
   will not help. Use option 3 or 4.

   The password is also rate-limited. After ten wrong attempts each further
   check waits its turn, up to 30 seconds apart, and a request whose turn is
   more than a minute away is turned away with "wait N seconds and try again".
   It recovers by itself, completely after 15 quiet minutes. Signing in as an
   administrator is never slowed.
3. **The environment override.** Set `FLUMIP_AUTH_ENABLED=false` in
   `/etc/flumip/flumip.env` and `sudo systemctl restart flumip`. With
   Docker, set it in `.env` and run `docker compose up -d`.
4. **The database.** With Docker, open it with
   `docker compose exec postgres psql -U postgres flumip`.

   ```sql
   UPDATE settings SET "loginRequired" = false, "settingsPassword" = 'changeme';
   ```

   Change that password again immediately afterwards.

   ⚠️ **That column holds a PBKDF2 hash, not the password** — and the statement
   above still works anyway. A value that is not a hash is read as a password
   left there by an install that predates hashing: it is accepted once, and
   accepting it is what replaces it with a hash of itself. So writing a plaintext
   password in is a supported way back in, and the next sign-in tidies up after
   you. Nothing can read the real password out of that column, including this
   server.

## How it works, briefly

The whole OpenID Connect exchange runs on FLUMIP's *web* server, which is the
same origin that serves the app. The Flutter app never sees a provider token.

```
browser → GET  <site>/auth/login       redirect to your provider, with PKCE
                                       (to <site> first, if reached by another name)
provider → GET <site>/auth/callback    code exchanged server-to-server
                                       Set-Cookie: flumip_auth (HttpOnly)
                                       redirect to "/"
app     → GET  <site>/auth/session     cookie traded for a short-lived bearer
app     → API calls with Authorization: Bearer <token>
```

The cookie is `HttpOnly`, so no script — including a compromised FLUMIP page —
can read it. It is `SameSite=Lax` because it has to survive the cross-site
redirect back from your provider, and `Secure` only when the public scheme is
`https`, because a `Secure` cookie on a plain-HTTP install is silently discarded.

Two web routes do authenticate with the cookie: result downloads
(`/download/…`) and SNP uploads (`/snp_upload/…`), because a browser download or
a streamed upload cannot carry a custom header. `SameSite=Lax` is what keeps
another site from using them: the browser does not send the cookie on a
cross-site upload, and a download only hands the file to the person whose
browser it is.

API calls — answered by the same server under `/api` — do not authenticate with
the cookie. They carry a bearer token instead, in an `Authorization: Bearer`
header, which the browser never attaches on its own, so no other site can make a
signed-in browser call the API. (Not `Basic`, which Serverpod offers for its own `id:hash` auth keys:
relic splits a decoded `Basic` value on a colon, so an opaque token without one is
rejected with a 400 before FLUMIP's own code runs.) That bearer is short-lived
(30 minutes), held only in memory, and re-minted from the cookie as needed. Signing
out revokes the browser session, which cascades to every bearer minted from it, so
other tabs lose access too.

Only sha256 hashes of the cookie and the bearer are stored. A database backup
yields no usable credentials.

FLUMIP does not verify the ID token's signature, which is permitted here because
the token arrives directly from the token endpoint over TLS, authenticated with
the client secret — OpenID Connect Core §3.1.3.7. That saves a JWKS cache and key
rotation handling. It is only sound because the token never comes from a client;
see the comment on `IdTokenClaims` in the server source.

Sessions last 12 hours and live in PostgreSQL, so restarts do not sign anyone out.
Expired rows are cleaned up opportunistically.
