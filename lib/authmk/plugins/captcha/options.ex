defmodule Authmk.Plugins.Captcha.Options do
  @moduledoc false

  @schema NimbleOptions.new!(
            provider: [
              type: {:or, [{:in, [:turnstile, :recaptcha, :hcaptcha, :captchafox]}, {:fun, 1}]},
              required: true,
              doc: "The provider, or a function of the context returning one."
            ],
            secret_key: [
              type: {:or, [:string, {:fun, 1}]},
              required: true,
              doc:
                "The secret key, or a function of the context returning one (`nil` turns the captcha off for that request)."
            ],
            site_key: [
              type: {:or, [:string, {:fun, 1}]},
              doc:
                "Sent to providers that check it (hCaptcha, CaptchaFox). Or a function of the context."
            ],
            endpoints: [
              type: {:list, :atom},
              default: [:sign_up_email, :sign_in_email, :request_password_reset],
              doc: "Endpoint names that need a captcha."
            ],
            min_score: [
              type: :float,
              default: 0.5,
              doc: "reCAPTCHA v3: the lowest score let through."
            ],
            verify_url: [type: :string, doc: "Overrides the provider's verification URL."]
          )

  def schema, do: @schema
end
