defmodule PhoenixAppWeb.ImportTest do
  # SQLite takes one writer at a time: tests that write run one by one.
  use PhoenixAppWeb.ConnCase, async: false

  # A user from a system that hashed passwords with PBKDF2 keeps their id
  # and password.
  test "an imported user signs in with their old password", %{conn: conn} do
    salt = :crypto.strong_rand_bytes(16)
    key = :crypto.pbkdf2_hmac(:sha256, "correct horse", salt, 1000, 32)
    id = Ecto.UUID.generate()

    {:ok, _user} =
      Authmk.Import.user(PhoenixApp.Auth, %{
        id: id,
        email: "ada@example.com",
        email_verified: true,
        password_hash: "$pbkdf2-sha256$1000$#{Base.encode64(salt)}$#{Base.encode64(key)}"
      })

    conn =
      conn
      |> put_req_header("origin", "http://localhost:4000")
      |> post("/auth/sign-in/email", %{email: "ada@example.com", password: "correct horse"})

    assert json_response(conn, 200)["user"]["id"] == id
  end
end
