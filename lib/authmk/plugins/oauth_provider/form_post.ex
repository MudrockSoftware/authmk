defmodule Authmk.Plugins.OAuthProvider.FormPost do
  @moduledoc false
  # `response_mode=form_post` (OAuth 2.0 Form Post Response Mode): the
  # answer to an authorization request goes to the client in a form posted
  # by the browser, not in the redirect URI's query, so codes stay out of
  # its URLs, history and logs.
  #
  # Answers can come from JSON endpoints (`/oauth2/continue`), which can't
  # send a page. So they all go through `/oauth2/form-post`, with the answer
  # encrypted and valid for a minute, and that page posts it.

  alias Authmk.{Context, Crypto, URL}
  alias Authmk.Plugins.OAuthProvider.Config

  @purpose "oauth-form-post"
  @max_age 60

  @doc "Where to send the browser for `params` to reach `redirect_uri` by POST."
  def url(%Context{config: config} = ctx, redirect_uri, params) do
    answer = %{
      "redirect_uri" => redirect_uri,
      "params" => params |> Enum.reject(&is_nil(elem(&1, 1))) |> Map.new(),
      "exp" => System.system_time(:second) + @max_age
    }

    ctx
    |> Config.endpoint_url(:oauth2_form_post, "/oauth2/form-post")
    |> URL.append_query(response: Crypto.encrypt(config, @purpose, JSON.encode!(answer)))
  end

  @doc "GET /oauth2/form-post: the page posting the answer."
  def render(%Context{config: config, raw_params: params} = ctx) do
    with response when is_binary(response) <- params["response"],
         {:ok, json} <- Crypto.decrypt(config, @purpose, response),
         {:ok, %{"redirect_uri" => uri, "params" => fields, "exp" => exp}} <- JSON.decode(json),
         true <- exp > System.system_time(:second) do
      {:html, 200, page(uri, fields), headers(ctx)}
    else
      _invalid ->
        {:error, Authmk.Error.custom(:invalid_response, 400, "The answer expired or was changed")}
    end
  end

  defp page(uri, fields) do
    inputs =
      Enum.map_join(fields, "\n", fn {name, value} ->
        ~s(<input type="hidden" name="#{escape(name)}" value="#{escape(value)}">)
      end)

    """
    <!DOCTYPE html>
    <html><head><meta charset="utf-8"><title>Continue</title></head>
    <body onload="document.forms[0].submit()">
    <form method="post" action="#{escape(uri)}">
    #{inputs}
    <noscript><button type="submit">Continue</button></noscript>
    </form>
    </body></html>
    """
  end

  defp headers(ctx) do
    ctx
    |> Context.put_resp_header("cache-control", "no-store")
    |> Context.put_resp_header("referrer-policy", "no-referrer")
    |> Context.put_resp_header("x-frame-options", "DENY")
    |> Context.put_resp_header("content-security-policy", "frame-ancestors 'none'")
  end

  defp escape(text), do: text |> to_string() |> Plug.HTML.html_escape()
end
