defmodule Authmk.ConfigErrorsTest do
  # Config mistakes stop the app at compile time or startup, saying what to fix.
  use ExUnit.Case, async: true

  alias Authmk.Endpoint
  alias Authmk.Storage.ETS

  defmodule SamePath do
    use Authmk.Plugin

    @impl true
    def endpoints(_opts),
      do: [
        Endpoint.new(
          name: :other_sign_out,
          method: :post,
          path: "/sign-out",
          handler: {__MODULE__, :run}
        )
      ]
  end

  defmodule SameName do
    use Authmk.Plugin

    @impl true
    def endpoints(_opts),
      do: [
        Endpoint.new(name: :sign_out, method: :post, path: "/leave", handler: {__MODULE__, :run})
      ]
  end

  defmodule Partner do
    use Authmk.Plugin

    @impl true
    def trusted_origins(opts), do: [opts[:origin]]
  end

  # Two models that need each other's table first.
  defmodule Cycle do
    use Authmk.Plugin

    @impl true
    def schema(_opts) do
      %{
        chicken: [plural: "chickens", fields: [egg_id: [references: :egg]]],
        egg: [plural: "eggs", fields: [chicken_id: [references: :chicken]]]
      }
    end
  end

  # An auth module with `opts`, as an app would define it, and its config.
  defp load(opts) do
    module = Module.concat(__MODULE__, "Auth#{System.unique_integer([:positive])}")

    opts =
      Keyword.merge(
        [otp_app: :authmk, repo: Authmk.Test.Repo, base_url: "http://localhost:4000"],
        opts
      )

    Module.create(module, quote(do: use(Authmk, unquote(Macro.escape(opts)))), __ENV__)
    Authmk.Config.load(module)
  end

  defp assert_refused(message, opts),
    do: assert_raise(ArgumentError, message, fn -> load(opts) end)

  test "rate limits need the storage they name" do
    assert_refused(~r/needs secondary_storage/, rate_limit: [storage: :secondary_storage])

    assert_refused(~r/needs the Authmk.Plugins.DatabaseRateLimit/,
      rate_limit: [storage: :database]
    )
  end

  test "stateless sessions can't also be stored" do
    assert_refused(~r/keeps sessions nowhere/,
      session: [stateless: true, store_in_database: true]
    )
  end

  test "secondary storage: a module, with or without options" do
    assert load(secondary_storage: Authmk.Test.Store).secondary_storage == {Authmk.Test.Store, []}

    assert load(secondary_storage: {Authmk.Storage.Redis, conn: :redix}).secondary_storage ==
             {Authmk.Storage.Redis, [conn: :redix]}

    # The ETS table is always the auth module's own.
    config = load(secondary_storage: {ETS, table: :other})

    assert config.secondary_storage ==
             {ETS, [table: ETS.table(config.auth)]}
  end

  test "two endpoints can't share a path or a name" do
    assert_refused(~r/two endpoints are declared for .*sign-out/, plugins: [SamePath])
    assert_refused(~r/two endpoints are named :sign_out/, plugins: [SameName])
  end

  test "plugins add trusted origins" do
    config = load(plugins: [{Partner, origin: "https://partner.example"}])
    assert "https://partner.example" in config.trusted_origins
  end

  test "base_url must be a web URL, or name the hosts it allows" do
    assert_refused(~r/base_url must be an http\(s\) URL/, base_url: "localhost:4000")
    assert_refused(~r/needs at least one host/, base_url: [allowed_hosts: []])

    assert_refused(~r/base_url fallback must be an http\(s\) URL/,
      base_url: [allowed_hosts: ["app.example.com"], fallback: "app.example.com"]
    )
  end

  test "fields need one kind, and references a name ending in _id" do
    refused = &assert_refused(&1, schema: [user: [additional_fields: [{&2, &3}]]])

    refused.(~r/field :plan needs a :type or :references/, :plan, [])
    refused.(~r/reference field :boss must end in _id/, :boss, references: :user)
    refused.(~r/field :boss_id sets both/, :boss_id, type: :string, references: :user)
  end

  test "models can't reference each other in a circle" do
    assert_refused(~r/models reference each other in a cycle/, plugins: [Cycle])
  end

  test "a schema module for the wrong model, or for none, doesn't compile" do
    config = load(schema: [user: [module: __MODULE__.Person]])

    schema =
      &~s"""
      defmodule #{inspect(__MODULE__)}.#{&1} do
        use Ecto.Schema
        use Authmk.Schema, auth: #{inspect(config.auth)}, model: #{&2}

        schema "users" do
          authmk_fields()
        end
      end
      """

    assert_raise ArgumentError, ~r/expects the user schema in .*Person, not .*Impostor/, fn ->
      Code.eval_string(schema.("Impostor", ":user"))
    end

    assert_raise ArgumentError, ~r/unknown model :pet/, fn ->
      Code.eval_string(schema.("Pet", ":pet"))
    end
  end
end
