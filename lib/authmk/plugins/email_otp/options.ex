defmodule Authmk.Plugins.EmailOTP.Options do
  @moduledoc false

  @types [:sign_in, :email_verification, :forget_password, :change_email]

  @schema NimbleOptions.new!(
            send_otp: [
              type: {:fun, 2},
              required: true,
              doc:
                "Sends a code by email: called with `%{email: email, otp: code, type: type}` (`:sign_in`, `:email_verification`, `:forget_password` or `:change_email`) and the context."
            ],
            types: [
              type: {:list, {:in, @types}},
              default: @types,
              doc:
                "The code types this plugin handles. Endpoints for other types are left out, and they can't be sent or checked."
            ],
            otp_length: [type: :pos_integer, default: 6],
            expires_in: [type: :pos_integer, default: 300, doc: "Seconds a code lasts."],
            allowed_attempts: [
              type: :pos_integer,
              default: 3,
              doc: "Wrong guesses before a code stops working."
            ],
            disable_sign_up: [
              type: :boolean,
              default: false,
              doc: "Codes only sign in existing users."
            ],
            override_default_email_verification: [
              type: :boolean,
              default: false,
              doc:
                "Email verification sends a code instead of a link, wherever authmk would send the link."
            ],
            min_password_length: [type: :pos_integer, default: 8],
            max_password_length: [type: :pos_integer, default: 128]
          )

  def schema, do: @schema

  def types, do: @types
end
