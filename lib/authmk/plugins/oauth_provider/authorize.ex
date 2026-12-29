defmodule Authmk.Plugins.OAuthProvider.Authorize do
  @moduledoc false
  # The authorization endpoint and the two pages it may stop at: sign-in
  # (then `/oauth2/continue`) and consent (then `/oauth2/consent`).
  #
  # Until the client's redirect URI is known to be registered, errors go to
  # authmk's error page, never to the URI (RFC 6749 4.1.2.1).

  alias Authmk.{Context, Crypto, Store, URL, Verification}
  alias Authmk.Plugins.JWT
  alias Authmk.Plugins.OAuthProvider.{Claims, Clients, Config, FormPost, PushedRequests, Requests}

  @request_purpose "oauth-authorize-request"
  @request_max_age 600
  @code_purpose "oauth-code"

  @doc "GET /oauth2/authorize, with the params or a pushed request's `request_uri`."
  def authorize(%Context{raw_params: params} = ctx) do
    with {:ok, params} <- request_params(ctx, params),
         {:ok, request} <- parse(ctx, params) do
      proceed(ctx, request)
    end
  end

  defp request_params(ctx, %{"request_uri" => request_uri} = params) do
    case PushedRequests.take(ctx, request_uri, params["client_id"]) do
      {:ok, pushed} -> {:ok, pushed}
      :error -> error_page(ctx, "invalid_request_uri", "The pushed request expired or was used")
    end
  end

  defp request_params(ctx, params) do
    if par_required?(ctx, params["client_id"]),
      do: error_page(ctx, "invalid_request", "Push the request to /oauth2/par first"),
      else: {:ok, params}
  end

  # For every client, or for those `client_options` says.
  defp par_required?(ctx, client_id) do
    case Clients.fetch(ctx, client_id) do
      nil -> Config.opts(ctx)[:require_pushed_authorization_requests]
      client -> Config.client_opts(ctx, client)[:require_pushed_authorization_requests]
    end
  end

  @doc "POST /oauth2/continue: after the sign-in page, with `oauth_query`."
  def continue(%Context{} = ctx) do
    with {:ok, request} <- signed_request(ctx) do
      proceed(ctx, request)
    end
    |> answer()
  end

  @doc """
  POST /oauth2/consent: the user's answer. `accept: false` sends the client
  `access_denied`. `scope` may narrow what was asked.
  """
  def consent(%Context{params: params, user: user} = ctx) do
    with {:ok, request} <- signed_request(ctx),
         {:ok, scopes} <- granted_scopes(request, params.scope) do
      if params.accept do
        :ok = save_consent(ctx, request.client, user, scopes)
        issue_code(ctx, %{request | scopes: scopes})
      else
        to_client(ctx, request, error(request, "access_denied", "The user said no"))
      end
    end
    |> answer()
  end

  # The pages call these with fetch: redirects become JSON to follow.
  defp answer({:redirect, url, ctx}), do: {:ok, %{redirect: true, url: url}, ctx}
  defp answer(other), do: other

  # Checks every param; afterwards the client and redirect URI are trusted.
  defp parse(ctx, params) do
    opts = opts(ctx)

    with {:ok, client} <- client(ctx, params["client_id"]),
         {:ok, redirect_uri} <- redirect_uri(ctx, client, params["redirect_uri"], opts) do
      request = %{
        client: client,
        client_id: client.client_id,
        redirect_uri: redirect_uri,
        # Text or nothing: `Requests.check/4` refuses the rest below.
        state: Requests.text(params["state"]),
        issuer: Config.issuer(ctx),
        scopes: [],
        nonce: params["nonce"],
        response_mode: if(params["response_mode"] == "form_post", do: "form_post", else: "query"),
        login_hint: Requests.text(params["login_hint"]),
        acr_values: Requests.text(params["acr_values"]),
        id_token_hint: Requests.text(params["id_token_hint"]),
        prompt: String.split(Requests.text(params["prompt"]) || "", " ", trim: true),
        max_age: Requests.max_age(params["max_age"]),
        signed_in_after: params["signed_in_after"],
        code_challenge: params["code_challenge"],
        code_challenge_method: params["code_challenge_method"],
        resource: params["resource"]
      }

      case Requests.check(ctx, client, params, opts) do
        {:ok, scopes} -> {:ok, %{request | scopes: scopes}}
        {:error, code, description} -> to_client(ctx, request, error(request, code, description))
      end
    end
  end

  # These errors can't be sent to the client: its redirect URI isn't
  # trusted yet.
  defp client(ctx, client_id) do
    case Clients.fetch(ctx, client_id) do
      nil -> error_page(ctx, "invalid_client", "Unknown client")
      client -> {:ok, client}
    end
  end

  defp redirect_uri(ctx, client, nil, _opts) do
    case Clients.list(client.redirect_uris) do
      [only] -> {:ok, only}
      _several -> error_page(ctx, "invalid_request", "redirect_uri is required")
    end
  end

  defp redirect_uri(ctx, client, uri, opts) do
    if Clients.redirect_uri_allowed?(client, uri, opts),
      do: {:ok, uri},
      else: error_page(ctx, "invalid_request", "redirect_uri isn't registered for this client")
  end

  # Signed in, recently enough, and consented: the code. Otherwise the
  # sign-in or consent page, or an error when the client said prompt=none.
  defp proceed(%Context{} = ctx, request) do
    cond do
      needs_sign_in?(ctx, request) and "none" in request.prompt ->
        to_client(ctx, request, error(request, "login_required", "The user isn't signed in"))

      needs_sign_in?(ctx, request) ->
        {:redirect, page(ctx, :login_page, request), ctx}

      not reference_allowed?(ctx, request.client) ->
        to_client(
          ctx,
          request,
          error(request, "access_denied", "This app is for its organization's members")
        )

      needs_consent?(ctx, request) and "none" in request.prompt ->
        to_client(ctx, request, error(request, "consent_required", "The user hasn't consented"))

      needs_consent?(ctx, request) ->
        {:redirect, page(ctx, :consent_page, request), ctx}

      true ->
        issue_code(ctx, request)
    end
  end

  # `prompt=login` and `max_age` ask for a recent sign-in. The request sent
  # to the sign-in page drops `prompt=login` but remembers when it was
  # made, so only a sign-in after that counts.
  defp needs_sign_in?(%Context{session: nil}, _request), do: true

  defp needs_sign_in?(%Context{session: session} = ctx, request) do
    auth_time = DateTime.to_unix(session.inserted_at)

    "login" in request.prompt or not hinted_user?(ctx, request.id_token_hint) or
      (is_integer(request.signed_in_after) and auth_time < request.signed_in_after) or
      (is_integer(request.max_age) and System.system_time(:second) - auth_time > request.max_age)
  end

  # An `id_token_hint` naming another user than the one signed in asks for
  # that user to sign in. One that isn't ours, or can't be read, is ignored.
  defp hinted_user?(_ctx, nil), do: true

  defp hinted_user?(%Context{user: user} = ctx, hint) do
    case JWT.verified_claims(ctx, hint) do
      {:ok, %{"iss" => iss, "sub" => sub} = claims} ->
        iss != Config.issuer(ctx) or sub == hinted_subject(ctx, user, claims["aud"])

      _unreadable ->
        true
    end
  end

  defp hinted_subject(ctx, user, aud) do
    case Clients.fetch(ctx, List.first(List.wrap(aud))) do
      nil -> Claims.subject(user)
      client -> Claims.subject(user, client, opts(ctx))
    end
  end

  # Clients owned by an organization (or other reference) may be limited to
  # its members.
  defp reference_allowed?(%Context{user: user} = ctx, %{reference_id: reference_id})
       when is_binary(reference_id) do
    case opts(ctx)[:reference_access] do
      nil -> true
      allowed? -> allowed?.(user, reference_id, ctx) == true
    end
  end

  defp reference_allowed?(_ctx, _client), do: true

  defp needs_consent?(%Context{user: user} = ctx, request) do
    "consent" in request.prompt or not granted?(ctx, request.client, user, request.scopes)
  end

  @doc """
  Whether the client may hold these scopes for the user: it skips consent,
  or the user's consent covers them. Checked again when a code is exchanged,
  since the user can revoke the consent in between.
  """
  def granted?(ctx, client, user, scopes),
    do: Clients.trusted?(ctx, client) or consented?(ctx, client, user, scopes)

  defp consented?(ctx, client, user, scopes) do
    case Store.get_by(ctx, :oauth_consent, oauth_client_id: client.id, user_id: user.id) do
      nil -> false
      consent -> Enum.all?(scopes, &(&1 in Clients.list(consent.scopes)))
    end
  end

  defp save_consent(ctx, client, user, scopes) do
    result =
      case Store.get_by(ctx, :oauth_consent, oauth_client_id: client.id, user_id: user.id) do
        nil ->
          Store.insert(ctx, :oauth_consent, %{
            oauth_client_id: client.id,
            user_id: user.id,
            scopes: Enum.join(scopes, " "),
            reference_id: client.reference_id
          })

        consent ->
          all = Enum.uniq(Clients.list(consent.scopes) ++ scopes)
          Store.update(ctx, :oauth_consent, consent, %{scopes: Enum.join(all, " ")})
      end

    with {:ok, _consent} <- result, do: :ok
  end

  defp issue_code(%Context{user: user, session: session} = ctx, request) do
    data = %{
      "client_id" => request.client_id,
      "redirect_uri" => request.redirect_uri,
      "scopes" => request.scopes,
      "user_id" => to_string(user.id),
      "session_id" => to_string(session.id),
      "auth_time" => DateTime.to_unix(session.inserted_at),
      "nonce" => request.nonce,
      "code_challenge" => request.code_challenge,
      "resource" => request.resource
    }

    data = Map.merge(data, authentication(ctx, request))

    expires_in = Config.client_opts(ctx, request.client)[:code_expires_in]
    {:ok, code} = Verification.create(ctx, @code_purpose, data, expires_in)

    to_client(ctx, request, code: code, state: request.state, iss: request.issuer)
  end

  # How the user signed in (`acr`, `amr`), as the app's
  # `authentication_context` says, for the ID token.
  defp authentication(ctx, request) do
    case opts(ctx)[:authentication_context] do
      nil ->
        %{}

      fun ->
        context =
          fun.(
            %{
              user: ctx.user,
              session: ctx.session,
              client: request.client,
              acr_values: String.split(request.acr_values || "", " ", trim: true)
            },
            ctx
          ) || %{}

        %{"acr" => context[:acr], "amr" => context[:amr]}
    end
  end

  # The answer, in the redirect URI's query or posted to it.
  defp to_client(ctx, %{response_mode: "form_post"} = request, params),
    do: {:redirect, FormPost.url(ctx, request.redirect_uri, params), ctx}

  defp to_client(ctx, request, params),
    do: {:redirect, URL.append_query(request.redirect_uri, params), ctx}

  @doc "Takes an authorization code: its data, once, or `:error`."
  def consume_code(ctx, code) do
    case Verification.consume(ctx, @code_purpose, code) do
      {:ok, data} -> {:ok, data}
      _invalid -> :error
    end
  end

  # The sign-in or consent page, with the request signed so it comes back
  # unchanged.
  defp page(%Context{config: config} = ctx, page, request) do
    params = %{
      "client_id" => request.client_id,
      "redirect_uri" => request.redirect_uri,
      "scope" => Enum.join(request.scopes, " "),
      "state" => request.state,
      "nonce" => request.nonce,
      "response_mode" => request.response_mode,
      "login_hint" => request.login_hint,
      "acr_values" => request.acr_values,
      "id_token_hint" => request.id_token_hint,
      "prompt" => Enum.join(request.prompt -- ["login"], " "),
      "max_age" => request.max_age,
      "code_challenge" => request.code_challenge,
      "code_challenge_method" => request.code_challenge_method,
      "signed_in_after" => signed_in_after(request),
      "resource" => request.resource,
      "response_type" => "code",
      # The request continues only in the tenant it was made in.
      "tenant" => ctx.tenant,
      "exp" => System.system_time(:second) + @request_max_age
    }

    signed = Crypto.sign(config, @request_purpose, JSON.encode!(params))

    URL.append_query(Config.page(ctx, page),
      client_id: request.client_id,
      scope: params["scope"],
      login_hint: request.login_hint,
      acr_values: request.acr_values,
      oauth_query: signed
    )
  end

  defp signed_in_after(request) do
    if "login" in request.prompt,
      do: System.system_time(:second),
      else: request.signed_in_after
  end

  defp signed_request(%Context{config: config, params: params} = ctx) do
    with {:ok, json} <- Crypto.verify(config, @request_purpose, params.oauth_query),
         {:ok, %{"exp" => exp} = request_params} when is_integer(exp) <- JSON.decode(json),
         true <- exp > System.system_time(:second),
         true <- request_params["tenant"] == ctx.tenant do
      parse(ctx, request_params)
    else
      _invalid ->
        {:error,
         Authmk.Error.custom(:invalid_oauth_query, 400, "The request expired or was changed")}
    end
  end

  defp granted_scopes(request, nil), do: {:ok, request.scopes}

  defp granted_scopes(request, scope) do
    scopes = String.split(scope, " ", trim: true)

    if scopes != [] and Enum.all?(scopes, &(&1 in request.scopes)),
      do: {:ok, scopes},
      else:
        {:error, Authmk.Error.custom(:invalid_scope, 400, "Only scopes asked for can be granted")}
  end

  defp error(request, code, description),
    do: [error: code, error_description: description, state: request.state, iss: request.issuer]

  defp error_page(ctx, code, description) do
    {:redirect, URL.endpoint(ctx, "/error", error: code, error_description: description), ctx}
  end

  defp opts(ctx), do: Config.opts(ctx)
end
