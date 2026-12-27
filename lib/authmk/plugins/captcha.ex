defmodule Authmk.Plugins.Captcha do
  @moduledoc """
  Captchas on the endpoints bots like: Cloudflare Turnstile, Google
  reCAPTCHA (v2 and v3), hCaptcha and CaptchaFox.

      use Authmk,
        plugins: [
          Authmk.Plugins.EmailPassword,
          {Authmk.Plugins.Captcha, provider: :turnstile, secret_key: System.fetch_env!("TURNSTILE_SECRET")}
        ],
        ...

  The client sends the widget's token in the `x-captcha-response` header,
  or, from a plain HTML form, in the field the provider's widget adds
  (`cf-turnstile-response`, `g-recaptcha-response`, `h-captcha-response`,
  `cf-captcha-response`) or a `captcha_response` field.
  Requests to the protected `endpoints` without it are refused
  (`captcha_required`), and so are those the provider turns down
  (`captcha_failed`) or, with reCAPTCHA v3, that score below `min_score`.
  When the provider can't be reached, the request is refused too
  (`captcha_unavailable`): bots don't get through an outage.

  For apps with several tenants, `provider`, `secret_key` and `site_key`
  also take a function of the `Authmk.Context`, so each tenant can have its
  own keys. A `secret_key` function that returns `nil` turns the captcha off
  for that request.

  ## Options

  #{NimbleOptions.docs(Authmk.Plugins.Captcha.Options.schema())}
  """

  use Authmk.Plugin

  alias Authmk.{Context, Error, Request}
  alias Authmk.OAuth.HTTP
  alias Authmk.Plugins.Captcha.Options

  @header "x-captcha-response"

  # The fields the providers' widgets add to a form, and a generic one.
  @fields %{
    turnstile: "cf-turnstile-response",
    recaptcha: "g-recaptcha-response",
    hcaptcha: "h-captcha-response",
    captchafox: "cf-captcha-response"
  }
  @generic_field "captcha_response"

  @verify_urls %{
    turnstile: "https://challenges.cloudflare.com/turnstile/v0/siteverify",
    recaptcha: "https://www.google.com/recaptcha/api/siteverify",
    hcaptcha: "https://api.hcaptcha.com/siteverify",
    captchafox: "https://api.captchafox.com/siteverify"
  }

  @impl true
  def init(opts), do: NimbleOptions.validate!(opts, Options.schema())

  @impl true
  def before_endpoint(endpoint, %Context{} = ctx) do
    opts = opts(ctx)

    with true <- endpoint in opts[:endpoints],
         %{secret_key: secret} = settings when is_binary(secret) <- settings(ctx, opts) do
      case token(ctx, settings.provider) do
        nil -> {:halt, error(:captcha_required)}
        token -> verify(ctx, opts, settings, token)
      end
    else
      _not_protected -> {:cont, ctx}
    end
  end

  # This request's provider and keys: fixed, or from functions of the context.
  defp settings(ctx, opts) do
    %{
      provider: resolve(opts[:provider], ctx),
      secret_key: resolve(opts[:secret_key], ctx),
      site_key: resolve(opts[:site_key], ctx)
    }
  end

  defp resolve(value, ctx) when is_function(value, 1), do: value.(ctx)
  defp resolve(value, _ctx), do: value

  # The header first, then the form fields.
  defp token(%Context{conn: conn, raw_params: params}, provider) do
    header = Plug.Conn.get_req_header(conn, @header)
    fields = [@fields[provider], @generic_field]

    [List.first(header) | Enum.map(fields, &field(params, &1))]
    |> Enum.find(&(is_binary(&1) and &1 != ""))
  end

  defp field(params, name) when is_map(params), do: params[name]
  defp field(_params, _name), do: nil

  defp verify(ctx, opts, settings, token) do
    form =
      [secret: settings.secret_key, response: token, remoteip: Request.client_ip(ctx)] ++
        if(settings.site_key, do: [sitekey: settings.site_key], else: [])

    url = opts[:verify_url] || @verify_urls[settings.provider]

    case url && HTTP.post_form(ctx, url, form) do
      {:ok, 200, %{"success" => true} = answer} -> check_score(ctx, opts, answer)
      {:ok, 200, %{"success" => false}} -> {:halt, error(:captcha_failed)}
      _unreachable_or_odd -> {:halt, error(:captcha_unavailable)}
    end
  end

  # reCAPTCHA v3 scores requests from 0 (bot) to 1 (human); v2 has no score.
  defp check_score(ctx, opts, answer) do
    case answer do
      %{"score" => score} when is_number(score) ->
        if score >= opts[:min_score], do: {:cont, ctx}, else: {:halt, error(:captcha_failed)}

      _no_score ->
        {:cont, ctx}
    end
  end

  defp opts(ctx), do: Context.plugin_opts(ctx, __MODULE__)

  defp error(:captcha_required), do: Error.custom(:captcha_required, 400, "Complete the captcha")
  defp error(:captcha_failed), do: Error.custom(:captcha_failed, 403, "The captcha wasn't solved")

  defp error(:captcha_unavailable),
    do: Error.custom(:captcha_unavailable, 503, "The captcha couldn't be checked; try again")
end
