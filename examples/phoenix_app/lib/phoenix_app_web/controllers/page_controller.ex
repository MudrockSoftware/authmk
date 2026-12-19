defmodule PhoenixAppWeb.PageController do
  use PhoenixAppWeb, :controller

  def home(conn, _params) do
    providers = Map.keys(PhoenixApp.Auth.config().social_providers)
    last_used = Authmk.Plugins.LastSignInMethod.get(conn, PhoenixApp.Auth)
    render(conn, :home, providers: providers, last_used: last_used)
  end

  # Shows which app asks for what; the page posts the answer to authmk.
  def consent(conn, %{"client_id" => client_id, "scope" => scope}) do
    client = Authmk.Plugins.OAuthProvider.public_client(PhoenixApp.Auth, client_id) || %{}
    render(conn, :consent, client: client, scope: scope)
  end

  def admin(conn, _params), do: text(conn, "Admins only")

  def account(conn, params) do
    render(conn, :account, user: conn.assigns.current_user, error: params["error"])
  end

  # Turning 2FA on without JavaScript: the page needs the authenticator URI
  # and backup codes, which only the endpoint's answer has.
  def enable_two_factor(conn, %{"password" => password}) do
    case Authmk.run(PhoenixApp.Auth, conn, :enable_two_factor, %{"password" => password}) do
      {:ok, %{totp_uri: uri, backup_codes: codes}, conn} ->
        render(conn, :two_factor, totp_uri: uri, backup_codes: codes)

      {:error, error, conn} ->
        redirect(conn, to: ~p"/account?#{[error: error.code]}")
    end
  end
end
