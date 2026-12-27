defmodule Authmk.Import do
  @moduledoc """
  Creating users from server code, and bringing them over from another
  system: with their ids, password hashes and authenticator apps, so they
  sign in as before.

      {:ok, user} =
        Authmk.Import.user(MyApp.Auth, %{
          id: "8a3c...",
          email: "ada@example.com",
          name: "Ada",
          password_hash: "$pbkdf2-sha256$27500$...$..."
        })

      {:ok, _backup_codes} = Authmk.Import.totp(MyApp.Auth, user, "JBSWY3DPEHPK3PXP")

  Password hashes must be ones your `password_hasher` or one of your
  `legacy_password_hashers` handles (see `Authmk.Password.PBKDF2`). Legacy
  hashes are replaced with `password_hasher` hashes at each user's next
  sign-in.

  Records are written through authmk, so database hooks run (audit log,
  organization hooks, ...); no emails are sent.
  """

  alias Authmk.{Context, Credentials, Email, Error, PasswordPolicy, Store}
  alias Authmk.Plugins.TwoFactor
  alias Authmk.Plugins.TwoFactor.{BackupCodes, TOTP}

  @doc """
  Creates a user. `attrs`: `:email` (required), `:name` (defaults to the
  email's local part), `:email_verified` (default `false`), any other user
  field (like `:image` or `:role`), and:

    * `:id` - the user's id, kept from the other system. It must suit your
      primary key type. Without it, a new one.
    * `:password` - a password to hash with `password_hasher`, checked
      against its length limits; or
    * `:password_hash` - a hash to keep as it is.

  Returns `{:ok, user}`, or `{:error, %Authmk.Error{}}`: `invalid_email`,
  `user_already_exists` (email or `:id` taken),
  `password_too_short`/`password_too_long`, or `invalid_password_hash` for
  a hash no configured hasher handles.
  """
  @spec user(module(), map() | keyword()) :: {:ok, struct()} | {:error, Error.t()}
  def user(auth, attrs) do
    ctx = Context.new(auth.config())
    {id, attrs} = attrs |> Map.new() |> Map.pop(:id)
    {password, attrs} = Map.pop(attrs, :password)
    {hash, attrs} = Map.pop(attrs, :password_hash)
    email = Email.normalize(attrs[:email] || "")

    attrs =
      Map.merge(
        %{name: email |> String.split("@") |> hd(), email_verified: false},
        Map.put(attrs, :email, email)
      )

    with :ok <- check(Email.valid?(email), Error.new(:invalid_email)),
         :ok <- check(is_nil(Store.get_by(ctx, :user, email: email)), user_exists()),
         :ok <- check(is_nil(id) or is_nil(Store.get_by(ctx, :user, id: id)), user_exists()),
         {:ok, hash} <- password_hash(ctx, password, hash) do
      Store.transaction(ctx, fn -> insert_user(ctx, id, attrs, hash) end)
    end
  end

  defp insert_user(ctx, id, attrs, hash) do
    result =
      if id,
        do: Store.insert_with_id(ctx, :user, id, attrs),
        else: Store.insert(ctx, :user, attrs)

    with {:ok, user} <- result,
         :ok <- store_hash(ctx, user, hash),
         do: {:ok, user}
  end

  @doc """
  Gives a user an authenticator app they already use: `secret` is its TOTP
  secret in base32, as in `otpauth://` URIs. Turns two-factor sign-in on
  for them, and returns new backup codes to hand over (backup codes can't
  be imported: other systems keep them hashed). Needs
  `Authmk.Plugins.TwoFactor`; the app's codes must use its `totp_period`.

  Returns `{:ok, backup_codes}`, or `{:error, %Authmk.Error{}}` with
  `invalid_totp_secret` or `two_factor_already_enabled`.
  """
  @spec totp(module(), struct(), String.t()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def totp(auth, user, secret) when is_binary(secret) do
    config = auth.config()

    if TwoFactor not in Enum.map(config.plugins, &elem(&1, 0)),
      do: raise(ArgumentError, "#{inspect(auth)} doesn't use Authmk.Plugins.TwoFactor")

    ctx = Context.new(config)

    secret =
      secret |> String.replace(~r/[\s-]/, "") |> String.upcase() |> String.trim_trailing("=")

    codes = BackupCodes.generate(Context.plugin_opts(ctx, TwoFactor))

    with {:ok, secret} <- decode_secret(secret),
         :ok <-
           check(
             is_nil(Store.get_by(ctx, :two_factor, user_id: user.id)),
             Error.custom(
               :two_factor_already_enabled,
               400,
               "Two-factor authentication is already on"
             )
           ),
         {:ok, _user} <- Store.transaction(ctx, fn -> enable_totp(ctx, user, secret, codes) end) do
      {:ok, codes}
    end
  end

  defp enable_totp(%Context{config: config} = ctx, user, secret, codes) do
    attrs = %{
      user_id: user.id,
      secret: TOTP.encrypt(config, secret),
      backup_codes: BackupCodes.encrypt(config, codes)
    }

    with {:ok, _two_factor} <- Store.insert(ctx, :two_factor, attrs),
         do: Store.update(ctx, :user, user, %{two_factor_enabled: true})
  end

  # Secrets shorter than 80 bits are too weak to keep (RFC 4226 asks for 128).
  defp decode_secret(secret) do
    case Base.decode32(secret, padding: false) do
      {:ok, bytes} when byte_size(bytes) >= 10 -> {:ok, bytes}
      _invalid -> {:error, Error.custom(:invalid_totp_secret, 400, "Invalid TOTP secret")}
    end
  end

  defp password_hash(_ctx, nil, nil), do: {:ok, nil}

  defp password_hash(%Context{config: config} = ctx, password, nil) when is_binary(password) do
    with :ok <- PasswordPolicy.check(ctx, password, 8, 128),
         do: {:ok, config.password_hasher.hash(password)}
  end

  defp password_hash(%Context{config: config}, nil, hash) when is_binary(hash) do
    hasher = config.password_hasher

    handled =
      Enum.any?(config.legacy_password_hashers || [], & &1.handles?(hash)) or
        (Code.ensure_loaded?(hasher) and function_exported?(hasher, :handles?, 1) and
           hasher.handles?(hash))

    if handled,
      do: {:ok, hash},
      else: {:error, Error.custom(:invalid_password_hash, 400, "No hasher handles this hash")}
  end

  defp password_hash(_ctx, _password, _hash),
    do: raise(ArgumentError, "give either :password or :password_hash, not both")

  defp store_hash(_ctx, _user, nil), do: :ok

  defp store_hash(ctx, user, hash) do
    attrs = %{
      user_id: user.id,
      account_id: to_string(user.id),
      provider_id: Credentials.provider_id(),
      password: hash
    }

    with {:ok, _account} <- Store.insert(ctx, :account, attrs), do: :ok
  end

  defp user_exists, do: Error.new(:user_already_exists)

  defp check(true, _error), do: :ok
  defp check(false, error), do: {:error, error}
end
