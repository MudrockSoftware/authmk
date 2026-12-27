defmodule Authmk.SCIMRefusalsTest do
  # Connections someone may not manage, and patches a directory got wrong.
  # What directories do is in scim_test.
  use Authmk.EmulationCase, async: true

  alias Authmk.Plugins.SCIM
  alias Authmk.Test.Browser

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      plugins: [
        Authmk.Plugins.EmailPassword,
        Authmk.Plugins.Organization,
        {Authmk.Plugins.SCIM, can_manage: &__MODULE__.admin?/3}
      ]

    def admin?(_action, _organization_id, %{user: user}), do: user.email == "admin@acme.example"
  end

  # Connections are only made from the server.
  defmodule ServerOnlyAuth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      plugins: [
        Authmk.Plugins.EmailPassword,
        Authmk.Plugins.Organization,
        Authmk.Plugins.SCIM
      ]
  end

  @moduletag auth: Auth

  setup %{auth: auth, browser: browser} do
    {admin, _user} = sign_up(browser, %{email: "admin@acme.example"})
    {admin, conn} = post(admin, "/organization/create", %{name: "Acme", slug: "acme"})
    org_id = json(conn)["id"]
    {:ok, connection} = SCIM.create_connection(auth, organization_id: org_id)
    headers = [{"authorization", "Bearer " <> connection.token}]
    directory = %{Browser.new(auth) | origin: nil, headers: headers}
    %{admin: admin, org_id: org_id, connection: connection, directory: directory}
  end

  defp scim(directory, method, path, body \\ %{}) do
    {_directory, conn} = Browser.request(directory, method, "/scim/v2" <> path, body)
    {conn.status, json(conn)}
  end

  defp create_user(directory, email) do
    {201, %{"id" => id}} = scim(directory, :post, "/Users", %{"userName" => email})
    id
  end

  @manage ["/scim/connections/rotate-token", "/scim/connections/decommission"]

  test "connections that aren't there, or aren't the user's", context do
    %{admin: admin, connection: connection, directory: directory} = context

    for path <- @manage, id <- [Ecto.UUID.generate(), "not an id"] do
      {_admin, conn} = post(admin, path, %{connection_id: id})
      assert conn.status == 404
      assert json(conn)["error"]["code"] == "scim_connection_not_found"
    end

    {eve, _user} = sign_up(Browser.new(Auth), %{email: "eve@acme.example"})

    for path <- @manage do
      {_eve, conn} = post(eve, path, %{connection_id: connection.id})
      assert conn.status == 403
      refute conn.resp_body =~ "token"
    end

    assert {200, _list} = scim(directory, :get, "/Users")
  end

  @tag auth: ServerOnlyAuth
  test "without can_manage, nobody manages connections over HTTP", context do
    %{admin: admin, org_id: org_id, connection: connection, directory: directory} = context
    {admin, conn} = post(admin, "/scim/connections", %{organization_id: org_id})
    assert conn.status == 403
    {admin, conn} = get(admin, "/scim/connections", %{organization_id: org_id})
    assert conn.status == 403

    for path <- @manage do
      {_admin, conn} = post(admin, path, %{connection_id: connection.id})
      assert conn.status == 403
    end

    assert {200, _list} = scim(directory, :get, "/Users")
  end

  test "patches of a user: all or nothing", %{directory: directory} do
    id = create_user(directory, "ada@acme.example")
    patch = &scim(directory, :patch, "/Users/" <> id, %{"Operations" => &1})

    for {operation, type} <- [
          {%{"op" => "replace", "path" => "emails", "value" => [%{"type" => "work"}]},
           "invalidValue"},
          {%{"op" => "replace", "path" => ~s(emails[type eq "work"].type), "value" => "home"},
           "invalidPath"},
          {%{"op" => "replace", "path" => "nickName", "value" => "a"}, "invalidPath"},
          {%{"op" => "replace", "value" => %{"displayName" => "Eve", "nickName" => "e"}},
           "invalidPath"},
          {%{"op" => "remove", "path" => "userName"}, "mutability"},
          {%{"op" => "replace"}, "noTarget"},
          {%{"path" => "active"}, "invalidSyntax"}
        ] do
      # The first operation is fine; the second makes the whole patch fail.
      rename = %{"op" => "replace", "path" => "displayName", "value" => "Changed"}
      assert {400, %{"scimType" => ^type}} = patch.([rename, operation])
    end

    assert {200, user} = scim(directory, :get, "/Users/" <> id)
    assert user["userName"] == "ada@acme.example"
    refute user["displayName"] in ["Changed", "Eve"]
  end

  test "patches of a group's members", %{directory: directory} do
    ada = create_user(directory, "ada@acme.example")
    bob = create_user(directory, "bob@acme.example")
    group = %{"displayName" => "Staff", "members" => [%{"value" => ada}]}
    {201, %{"id" => id}} = scim(directory, :post, "/Groups", group)
    patch = &scim(directory, :patch, "/Groups/" <> id, %{"Operations" => [&1]})
    members = fn {200, group} -> group["members"] |> Enum.map(& &1["value"]) |> Enum.sort() end

    # Named twice, a member once.
    both = [%{"value" => ada}, %{"value" => bob}, %{"value" => bob}]
    replace = %{"op" => "replace", "path" => "members", "value" => both}
    assert members.(patch.(replace)) == Enum.sort([ada, bob])

    for {operation, type} <- [
          {%{"op" => "add", "path" => "members", "value" => "ada"}, "invalidValue"},
          {%{"op" => "replace", "path" => "members", "value" => [%{"display" => "Ada"}]},
           "invalidValue"},
          {%{"op" => "remove", "path" => "members", "value" => [ada]}, "invalidValue"},
          {%{"op" => "remove", "path" => ~s(members[value eq ada])}, "invalidPath"}
        ] do
      assert {400, %{"scimType" => ^type}} = patch.(operation)
    end

    assert members.(scim(directory, :get, "/Groups/" <> id)) == Enum.sort([ada, bob])

    remove = %{"op" => "remove", "path" => "members", "value" => [%{"value" => ada}]}
    assert members.(patch.(remove)) == [bob]
  end
end
