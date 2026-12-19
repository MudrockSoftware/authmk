defmodule PhoenixAppWeb.Router do
  use PhoenixAppWeb, :router
  import Authmk.Phoenix.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {PhoenixAppWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug Authmk.Plug.FetchSession, auth: PhoenixApp.Auth
  end

  pipeline :require_authenticated do
    plug Authmk.Plug.RequireUser, redirect_to: "/sign-in"
  end

  pipeline :require_admin do
    plug Authmk.Plug.RequireRole, roles: ["admin"], redirect_to: "/"
  end

  pipeline :api do
    plug :accepts, ["json"]
    plug Authmk.Plug.FetchSession, auth: PhoenixApp.Auth
    # Users and service accounts (by API key) alike.
    plug Authmk.Plug.RequireAuthenticated, allow_principals: true
  end

  scope "/" do
    authmk_routes("/auth", PhoenixApp.Auth)

    # authmk's admin dashboard, for users Authmk.Plugins.Admin calls admins.
    # In production it needs a licence key in AUTHMK_LICENCE_KEY.
    forward "/admin/auth", Authmk.Dashboard, auth: PhoenixApp.Auth
  end

  scope "/", PhoenixAppWeb do
    pipe_through :browser

    get "/", PageController, :home

    authmk_live_session :signed_out, PhoenixApp.Auth,
      require: :signed_out,
      redirect_to: "/settings" do
      live "/sign-in", SignInLive
      live "/forgot-password", PasswordLive
      live "/reset-password", PasswordLive
    end

    authmk_live_session :signed_in, PhoenixApp.Auth, require: :user, redirect_to: "/sign-in" do
      live "/settings", SettingsLive
    end

    # An organization's invoices, for those Authmk.Plugins.Gate lets view
    # them there. Patching to another organization is checked again.
    authmk_live_session :invoices, PhoenixApp.Auth,
      require: :user,
      redirect_to: "/sign-in",
      on_mount: [
        {Authmk.LiveView,
         {:require_ability, PhoenixApp.Auth, {:invoice, :view}, "/settings",
          {:param, :organization, "organization_id"}}}
      ] do
      live "/orgs/:organization_id/invoices", InvoicesLive
    end
  end

  scope "/", PhoenixAppWeb do
    pipe_through [:browser, :require_admin]

    get "/admin", PageController, :admin
  end

  scope "/", PhoenixAppWeb do
    pipe_through [:browser, :require_authenticated]

    get "/account", PageController, :account
    post "/account/two-factor", PageController, :enable_two_factor

    get "/consent", PageController, :consent
  end

  scope "/api", PhoenixAppWeb do
    pipe_through :api

    get "/whoami", ApiController, :whoami
  end

  # For other apps, with access tokens from the OAuth provider.
  pipeline :oauth_api do
    plug :accepts, ["json"]
    plug Authmk.Plug.RequireAccessToken, auth: PhoenixApp.Auth, scopes: ["profile"]
  end

  scope "/api", PhoenixAppWeb do
    pipe_through :oauth_api

    get "/profile", ApiController, :profile
  end

  # The MCP server: tools for MCP clients holding a token for it.
  pipeline :mcp do
    plug :accepts, ["json"]
    plug :require_mcp_token
  end

  scope "/", PhoenixAppWeb do
    pipe_through :mcp

    get "/mcp", ApiController, :mcp
  end

  defp require_mcp_token(conn, _opts) do
    base_url = Application.fetch_env!(:phoenix_app, PhoenixApp.Auth)[:base_url]

    opts =
      Authmk.Plug.RequireAccessToken.init(
        auth: PhoenixApp.Auth,
        resource: PhoenixApp.Auth.mcp_url(),
        resource_metadata: base_url <> "/.well-known/oauth-protected-resource/mcp"
      )

    Authmk.Plug.RequireAccessToken.call(conn, opts)
  end

  # Enable LiveDashboard and Swoosh mailbox preview in development
  if Application.compile_env(:phoenix_app, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: PhoenixAppWeb.Telemetry
      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end
end
