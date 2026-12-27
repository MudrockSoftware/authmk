defmodule Authmk.DashboardFieldsTest do
  # The app's own fields of every type, edited in the dashboard: shown and
  # stored by their type, wrong values refused with what was expected, and
  # exported as CSV.
  use Authmk.EmulationCase, async: true

  import Authmk.Test.DashboardHelpers

  alias Authmk.Testing

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      schema: [
        user: [
          additional_fields: [
            bio: [type: :text],
            seats: [type: :integer],
            beta: [type: :boolean],
            settings: [type: :map],
            renews_at: [type: :datetime]
          ]
        ]
      ],
      plugins: [Authmk.Plugins.EmailPassword, Authmk.Plugins.Admin]
  end

  @moduletag auth: Auth

  setup do
    %{
      admin: Testing.create_user(Auth, email: "admin@example.com", role: "admin"),
      ada: Testing.create_user(Auth, email: "ada@example.com", name: "Ada")
    }
  end

  defp update(admin, user, fields),
    do: post_json(Auth, "users/#{user.id}/update", admin, %{fields: fields})

  test "each type is stored, shown and cleared", %{admin: admin, ada: ada} do
    fields = %{
      "bio" => "Writes programs",
      "seats" => 3,
      "beta" => true,
      "settings" => %{"theme" => "dark"},
      "renews_at" => "2030-01-02T03:04:05+01:00"
    }

    assert {200, _} = update(admin, ada, fields)
    stored = Testing.get_user_by(Auth, id: ada.id)
    assert {stored.bio, stored.seats, stored.beta} == {"Writes programs", 3, true}
    assert DateTime.compare(stored.renews_at, ~U[2030-01-02 02:04:05Z]) == :eq

    {200, %{"user" => %{"fields" => shown}}} = get_json(Auth, "users/#{ada.id}", admin)
    assert Map.delete(shown, "renews_at") == Map.delete(fields, "renews_at")
    assert "2030-01-02T02:04:05" <> _ = shown["renews_at"]

    # The export keeps a map as JSON in its one cell.
    conn = api(Auth, :get, "exports/users.csv?search=ada", admin)
    assert conn.status == 200
    assert conn.resp_body =~ ~s("{""theme"":""dark""}")

    assert {200, _} = update(admin, ada, %{seats: nil, settings: nil})
    stored = Testing.get_user_by(Auth, id: ada.id)
    assert {stored.seats, stored.settings, stored.beta} == {nil, nil, true}
  end

  test "a wrong value is refused, saying what's expected", %{admin: admin, ada: ada} do
    for {field, value, expected} <- [
          {"bio", 1, "text"},
          {"seats", "3", "a whole number"},
          {"beta", "yes", "true or false"},
          {"settings", "dark", "an object"},
          {"renews_at", "tomorrow", "a date and time"},
          {"renews_at", 1_900_000_000, "a date and time"}
        ] do
      message = "#{field} must be #{expected}"
      assert {400, %{"error" => %{"message" => ^message}}} = update(admin, ada, %{field => value})
    end

    assert {400, %{"error" => %{"message" => "fields must be an object"}}} =
             update(admin, ada, ["seats", 3])

    assert Testing.get_user_by(Auth, id: ada.id).seats == nil
  end
end
