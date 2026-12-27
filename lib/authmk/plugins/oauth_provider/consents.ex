defmodule Authmk.Plugins.OAuthProvider.Consents do
  @moduledoc false
  # The clients a user has agreed to, and taking that back: revoking a
  # consent also ends the tokens the client holds for the user.

  import Ecto.Query

  alias Authmk.{Context, Error, Store}
  alias Authmk.Plugins.OAuthProvider.{Clients, Config, Tokens}

  def list(%Context{user: user} = ctx), do: {:ok, %{consents: for_user(ctx, user.id)}, ctx}

  def revoke(%Context{params: params, user: user} = ctx) do
    with :ok <- revoke_for(ctx, user.id, params.client_id), do: {:ok, %{success: true}, ctx}
  end

  @doc "A user's consents, in the context's tenant (with tenants)."
  def for_user(ctx, user_id) do
    query =
      from(c in Store.module(ctx, :oauth_consent),
        where: c.user_id == ^user_id,
        order_by: [desc: c.inserted_at, desc: c.id]
      )

    consents = Store.list(ctx, :oauth_consent, in_tenant(ctx, query))
    clients = clients(ctx, Enum.map(consents, & &1.oauth_client_id))

    for consent <- consents, client = clients[consent.oauth_client_id] do
      %{
        client_id: client.client_id,
        client_name: client.name,
        client_uri: client.uri,
        logo_uri: client.icon,
        scopes: Clients.list(consent.scopes),
        created_at: consent.inserted_at,
        updated_at: consent.updated_at
      }
    end
  end

  @doc "Takes back a user's consent to a client, and ends the client's tokens for them."
  def revoke_for(ctx, user_id, client_id) do
    with %{} = client <- Clients.get(ctx, client_id),
         %{} = consent <-
           Store.get_by(ctx, :oauth_consent, oauth_client_id: client.id, user_id: user_id),
         {:ok, _consent} <- Store.transaction(ctx, fn -> delete(ctx, consent) end) do
      :ok
    else
      nil -> {:error, Error.custom(:consent_not_found, 404, "No such consent")}
      {:error, error} -> {:error, error}
    end
  end

  # Together: a consent gone with its tokens left would keep the client in.
  defp delete(ctx, consent) do
    with {:ok, consent} <- Store.delete(ctx, :oauth_consent, consent),
         :ok <- Tokens.delete_for_user_client(ctx, consent.user_id, consent.oauth_client_id),
         do: {:ok, consent}
  end

  defp clients(_ctx, []), do: %{}

  defp clients(ctx, ids) do
    query = from(c in Store.module(ctx, :oauth_client), where: c.id in ^Enum.uniq(ids))
    ctx |> Store.list(:oauth_client, query) |> Map.new(&{&1.id, &1})
  end

  defp in_tenant(ctx, query) do
    if Config.opts(ctx)[:tenants], do: Clients.where_tenant(query, ctx.tenant), else: query
  end
end
