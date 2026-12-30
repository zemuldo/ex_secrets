defmodule ExSecrets.Google.Auth do
  @moduledoc """
  Google access tokens for the Secret Manager provider.

  Three ways to sign in, chosen from the provider configuration in this order:

    1. `workload_identity:` — Workload Identity Federation without a
       credentials file. A subject token (see `ExSecrets.Google.SubjectToken`)
       is exchanged at Google's Security Token Service for a short-lived
       access token. With `service_account:` set, that token is then used to
       impersonate the service account.
    2. `credentials:` / `credentials_path:` — a Google credentials JSON, either
       a service account key (`"type": "service_account"`) or a Workload
       Identity Federation configuration (`"type": "external_account"`, as
       written by `gcloud iam workload-identity-pools create-cred-config`).
       The older `service_account_credentials:` and
       `service_account_credentials_path:` keys are still read.
    3. `metadata_server: true` — the metadata server of Compute Engine, Cloud
       Run, GKE and Cloud Functions.

  Tokens are cached in `:persistent_term` until a minute before they expire,
  so secrets read in `config/runtime.exs`, before the application starts,
  share one token instead of signing in once per secret.
  """

  alias ExSecrets.Google.Http
  alias ExSecrets.Google.SubjectToken

  @scope "https://www.googleapis.com/auth/cloud-platform"
  @sts_url "https://sts.googleapis.com/v1/token"
  @oauth_token_url "https://oauth2.googleapis.com/token"
  @metadata_url "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token"
  @impersonation_url "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/"
  @jwt_token_type "urn:ietf:params:oauth:token-type:jwt"
  @refresh_margin 60

  @type method ::
          {:workload_identity, map()}
          | {:service_account, map()}
          | :metadata_server

  @doc "Returns a valid access token for `config`, from the cache when possible."
  @spec access_token(map()) :: {:ok, String.t()} | {:error, term()}
  def access_token(config) do
    with {:ok, method} <- method(config) do
      key = cache_key(method)

      case cached(key) do
        {:ok, token} -> {:ok, token}
        :stale -> refresh(key, method, config)
      end
    end
  end

  defp cached(key) do
    case :persistent_term.get(key, nil) do
      {token, expires_at} when is_binary(token) and is_integer(expires_at) ->
        if expires_at - now() > @refresh_margin, do: {:ok, token}, else: :stale

      _ ->
        :stale
    end
  end

  @doc "Drops the cached token for `config`, so the next call signs in again."
  @spec invalidate(map()) :: :ok
  def invalidate(config) do
    with {:ok, method} <- method(config), do: :persistent_term.erase(cache_key(method))
    :ok
  end

  @doc "Drops every cached Google token."
  @spec clear_cache() :: :ok
  def clear_cache() do
    for {{__MODULE__, _} = key, _} <- :persistent_term.get(), do: :persistent_term.erase(key)
    :ok
  end

  @doc """
  Returns the sign-in method `config` selects, or `{:error, :not_configured}`.
  Also used to find the project of a service account key.
  """
  @spec method(map()) :: {:ok, method()} | {:error, term()}
  def method(config) do
    cond do
      wi = config[:workload_identity] ->
        workload_identity(wi)

      creds = config[:credentials] || config[:service_account_credentials] ->
        from_credentials(creds)

      path = config[:credentials_path] || config[:service_account_credentials_path] ->
        from_path(path)

      config[:metadata_server] ->
        {:ok, :metadata_server}

      true ->
        {:error, :not_configured}
    end
  end

  # -- configuration -----------------------------------------------------------

  defp workload_identity(wi) when is_list(wi), do: workload_identity(Map.new(wi))

  defp workload_identity(%{audience: audience, subject_token: source} = wi)
       when is_binary(audience) do
    with {:ok, impersonation_url} <- impersonation_url(wi) do
      {:ok,
       {:workload_identity,
        %{
          audience: audience,
          subject_token: source,
          subject_token_type: Map.get(wi, :subject_token_type, @jwt_token_type),
          token_url: Map.get(wi, :token_url, @sts_url),
          impersonation_url: impersonation_url
        }}}
    end
  end

  defp workload_identity(_), do: {:error, {:invalid_configuration, :workload_identity}}

  defp impersonation_url(%{service_account: email}) when is_binary(email) do
    if Regex.match?(~r/\A[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\z/, email),
      do: {:ok, @impersonation_url <> email <> ":generateAccessToken"},
      else: {:error, {:invalid_configuration, :service_account}}
  end

  defp impersonation_url(_), do: {:ok, nil}

  defp from_path(path) do
    with {:ok, content} <- File.read(path),
         {:ok, creds} <- Http.decode_json(content) do
      from_credentials(creds)
    else
      _ -> {:error, {:invalid_configuration, :credentials_path}}
    end
  end

  defp from_credentials(%{"type" => "service_account"} = creds),
    do: {:ok, {:service_account, creds}}

  defp from_credentials(%{"type" => "external_account", "audience" => audience} = creds) do
    with {:ok, source} <- credential_source(creds["credential_source"]) do
      {:ok,
       {:workload_identity,
        %{
          audience: audience,
          subject_token: source,
          subject_token_type: creds["subject_token_type"] || @jwt_token_type,
          token_url: creds["token_url"] || @sts_url,
          impersonation_url: creds["service_account_impersonation_url"]
        }}}
    end
  end

  defp from_credentials(_), do: {:error, {:invalid_configuration, :credentials}}

  defp credential_source(%{"file" => path} = source), do: {:ok, {:file, path, format(source)}}

  defp credential_source(%{"url" => url} = source),
    do: {:ok, {:url, url, source["headers"] || %{}, format(source)}}

  defp credential_source(_), do: {:error, {:invalid_configuration, :credential_source}}

  defp format(%{"format" => %{"type" => "json", "subject_token_field_name" => field}}),
    do: {:json, field}

  defp format(_), do: :text

  # -- sign-in -----------------------------------------------------------------

  defp refresh(key, method, config) do
    case request_token(method, http_opts(config)) do
      {:ok, token, expires_in} ->
        :persistent_term.put(key, {token, now() + expires_in})
        {:ok, token}

      {:error, reason} ->
        {:error, {:token_error, reason}}
    end
  end

  defp request_token({:workload_identity, wi}, opts) do
    with {:ok, subject_token} <- SubjectToken.fetch(wi.subject_token, wi.audience),
         {:ok, token, expires_in} <- exchange(wi, subject_token, opts) do
      case wi.impersonation_url do
        nil -> {:ok, token, expires_in}
        url -> impersonate(url, token, opts)
      end
    end
  end

  defp request_token({:service_account, creds}, opts) do
    with {:ok, assertion} <- service_account_jwt(creds) do
      body =
        URI.encode_query(%{
          grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
          assertion: assertion
        })

      creds["token_uri"]
      |> Kernel.||(@oauth_token_url)
      |> Http.post(body, %{"Content-Type" => "application/x-www-form-urlencoded"}, opts)
      |> oauth_token()
    end
  end

  defp request_token(:metadata_server, opts) do
    @metadata_url
    |> Http.get(%{"Metadata-Flavor" => "Google"}, opts)
    |> oauth_token()
  end

  defp exchange(wi, subject_token, opts) do
    body =
      Poison.encode!(%{
        grantType: "urn:ietf:params:oauth:grant-type:token-exchange",
        audience: wi.audience,
        scope: @scope,
        requestedTokenType: "urn:ietf:params:oauth:token-type:access_token",
        subjectTokenType: wi.subject_token_type,
        subjectToken: subject_token
      })

    wi.token_url
    |> Http.post(body, %{"Content-Type" => "application/json"}, opts)
    |> oauth_token()
  end

  defp impersonate(url, federated_token, opts) do
    body = Poison.encode!(%{scope: [@scope]})

    headers = %{
      "Authorization" => "Bearer " <> federated_token,
      "Content-Type" => "application/json"
    }

    with {:ok, 200, response} <- Http.post(url, body, headers, opts),
         {:ok, %{"accessToken" => token, "expireTime" => expire_time}} <-
           Http.decode_json(response),
         {:ok, expires_at, _} <- DateTime.from_iso8601(expire_time) do
      {:ok, token, DateTime.to_unix(expires_at) - now()}
    else
      {:ok, status, _} when is_integer(status) ->
        {:error, {:impersonation, Http.status_error(status)}}

      {:error, reason} ->
        {:error, {:impersonation, reason}}

      _ ->
        {:error, {:impersonation, :invalid_response}}
    end
  end

  defp oauth_token({:ok, 200, body}) do
    case Http.decode_json(body) do
      {:ok, %{"access_token" => token} = data} when is_binary(token) ->
        {:ok, token, expires_in(data["expires_in"])}

      _ ->
        {:error, :invalid_response}
    end
  end

  defp oauth_token({:ok, status, _}), do: {:error, Http.status_error(status)}
  defp oauth_token({:error, reason}), do: {:error, reason}

  defp expires_in(seconds) when is_integer(seconds), do: seconds

  defp expires_in(seconds) when is_binary(seconds) do
    case Integer.parse(seconds) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp expires_in(_), do: 0

  defp service_account_jwt(%{"private_key" => key, "client_email" => email} = creds) do
    issued_at = now()

    claims = %{
      "iss" => email,
      "sub" => email,
      "aud" => creds["token_uri"] || @oauth_token_url,
      "iat" => issued_at,
      "exp" => issued_at + 3600,
      "scope" => @scope
    }

    try do
      signer = Joken.Signer.create("RS256", %{"pem" => key})

      case Joken.encode_and_sign(claims, signer) do
        {:ok, jwt, _} -> {:ok, jwt}
        _ -> {:error, :invalid_service_account_key}
      end
    rescue
      _ -> {:error, :invalid_service_account_key}
    end
  end

  defp service_account_jwt(_), do: {:error, :invalid_service_account_key}

  # -- helpers -----------------------------------------------------------------

  defp cache_key(method), do: {__MODULE__, :erlang.phash2(method)}

  defp http_opts(config) do
    [
      retries: config[:retries] || 3,
      backoff_ms: config[:retry_backoff_ms] || 250
    ]
  end

  defp now(), do: System.system_time(:second)
end
