defmodule Authmk.Plugins.JWT.KeyStore do
  @moduledoc """
  Where the JWT plugin keeps its signing keys. The default is
  `Authmk.Plugins.JWT.DatabaseKeyStore` (the `jwks` table). Implement this
  behaviour to keep them elsewhere, and pass the module as `key_store`.

  Keys are maps with `:id` (the `kid`), `:public_key` (a JWK as JSON),
  `:private_key` (JSON, or encrypted JSON), `:algorithm` and `:inserted_at`.

  With the plugin's `tenants: true`, keys belong to a tenant: `list/1` returns
  only the keys of the context's `tenant` (`nil` is a tenant of its own:
  requests without one), and `insert/2` gets it as `:tenant` in `attrs`.
  """

  alias Authmk.Context

  @doc "Every key, newest first."
  @callback list(Context.t()) :: [map()]

  @doc "Stores a new key: `attrs` has everything but `:id` and `:inserted_at`."
  @callback insert(Context.t(), attrs :: map()) :: {:ok, map()} | {:error, term()}

  @doc """
  Changes a key of the context's tenant: `attrs` is `%{state: state}`
  (the JWT plugin's `key_states`). Keys then carry `:state`.
  """
  @callback update(Context.t(), id :: String.t(), attrs :: map()) ::
              {:ok, map()} | {:error, term()}

  @optional_callbacks update: 3
end

defmodule Authmk.Plugins.JWT.DatabaseKeyStore do
  @moduledoc "Keys in the `jwks` table. See `Authmk.Plugins.JWT.KeyStore`."

  @behaviour Authmk.Plugins.JWT.KeyStore

  import Ecto.Query

  alias Authmk.{Context, Store}

  @impl true
  def list(ctx), do: ctx |> Store.all(:jwks, scope(ctx), limit: 100) |> Enum.map(&to_map/1)

  # With tenants (the table then has a tenant column), only the context's
  # tenant's keys.
  defp scope(%Context{tenant: tenant} = ctx) do
    cond do
      :tenant not in Store.module(ctx, :jwks).__schema__(:fields) -> []
      is_nil(tenant) -> dynamic([key], is_nil(key.tenant))
      true -> dynamic([key], key.tenant == ^tenant)
    end
  end

  @impl true
  def insert(ctx, attrs) do
    with {:ok, record} <- Store.insert(ctx, :jwks, attrs), do: {:ok, to_map(record)}
  end

  @impl true
  def update(ctx, id, attrs) do
    case ctx
         |> Store.all(:jwks, scope(ctx), limit: 100)
         |> Enum.find(&(to_string(&1.id) == id)) do
      nil ->
        {:error, :not_found}

      record ->
        with {:ok, record} <- Store.update(ctx, :jwks, record, attrs), do: {:ok, to_map(record)}
    end
  end

  defp to_map(record) do
    %{
      id: to_string(record.id),
      public_key: record.public_key,
      private_key: record.private_key,
      algorithm: record.algorithm,
      state: Map.get(record, :state),
      inserted_at: record.inserted_at
    }
  end
end
