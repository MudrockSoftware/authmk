defmodule Authmk do
  @moduledoc """
  An extensible, plugin-based authentication framework for Elixir.

  Define an auth module:

      defmodule MyApp.Auth do
        use Authmk,
          otp_app: :my_app,
          repo: MyApp.Repo,
          plugins: [Authmk.Plugins.EmailPassword]

        @impl Authmk
        def send_verification_email(%{user: user, url: url}, _ctx) do
          MyApp.Mailer.deliver_verification(user.email, url)
        end
      end

  Start it in your supervision tree, after the repo:

      children = [MyApp.Repo, MyApp.Auth, ...]

  Mount it in your router:

      forward "/auth", MyApp.Auth

  Set runtime options in `config/runtime.exs`:

      config :my_app, MyApp.Auth, base_url: "https://example.com"

  See `Authmk.Options` for every option.

  ## Callbacks

  Every callback has a default, so implement only the ones you need. Hook
  callbacks (`before_endpoint/2`, `after_endpoint/3`, `database_hook/4`) run
  for every request: match what you care about and keep a catch-all clause.
  """

  alias Authmk.{Context, Error}

  @type link :: %{user: struct(), url: String.t(), token: String.t()}

  @doc "Sends the email verification link. The default logs a warning."
  @callback send_verification_email(link(), Context.t()) :: term()

  @doc "Sends the password reset link. The default logs a warning."
  @callback send_reset_password(link(), Context.t()) :: term()

  @doc "Sends the link that confirms an email change to the new address."
  @callback send_change_email_verification(
              %{user: struct(), new_email: String.t(), url: String.t(), token: String.t()},
              Context.t()
            ) :: term()

  @doc """
  Sends the link that confirms an email change to the *current* address,
  when `user: [change_email: [confirm_current_email: true]]`.
  """
  @callback send_change_email_confirmation(
              %{user: struct(), new_email: String.t(), url: String.t(), token: String.t()},
              Context.t()
            ) :: term()

  @doc "Sends the link that confirms account deletion."
  @callback send_delete_account_verification(link(), Context.t()) :: term()

  @doc "Called after a password reset."
  @callback on_password_reset(%{user: struct()}, Context.t()) :: term()

  @doc """
  Called when someone signs up with an email that already has an account
  while email verification is required. Use it to tell the real owner.
  """
  @callback on_existing_user_sign_up(%{user: struct()}, Context.t()) :: term()

  @doc "Called after a user verifies their email."
  @callback after_email_verification(user :: struct(), Context.t()) :: term()

  @doc """
  Shapes the `GET /get-session` response. Receives `%{session: map, user: map}`
  and returns the map to send. The default returns it unchanged.
  """
  @callback customize_session(session :: map(), Context.t()) :: map()

  @doc """
  Extra trusted origins for this request, on top of `trusted_origins`. Runs on
  every origin and redirect check, so keep it fast. The default is `[]`.
  """
  @callback dynamic_trusted_origins(Context.t()) :: [String.t()]

  @doc "Called before a user's email is marked as verified."
  @callback before_email_verification(user :: struct(), Context.t()) :: term()

  @doc """
  Called with every error an endpoint returns, and with the exception when
  one crashes. Use it to log or report. The default does nothing.
  """
  @callback on_api_error(Error.t() | Exception.t(), Context.t()) :: term()

  @doc "Runs before every endpoint. Return `{:halt, error}` to stop the request."
  @callback before_endpoint(endpoint :: atom(), Context.t()) ::
              {:cont, Context.t()} | {:halt, Error.t()}

  @doc "Runs after every endpoint, and may change its result."
  @callback after_endpoint(endpoint :: atom(), Context.t(), result :: term()) :: term()

  @doc """
  Adjusts or refuses a social provider's user before sign-in. Receives
  `%{provider: atom | string, user: map, profile: map, tokens: Authmk.OAuth.Tokens.t()}`,
  where `user` is the provider's mapping (`:id`, `:email`, `:email_verified`,
  `:name`, `:image`) and `profile` its raw answer. Return `{:ok, user}`, or
  `{:error, %Authmk.Error{}}` to refuse. Use it to fill in a placeholder email
  for providers that share none, or to allow only some users. The default
  returns the user unchanged.
  """
  @callback map_social_profile(
              %{
                provider: atom() | String.t(),
                user: map(),
                profile: map(),
                tokens: Authmk.OAuth.Tokens.t()
              },
              Context.t()
            ) :: {:ok, map()} | {:error, Error.t()}

  @doc "Runs around database writes. See `c:Authmk.Plugin.database_hook/4`."
  @callback database_hook(event :: atom(), model :: atom(), data :: term(), Context.t()) :: term()

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      @behaviour Authmk
      @behaviour Plug

      @authmk_options opts
      @authmk_compile_options Authmk.Options.validate_compile!(opts)
      @authmk_schema Authmk.Schema.Resolver.resolve(__MODULE__, @authmk_compile_options)

      Authmk.Schema.define_library_modules(@authmk_schema, __ENV__)

      @doc false
      def __authmk__(:options), do: @authmk_options
      def __authmk__(:compile_options), do: @authmk_compile_options
      def __authmk__(:schema), do: @authmk_schema

      @doc false
      def child_spec(_arg) do
        %{
          id: __MODULE__,
          start: {Authmk.Supervisor, :start_link, [__MODULE__]},
          type: :supervisor
        }
      end

      @doc "The runtime config. See `Authmk.Config`."
      def config, do: Authmk.Config.fetch!(__MODULE__)

      @impl Plug
      def init(opts), do: opts

      @impl Plug
      def call(conn, _opts), do: Authmk.Router.call(conn, __MODULE__)

      @impl Authmk
      def send_verification_email(_link, _ctx),
        do: Authmk.missing_callback(__MODULE__, :send_verification_email)

      @impl Authmk
      def send_reset_password(_link, _ctx),
        do: Authmk.missing_callback(__MODULE__, :send_reset_password)

      @impl Authmk
      def send_change_email_verification(_link, _ctx),
        do: Authmk.missing_callback(__MODULE__, :send_change_email_verification)

      @impl Authmk
      def send_change_email_confirmation(_link, _ctx),
        do: Authmk.missing_callback(__MODULE__, :send_change_email_confirmation)

      @impl Authmk
      def send_delete_account_verification(_link, _ctx),
        do: Authmk.missing_callback(__MODULE__, :send_delete_account_verification)

      @impl Authmk
      def on_password_reset(_data, _ctx), do: :ok

      @impl Authmk
      def on_existing_user_sign_up(_data, _ctx), do: :ok

      @impl Authmk
      def after_email_verification(_user, _ctx), do: :ok

      @impl Authmk
      def before_email_verification(_user, _ctx), do: :ok

      @impl Authmk
      def customize_session(session, _ctx), do: session

      @impl Authmk
      def dynamic_trusted_origins(_ctx), do: []

      @impl Authmk
      def on_api_error(_error, _ctx), do: :ok

      @impl Authmk
      def before_endpoint(_endpoint, ctx), do: {:cont, ctx}

      @impl Authmk
      def after_endpoint(_endpoint, _ctx, result), do: result

      @impl Authmk
      def map_social_profile(%{user: user}, _ctx), do: {:ok, user}

      @impl Authmk
      def database_hook(_event, _model, data, _ctx), do: {:ok, data}

      defoverridable send_verification_email: 2,
                     send_reset_password: 2,
                     send_change_email_verification: 2,
                     send_change_email_confirmation: 2,
                     send_delete_account_verification: 2,
                     on_password_reset: 2,
                     on_existing_user_sign_up: 2,
                     after_email_verification: 2,
                     before_email_verification: 2,
                     customize_session: 2,
                     dynamic_trusted_origins: 1,
                     on_api_error: 2,
                     before_endpoint: 2,
                     after_endpoint: 3,
                     map_social_profile: 2,
                     database_hook: 4
    end
  end

  @doc """
  Runs the endpoint named `endpoint` for a request your app is serving
  itself, such as a controller action behind your own form, and gives you
  its result to show. Use it when a page needs what an endpoint returns,
  which a form posting straight to authmk can't show: the authenticator
  URI and backup codes from `:enable_two_factor`, for example.

  `params` has string keys, as a request's do; the request's own params
  aren't used. Everything else is as when the endpoint is called over
  HTTP: the session from the request's cookies, `on_request` and
  `before_endpoint` hooks, the origin check, rate limits and telemetry.
  Endpoints that change something (anything but `GET`) run only for a
  `POST`, `PUT`, `PATCH` or `DELETE` request, so the origin check covers
  them; a `GET` request gets a `:method_not_allowed` error.

  Cookies and headers the endpoint sets are on the returned conn; send
  that conn. Returns:

    * `{:ok, body, conn}`: the endpoint's JSON body, as a map with atom
      keys where the endpoint uses them
    * `{:redirect, url, conn}`: the endpoint redirects
    * `{:json, status, body, conn}` and `{:html, status, html, conn}`:
      protocol answers (OAuth errors, pages)
    * `{:error, %Authmk.Error{}, conn}`: it failed, or the app has no
      endpoint by that name (`:not_found`)

  ## Example

      def enable(conn, %{"password" => password}) do
        case Authmk.run(MyApp.Auth, conn, :enable_two_factor, %{"password" => password}) do
          {:ok, %{totp_uri: uri, backup_codes: codes}, conn} ->
            render(conn, :set_up, totp_uri: uri, backup_codes: codes)

          {:error, error, conn} ->
            conn |> put_flash(:error, error.message) |> redirect(to: ~p"/account")
        end
      end
  """
  @spec run(module(), Plug.Conn.t(), atom(), map()) ::
          {:ok, map(), Plug.Conn.t()}
          | {:redirect, String.t(), Plug.Conn.t()}
          | {:json | :html, pos_integer(), term(), Plug.Conn.t()}
          | {:error, Error.t(), Plug.Conn.t()}
  def run(auth, %Plug.Conn{} = conn, endpoint, params \\ %{})
      when is_atom(auth) and is_atom(endpoint) and is_map(params),
      do: Authmk.Router.run_for_conn(conn, auth, endpoint, params)

  @doc false
  def missing_callback(auth, callback) do
    Authmk.Log.warning("#{inspect(auth)} doesn't implement #{callback}/2, so no email was sent")
    :ok = Authmk.Deliveries.not_implemented(auth, callback)
    :ok
  end
end
