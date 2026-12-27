defmodule Authmk.URL do
  @moduledoc false
  # Builds links to auth endpoints and appends query params to redirect URLs.

  alias Authmk.Context

  @doc """
  Absolute URL of an auth endpoint: under the `endpoint_base_url` option's
  URL for this context, or `base_url` and `base_path`. `nil` query values
  are left out.
  """
  @spec endpoint(Context.t(), String.t(), keyword()) :: String.t()
  def endpoint(%Context{} = ctx, path, query \\ []),
    do: append_query(endpoint_base(ctx) <> path, query)

  defp endpoint_base(%Context{config: %{endpoint_base_url: base}} = ctx)
       when is_function(base, 1) do
    case base.(ctx) do
      "http" <> _ = url -> String.trim_trailing(url, "/")
      other -> raise ArgumentError, "endpoint_base_url must return a URL, got: #{inspect(other)}"
    end
  end

  defp endpoint_base(%Context{base_url: nil}) do
    raise ArgumentError,
          "no base URL for this call: set a base_url fallback for server-side use"
  end

  defp endpoint_base(%Context{base_url: base_url, config: config}),
    do: base_url <> config.base_path

  @doc """
  Appends query params to a URL that may already have some. Spaces become
  `%20`, not `+`: some providers (Cognito) only read the former.
  """
  @spec append_query(String.t(), keyword()) :: String.t()
  def append_query(url, query) do
    case Enum.reject(query, fn {_key, value} -> is_nil(value) end) do
      [] -> url
      query -> url <> separator(url) <> URI.encode_query(query, :rfc3986)
    end
  end

  defp separator(url), do: if(String.contains?(url, "?"), do: "&", else: "?")
end
