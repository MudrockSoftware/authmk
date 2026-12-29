defmodule Authmk.Options.Schemas do
  @moduledoc false

  @day 86_400

  @compile_schema NimbleOptions.new!(
                    otp_app: [type: :atom, required: true, doc: "Your OTP application."],
                    repo: [type: :atom, required: true, doc: "Your Ecto repo."],
                    plugins: [
                      type: {:list, {:or, [:atom, {:tuple, [:atom, :keyword_list]}]}},
                      default: [],
                      doc: "Plugins, as `Module` or `{Module, opts}`."
                    ],
                    schema: [
                      type: :keyword_list,
                      default: [],
                      doc:
                        "Per-model config: `:table`, `:module`, `:fields` (renames), `:additional_fields`."
                    ],
                    table_naming: [type: {:in, [:plural, :singular]}, default: :plural],
                    table_prefix: [type: :string, default: ""],
                    primary_key: [
                      type: Authmk.Schema.PrimaryKey.option_type(),
                      default: :binary_id,
                      doc: "Default primary key kind. See `Authmk.Schema.PrimaryKey`."
                    ]
                  )

  @runtime_schema NimbleOptions.new!(
                    base_url: [
                      type:
                        {:or,
                         [
                           :string,
                           {:keyword_list,
                            [
                              allowed_hosts: [type: {:list, :string}, required: true],
                              protocol: [type: {:in, [:auto, "http", "https"]}, default: :auto],
                              fallback: [type: :string]
                            ]}
                         ]},
                      required: true,
                      doc:
                        "Public URL of your app, like `\"https://example.com\"`, or an allow list of hosts. See `Authmk.BaseURL`."
                    ],
                    base_path: [
                      type: :string,
                      default: "/auth",
                      doc: "Where the auth router is mounted."
                    ],
                    secret: [
                      type: :string,
                      doc:
                        "At least 32 random characters. Defaults to the `AUTHMK_SECRET` environment variable."
                    ],
                    secrets: [
                      type: {:list, {:tuple, [:non_neg_integer, :string]}},
                      doc:
                        "Versioned secrets for rotation, newest first. Defaults to `AUTHMK_SECRETS`."
                    ],
                    tenant: [
                      type: {:fun, 1},
                      doc:
                        "`fn conn -> tenant_id | nil end`: the tenant a request is for, such as an organization picked by the path or host. It is on the context as `tenant`, for plugins that keep data per tenant (`Authmk.Plugins.OAuthProvider` and `Authmk.Plugins.JWT` with `tenants: true`). It must return a string or `nil`."
                    ],
                    endpoint_base_url: [
                      type: {:fun, 1},
                      doc:
                        "`fn ctx -> url end`: where authmk's endpoints are for this request, for every endpoint URL it builds (links in emails, social and SSO redirect URIs, SAML and SCIM URLs, the JWKS URL, the OAuth provider's endpoints, the error page), like `\"https://example.com/orgs/acme/auth\"`. For apps that serve authmk under each tenant's own path. The OAuth provider's issuer does not follow it: set `issuer`. Defaults to `base_url` followed by `base_path`."
                    ],
                    app_name: [type: :string, default: "authmk"],
                    social_providers: [
                      type: :keyword_list,
                      default: [],
                      doc: "Social sign-in providers. See `Authmk.OAuth.Providers`."
                    ],
                    account: [
                      type: :keyword_list,
                      default: [],
                      keys: [
                        store_state: [
                          type: {:in, [:cookie, :database]},
                          default: :cookie,
                          doc:
                            "Where in-progress social sign-ins are kept. See `Authmk.OAuth.State`."
                        ],
                        encrypt_oauth_tokens: [
                          type: :boolean,
                          default: true,
                          doc:
                            "Encrypt stored OAuth tokens (AES-GCM). Tokens stored in the clear before still read."
                        ],
                        update_account_on_sign_in: [type: :boolean, default: true],
                        social_provider_for: [
                          type: {:fun, 2},
                          doc:
                            "`fn name, ctx -> keyword | nil end`: the options of a provider that isn't in `social_providers`, for this request; `nil` when there's none. See \"Providers chosen at runtime\" in `Authmk.OAuth.Providers`."
                        ],
                        account_linking: [
                          type: :keyword_list,
                          default: [],
                          doc: "See `Authmk.OAuth.Accounts`.",
                          keys: [
                            enabled: [type: :boolean, default: true],
                            trusted_providers: [type: {:list, :atom}, default: []],
                            allow_different_emails: [type: :boolean, default: false],
                            allow_unlinking_all: [type: :boolean, default: false],
                            require_local_email_verified: [type: :boolean, default: true]
                          ]
                        ]
                      ]
                    ],
                    errors: [
                      type: :keyword_list,
                      default: [],
                      keys: [
                        rescue: [
                          type: :boolean,
                          default: true,
                          doc:
                            "Answer crashes with a JSON `internal_error`. `false` re-raises them to your Plug or Phoenix error handling."
                        ],
                        error_url: [
                          type: :string,
                          doc:
                            "Where redirect flows send users on errors. Defaults to authmk's `/error` page."
                        ],
                        page: [
                          type: {:tuple, [:atom, :atom]},
                          doc:
                            "Your own template for the `/error` page, as `{module, function}`. authmk calls `module.function(data, ctx)` and serves the HTML (a binary or iodata) it returns, with status 400 and the page's security headers. `data` is what authmk's page gets: `:code`, `:message`, `:app_name`, `:home`, `:logo_url`, `:primary_color` and `:primary_content_color` (see `Authmk.Branding`). Escape everything you put in the HTML: `:code` and `:message` come from the request. If it raises, authmk logs the error and serves its own page."
                        ]
                      ]
                    ],
                    secondary_storage: [
                      type: {:or, [:atom, {:tuple, [:atom, :keyword_list]}]},
                      doc:
                        "`Authmk.Storage.ETS`, `{Authmk.Storage.Redis, conn: ...}` or your own `Authmk.Storage`."
                    ],
                    verification: [
                      type: :keyword_list,
                      default: [],
                      keys: [
                        store_in_database: [
                          type: :boolean,
                          default: false,
                          doc:
                            "With secondary storage, also keep verification tokens in the database."
                        ]
                      ]
                    ],
                    trusted_origins: [
                      type: {:list, :string},
                      default: [],
                      doc: "Extra origins allowed to send requests and receive redirects."
                    ],
                    cors: [
                      type: :keyword_list,
                      default: [],
                      doc:
                        "CORS for browser apps on other origins (SPAs, Tauri, Capacitor). With `trusted_origins: true`, requests from origins in `trusted_origins` get CORS headers with credentials (cookies), so the app can read authmk's answers. Other origins never do.",
                      keys: [
                        trusted_origins: [type: :boolean, default: false]
                      ]
                    ],
                    disabled_paths: [
                      type: {:list, :string},
                      default: [],
                      doc: "Endpoint paths to turn off."
                    ],
                    background: [
                      type:
                        {:or,
                         [{:in, [:task, :inline]}, {:tuple, [{:in, [:oban]}, :keyword_list]}]},
                      default: :task,
                      doc:
                        "Run emails and other side work in a supervised task, inline, or as Oban jobs (`{:oban, name: Oban, queue: :default}`). See `Authmk.Background`."
                    ],
                    password_hasher: [type: :atom, default: Authmk.Password.Argon2],
                    legacy_password_hashers: [
                      type: {:list, :atom},
                      default: [],
                      doc:
                        "Hashers for passwords imported from another system, like `[Authmk.Password.PBKDF2]`. Each needs `handles?/1`. A hash one of them handles is checked by it, and replaced with a `password_hasher` hash once the password is right."
                    ],
                    find_many_limit: [type: :pos_integer, default: 100],
                    email_verification: [
                      type: :keyword_list,
                      default: [],
                      keys: [
                        send_on_sign_up: [type: :boolean, default: false],
                        send_on_sign_in: [type: :boolean, default: false],
                        auto_sign_in_after_verification: [type: :boolean, default: false],
                        expires_in: [type: :pos_integer, default: 3600]
                      ]
                    ],
                    session: [
                      type: :keyword_list,
                      default: [],
                      keys: [
                        expires_in: [type: :pos_integer, default: 7 * @day],
                        update_age: [type: :pos_integer, default: @day],
                        fresh_age: [
                          type: :non_neg_integer,
                          default: @day,
                          doc: "`0` disables the check."
                        ],
                        disable_refresh: [type: :boolean, default: false],
                        stateless: [
                          type: :boolean,
                          default: false,
                          doc:
                            "Keep sessions nowhere on the server: the cache cookie is the session. See `Authmk.SessionStore`."
                        ],
                        store_in_database: [
                          type: :boolean,
                          default: false,
                          doc: "With secondary storage, also keep sessions in the database."
                        ],
                        preserve_in_database: [
                          type: :boolean,
                          default: false,
                          doc:
                            "Keep revoked sessions' database rows, marked ended, instead of deleting them."
                        ],
                        defer_refresh: [
                          type: :boolean,
                          default: false,
                          doc:
                            "Keep `GET /get-session` read-only; it reports `needs_refresh` and `POST /get-session` refreshes."
                        ],
                        cookie_cache: [
                          type: :keyword_list,
                          default: [],
                          doc: "See `Authmk.CookieCache`.",
                          keys: [
                            enabled: [type: :boolean, default: false],
                            max_age: [type: :pos_integer, default: 300, doc: "Seconds."],
                            strategy: [
                              type: {:in, [:signed, :encrypted, :jwt, :jwt_jwks]},
                              default: :signed,
                              doc: "See `Authmk.CookieCache`."
                            ],
                            version: [
                              type: {:or, [:string, {:fun, 1}]},
                              default: "1",
                              doc:
                                "Change it to invalidate every cache (and every stateless session). A function of the user returns that user's version, to invalidate theirs."
                            ]
                          ]
                        ]
                      ]
                    ],
                    user: [
                      type: :keyword_list,
                      default: [],
                      keys: [
                        change_email: [
                          type: :keyword_list,
                          default: [],
                          keys: [
                            enabled: [type: :boolean, default: false],
                            confirm_current_email: [
                              type: :boolean,
                              default: false,
                              doc: "Confirm from the current address before mailing the new one."
                            ]
                          ]
                        ],
                        delete_user: [
                          type: :keyword_list,
                          default: [],
                          keys: [
                            enabled: [type: :boolean, default: false],
                            verify_with_email: [type: :boolean, default: false],
                            expires_in: [type: :pos_integer, default: @day]
                          ]
                        ]
                      ]
                    ],
                    cookies: [
                      type: :keyword_list,
                      default: [],
                      keys: [
                        prefix: [type: :string, default: "authmk"],
                        secure: [type: {:in, [:auto, true, false]}, default: :auto],
                        same_site: [type: {:in, ["Lax", "Strict", "None"]}, default: "Lax"],
                        domain: [type: :string],
                        session_token: [
                          type: :keyword_list,
                          doc: "Overrides for the session_token cookie.",
                          keys: [
                            name: [type: :string],
                            same_site: [type: {:in, ["Lax", "Strict", "None"]}],
                            domain: [type: :string]
                          ]
                        ],
                        session_data: [
                          type: :keyword_list,
                          doc: "Overrides for the session_data cookie.",
                          keys: [
                            name: [type: :string],
                            same_site: [type: {:in, ["Lax", "Strict", "None"]}],
                            domain: [type: :string]
                          ]
                        ],
                        dont_remember: [
                          type: :keyword_list,
                          doc: "Overrides for the dont_remember cookie.",
                          keys: [
                            name: [type: :string],
                            same_site: [type: {:in, ["Lax", "Strict", "None"]}],
                            domain: [type: :string]
                          ]
                        ]
                      ]
                    ],
                    rate_limit: [
                      type: :keyword_list,
                      default: [],
                      keys: [
                        enabled: [type: :boolean, default: true],
                        window: [type: :pos_integer, default: 10, doc: "Seconds."],
                        storage: [
                          type: {:in, [:memory, :secondary_storage, :database]},
                          default: :memory,
                          doc: "`:database` needs `Authmk.Plugins.DatabaseRateLimit`."
                        ],
                        max: [type: :pos_integer, default: 100],
                        rules: [
                          type: {:map, :string, {:or, [{:in, [false]}, :keyword_list]}},
                          default: %{},
                          doc:
                            ~s(Per-path rules, like `%{"/sign-in/email" => [window: 60, max: 5]}`, or `false`.)
                        ]
                      ]
                    ],
                    advanced: [
                      type: :keyword_list,
                      default: [],
                      keys: [
                        ip_address_headers: [
                          type: {:list, :string},
                          default: [],
                          doc:
                            "Headers holding the client IP, like `x-forwarded-for`. Only set this behind a trusted proxy."
                        ],
                        disable_ip_tracking: [type: :boolean, default: false],
                        disable_origin_check: [type: :boolean, default: false],
                        http_options: [
                          type: :keyword_list,
                          default: [],
                          doc:
                            "Extra `Req` options for outbound requests to OAuth providers, like a test stub."
                        ],
                        validate_schema: [
                          type: :boolean,
                          default: false,
                          doc:
                            "Check at startup that the database has every table and column. See `Authmk.SchemaCheck`."
                        ]
                      ]
                    ]
                  )

  def compile, do: @compile_schema
  def runtime, do: @runtime_schema
end
