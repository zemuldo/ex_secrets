# Changelog

## 0.6.0

### Added

- **Read another version of a secret.** `ExSecrets.fetch/2` and `fetch!/2`
  take `version:`, a version number or an alias such as `"previous"`, read
  instead of the provider's configured version. Each version is cached on its
  own, so reading `"previous"` never replaces the cached current value. This
  lets a verifier accept the old and the new value of a key while a rotation is
  under way, without a second secret.
- Providers may implement `fetch/2` (name, options). Google Secret Manager
  does; providers without versions are skipped for a versioned read, as if
  they did not have the secret.
- Google Secret Manager: a disabled or destroyed version is
  `{:error, :disabled}` (it was `{:error, {:http_error, 400}}`) and, like
  `:not_found`, is not logged as a warning. Access telemetry metadata carries
  `version`.

## 0.5.0

### Added

- **Google Secret Manager without a key file.** The provider can sign in with
  Workload Identity Federation (`workload_identity:`), exchanging a
  workload's own OIDC token at Google's Security Token Service, optionally
  impersonating a service account. Token sources: the Fly.io machine API
  (`subject_token: :fly`), a file, an environment variable, a URL or a
  function. Google `external_account` credential files (`credentials_path:`)
  and the Compute Engine / Cloud Run / GKE metadata server
  (`metadata_server: true`) work too.
- `ExSecrets.fetch/2` and `ExSecrets.fetch!/2`: `{:ok, value}` /
  `{:error, reason}` instead of `nil`, and a raise for required secrets.
  Reasons never contain values or tokens.
- `provider:` accepts a list, tried in order. Only `:not_found` moves on to
  the next provider; a warning is logged when `:system_env` still holds a key
  a remote provider served.
- Google options `secret_name` (template or function), `secret_names`,
  `version`, `location` (regional secrets), `endpoint`, `retries`,
  `retry_backoff_ms`, and access telemetry.
- Optional `fetch/1` provider callback.

### Changed

- Google access tokens are cached in `:persistent_term` and shared by all
  callers, including `config/runtime.exs` before the application starts.
  The provider no longer signs in when the application boots.
- Transport errors, 429 and 5xx are retried; a 401 signs in again once.
- CRC32C payload checks are back, in plain Elixir (no NIF).
- `ExSecrets.set/3` with Google uses the same secret id as reads. Before, it
  replaced `_` with `-`, so a secret written with `set` could not be read
  back with `get`.

### Fixed

- The AWS Secrets Manager provider called `Jason.decode/1`, but Jason is not a
  dependency of this package, so in applications without Jason every AWS read
  raised `UndefinedFunctionError`. It now uses Poison, like the other providers.
- The Google provider crashed on every read that should have used its cached
  token (it read a credentials field the cached state did not hold) and
  restarted, so each read signed in again.
- The Google provider tests never ran (`_text.exs`); they are rewritten.

## 0.4.0

### Changed

- **Widened the HTTPoison requirement to `~> 1.8 or ~> 2.0 or ~> 3.0`.**
  HTTPoison 3.0 is the first release to require hackney 4.x, and hackney 1.x
  carries four open advisories — an SSRF allowlist bypass in
  `hackney_url:normalize/2`, CR/LF injection via query parameters and via an
  unvalidated `domain`, and a missing timeout on the `ssl:connect/2`
  post-handshake upgrade. Pinning `~> 1.8` held every application depending on
  this library on the vulnerable line, whether or not it used a remote provider.

  The range spans all three majors: the surface used here (`HTTPoison.get/3`,
  `post/4`, `%HTTPoison.Response{}`) is unchanged across them, so existing
  consumers need no change and new ones can resolve hackney 4.x.

### Fixed

- `ExSecrets.Providers.DotEnv` raised twice when `.env` was missing
  (`raise(raise(...))`), so the error surfaced was an `ArgumentError` about the
  exception struct rather than the intended `InvalidConfiguration`.
