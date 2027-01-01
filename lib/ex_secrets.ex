defmodule ExSecrets do
  @moduledoc """
  This module functions to access secrets in an Elixir application.
  """

  alias ExSecrets.Cache
  alias ExSecrets.Utils.Resolver
  alias ExSecrets.Utils.SecretFetchLimiter

  require Logger

  @doc """
  Get secret value.
  You can pass two options:
    - provider: Name of the provider to use. Default is :system_env
    - default_value: Default value to return if secret is not found. Default is nil

  ## Examples

      iex> ExSecrets.get("FOO")
      nil
      iex> Application.put_env(:ex_secrets, :default_provider, :dot_env)
      :ok
      iex> ExSecrets.get("FOO")
      nil
      iex> System.put_env "FOO", "BAR"
      :ok
      iex> ExSecrets.get("FOO")
      "BAR"
      iex> System.delete_env "FOO"
      :ok
      iex> ExSecrets.get("FOO")
      "BAR"
      iex> ExSecrets.reset()
      :ok
      iex> ExSecrets.get("FOO")
      nil
      iex> Application.delete_env(:ex_secrets, :default_provider)
      :ok
      iex> Application.put_env(:ex_secrets, :providers, %{dot_env: %{path: "test/support/fixtures/dot_env_test.env"}})
      :ok
      iex> ExSecrets.get("ERL", provider: :dot_env)
      nil
      iex> ExSecrets.get("ERL", provider: :dot_env, default_value: "ANG")
      "ANG"
      iex> Application.delete_env(:ex_secrets, :providers)
      :ok
      iex> Application.put_env(:ex_secrets, :providers, %{dot_env: %{path: "test/support/fixtures/dot_env_test.env"}})
      :ok
      iex> ExSecrets.get("DEVS", provider: :dot_env)
      "ROCKS"
      iex> Application.delete_env(:ex_secrets, :providers)
      :ok
  """
  @spec get(String.t(), provider: atom(), default_value: any()) :: String.t() | nil
  def get(key, opts \\ [])

  def get(key, []) do
    with provider when is_atom(provider) <- get_any_provider(),
         value when not is_nil(value) <- get(key, provider: provider) do
      value
    else
      _ -> get_default(key)
    end
  end

  def get(key, provider: providers, default_value: default_value) when is_list(providers) do
    case fetch(key, provider: providers) do
      {:ok, value} -> value
      {:error, _} -> default_value
    end
  end

  def get(key, provider: providers) when is_list(providers) do
    case fetch(key, provider: providers) do
      {:ok, value} -> value
      {:error, _} -> nil
    end
  end

  def get(key, provider: provider, default_value: default_value) do
    with value when is_nil(value) <- Cache.get(key),
         fetch <- SecretFetchLimiter.allow(key, ExSecrets, :get_using_provider, [key, provider]),
         value when not is_nil(value) <- Cache.pass_by(key, fetch) do
      value
    else
      nil -> default_value
      value -> value
    end
  end

  def get(key, provider: provider) do
    with value when is_nil(value) <- Cache.get(key),
         fetch <- SecretFetchLimiter.allow(key, ExSecrets, :get_using_provider, [key, provider]),
         value when not is_nil(value) <- Cache.pass_by(key, fetch) do
      value
    else
      nil -> get_default(key)
      value -> value
    end
  end

  def get(key, default_value: default_value) do
    with value when is_nil(value) <- Cache.get(key),
         provider <- get_any_provider(),
         fetch <- SecretFetchLimiter.allow(key, ExSecrets, :get_using_provider, [key, provider]),
         value when not is_nil(value) <- Cache.pass_by(key, fetch) do
      value
    else
      nil -> default_value
      value -> value
    end
  end

  def get(key, provider) do
    m = "ExSecrets.get(key, provider) is deprecated. Use ExSecrets.get/2 with options."

    IO.puts("#{IO.ANSI.yellow()}ExSecrets Warning ==> #{NaiveDateTime.utc_now()} ==> #{m}")

    get(key, provider: provider)
  end

  @doc """
  Get secret value with provider name and default value
  """
  @deprecated "Use get/2 instead."
  def get(key, provider, default) do
    case get(key, provider: provider) do
      nil -> default
      value -> value
    end
  end

  @doc """
  Set secret value.

  Supported for providers:

  - :system_env
  - :dot_env
  - :azure_key_vault
  - :azure_managed_identity
  - :google_secret_manager

  Calling this function requires the provider to be configured with credentials that allow create secrets like Secret Admionistrator in Azure Key Vault.

  ## Examples

      iex> File.touch(".env.dev")
      :ok
      iex> Application.put_env(:ex_secrets, :providers, %{dot_env: %{path: ".env.dev"}})
      :ok
      iex> ExSecrets.set("TEST", "test", provider: :dot_env)
      :ok
      iex> Application.delete_env(:ex_secrets, :providers)
      :ok
      iex> File.rm(".env.dev")
  """

  @spec set(String.t(), String.t(), Keyword.t()) :: :ok | :error
  def set(key, value, opts \\ [])

  def set(key, value, opts) do
    with provider <- Keyword.get(opts, :provider),
         provider when is_atom(provider) <- Resolver.call(provider),
         :ok <- Kernel.apply(provider, :set, [key, value]) do
      Cache.save(key, value)
      :ok
    else
      _ ->
        :error
    end
  end

  @doc """
  Internal function for fetching secret with provide for catching and rate limiting.
  Do not rely on this function.
  """
  def get_using_provider(key, provider) do
    with provider when is_atom(provider) <- Resolver.call(provider),
         value <- Kernel.apply(provider, :get, [key]) do
      value
    else
      _ -> get_default(key)
    end
  end

  defp get_default(key) do
    with value when is_nil(value) <- Cache.get(key),
         provider when provider not in [:system_env] <- get_default_prider(),
         fetch <- SecretFetchLimiter.allow(key, ExSecrets, :get_using_provider, [key, provider]) do
      Cache.pass_by(key, fetch)
    else
      provider when is_atom(provider) -> get_using_provider(key, provider)
      value -> value
    end
  end

  defp get_default_prider() do
    Application.get_env(:ex_secrets, :default_provider, :system_env)
  end

  defp get_any_provider() do
    with providers when is_map(providers) <-
           Application.get_env(:ex_secrets, :providers, %{}),
         provider <- Map.keys(providers) |> Kernel.++([:system_env]) |> Enum.at(0) do
      provider
    else
      _ -> nil
    end
  end

  @doc """
  Fetches a secret, returning `{:ok, value}` or `{:error, reason}`.

  Unlike `get/2`, a failure is not turned into `nil`: a secret that does not
  exist is `{:error, :not_found}`, and a provider failure (permission denied,
  network, bad configuration) comes back as its own reason. Reasons never
  contain secret values.

  Options:

    * `:provider` — a provider name, or a list tried in order. The next
      provider is tried only when the secret is `:not_found`; any other error
      is returned at once, so a broken remote provider never silently falls
      back to a stale local value. When a remote provider answers and
      `:system_env` later in the list also has the key, a warning is logged so
      the leftover environment variable can be removed. Defaults to the first
      configured provider.
    * `:version` — a version number or an alias (for example `"previous"`) to
      read instead of the provider's configured version. Each version is cached
      on its own, so reading `"previous"` never replaces the cached current
      value. Only providers that keep versions (Google Secret Manager) take it;
      the others are skipped as if they did not have the secret. With Google, a
      disabled version is `{:error, :disabled}` and a missing alias
      `{:error, :not_found}`.

  A verifier that must accept the old value of a key while a rotation is under
  way reads both:

      current = ExSecrets.fetch!("API_TOKEN", provider: :google_secret_manager)

      previous =
        case ExSecrets.fetch("API_TOKEN", provider: :google_secret_manager, version: "previous") do
          {:ok, value} -> value
          {:error, _} -> nil
        end

  ## Examples

      iex> System.put_env("EX_SECRETS_FETCH_DOC", "value")
      :ok
      iex> ExSecrets.fetch("EX_SECRETS_FETCH_DOC", provider: :system_env)
      {:ok, "value"}
      iex> ExSecrets.fetch("EX_SECRETS_FETCH_DOC_MISSING", provider: :system_env)
      {:error, :not_found}
      iex> System.delete_env("EX_SECRETS_FETCH_DOC")
      :ok
  """
  @spec fetch(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def fetch(key, opts \\ []) do
    providers =
      opts
      |> Keyword.get(:provider, get_any_provider())
      |> List.wrap()

    with {:ok, version} <- version_option(opts) do
      case Cache.get(cache_key(key, version)) do
        nil -> fetch_in_order(key, version, providers, :not_found)
        value -> {:ok, value}
      end
    end
  end

  defp version_option(opts) do
    case Keyword.get(opts, :version) do
      nil -> {:ok, nil}
      version when is_integer(version) and version > 0 -> {:ok, Integer.to_string(version)}
      version when is_binary(version) and version != "" -> {:ok, version}
      _ -> {:error, {:invalid_option, :version}}
    end
  end

  # "@" cannot appear in a secret name, so a versioned entry never collides with
  # a key of its own.
  defp cache_key(key, nil), do: key
  defp cache_key(key, version), do: "#{key}@#{version}"

  @doc """
  Like `fetch/2`, but returns the value or raises
  `ExSecrets.Exceptions.SecretNotAvailable`. Use it for secrets the
  application cannot run without, so a release fails at boot instead of
  starting with a missing credential.
  """
  @spec fetch!(String.t(), keyword()) :: String.t()
  def fetch!(key, opts \\ []) do
    case fetch(key, opts) do
      {:ok, value} -> value
      {:error, reason} -> raise ExSecrets.Exceptions.SecretNotAvailable, key: key, reason: reason
    end
  end

  defp fetch_in_order(_key, _version, [], last_reason), do: {:error, last_reason}

  defp fetch_in_order(key, version, [provider | rest], _last_reason) do
    entry = cache_key(key, version)

    case SecretFetchLimiter.allow(entry, ExSecrets, :fetch_using_provider, [
           key,
           provider,
           version
         ]) do
      {:ok, value} ->
        if is_nil(version), do: warn_if_shadowed(key, provider, rest)
        {:ok, Cache.pass_by(entry, value)}

      {:error, :not_found} ->
        fetch_in_order(key, version, rest, :not_found)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Internal function for fetching a secret with one provider, for caching and
  rate limiting. Do not rely on this function.
  """
  def fetch_using_provider(key, provider, version \\ nil) do
    with module when is_atom(module) <- Resolver.call(provider),
         {:module, module} <- Code.ensure_loaded(module) do
      cond do
        not is_nil(version) and function_exported?(module, :fetch, 2) ->
          module.fetch(key, version: version)

        # A provider without versions does not have this one.
        not is_nil(version) ->
          {:error, :not_found}

        function_exported?(module, :fetch, 1) ->
          module.fetch(key)

        true ->
          get_as_fetch(module, key)
      end
    else
      _ -> {:error, {:unknown_provider, provider}}
    end
  end

  defp get_as_fetch(module, key) do
    case module.get(key) do
      nil -> {:error, :not_found}
      value -> {:ok, value}
    end
  end

  defp warn_if_shadowed(key, provider, rest) do
    if provider != :system_env and :system_env in rest and System.get_env(key) != nil do
      Logger.warning(
        "ExSecrets: #{inspect(key)} came from #{inspect(provider)} but is also set in the " <>
          "environment; the environment value is ignored and can be removed"
      )
    end

    :ok
  end

  @doc """
  Resets cache and reloads all providers.
  """
  def reset() do
    GenServer.call(:ex_secrets_cache_store, :clear)
    ExSecrets.Application.get_providers() |> Enum.each(&Kernel.apply(&1, :reset, []))
    :ok
  end
end
