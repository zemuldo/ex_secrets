# ExSecrets

App config secret manager for different providers.

## Installation

Install by adding `ex_secrets` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:ex_secrets, "~> 0.6"}
  ]
end
```

## How it works

This library loads secrets on demand from APIs or files. For dotenv file, it is loaded at startup and saved in the cache.
Secrets are encrypted when store in the cache with a master key generated at startup. Enables developers to access keys securely.

Key features include:

- FETCH and SET secrets.
- Key fetch throttling.
- Authentications with providers like Azure Keyvault and Google Secrets manager and token renewals.
- Catching of secrets.
- Default key options.
- You can configure multiple secrets and access from different providers.
- RESET and RELOAD secrets without shutting down your application.

## Usage

### Get a secret

Secrets are first fetched using system environment. If found thats the value that is used. For this, no configuration is required.

```elixir
iex(1)> ExSecrets.get("FOO")
nil
iex(2)> System.put_env "FOO", "BAR"
:ok
iex(3)> ExSecrets.get("FOO")
"BAR"
iex(4)>
```

To overide secret fetch from system environment by default, Specify your own default provider.

```elixir
iex(1)> ExSecrets.get("FOO")
nil
iex(2)> Application.put_env(:ex_secrets, :default_provider, :dot_env)
:ok
iex(3)> ExSecrets.get("FOO")
nil
iex(4)> System.put_env "FOO", "BAR"
:ok
iex(5)> ExSecrets.get("FOO")
nil
iex(7)>
```

### Fetch a secret, with errors

`get/2` returns `nil` when anything goes wrong. `fetch/2` tells you why, and
`fetch!/2` raises, which suits secrets an application cannot start without:

```elixir
iex> ExSecrets.fetch("DB_PASSWORD", provider: :google_secret_manager)
{:ok, "..."}
iex> ExSecrets.fetch("NOPE", provider: :google_secret_manager)
{:error, :not_found}
iex> ExSecrets.fetch!("DB_PASSWORD", provider: :google_secret_manager)
"..."
```

Reasons never contain a secret value or a token.

### Several providers in order

Pass a list to try providers in order, for example while moving secrets from
environment variables to a secret manager one at a time:

```elixir
ExSecrets.fetch!("DB_PASSWORD", provider: [:google_secret_manager, :system_env])
```

The next provider is tried only when the secret does not exist
(`:not_found`). Any other failure, such as permission denied or a network
error, is returned at once, so a broken secret manager never silently falls
back to an old environment value. When the secret manager answers and the
environment still holds the same key, a warning says the variable can be removed.

### Set Secret

You can set a new secret version using:

```elixir
iex(20)> ExSecrets.set("TEST", "test", provider: :azure_key_vault)
:ok
```

### Reset and Reload

To reset the secrets and reload, this will clear the cached values and reload doenv. For other providers, values will be fetched on demand.

```elixir
iex(20)> ExSecrets.reset()
:ok
```

## Supported Providers

You can configure:

- Dot env file
- Azure Keyvault
- Azure Managed Identity
- Google Secret Manager
- AWS Secret Manager

## Provider Config

Azure KeyVault configuration:

```elixir
  config :ex_secrets, :providers, %{
    azure_key_vault: %{
      tenant_id: "tenant-id",
      client_id: "client-id",
      client_secret: "client-secret",
      key_vault_name: "key-vault-name"
    }
  }
```

Using certificate. You can use `client_certificate_path` or `client_certificate_string`. See Azure keyvault provider section for more details

```elixir
  config :ex_secrets, :providers, %{
    azure_key_vault: %{
      tenant_id: "tenant-id",
      client_id: "client-id",
      client_certificate_path: "/path-to/mycert.key",
      client_certificate_string: "base 64 encoded string of the cert",
      client_certificate_x5t: "x5t of the cert",
      key_vault_name: "key-vault-name"
    }
  }
```

  Azure Managed Identity Configuration:

  ```elixir
  config :ex_secrets, :providers, %{
    azure_managed_identity: %{
      key_vault_name: "key-vault-name"
    }
  }
  ```

### Google Secret Manager

Four ways to sign in. The first three need no long-lived key.

**Workload Identity Federation on Fly.io.** The machine asks the Fly API
(the `/.fly/api` socket) for a short-lived OIDC token, and Google's Security
Token Service exchanges it for an access token:

```elixir
config :ex_secrets, :providers, %{
  google_secret_manager: %{
    project_id: "my-project",
    workload_identity: %{
      audience:
        "//iam.googleapis.com/projects/123456789/locations/global/workloadIdentityPools/my-pool/providers/my-provider",
      subject_token: :fly
    }
  }
}
```

Create a workload identity pool with an OIDC provider whose issuer is
`https://oidc.fly.io/<your-org>`, then grant `roles/secretmanager.secretAccessor`
on each secret to the principal for the app, for example
`principalSet://iam.googleapis.com/projects/123456789/locations/global/workloadIdentityPools/my-pool/attribute.app_id/<fly app id>`
with an attribute mapping `attribute.app_id=assertion.app_id`.

Other token sources for `subject_token`: `{:file, path}`, `{:env, "NAME"}`,
`{:url, url, headers}` (each with an optional `{:json, "field"}` format) or a
zero-arity function. Add `service_account: "reader@my-project.iam.gserviceaccount.com"`
to impersonate a service account instead of granting the federated principal directly.

**A credentials file**, either a Workload Identity Federation configuration
(`gcloud iam workload-identity-pools create-cred-config`, `"type": "external_account"`)
or a service account key:

```elixir
google_secret_manager: %{project_id: "my-project", credentials_path: "/etc/gcp/creds.json"}
```

**The metadata server** on Compute Engine, Cloud Run, GKE or Cloud Functions:

```elixir
google_secret_manager: %{project_id: "my-project", metadata_server: true}
```

**Naming and other options:**

```elixir
google_secret_manager: %{
  project_id: "my-project",
  metadata_server: true,
  # ExSecrets.get("DB_PASSWORD") reads the secret "my-app--DB_PASSWORD"
  secret_name: "my-app--{name}",
  # single keys mapped elsewhere; wins over secret_name
  secret_names: %{"SHARED_KEY" => "shared--SHARED_KEY"},
  version: "latest",          # or a version number or alias
  location: "europe-west1",   # regional secrets (optional)
  retries: 3,                 # transport errors, 429 and 5xx
  retry_backoff_ms: 250
}
```

Secret ids must match `[A-Za-z0-9_-]{1,255}`. The payload's CRC32C is checked
on every read, and each read emits `[:ex_secrets, :google_secret_manager, :access]`
telemetry (secret id and result, never the value). Access tokens are cached
until a minute before they expire, also for secrets read in `config/runtime.exs`
before the application starts.

A service account key with `service_account_credentials` or
`service_account_credentials_path` still works; `project_id` then defaults to the key's project:

```elixir
  config :ex_secrets, :providers, %{
    google_secret_manager: %{
      service_account_credentials: %{
        "type" => "service_account",
        "project_id" => "project-id",
        "private_key_id" => "key-id",
        "private_key" => "-----BEGIN PRIVATE KEY-----...-----END PRIVATE KEY-----\n",
        "client_email" => "secretaccess@project-id.iam.gserviceaccount.com",
        "client_id" => "client-id",
        "auth_uri" => "https://accounts.google.com/o/oauth2/auth",
        "token_uri" => "https://oauth2.googleapis.com/token",
        "auth_provider_x509_cert_url" => "https://www.googleapis.com/oauth2/v1/certs",
        "client_x509_cert_url" => "https://www.googleapis.com/robot/v1/metadata/x509/secretaccess%40project-id.iam.gserviceaccount.com",
        "universe_domain" => "googleapis.com"
        },
        service_account_credentials_path: "/path-to/cred.json"
    }
  }
```

AWS Secret Manager:

Using secret access key. Using instance role is coming soon.

  ```elixir
  config :ex_secrets, :providers, %{
        aws_secrets_manager: %{
          access_key_id: "taccess_key_id",
          secret_access_key: "secret_access_key"
        }
  }
  ```

  Dotenv file:

  ```elixir
  config :ex_secrets, :providers, %{
    dot_env: %{path: "/path/.env"}
  }
  ```
