defmodule Authmk.Credentials do
  @moduledoc """
  Password credentials. A user's password hash lives on their account row
  with `provider_id: "credential"`.
  """

  alias Authmk.{Background, Context, Error, PasswordPolicy, Sessions, Store}

  @provider_id "credential"

  @doc "The provider id of password accounts."
  @spec provider_id() :: String.t()
  def provider_id, do: @provider_id

  @doc "The user's password account, or `nil`."
  @spec account(Context.t(), term()) :: struct() | nil
  def account(ctx, user_id),
    do: Store.get_by(ctx, :account, user_id: user_id, provider_id: @provider_id)

  @doc """
  Checks `password` against the user's password. Spends the same time when
  the user has no password, so timing reveals nothing.
  """
  @spec check_password(Context.t(), struct() | nil, String.t()) :: :ok | {:error, Error.t()}
  def check_password(%Context{config: config} = ctx, user, password) do
    case user && account(ctx, user.id) do
      %{password: hash} = account when is_binary(hash) ->
        check_hash(ctx, account, password, hash)

      _no_password ->
        config.password_hasher.no_user_verify()
        {:error, Error.new(:invalid_password)}
    end
  end

  defp check_hash(%Context{config: config} = ctx, account, password, hash) do
    case Enum.find(config.legacy_password_hashers || [], & &1.handles?(hash)) do
      nil -> verify(config.password_hasher, password, hash)
      legacy -> with :ok <- verify(legacy, password, hash), do: rehash(ctx, account, password)
    end
  end

  defp verify(hasher, password, hash) do
    if hasher.verify(password, hash), do: :ok, else: {:error, Error.new(:invalid_password)}
  end

  # An imported hash is replaced once the password is known to be right. A
  # password the policy can't hash (too long for bcrypt) keeps its old one.
  defp rehash(%Context{config: config} = ctx, account, password) do
    with :ok <- PasswordPolicy.check_hashable(config, password),
         {:ok, _account} <-
           Store.update(ctx, :account, account, %{password: config.password_hasher.hash(password)}) do
      :ok
    else
      _not_rehashed -> :ok
    end
  end

  @doc "Sets the user's password, creating their password account when needed."
  @spec set_password(Context.t(), struct(), String.t()) :: {:ok, struct()} | {:error, Error.t()}
  def set_password(%Context{config: config} = ctx, user, password) do
    with :ok <- PasswordPolicy.check_hashable(config, password) do
      hash = config.password_hasher.hash(password)

      case account(ctx, user.id) do
        nil ->
          attrs = %{user_id: user.id, account_id: to_string(user.id), provider_id: @provider_id}
          Store.insert(ctx, :account, Map.put(attrs, :password, hash))

        account ->
          Store.update(ctx, :account, account, %{password: hash})
      end
    end
  end

  @doc """
  What follows a password reset, by link or by code: the user's sessions end
  when `revoke?` (see `Authmk.Plugins.EmailPassword.revoke_sessions_on_reset?/1`),
  then `on_password_reset` runs. Whoever knew the old password may still be
  signed in.
  """
  @spec password_reset(Context.t(), struct(), boolean()) :: :ok
  def password_reset(ctx, user, revoke?) do
    if revoke?, do: :ok = Sessions.revoke_all(ctx, user.id)
    Background.callback(ctx, :on_password_reset, %{user: user})
    :ok
  end
end
