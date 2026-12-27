defmodule Authmk.Password.PBKDF2 do
  @moduledoc """
  PBKDF2 password hashes, for passwords imported from systems that used
  them. Use it in `legacy_password_hashers`, not as `password_hasher`:
  imported hashes are checked, then replaced with Argon2id (or your
  `password_hasher`) at the user's next sign-in.

      legacy_password_hashers: [Authmk.Password.PBKDF2]

  Hashes look like `$pbkdf2-sha256$27500$<salt>$<hash>`: the digest
  (`sha1`, `sha256` or `sha512`), the iteration count, then the salt and the
  derived key in base64 (padding optional; `.` may stand for `+`, as in
  passlib's format). Systems that store the salt, hash and iterations
  separately can be imported by joining them in this format.

  `hash/1` makes PBKDF2-SHA256 hashes with 600,000 iterations, for tests
  and migrations; new passwords are better hashed with Argon2id.
  """

  @behaviour Authmk.Password

  @digests %{"sha1" => :sha, "sha256" => :sha256, "sha512" => :sha512}
  @iterations 600_000
  # Guard against hashes that would take forever to check.
  @max_iterations 10_000_000

  @impl true
  def hash(password) do
    salt = :crypto.strong_rand_bytes(16)
    key = :crypto.pbkdf2_hmac(:sha256, password, salt, @iterations, 32)
    "$pbkdf2-sha256$#{@iterations}$#{encode(salt)}$#{encode(key)}"
  end

  @impl true
  def verify(password, hash) do
    case parse(hash) do
      {:ok, digest, iterations, salt, key} ->
        derived = :crypto.pbkdf2_hmac(digest, password, salt, iterations, byte_size(key))
        :crypto.hash_equals(derived, key)

      :error ->
        false
    end
  end

  @impl true
  def no_user_verify do
    _ = :crypto.pbkdf2_hmac(:sha256, "password", "salt-salt-salt-s", @iterations, 32)
    false
  end

  @impl true
  def handles?(hash), do: match?({:ok, _, _, _, _}, parse(hash))

  defp parse(hash) when is_binary(hash) do
    with ["", "pbkdf2-" <> name, iterations, salt, key] <- String.split(hash, "$"),
         {:ok, digest} <- Map.fetch(@digests, name),
         {iterations, ""} when iterations in 1..@max_iterations <- Integer.parse(iterations),
         {:ok, salt} <- decode(salt),
         {:ok, key} when byte_size(key) >= 16 <- decode(key) do
      {:ok, digest, iterations, salt, key}
    else
      _invalid -> :error
    end
  end

  defp parse(_hash), do: :error

  defp encode(bytes), do: Base.encode64(bytes, padding: false)

  defp decode(text), do: text |> String.replace(".", "+") |> Base.decode64(padding: false)
end
