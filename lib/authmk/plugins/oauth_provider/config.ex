defmodule Authmk.Plugins.OAuthProvider.Config do
  @moduledoc false
  # The plugin's options, for its handler modules. They find the plugin
  # through the endpoint (or, for server-side calls, the context), so they
  # don't depend on the plugin module, which depends on them.

  alias Authmk.{Context, URL}
  alias Authmk.OAuth.HTTP
  alias Authmk.Plugins.JWT

  def opts(%Context{private: %{oauth_provider_plugin: plugin}} = ctx),
    do: Context.plugin_opts(ctx, plugin)

  def opts(%Context{endpoint: %{plugin: plugin}} = ctx) when not is_nil(plugin),
    do: Context.plugin_opts(ctx, plugin)

  @doc "The issuer identifier: the `issuer` option, or the base URL and path."
  def issuer(%Context{config: config} = ctx) do
    case opts(ctx)[:issuer] do
      nil -> base_url(ctx) <> config.base_path
      issuer when is_binary(issuer) -> issuer
      issuer -> issuer.(ctx)
    end
  end

  @doc """
  The public URL of the provider's endpoint `name`, served at `path` under
  authmk's base path: the app's `endpoint_url` when it gives one.
  """
  def endpoint_url(%Context{} = ctx, name, path) do
    custom = if fun = opts(ctx)[:endpoint_url], do: fun.(name, ctx)
    custom || URL.endpoint(%{ctx | base_url: base_url(ctx)}, path)
  end

  @doc "Where the signing keys are, for discovery."
  def jwks_url(ctx) do
    custom = if fun = opts(ctx)[:endpoint_url], do: fun.(:jwks, ctx)
    custom || JWT.jwks_url(%{ctx | base_url: base_url(ctx)})
  end

  @doc "One of the app's pages (`:login_page`, ...), absolute, or `nil` without one."
  def page(%Context{} = ctx, key) do
    case opts(ctx)[key] do
      nil -> nil
      page when is_binary(page) -> absolute(ctx, page)
      page -> absolute(ctx, page.(ctx))
    end
  end

  defp absolute(ctx, "/" <> _ = path), do: ctx.base_url <> path
  defp absolute(_ctx, url), do: url

  # What `client_options` may change, per client.
  @client_options NimbleOptions.new!(
                    code_expires_in: [type: :pos_integer],
                    access_token_expires_in: [type: :pos_integer],
                    id_token_expires_in: [type: :pos_integer],
                    refresh_token_expires_in: [type: :pos_integer],
                    require_pushed_authorization_requests: [type: :boolean],
                    signing_algorithm: [type: :string],
                    client_credentials_subject: [type: :string],
                    default_scopes: [type: {:list, :string}]
                  )

  @doc """
  The options for `client`: the provider's, with what `client_options`
  returns for it on top. `:signing_algorithm` is `nil` for the JWT plugin's
  default.
  """
  def client_opts(%Context{} = ctx, client) do
    opts = Keyword.put(opts(ctx), :signing_algorithm, nil)

    case opts[:client_options] do
      nil ->
        opts

      client_options ->
        overrides = NimbleOptions.validate!(client_options.(client, ctx), @client_options)
        Keyword.merge(opts, overrides)
    end
  end

  @doc """
  The tenant a client's tokens are signed and issued for: its
  `reference_id` with `tenants`, otherwise the request's.
  """
  def client_context(%Context{} = ctx, client) do
    if opts(ctx)[:tenants], do: %{ctx | tenant: client.reference_id}, else: ctx
  end

  @doc """
  The context for requests to a client's own URLs (`jwks_uri`,
  `backchannel_logout_uri`). Anyone may register a client, so only public
  hosts, unless it's one of `trusted_clients`.
  """
  def http_context(ctx, client) do
    if client.client_id in opts(ctx)[:trusted_clients],
      do: ctx,
      else: HTTP.public_hosts_only(ctx)
  end

  # Server-side calls (a revocation from your code) have no request.
  defp base_url(%Context{base_url: nil, config: config}) do
    {:ok, base_url} = Authmk.BaseURL.resolve(config, nil)
    base_url
  end

  defp base_url(%Context{base_url: base_url}), do: base_url
end
