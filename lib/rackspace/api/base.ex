defmodule Rackspace.Api.Base do
  @moduledoc ~S"""
  Base module for service access.

  It should be used as base module for any concrete implementation of specific service.
  When used, in module you need to specify which service it is implmenting so some function may now
  how to read configuration received from rackspace. For instance, base_url(region) is using service keyword
  to find what is the base url for such service

  Possible services are:
  - `:autoscale`
  - `:cloud_servers_open_stack`
  - `:cloud_backup`
  - `:cloud_big_data`
  - `:cloud_block_storage`
  - `:cloud_databases`
  - `:cloud_dns`
  - `:cloud_feeds`
  - `:cloud_files`
  - `:cloud_files_cdn`
  - `:cloud_images`
  - `:cloud_load_balancers`
  - `:cloud_metrics`
  - `:cloud_monitoring`
  - `:cloud_networks`
  - `:cloud_orchestration`
  - `:cloud_queues`
  - `:cloud_sites`
  - `:rack_cdn`
  - `:rackconnect`

  ## Examples
    ```elixir
    defmodule Rackspace.Api.CloudFiles.Container
      defstruct name: nil, count: 0, bytes: 0
      use Rackspace.Api.Base, service: :cloud_files

      def list([region: region]) do
        url = "#{base_url(region)}?format=json"
        # ... use url in HTTPotion
      end
    end
    ```
  """

  @doc """
  Validates a container name and percent-encodes it as a single URL path segment.

  Returns `{:ok, encoded}`, or `{:error, %Rackspace.Error{}}` when the name is empty,
  contains `/`, or is a `.`/`..` dot segment (which could address the account instead).
  """
  def container_path(container) do
    with {:ok, name} <- name_to_string(container, "container"),
         :ok <- check_segment(name, "container") do
      if String.contains?(name, "/") do
        invalid("container", name, "must not contain \"/\"")
      else
        {:ok, encode_segment(name)}
      end
    end
  end

  @doc """
  Validates container and object names and builds the encoded `container/object` URL path.

  `/` inside an object name is kept as a literal separator (Cloud Files pseudo-folders);
  every other reserved character is percent-encoded. Empty names and `.`/`..` segments
  are rejected so a crafted name cannot address a different container or object.
  """
  def object_path(container, object) do
    with {:ok, container} <- container_path(container),
         {:ok, name} <- name_to_string(object, "object"),
         {:ok, segments} <- object_segments(name) do
      {:ok, container <> "/" <> Enum.map_join(segments, "/", &encode_segment/1)}
    end
  end

  defp object_segments(name) do
    segments = String.split(name, "/")

    if Enum.any?(segments, &(&1 in [".", ".."])) do
      invalid("object", name, "must not contain \".\" or \"..\" path segments")
    else
      {:ok, segments}
    end
  end

  defp name_to_string(name, kind) when is_binary(name) or is_atom(name) or is_integer(name) do
    case to_string(name) do
      "" -> invalid(kind, name, "must not be empty")
      name -> {:ok, name}
    end
  end

  defp name_to_string(name, kind), do: invalid(kind, name, "must be a string")

  defp check_segment(name, kind) when name in [".", ".."],
    do: invalid(kind, name, "must not be \".\" or \"..\"")

  defp check_segment(_name, _kind), do: :ok

  defp encode_segment(segment), do: URI.encode(segment, &URI.char_unreserved?/1)

  @doc false
  # Items of a decoded JSON listing. An empty container or account answers 204 with an
  # empty body; a listing served with a non-JSON content type is still a JSON string.
  def listing_items(items) when is_list(items), do: {:ok, items}
  def listing_items(body) when body in [nil, ""], do: {:ok, []}

  def listing_items(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, items} when is_list(items) ->
        {:ok, items}

      _ ->
        {:error, %Rackspace.Error{code: 0, message: "unexpected listing body: #{inspect(body)}"}}
    end
  end

  def listing_items(body),
    do: {:error, %Rackspace.Error{code: 0, message: "unexpected listing body: #{inspect(body)}"}}

  defp invalid(kind, name, reason) do
    {:error,
     %Rackspace.Error{code: 0, message: "invalid #{kind} name #{inspect(name)}: #{reason}"}}
  end

  defmacro __using__(service: service) do
    quote do
      import unquote(__MODULE__)
      require Logger

      defp base_url(region, opts \\ []) do
        Application.get_env(:rackspace, unquote(service))
        |> Keyword.get(:endpoints)
        |> Enum.find(fn ep -> String.downcase(ep["region"]) == String.downcase(region) end)
        |> Map.get("publicURL")
      end

      # {:ok, %{token: token}} or {:error, %Rackspace.Error{}}; never raises. Public
      # functions call this before base_url/1, since the service catalog only exists
      # after a successful auth. Rackspace.Config refreshes serially, 5 minutes early.
      defp get_auth do
        with {:ok, token} <- Rackspace.Config.token(), do: {:ok, %{token: token}}
      end

      # Sends a request with the current token. On a 401 (the token was revoked or
      # expired early) it drops that token and sends the request once more with a new
      # one. Bodies here are binaries, so a resend is safe, and a 401 means Rackspace
      # did not act on the first attempt.
      defp authorized(send_request) do
        with {:ok, token} <- Rackspace.Config.token() do
          case send_request.(token) do
            {:ok, %Req.Response{status: 401}} ->
              Rackspace.Config.invalidate_token(token)
              with {:ok, new_token} <- Rackspace.Config.token(), do: send_request.(new_token)

            response ->
              response
          end
        end
      end

      defp request_timeout(opts) do
        timeout = Application.get_env(:rackspace, :timeout) || 5_000
        Keyword.get(opts, :timout, timeout)
      end

      defp validate_resp(resp) do
        case resp do
          {:ok, %Req.Response{status: status_code} = data}
          when status_code >= 200 and status_code <= 300 ->
            {:ok, data}

          {:ok, %Req.Response{status: status_code, body: message}} ->
            # validation and conflict errors in case 4XX errors and 500 should have empty body
            {:error, %Rackspace.Error{code: status_code, message: message}}

          # Auth errors from Rackspace.Config.token/0 pass through with their code intact.
          {:error, %Rackspace.Error{} = error} ->
            {:error, error}

          {:error, exception} ->
            {:error, %Rackspace.Error{code: 0, message: Exception.message(exception)}}
        end
      end

      defp request_get(url, params \\ [], opts \\ []) do
        timeout = request_timeout(opts)
        url = url |> query_params(params)

        authorized(fn token ->
          # raw: true (Object.get only) returns the stored bytes untouched. Without it Req
          # decodes by content type: JSON to maps, zip/tar unpacked, gzip decompressed.
          Req.get(url,
            headers: %{"x-auth-token" => token, "content-type" => "application/json"},
            retry: false,
            receive_timeout: timeout,
            raw: Keyword.get(opts, :raw, false)
          )
        end)
      end

      defp request_post(url, body \\ <<>>, params \\ [], opts \\ []) do
        timeout = request_timeout(opts)
        url = url |> query_params(params)

        authorized(fn token ->
          Req.post(url,
            body: body,
            headers: %{"x-auth-token" => token},
            retry: false,
            receive_timeout: timeout
          )
        end)
      end

      defp request_put(url, body \\ <<>>, params \\ [], opts \\ []) do
        timeout = request_timeout(opts)
        expire_at = Keyword.get(params, :expire_at, 63_072_000)
        url = url |> query_params(params)

        headers =
          if expire_at == nil do
            %{"Content-Length" => params[:length], "Content-Type" => params[:content_type]}
          else
            %{
              "x-delete-after" => expire_at,
              "Content-Length" => params[:length],
              "Content-Type" => params[:content_type]
            }
          end

        authorized(fn token ->
          Req.put(url,
            headers: Map.put(headers, "x-auth-token", token),
            body: body,
            retry: false,
            receive_timeout: timeout
          )
        end)
      end

      defp request_delete(url, params \\ [], opts \\ [], body \\ <<>>) do
        content_type = opts[:content_type] || "application/json"
        accept = opts[:accept] || "application/json"
        timeout = request_timeout(opts)
        url = url |> query_params(params)

        authorized(fn token ->
          Req.delete(url,
            body: body,
            headers: %{
              "x-auth-token" => token,
              "accept" => accept,
              "content-type" => content_type
            },
            retry: false,
            receive_timeout: timeout
          )
        end)
      end

      defp query_params(url, params) do
        Enum.reduce(params, url, fn {k, v}, acc ->
          "#{acc}&#{URI.encode_www_form(to_string(k))}=#{URI.encode_www_form(to_string(v))}"
        end)
      end
    end
  end
end
