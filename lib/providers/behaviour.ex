defmodule ExSecrets.Providers.Behaviour do
  @moduledoc """
  Behaviour for providers.
  """

  @doc """
  Resets the provider to default state. Clears cache and resets the provider.
  """
  @callback reset() :: :ok

  @doc """
  Gets a secret from the provider.
  """
  @callback get(String.t()) :: String.t()

  @callback set(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}

  @doc """
  Fetches a secret, telling a missing secret (`{:error, :not_found}`) apart
  from a failure. Optional: for providers without it, `ExSecrets.fetch/2`
  treats a `nil` from `get/1` as `:not_found`.
  """
  @callback fetch(String.t()) :: {:ok, String.t()} | {:error, term()}

  @optional_callbacks fetch: 1
end
