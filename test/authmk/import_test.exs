defmodule Authmk.ImportTest do
  # Users brought over from another system sign in as before: same id, same
  # password (then hashed again with Argon2id), same authenticator app.
  use Authmk.EmulationCase, async: true

  import Ecto.Query

  alias Authmk.Import
  alias Authmk.Test.Browser
  alias Authmk.Test.Repo

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      legacy_password_hashers: [Authmk.Password.PBKDF2],
      plugins: [Authmk.Plugins.EmailPassword, Authmk.Plugins.TwoFactor]
  end

  defmodule BcryptAuth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      legacy_password_hashers: [Authmk.Password.PBKDF2, Authmk.Password.Bcrypt],
      plugins: [Authmk.Plugins.EmailPassword]
  end

  @moduletag auth: Auth

  # PBKDF2-SHA256, 1000 iterations, of "correct horse", as another system
  # might have stored it.
  defp legacy_hash(password, iterations \\ 1000) do
    salt = :crypto.strong_rand_bytes(16)
    key = :crypto.pbkdf2_hmac(:sha256, password, salt, iterations, 32)
    "$pbkdf2-sha256$#{iterations}$#{Base.encode64(salt)}$#{Base.encode64(key)}"
  end

  defp stored_hash(user_id) do
    Repo.one(
      from(a in "accounts",
        where: a.user_id == type(^user_id, :binary_id) and a.provider_id == "credential",
        select: a.password
      )
    )
  end

  defp sign_in(browser, password \\ "correct horse"),
    do: post(browser, "/sign-in/email", %{email: "ada@example.com", password: password})

  test "an imported user keeps their id and password, rehashed at sign-in", %{browser: browser} do
    id = Ecto.UUID.generate()

    assert {:ok, user} =
             Import.user(Auth, %{
               id: id,
               email: "Ada@Example.com",
               email_verified: true,
               password_hash: legacy_hash("correct horse")
             })

    assert user.id == id
    assert user.name == "ada"
    assert "$pbkdf2-sha256$" <> _ = stored_hash(id)

    {browser, conn} = sign_in(browser, "wrong horse")
    assert json(conn)["error"]["code"] == "invalid_credentials"
    assert "$pbkdf2-sha256$" <> _ = stored_hash(id)

    {_browser, conn} = sign_in(browser)
    assert json(conn)["user"]["id"] == id
    assert "$argon2id$" <> _ = stored_hash(id)

    {_browser, conn} = sign_in(Browser.new(Auth))
    assert json(conn)["user"]["id"] == id
  end

  @tag auth: BcryptAuth
  test "bcrypt passwords are imported and rehashed the same way", %{browser: browser} do
    {:ok, user} =
      Import.user(BcryptAuth, %{
        email: "ada@example.com",
        email_verified: true,
        password_hash: Bcrypt.hash_pwd_salt("correct horse", log_rounds: 4)
      })

    {_browser, conn} = sign_in(browser, "wrong horse")
    assert conn.status == 401
    assert "$2b$" <> _ = stored_hash(user.id)

    {_browser, conn} = sign_in(browser)
    assert conn.status == 200
    assert "$argon2id$" <> _ = stored_hash(user.id)
  end

  test "imports are checked" do
    assert {:error, %{code: :invalid_password_hash}} =
             Import.user(Auth, %{email: "ada@example.com", password_hash: "md5:abc"})

    assert {:error, %{code: :invalid_email}} = Import.user(Auth, %{email: "ada"})

    assert {:ok, _user} =
             Import.user(Auth, %{email: "ada@example.com", password: "correct horse"})

    assert {:error, %{code: :user_already_exists}} =
             Import.user(Auth, %{email: "ada@example.com"})

    # Regression: a taken id raised Ecto.ConstraintError.
    id = Ecto.UUID.generate()
    assert {:ok, _user} = Import.user(Auth, %{id: id, email: "eve@example.com"})

    assert {:error, %{code: :user_already_exists}} =
             Import.user(Auth, %{id: id, email: "mallory@example.com"})

    assert {:error, %{code: :password_too_short}} =
             Import.user(Auth, %{email: "bob@example.com", password: "short"})
  end

  test "an imported authenticator app works for two-factor sign-in", %{browser: browser} do
    secret = :crypto.strong_rand_bytes(20)
    {:ok, user} = Import.user(Auth, %{email: "ada@example.com", password: "correct horse"})

    assert {:error, %{code: :invalid_totp_secret}} = Import.totp(Auth, user, "not base32!")
    assert {:ok, [_ | _]} = Import.totp(Auth, user, Base.encode32(secret, padding: false))

    assert {:error, %{code: :two_factor_already_enabled}} =
             Import.totp(Auth, user, Base.encode32(secret))

    {browser, conn} = sign_in(browser)
    assert json(conn)["two_factor_redirect"] == true

    {_browser, conn} =
      post(browser, "/two-factor/verify-totp", %{code: NimbleTOTP.verification_code(secret)})

    assert json(conn)["user"]["email"] == "ada@example.com"
  end
end

defmodule Authmk.Password.PBKDF2Test do
  use ExUnit.Case, async: true

  alias Authmk.Password.PBKDF2

  test "hashes, verifies, and knows its own hashes" do
    hash = PBKDF2.hash("correct horse")
    assert PBKDF2.handles?(hash)
    assert PBKDF2.verify("correct horse", hash)
    refute PBKDF2.verify("wrong horse", hash)
    refute PBKDF2.no_user_verify()
  end

  test "reads other systems' formats, and refuses odd ones" do
    salt = "saltsaltsaltsalt"
    key = :crypto.pbkdf2_hmac(:sha512, "pw", salt, 100, 64)
    # passlib's adapted base64: "." for "+", no padding.
    ab64 = fn bytes -> bytes |> Base.encode64(padding: false) |> String.replace("+", ".") end
    assert PBKDF2.verify("pw", "$pbkdf2-sha512$100$#{ab64.(salt)}$#{ab64.(key)}")

    sha1 = :crypto.pbkdf2_hmac(:sha, "pw", salt, 100, 20)
    assert PBKDF2.verify("pw", "$pbkdf2-sha1$100$#{Base.encode64(salt)}$#{Base.encode64(sha1)}")

    for hash <- [
          "$pbkdf2-md5$100$c2FsdA$a2V5a2V5a2V5a2V5a2V5",
          "$pbkdf2-sha256$0$c2FsdA$a2V5a2V5a2V5a2V5a2V5",
          "$pbkdf2-sha256$99999999$c2FsdA$a2V5a2V5a2V5a2V5a2V5",
          "$pbkdf2-sha256$100$c2FsdA$a2V5",
          "$argon2id$v=19$...",
          nil
        ] do
      refute PBKDF2.handles?(hash)
      refute PBKDF2.verify("pw", hash)
    end
  end
end
