defmodule Authmk.PaymentWebhookEventsTest do
  # What each payment provider can send or answer besides the usual: other
  # events, unreadable bodies, every status it has, being down; and billing
  # accounts of organizations.
  use Authmk.EmulationCase, async: true

  alias Authmk.Payments
  alias Authmk.Plugins.{Chargebee, Commet, Organization, Polar}
  alias Authmk.Test.FakeBilling

  @moduletag :capture_log

  @secret "whsec_" <> Base.encode64("provider webhook key")
  @standard_key "provider webhook key"

  for {name, {module, own}} <- [
        PolarAuth: {Authmk.Plugins.Polar, server: :sandbox},
        DodoAuth: {Authmk.Plugins.DodoPayments, environment: :test},
        CreemAuth: {Authmk.Plugins.Creem, environment: :test},
        ChargebeeAuth: {Authmk.Plugins.Chargebee, site: "acme-test"},
        CommetAuth: {Authmk.Plugins.Commet, []},
        PlainSecretAuth:
          {Authmk.Plugins.Polar, server: :sandbox, webhook_secret: "a secret without a prefix"},
        BrokenSecretAuth:
          {Authmk.Plugins.Polar, server: :sandbox, webhook_secret: "whsec_not base64!"}
      ] do
    defmodule Module.concat(__MODULE__, name) do
      use Authmk,
        otp_app: :authmk,
        repo: Authmk.Test.Repo,
        base_url: "http://localhost:4000",
        background: :inline,
        rate_limit: [enabled: false],
        advanced: [http_options: [plug: {Req.Test, __MODULE__}]],
        plugins: [
          Authmk.Plugins.EmailPassword,
          Authmk.Plugins.Organization,
          {module,
           Keyword.merge(
             [
               api_key: "provider-key",
               webhook_secret: "whsec_" <> Base.encode64("provider webhook key"),
               organizations: true,
               authorize_reference: &Authmk.PaymentWebhookEventsTest.authorize/4,
               plans: [[name: "pro", id: "prod_pro"], [name: "team", id: "prod_team"]]
             ],
             own
           )}
        ]
    end
  end

  alias __MODULE__.{
    BrokenSecretAuth,
    ChargebeeAuth,
    CommetAuth,
    CreemAuth,
    DodoAuth,
    PlainSecretAuth,
    PolarAuth
  }

  # The app decides who bills an organization; authmk still checks that it exists.
  def authorize(_user, _organization_id, _action, _ctx), do: true

  @providers [PolarAuth, DodoAuth, CreemAuth, ChargebeeAuth, CommetAuth]

  # Every provider's API: makes customer "cus_1" and a checkout, and keeps
  # subscriptions under :subscription. With :down set, nobody answers; with
  # :refuse, it says no.
  defp provider(auth) do
    test = self()
    {:ok, state} = Agent.start_link(fn -> %{} end)

    Req.Test.stub(auth, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:billing_request, conn.method, conn.request_path, body})

      cond do
        FakeBilling.get(state, :down) ->
          Req.Test.transport_error(conn, :econnrefused)

        FakeBilling.get(state, :refuse) ->
          Req.Test.json(Plug.Conn.put_status(conn, 422), %{"error" => "no"})

        true ->
          Req.Test.json(conn, answer(auth, conn.method, conn.request_path, state))
      end
    end)

    state
  end

  defp answer(ChargebeeAuth, "GET", _path, state),
    do: %{"subscription" => FakeBilling.get(state, :subscription)}

  defp answer(_auth, "GET", _path, state), do: FakeBilling.get(state, :subscription)

  defp answer(ChargebeeAuth, "POST", path, state) do
    cond do
      String.ends_with?(path, "/customers") -> %{"customer" => %{"id" => "cus_1"}}
      path =~ "hosted_pages" -> %{"hosted_page" => %{"url" => "https://pay.example/1"}}
      true -> %{"subscription" => FakeBilling.get(state, :subscription)}
    end
  end

  defp answer(CommetAuth, "POST", path, state) do
    if String.ends_with?(path, "/customers"),
      do: %{"id" => "cus_1"},
      else: FakeBilling.get(state, :checkout) || %{"checkoutUrl" => "https://pay.example/1"}
  end

  defp answer(_auth, "POST", _path, _state) do
    %{
      "id" => "cus_1",
      "customer_id" => "cus_1",
      "url" => "https://pay.example/1",
      "checkout_url" => "https://pay.example/1"
    }
  end

  defp subscription(ChargebeeAuth, status),
    do: %{
      "id" => "sub_1",
      "customer_id" => "cus_1",
      "status" => status,
      "subscription_items" => [%{"item_price_id" => "prod_pro", "quantity" => 1}]
    }

  defp subscription(CommetAuth, status),
    do: %{
      "id" => "sub_1",
      "customerId" => "cus_1",
      "status" => status,
      "plan" => %{"id" => "prod_pro"}
    }

  defp subscription(DodoAuth, status),
    do: %{
      "subscription_id" => "sub_1",
      "customer" => %{"customer_id" => "cus_1"},
      "status" => status,
      "product_id" => "prod_pro"
    }

  defp subscription(CreemAuth, status),
    do: %{
      "id" => "sub_1",
      "customer" => %{"id" => "cus_1"},
      "status" => status,
      "product" => %{"id" => "prod_pro"}
    }

  defp subscription(_polar, status),
    do: %{
      "id" => "sub_1",
      "customer_id" => "cus_1",
      "status" => status,
      "product_id" => "prod_pro"
    }

  defp event(ChargebeeAuth),
    do: %{
      "event_type" => "subscription_changed",
      "content" => %{"subscription" => %{"id" => "sub_1"}}
    }

  defp event(CommetAuth),
    do: %{"event" => "subscription.updated", "data" => %{"subscriptionId" => "sub_1"}}

  defp event(DodoAuth),
    do: %{"type" => "subscription.updated", "data" => %{"subscription_id" => "sub_1"}}

  defp event(CreemAuth),
    do: %{"eventType" => "subscription.update", "object" => %{"id" => "sub_1"}}

  defp event(_polar), do: %{"type" => "subscription.updated", "data" => %{"id" => "sub_1"}}

  # Signed the way each provider signs.
  defp headers(ChargebeeAuth, _body),
    do: [{"authorization", "Basic " <> Base.encode64(@secret)}]

  defp headers(CommetAuth, body), do: [{"x-commet-signature", hex(body)}]
  defp headers(CreemAuth, body), do: [{"creem-signature", hex(body)}]
  defp headers(_standard, body), do: FakeBilling.standard_headers(body, @standard_key)

  defp hex(body),
    do: :crypto.mac(:hmac, :sha256, @secret, body) |> Base.encode16(case: :lower)

  defp send_webhook(auth, %{} = event), do: send_webhook(auth, JSON.encode!(event))
  defp send_webhook(auth, body), do: FakeBilling.webhook(auth, body, headers(auth, body))

  defp checkout(browser, params \\ %{}) do
    {browser, conn} =
      post(
        browser,
        "/billing/checkout",
        Map.merge(%{plan: "pro", success_url: "/done"}, params)
      )

    {browser, json(conn)}
  end

  # Signed up, with a billing account ("cus_1") from a first checkout.
  defp customer(browser, attrs \\ %{}) do
    {browser, user} = sign_up(browser, attrs)
    {browser, %{"url" => "https://pay.example/1"}} = checkout(browser)
    {browser, user}
  end

  defp organization(auth, user, id_or_slug \\ "acme") do
    {:ok, organization} =
      Organization.create_organization(auth, %{name: "Acme", slug: id_or_slug}, user["id"])

    to_string(organization.id)
  end

  for auth <- @providers do
    describe "#{inspect(auth)} webhooks" do
      @describetag auth: auth

      test "events about anything else are taken and ask the provider nothing", %{auth: auth} do
        provider(auth)

        for body <- [%{}, %{"type" => "invoice.paid"}, %{"event_type" => "customer_created"}] do
          assert send_webhook(auth, body).status == 200
        end

        refute_received {:billing_request, _method, _path, _body}
      end

      test "a signed body that isn't JSON is refused", %{auth: auth} do
        provider(auth)
        assert send_webhook(auth, "{not json").status == 400
        refute_received {:billing_request, _method, _path, _body}
      end

      test "with the provider down it's refused, and saved when sent again", %{
        auth: auth,
        browser: browser
      } do
        state = provider(auth)
        {_browser, user} = customer(browser)
        FakeBilling.put(state, :subscription, subscription(auth, "active"))

        FakeBilling.put(state, :down, true)
        assert send_webhook(auth, event(auth)).status == 400
        assert Payments.subscriptions(auth, user["id"]) == []

        FakeBilling.put(state, :down, false)
        assert send_webhook(auth, event(auth)).status == 200

        assert [%{plan: "pro", status: "active"}] = Payments.subscriptions(auth, user["id"])
      end

      test "users are told the provider is down, or said no, and no more", %{
        auth: auth,
        browser: browser
      } do
        state = provider(auth)
        {browser, _user} = sign_up(browser)

        FakeBilling.put(state, :down, true)
        {browser, answer} = checkout(browser)
        assert answer["error"]["code"] == "payment_provider_unavailable"

        FakeBilling.put(state, :down, false)
        FakeBilling.put(state, :refuse, true)
        {browser, answer} = checkout(browser)
        assert answer["error"]["code"] == "payment_provider_error"

        FakeBilling.put(state, :refuse, false)
        assert {_browser, %{"url" => "https://pay.example/1"}} = checkout(browser)
      end
    end
  end

  # Each provider's own words for a subscription, and ours. Only the active
  # ones give access.
  for {auth, statuses} <- [
        {PolarAuth, [{"incomplete_expired", "canceled"}, {"past_due", "past_due"}]},
        {DodoAuth,
         [
           {"pending", "incomplete"},
           {"active", "active"},
           {"on_hold", "past_due"},
           {"expired", "canceled"},
           {"failed", "canceled"}
         ]},
        {CreemAuth, [{"scheduled_cancel", "active"}, {"past_due", "past_due"}]},
        {ChargebeeAuth,
         [
           {"future", "incomplete"},
           {"in_trial", "trialing"},
           {"active", "active"},
           {"transferred", "canceled"}
         ]},
        {CommetAuth,
         [{"draft", "incomplete"}, {"pending_payment", "incomplete"}, {"active", "active"}]}
      ] do
    @tag auth: auth
    test "#{inspect(auth)}: its statuses", %{auth: auth, browser: browser} do
      state = provider(auth)
      {browser, _user} = customer(browser)

      for {theirs, ours} <- unquote(statuses) do
        FakeBilling.put(state, :subscription, subscription(auth, theirs))
        assert send_webhook(auth, event(auth)).status == 200

        {_browser, conn} = get(browser, "/billing/subscriptions")
        assert [%{"status" => ^ours, "active" => active}] = json(conn)
        assert active == ours in ["active", "trialing"], theirs
      end
    end
  end

  describe "Creem's checkout.completed" do
    @describetag auth: CreemAuth

    test "names the subscription by id, as an object, or has none", %{browser: browser} do
      state = provider(CreemAuth)
      {_browser, user} = customer(browser)
      completed = &%{"eventType" => "checkout.completed", "object" => %{"subscription" => &1}}

      # A one-time purchase.
      assert send_webhook(CreemAuth, completed.(nil)).status == 200
      assert Payments.subscriptions(CreemAuth, user["id"]) == []

      FakeBilling.put(state, :subscription, subscription(CreemAuth, "active"))
      assert send_webhook(CreemAuth, completed.("sub_1")).status == 200
      assert [%{status: "active"}] = Payments.subscriptions(CreemAuth, user["id"])

      FakeBilling.put(state, :subscription, subscription(CreemAuth, "canceled"))
      assert send_webhook(CreemAuth, completed.(%{"id" => "sub_1"})).status == 200
      assert [%{status: "canceled"}] = Payments.subscriptions(CreemAuth, user["id"])
    end
  end

  describe "Chargebee" do
    @describetag auth: ChargebeeAuth

    test "webhooks without Basic auth are refused", %{browser: _browser} do
      provider(ChargebeeAuth)
      body = JSON.encode!(event(ChargebeeAuth))

      for headers <- [[], [{"authorization", "Bearer " <> @secret}]] do
        assert FakeBilling.webhook(ChargebeeAuth, body, headers).status == 400
      end

      refute_received {:billing_request, _method, _path, _body}
    end

    test "customers by first and last name; a plan without a trial; one seat", %{
      browser: browser
    } do
      state = provider(ChargebeeAuth)
      {_browser, user} = customer(browser, %{name: "Ada King Lovelace"})

      assert_received {:billing_request, "POST", "/api/v2/customers", form}

      assert %{"first_name" => "Ada", "last_name" => "King Lovelace"} = URI.decode_query(form)

      # The item price's own trial is off too: the plan has none.
      assert_received {:billing_request, "POST", "/api/v2/hosted_pages/checkout_new_for_items",
                       form}

      assert URI.decode_query(form)["subscription[trial_end]"] == "0"

      FakeBilling.put(state, :subscription, subscription(ChargebeeAuth, "active"))
      assert send_webhook(ChargebeeAuth, event(ChargebeeAuth)).status == 200
      [%{id: id}] = Payments.subscriptions(ChargebeeAuth, user["id"])

      # Flat-fee prices take no quantity.
      assert {:ok, _subscription} = Payments.change_plan(ChargebeeAuth, id, "team")

      assert_received {:billing_request, "POST", "/api/v2/subscriptions/sub_1/update_for_items",
                       form}

      assert URI.decode_query(form) == %{"subscription_items[item_price_id][0]" => "prod_team"}
    end

    test "the site is a name, not a host" do
      for site <- ["acme.evil.example", "acme/..", "", "Acme"] do
        assert_raise ArgumentError, ~r/must be a site name/, fn ->
          Chargebee.init(
            site: site,
            api_key: "key",
            webhook_secret: "user:password",
            plans: [[name: "pro", id: "prod_pro"]]
          )
        end
      end
    end
  end

  describe "Commet" do
    @describetag auth: CommetAuth

    test "seats need a seat feature; nothing to pay goes straight on", %{browser: browser} do
      state = provider(CommetAuth)
      {browser, _user} = sign_up(browser)

      {browser, answer} = checkout(browser, %{seats: 3})
      assert answer["error"]["code"] == "invalid_seats"

      # A free plan: on already, there's no checkout to go to.
      FakeBilling.put(state, :checkout, %{"id" => "sub_1", "status" => "active"})
      {_browser, answer} = checkout(browser)
      assert answer["url"] =~ ~r{/done$}
    end

    test "usage needs a billing account", %{browser: browser} do
      provider(CommetAuth)
      {browser, user} = sign_up(browser)

      assert {:error, %{code: :no_billing_customer}} =
               Commet.track(CommetAuth, user["id"], "api_calls")

      refute_received {:billing_request, _method, _path, _body}

      {_browser, _answer} = checkout(browser)
      assert :ok = Commet.track(CommetAuth, user["id"], "api_calls")
      assert_received {:billing_request, "POST", "/api/v1/usage/events", body}

      assert JSON.decode!(body) ==
               %{"featureCode" => "api_calls", "customerId" => "cus_1", "value" => 1}
    end

    test "an organization named by our id: its subscription, not its owner's", %{
      browser: browser
    } do
      state = provider(CommetAuth)
      {_browser, user} = sign_up(browser)
      org_id = organization(CommetAuth, user)

      subscription = %{subscription(CommetAuth, "active") | "customerId" => "org_" <> org_id}
      FakeBilling.put(state, :subscription, subscription)
      assert send_webhook(CommetAuth, event(CommetAuth)).status == 200

      assert [%{plan: "pro", reference_type: "organization"}] =
               Payments.subscriptions(CommetAuth, {:organization, org_id})

      assert Payments.subscriptions(CommetAuth, user["id"]) == []
    end

    test "a plan change Commet turns down changes nothing", %{browser: browser} do
      state = provider(CommetAuth)
      {_browser, user} = customer(browser)
      FakeBilling.put(state, :subscription, subscription(CommetAuth, "active"))
      assert send_webhook(CommetAuth, event(CommetAuth)).status == 200
      [%{id: id}] = Payments.subscriptions(CommetAuth, user["id"])

      FakeBilling.put(state, :refuse, true)

      assert {:error, %{code: :payment_provider_error}} =
               Payments.change_plan(CommetAuth, id, "team")

      assert [%{plan: "pro"}] = Payments.subscriptions(CommetAuth, user["id"])
    end
  end

  describe "Polar" do
    @describetag auth: PolarAuth

    test "a customer made before is found by our id", %{browser: browser} do
      test = self()

      Req.Test.stub(PolarAuth, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:billing_request, conn.method, conn.request_path, body})

        case {conn.method, conn.request_path} do
          {"POST", "/v1/customers/"} ->
            Req.Test.json(Plug.Conn.put_status(conn, 422), %{"detail" => "external_id is taken"})

          {"GET", "/v1/customers/external/" <> _id} ->
            Req.Test.json(conn, %{"id" => "cus_before"})

          {"POST", "/v1/checkouts/"} ->
            Req.Test.json(conn, %{"url" => "https://pay.example/1"})
        end
      end)

      {browser, user} = sign_up(browser)
      assert {_browser, %{"url" => "https://pay.example/1"}} = checkout(browser)

      external = "/v1/customers/external/user_" <> user["id"]
      assert_received {:billing_request, "GET", ^external, _body}
      assert_received {:billing_request, "POST", "/v1/checkouts/", body}
      assert JSON.decode!(body)["customer_id"] == "cus_before"
    end

    test "organizations are customers of their own", %{browser: browser} do
      provider(PolarAuth)
      {browser, user} = sign_up(browser)
      org_id = organization(PolarAuth, user)

      assert {_browser, %{"url" => _url}} = checkout(browser, %{reference_id: org_id})
      assert_received {:billing_request, "POST", "/v1/customers/", body}

      assert %{"external_id" => "org_" <> ^org_id, "name" => "Acme"} = JSON.decode!(body)

      assert :ok = Polar.track(PolarAuth, {:organization, org_id}, "export")
      assert_received {:billing_request, "POST", "/v1/events/ingest", body}

      assert [%{"name" => "export", "external_customer_id" => "org_" <> ^org_id}] =
               JSON.decode!(body)["events"]
    end

    test "the app's yes doesn't make an organization exist", %{browser: browser} do
      provider(PolarAuth)
      {browser, _user} = sign_up(browser)

      for id <- [Ecto.UUID.generate(), "not-an-id"] do
        {_browser, answer} = checkout(browser, %{reference_id: id})
        assert answer["error"]["code"] == "forbidden"
      end

      refute_received {:billing_request, _method, _path, _body}
    end

    # Older secrets are the HMAC key as they are, whatever they look like.
    for {auth, secret} <- [
          {PlainSecretAuth, "a secret without a prefix"},
          {BrokenSecretAuth, "whsec_not base64!"}
        ] do
      @tag auth: auth
      test "#{inspect(auth)} signs with the whole secret only", %{auth: auth} do
        provider(auth)
        body = JSON.encode!(%{"type" => "order.paid"})

        good = FakeBilling.standard_headers(body, unquote(secret))
        assert FakeBilling.webhook(auth, body, good).status == 200

        for key <- ["", "not base64!", @standard_key] do
          bad = FakeBilling.standard_headers(body, key)
          assert FakeBilling.webhook(auth, body, bad).status == 400
        end
      end
    end
  end
end
