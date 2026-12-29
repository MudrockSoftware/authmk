defmodule Authmk.OAuth.Providers do
  @moduledoc """
  Built-in social providers, and the options every provider takes.

      social_providers: [
        github: [client_id: "...", client_secret: "..."],
        google: [client_id: "...", client_secret: "...", access_type: "offline"],
        acme: [provider: MyApp.Auth.Acme, client_id: "...", client_secret: "..."],
        intranet: [provider: :keycloak, issuer: "https://sso.example.com/realms/staff", ...]
      ]

  `provider:` is your `Authmk.OAuth.Provider` module, or a built-in
  provider's name, to use it under another name (twice, say). `:generic`
  is any OpenID Connect or OAuth 2.0 provider (`Authmk.OAuth.Providers.Generic`).

  ## Providers chosen at runtime

  Providers kept in your database, per tenant say, come from
  `account: [social_provider_for: ...]`. It gets the name in the request and
  returns the same options, or `nil`:

      account: [social_provider_for: &MyApp.Auth.social_provider/2]

      def social_provider(name, ctx) do
        with %{} = idp <- MyApp.IdPs.get(ctx.tenant, name),
          do: [provider: :generic, issuer: idp.issuer, client_id: idp.client_id, ...]
      end

  Set `provider:`. The function runs on every request that names a provider,
  so keep it fast. Never make atoms from `name`. These providers differ from
  those in `social_providers`, because someone else may run them:

    * **A name must mean one provider, across all tenants.** Linked accounts
      are stored by provider name and the user's id there. If two tenants
      both have `corp`, one can sign in as the other's users. Use a unique
      id as the name. Names in `social_providers` always win.
    * Their word on emails isn't taken: users count as unverified, so
      signing in never links to an existing user by email. Set
      `trust_email: true` only for providers you trust with every user.
    * authmk calls only public HTTPS addresses for them.

  ## Options

  #{NimbleOptions.docs(Authmk.OAuth.Providers.Options.schema())}
  """

  alias Authmk.Context
  alias Authmk.OAuth.{Provider, Providers}
  alias Authmk.OAuth.Providers.Options

  @built_in %{
    apple: Providers.Apple,
    atlassian: Providers.Atlassian,
    auth0: Providers.Auth0,
    cloudflare: Providers.Cloudflare,
    cognito: Providers.Cognito,
    discord: Providers.Discord,
    dropbox: Providers.Dropbox,
    dub: Providers.Dub,
    facebook: Providers.Facebook,
    figma: Providers.Figma,
    generic: Providers.Generic,
    github: Providers.GitHub,
    gitlab: Providers.GitLab,
    google: Providers.Google,
    gumroad: Providers.Gumroad,
    hubspot: Providers.HubSpot,
    huggingface: Providers.HuggingFace,
    kakao: Providers.Kakao,
    keycloak: Providers.Keycloak,
    kick: Providers.Kick,
    line: Providers.Line,
    linear: Providers.Linear,
    linkedin: Providers.LinkedIn,
    microsoft: Providers.Microsoft,
    naver: Providers.Naver,
    notion: Providers.Notion,
    okta: Providers.Okta,
    patreon: Providers.Patreon,
    paybin: Providers.Paybin,
    paypal: Providers.PayPal,
    polar: Providers.Polar,
    railway: Providers.Railway,
    reddit: Providers.Reddit,
    roblox: Providers.Roblox,
    salesforce: Providers.Salesforce,
    slack: Providers.Slack,
    spotify: Providers.Spotify,
    tiktok: Providers.TikTok,
    twitch: Providers.Twitch,
    twitter: Providers.Twitter,
    vercel: Providers.Vercel,
    vk: Providers.VK,
    wechat: Providers.WeChat,
    yandex: Providers.Yandex,
    zoom: Providers.Zoom
  }

  @doc "Built-in provider modules by name."
  @spec built_in() :: %{atom() => module()}
  def built_in, do: @built_in

  @doc "Builds the configured providers. Raises on unknown providers or invalid options."
  @spec build(keyword()) :: %{atom() => Provider.t()}
  def build(social_providers) do
    Map.new(social_providers, fn {id, options} -> {id, build_one(id, options)} end)
  end

  @doc """
  The provider called `name` for this request: from `social_providers`, else
  from `social_provider_for`. `nil` when neither has it. Raises when
  `social_provider_for` returns invalid options.
  """
  @spec fetch(Context.t(), String.t()) :: Provider.t() | nil
  def fetch(%Context{config: config} = ctx, name) do
    static = Enum.find(config.social_providers, fn {id, _provider} -> to_string(id) == name end)

    case static do
      {_id, provider} -> provider
      nil -> runtime(ctx, config.account[:social_provider_for], name)
    end
  end

  defp runtime(_ctx, nil, _name), do: nil

  defp runtime(ctx, fun, name) do
    case fun.(name, ctx) do
      nil -> nil
      options -> %{build_one(name, options) | runtime: true}
    end
  end

  defp build_one(id, options) do
    module = module(id, options[:provider])
    Code.ensure_loaded!(module)
    schema = Keyword.merge(Options.schema().schema, module.options_schema())
    Provider.new(id, module, NimbleOptions.validate!(options, schema))
  end

  defp module(id, nil), do: Map.get(@built_in, id) || raise(ArgumentError, unknown(id))
  defp module(_id, name) when is_map_key(@built_in, name), do: Map.fetch!(@built_in, name)
  defp module(_id, module), do: module

  defp unknown(id) do
    "unknown social provider #{inspect(id)}. Built in: #{inspect(Map.keys(@built_in))}. " <>
      "For others, pass `provider: YourModule` (see Authmk.OAuth.Provider)"
  end
end
