defmodule Authmk.PhoenixRouterTest.Greeting do
  import Phoenix.Component, only: [assign: 3]
  def on_mount(:default, _params, _session, socket), do: {:cont, assign(socket, :greeting, "hi")}
end

defmodule Authmk.PhoenixRouterTest.PageLive do
  use Phoenix.LiveView

  def mount(_params, _session, socket), do: {:ok, socket}

  def render(assigns) do
    ~H"""
    <p id="page">{assigns[:greeting]} {if @current_user, do: @current_user.email, else: "nobody"}</p>
    """
  end
end

# Defined here, not in test/support: compiled with the tests, so the macros
# themselves run in them.
defmodule Authmk.PhoenixRouterTest.Router do
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Authmk.Phoenix.Router

  alias Authmk.PhoenixRouterTest.{Greeting, PageLive}
  alias Authmk.Test.Phoenix.Auth

  pipeline :browser do
    plug :fetch_session
    plug Authmk.Plug.FetchSession, auth: Auth
  end

  scope "/" do
    authmk_routes("/auth", Auth)
  end

  scope "/" do
    pipe_through(:browser)

    authmk_live_session :public, Auth do
      live("/", PageLive)
    end

    authmk_live_session :signed_out, Auth, require: :signed_out, redirect_to: "/account" do
      live("/sign-in", PageLive)
    end

    authmk_live_session :signed_in, Auth,
      require: :user,
      redirect_to: "/sign-in",
      on_mount: Greeting do
      live("/account", PageLive)
    end
  end
end

defmodule Authmk.PhoenixRouterTest do
  use Authmk.EmulationCase, async: false

  alias Authmk.PhoenixRouterTest.Router
  alias Authmk.Test.Phoenix.{Auth, Endpoint}

  @moduletag auth: Auth

  setup do
    start_supervised!(Endpoint)
    :ok
  end

  defp visit(path, cookies \\ %{}) do
    conn =
      Enum.reduce(cookies, Plug.Test.conn(:get, path), fn {name, value}, conn ->
        Plug.Test.put_req_cookie(conn, name, value)
      end)

    conn
    |> Map.replace!(:secret_key_base, Endpoint.config(:secret_key_base))
    |> Plug.Conn.put_private(:phoenix_endpoint, Endpoint)
    |> Plug.Session.call(Plug.Session.init(store: :cookie, key: "_test", signing_salt: "salt"))
    |> Router.call(Router.init([]))
  end

  test "each live session lets in who it says, and sends others away", %{browser: browser} do
    {%{cookies: cookies}, _user} = sign_up(browser)

    assert visit("/").resp_body =~ "nobody"
    assert visit("/", cookies).resp_body =~ "ada@example.com"

    assert redirected_to(visit("/account")) =~ "/sign-in"
    assert visit("/sign-in").resp_body =~ "nobody"

    assert redirected_to(visit("/sign-in", cookies)) == "/account"
    # The app's own hook runs too, after authmk's.
    assert visit("/account", cookies).resp_body =~ "hi ada@example.com"
  end

  test "authmk_routes mounts the endpoints", %{browser: browser} do
    {%{cookies: cookies}, _user} = sign_up(browser)

    assert json(visit("/auth/get-session")) == nil
    assert json(visit("/auth/get-session", cookies))["user"]["email"] == "ada@example.com"
  end

  test "require: without redirect_to: doesn't compile" do
    assert_raise ArgumentError, ~r/needs redirect_to: "\/path"/, fn ->
      Code.eval_string("""
      defmodule Authmk.PhoenixRouterTest.NoRedirect do
        use Phoenix.Router
        import Phoenix.LiveView.Router
        import Authmk.Phoenix.Router

        authmk_live_session :signed_in, Authmk.Test.Phoenix.Auth, require: :user do
          live "/", Authmk.PhoenixRouterTest.PageLive
        end
      end
      """)
    end
  end
end
