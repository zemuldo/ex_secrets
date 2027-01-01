defmodule ExSecrets.Providers.GoogleSecretManager do
  @moduledoc """
  Reads (and writes) secrets in Google Secret Manager over its REST API.

  ## Signing in

  Pick one; see `ExSecrets.Google.Auth` for details.

  Workload Identity Federation from a Fly.io machine, with no key file at all:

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

  `subject_token` can also be `{:file, path}`, `{:env, name}`, `{:url, url, headers}`
  or a function (see `ExSecrets.Google.SubjectToken`). Add
  `service_account: "reader@my-project.iam.gserviceaccount.com"` to impersonate
  a service account instead of granting the federated identity directly.

  A credentials file, either a service account key or a Workload Identity
  Federation configuration from `gcloud iam workload-identity-pools create-cred-config`:

      google_secret_manager: %{project_id: "my-project", credentials_path: "/etc/gcp/creds.json"}

  The metadata server on Compute Engine, Cloud Run or GKE:

      google_secret_manager: %{project_id: "my-project", metadata_server: true}

  The older `service_account_credentials:` and `service_account_credentials_path:`
  keys still work; with a service account key, `project_id` defaults to the key's project.

  ## Naming

  By default `ExSecrets.get("DB_PASSWORD")` reads the secret `DB_PASSWORD`.

    * `secret_name: "my-app--{name}"` maps every key through a template.
    * `secret_names: %{"SECRET_KEY_BASE" => "shared--SECRET_KEY_BASE"}` maps
      single keys and wins over the template.
    * `version: "latest"` (default), a version number or an alias. One read can
      ask for another version: `ExSecrets.fetch(key, version: "previous")`.
    * `location: "europe-west1"` uses regional secrets and the regional endpoint.

  Secret ids must match `[A-Za-z0-9_-]{1,255}`; anything else is refused before
  a request is made.

  ## Behaviour

    * `fetch/1` returns `{:ok, value}` or `{:error, reason}` where reason is
      `:not_found`, `:permission_denied`, `:unauthenticated`,
      `{:http_error, status}`, `{:transport_error, reason}`,
      `{:token_error, reason}`, `:disabled` (the version is disabled or
      destroyed), `:checksum_mismatch`, `:invalid_response`,
      `:invalid_secret_name` or `:not_configured`. Reasons never contain a
      secret value or a token. `get/1` returns the value or `nil`.
    * Transport errors, 429 and 5xx are retried (`retries: 3`,
      `retry_backoff_ms: 250`); 401 drops the cached token and retries once;
      403 and 404 are returned at once.
    * Every payload's CRC32C is checked when Google sends one.
    * Each read emits `[:ex_secrets, :google_secret_manager, :access]`
      telemetry with `%{duration: native_time}` and
      `%{secret: id, result: :ok | {:error, reason}}`.
  """

  use ExSecrets.Providers.Base

  require Logger

  alias ExSecrets.Google.Auth
  alias ExSecrets.Google.Http
  alias ExSecrets.Utils.Config
  alias ExSecrets.Utils.Crc32c

  @process_name :ex_secrets_google_secret_manager
  @global_endpoint "https://secretmanager.googleapis.com"
  @secret_id ~r/\A[A-Za-z0-9_-]{1,255}\z/
  @version ~r/\A[A-Za-z0-9_-]{1,63}\z/
  @project ~r/\A[a-z0-9][a-z0-9-]{0,62}\z/
  @location ~r/\A[a-z0-9-]{1,63}\z/

  @impl GenServer
  def init(_), do: {:ok, %{}}

  def process_name(), do: @process_name

  @impl ExSecrets.Providers.Behaviour
  def reset() do
    Auth.clear_cache()
  end

  @impl ExSecrets.Providers.Behaviour
  def get(name) do
    case fetch(name) do
      {:ok, value} -> value
      {:error, _} -> nil
    end
  end

  @impl ExSecrets.Providers.Behaviour
  def fetch(name), do: fetch(name, [])

  @doc """
  Like `fetch/1`, with options:

    * `version:` a version number or an alias (`"previous"`) to read instead of
      the configured `version` (`"latest"` by default). A disabled or destroyed
      version is `{:error, :disabled}`; a version or alias that does not exist is
      `{:error, :not_found}`.
  """
  @impl ExSecrets.Providers.Behaviour
  def fetch(name, opts) when is_list(opts) do
    config = config()
    started = System.monotonic_time()
    version = version(opts, config)

    result =
      with {:ok, secret} <- secret_id(name, config),
           {:ok, base} <- secret_base(config),
           {:ok, version} <- version do
        access("#{base}/secrets/#{secret}/versions/#{version}:access", config)
      end

    report(name, version, config, result, started)
    result
  end

  defp version(opts, config) do
    {value, field} =
      case Keyword.fetch(opts, :version) do
        {:ok, value} -> {value, :version_option}
        :error -> {Map.get(config, :version, "latest"), :version}
      end

    value = if is_integer(value) and value > 0, do: Integer.to_string(value), else: value

    if is_binary(value) and Regex.match?(@version, value),
      do: {:ok, value},
      else: {:error, {:invalid_configuration, field}}
  end

  @impl ExSecrets.Providers.Behaviour
  def set(name, value) do
    config = config()

    with {:ok, secret} <- secret_id(name, config),
         {:ok, base} <- secret_base(config),
         :ok <- create_secret(base, secret, config),
         :ok <- add_version(base, secret, value, config) do
      :ok
    else
      _ -> :error
    end
  end

  # -- reading -----------------------------------------------------------------

  defp access(url, config, retried_auth \\ false) do
    with {:ok, token} <- Auth.access_token(config) do
      case Http.get(url, auth(token), http_opts(config)) do
        {:ok, 200, body} ->
          decode_payload(body)

        {:ok, 401, _} when not retried_auth ->
          Auth.invalidate(config)
          access(url, config, true)

        {:ok, status, body} ->
          {:error, access_error(status, body)}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # A disabled or destroyed version: 400 with status FAILED_PRECONDITION.
  defp access_error(400, body) do
    case Http.decode_json(body) do
      {:ok, %{"error" => %{"status" => "FAILED_PRECONDITION"}}} -> :disabled
      _ -> Http.status_error(400)
    end
  end

  defp access_error(status, _body), do: Http.status_error(status)

  defp decode_payload(body) do
    with {:ok, %{"payload" => %{"data" => data} = payload}} <- Http.decode_json(body),
         {:ok, value} <- Base.decode64(data),
         :ok <- verify_checksum(value, payload["dataCrc32c"]) do
      {:ok, value}
    else
      {:error, :checksum_mismatch} -> {:error, :checksum_mismatch}
      _ -> {:error, :invalid_response}
    end
  end

  defp verify_checksum(_value, nil), do: :ok

  defp verify_checksum(value, expected) do
    parsed =
      cond do
        is_integer(expected) -> {expected, ""}
        is_binary(expected) -> Integer.parse(expected)
        true -> :error
      end

    case parsed do
      {crc, ""} -> if Crc32c.checksum(value) == crc, do: :ok, else: {:error, :checksum_mismatch}
      _ -> {:error, :checksum_mismatch}
    end
  end

  # -- writing -----------------------------------------------------------------

  defp create_secret(base, secret, config) do
    body = if Map.get(config, :location), do: %{}, else: %{replication: %{automatic: %{}}}

    with {:ok, token} <- Auth.access_token(config) do
      case Http.post(
             "#{base}/secrets?secretId=#{secret}",
             Poison.encode!(body),
             json_auth(token),
             http_opts(config)
           ) do
        {:ok, status, _} when status in [200, 409] -> :ok
        {:ok, status, _} -> {:error, Http.status_error(status)}
        error -> error
      end
    end
  end

  defp add_version(base, secret, value, config) do
    with {:ok, token} <- Auth.access_token(config) do
      body =
        Poison.encode!(%{
          payload: %{
            data: Base.encode64(value),
            dataCrc32c: Integer.to_string(Crc32c.checksum(value))
          }
        })

      case Http.post(
             "#{base}/secrets/#{secret}:addVersion",
             body,
             json_auth(token),
             http_opts(config)
           ) do
        {:ok, 200, _} -> :ok
        {:ok, status, _} -> {:error, Http.status_error(status)}
        error -> error
      end
    end
  end

  # -- configuration -------------------------------------------------------------

  defp config() do
    case Config.provider_env(:google_secret_manager) do
      config when is_map(config) -> config
      config when is_list(config) -> Map.new(config)
      _ -> %{}
    end
  end

  @doc false
  def secret_id(name, config) do
    id =
      case config |> Map.get(:secret_names, %{}) |> Map.get(name) do
        nil -> apply_template(Map.get(config, :secret_name, "{name}"), name)
        mapped -> mapped
      end

    if is_binary(id) and Regex.match?(@secret_id, id),
      do: {:ok, id},
      else: {:error, :invalid_secret_name}
  end

  defp apply_template(template, name) when is_binary(template) and is_binary(name),
    do: String.replace(template, "{name}", name)

  defp apply_template(fun, name) when is_function(fun, 1), do: fun.(name)
  defp apply_template(_, _), do: nil

  defp secret_base(config) do
    with {:ok, project} <- project_id(config),
         {:ok, location} <- location(config) do
      case location do
        nil ->
          {:ok, "#{endpoint(config, @global_endpoint)}/v1/projects/#{project}"}

        location ->
          regional = "https://secretmanager.#{location}.rep.googleapis.com"
          {:ok, "#{endpoint(config, regional)}/v1/projects/#{project}/locations/#{location}"}
      end
    end
  end

  defp location(config) do
    case Map.get(config, :location) do
      nil -> {:ok, nil}
      location when is_binary(location) -> valid(location, @location, :location)
      _ -> {:error, {:invalid_configuration, :location}}
    end
  end

  defp valid(value, pattern, field) do
    if Regex.match?(pattern, value),
      do: {:ok, value},
      else: {:error, {:invalid_configuration, field}}
  end

  defp endpoint(config, default),
    do: config |> Map.get(:endpoint, default) |> String.trim_trailing("/")

  defp project_id(config) do
    project =
      case Map.get(config, :project_id) do
        nil ->
          case Auth.method(config) do
            {:ok, {:service_account, creds}} -> creds["project_id"]
            _ -> nil
          end

        project ->
          project
      end

    cond do
      is_nil(project) -> {:error, :not_configured}
      is_binary(project) and Regex.match?(@project, project) -> {:ok, project}
      true -> {:error, {:invalid_configuration, :project_id}}
    end
  end

  defp auth(token), do: %{"Authorization" => "Bearer " <> token}
  defp json_auth(token), do: token |> auth() |> Map.put("Content-Type", "application/json")

  defp http_opts(config) do
    [retries: Map.get(config, :retries, 3), backoff_ms: Map.get(config, :retry_backoff_ms, 250)]
  end

  defp report(name, version, config, result, started) do
    secret =
      case secret_id(name, config) do
        {:ok, id} -> id
        _ -> nil
      end

    version = with {:ok, version} <- version, do: version, else: (_ -> nil)

    outcome =
      case result do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end

    :telemetry.execute(
      [:ex_secrets, :google_secret_manager, :access],
      %{duration: System.monotonic_time() - started},
      %{secret: secret, version: version, result: outcome}
    )

    case outcome do
      # Expected states, not faults: a missing secret or alias, and a version
      # switched off at the end of a rotation.
      {:error, reason} when reason in [:not_found, :disabled] ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "ExSecrets: Google Secret Manager could not read #{inspect(secret || name)}" <>
            "#{version_note(version)}: #{inspect(reason)}"
        )

      :ok ->
        :ok
    end
  end

  defp version_note(version) when version in [nil, "latest"], do: ""
  defp version_note(version), do: " (version #{version})"
end
