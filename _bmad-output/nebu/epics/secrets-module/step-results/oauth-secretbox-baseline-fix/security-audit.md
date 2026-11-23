## Security Review — oauth-secretbox-baseline-fix

**Diff scope:** `git diff --cached -- server/lib`: `server/lib/nebu/oauth/authorize.ex` and `server/lib/nebu/oauth/account.ex`. The IdP-resolution step (`Nebu.Matrix.idp_authorize_location/2`) is now wrapped in a private `idp_location` helper that rescues any exception and catches exits, returning `:error`. The authorize flow maps that to a `server_error` redirect, and the account flow maps it to a 503 `unavailable` page.
**Date:** 2026-11-22
**Prescan candidates:** none (sec-prescan.md)

### Findings

No security issues found.

### Verification (checks requested by the orchestrator)

1. **Fail-closed: no IdP request with an empty client secret.** `SsoLogin.oauth_idp_authorize_location/2` calls `oidc_config()` first. That call goes through `resolve_client_credentials/0` and SecretBox, which raises before `discovery_doc/1` or any URL is built. The diff adds its rescue around the whole call, one level above SecretBox and SsoLogin. SecretBox and `resolve_client_credentials` are not changed, so the code never falls back to an empty secret. Also, the authorize-location step sends no secret-bearing request at all: discovery is an unauthenticated GET, and the secret is only used later in the token exchange at the callback.
2. **No row persisted.** The `with` chain runs in this order: `:idp`, then `:encrypt`, then `:insert`. A `{:idp, :error}` result short-circuits before `AuthzStore.insert` or `AccountStore.insert_login_request`, so no `oauth_authz_requests` or login-request row is created.
3. **No binding/state cookie on the error path.** `put_resp_cookie` is called only in the success body of the `with`. The `fail.("server_error")` and `unavailable(conn)` branches start from the original `conn`. The conn passed into `idp_authorize_location` is not threaded back, so nothing it might have assigned survives.
4. **Logs.** The rescue logs only `inspect(e.__struct__)`, which is the exception module name. It never logs the message, the reason or the stacktrace. The `:exit` catch ignores `_reason`, so no GenServer call payload ends up in the log (see the memory note on GenServer exit payloads). The `Logger.error` line in authorize includes `client_id`. That is a public registration identifier and was already logged on the sibling branches. No token, verifier, state or secret is logged.
5. **Open redirect.** `fail` is bound to `error_redirect(conn, issuer, redirect_uri, request.response_mode, request.state, ...)`, using the `redirect_uri` that was already checked against the client's exact registered URIs before `delegate/5` runs. This is the same closure the existing `temporarily_unavailable` and `encrypt` branches already use, so no new redirect target is added.
6. **Information leak.** The client receives only the static `server_error` code with the fixed description from `@descriptions`, or the generic 503 page (with `Retry-After`). It cannot learn whether the internal secret is missing or the IdP config is broken. The response does not echo any exception text.
7. **Scope of the rescue.** The rescue also catches non-SecretBox exceptions inside `idp_authorize_location`, such as discovery parsing crashes, and maps them to `server_error`. That is fail-closed and acceptable. The brief's callback-path concern (`idp_complete_login`) is already covered by the existing rescue in `Nebu.Matrix.idp_complete_login/4`, which logs only the exception type and returns `:idp_unavailable`.

Other categories (SQL injection, path traversal, XSS, CSRF, auth bypass, JWT, timing, body limits, rate limits, weak crypto) are not touched by this diff. No routes, templates, queries or crypto calls were added.

### Summary

CRITICAL: 0 — block commit
HIGH: 0 — block commit
MEDIUM: 0
LOW: 0

**Verdict:** APPROVED
