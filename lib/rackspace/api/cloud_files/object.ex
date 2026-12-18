defmodule Rackspace.Api.CloudFiles.Object do
  defstruct container: nil,
            bytes: 0,
            content_type: nil,
            content_encoding: nil,
            hash: nil,
            last_modified: nil,
            name: nil,
            metadata: [],
            data: <<>>

  require Logger
  use Rackspace.Api.Base, service: :cloud_files

  def list(container, opts \\ []) do
    with {:ok, path} <- container_path(container),
         {:ok, _auth} <- get_auth(),
         region = opts[:region] || Application.get_env(:rackspace, :default_region),
         url = "#{base_url(region)}/#{path}?format=json",
         {:ok, data} <- validate_resp(request_get(url, opts)),
         {:ok, items} <- listing_items(data.body) do
      Enum.reduce(items, [], fn object, acc ->
        [
          %__MODULE__{
            container: container,
            name: object["name"],
            bytes: object["bytes"],
            content_type: object["content_type"]
          }
          | acc
        ]
      end)
    else
      {:error, error} -> error
    end
  end

  def get(container, object, opts \\ []) do
    with {:ok, path} <- object_path(container, object),
         {:ok, _auth} <- get_auth() do
      region = opts[:region] || Application.get_env(:rackspace, :default_region)
      url = "#{base_url(region)}/#{path}?format=json"
      resp = request_get(url, opts, raw: true)

      case validate_resp(resp) do
        {:ok, resp} ->
          headers = resp.headers |> Enum.into(%{})

          metadata =
            Enum.filter(headers, fn {k, _v} ->
              to_string(k) |> String.starts_with?("x-container-meta")
            end)

          bytes =
            case headers["content-length"] do
              nil ->
                nil

              value when is_list(value) ->
                {bytes, _} = Integer.parse(List.first(value))
                bytes

              value ->
                {bytes, _} = Integer.parse(value)
                bytes
            end

          %__MODULE__{
            container: container,
            name: object,
            data: resp.body,
            hash: headers["etag"],
            content_type: headers["content-type"],
            content_encoding: headers["content-encoding"],
            bytes: bytes,
            last_modified: headers["last-modified"],
            metadata: metadata
          }

        {:error, error} ->
          error
      end
    else
      {:error, error} -> error
    end
  end

  def put(container, name, data, opts \\ []) do
    with {:ok, path} <- object_path(container, name),
         {:ok, _auth} <- get_auth() do
      region = opts[:region] || Application.get_env(:rackspace, :default_region)
      url = "#{base_url(region)}/#{path}?format=json"
      resp = request_put(url, data, opts)

      case validate_resp(resp) do
        {:ok, _} -> {:ok, :created}
        {:error, error} -> error
      end
    else
      {:error, error} -> error
    end
  end

  def delete(container, object, opts \\ []) do
    with {:ok, path} <- object_path(container, object),
         {:ok, _auth} <- get_auth() do
      region = opts[:region] || Application.get_env(:rackspace, :default_region)
      url = "#{base_url(region)}/#{path}?format=json"
      resp = request_delete(url)

      case validate_resp(resp) do
        {:ok, _} -> {:ok, :deleted}
        {:error, error} -> error
      end
    else
      {:error, error} -> error
    end
  end

  # Cloud Files accepts at most this many objects per bulk-delete request.
  @bulk_delete_limit 10_000

  @doc """
  Deletes `objects` from `container` using the Cloud Files bulk-delete API.

  Returns `{:ok, number_deleted}`. Objects that do not exist are not an error. Lists
  longer than #{@bulk_delete_limit} are sent as several requests; if one fails, its
  `%Rackspace.Error{}` is returned, and objects deleted by earlier requests stay deleted.
  """
  def delete_multiple_objects(container, objects, opts \\ []) do
    with {:ok, paths} <- object_paths(container, objects),
         {:ok, _auth} <- get_auth() do
      region = opts[:region] || Application.get_env(:rackspace, :default_region)
      url = "#{base_url(region)}?format=json&bulk-delete=true"
      delete_opts = Keyword.put(opts, :content_type, "text/plain")

      paths
      |> Enum.chunk_every(@bulk_delete_limit)
      |> Enum.reduce_while({:ok, 0}, fn chunk, {:ok, total} ->
        case bulk_delete(url, chunk, delete_opts) do
          {:ok, deleted} -> {:cont, {:ok, total + deleted}}
          {:error, error} -> {:halt, error}
        end
      end)
    else
      {:error, error} -> error
    end
  end

  defp bulk_delete(url, paths, opts) do
    with {:ok, resp} <- validate_resp(request_delete(url, [], opts, Enum.join(paths, "\n"))) do
      bulk_delete_result(resp.body)
    end
  end

  # Swift answers 200 even when deletions fail; the real outcome is in the JSON body.
  defp bulk_delete_result(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) ->
        bulk_delete_result(decoded)

      _ ->
        {:error,
         %Rackspace.Error{code: 0, message: "unexpected bulk delete body: #{inspect(body)}"}}
    end
  end

  defp bulk_delete_result(%{"Number Deleted" => deleted} = body) do
    status = response_status_code(body["Response Status"])

    if body["Errors"] in [nil, []] and status in 200..299 do
      {:ok, deleted}
    else
      {:error, %Rackspace.Error{code: status, message: body}}
    end
  end

  defp bulk_delete_result(body),
    do:
      {:error,
       %Rackspace.Error{code: 0, message: "unexpected bulk delete body: #{inspect(body)}"}}

  # "Response Status" is a status line such as "200 OK" or "400 Bad Request".
  defp response_status_code(status_line) when is_binary(status_line) do
    case Integer.parse(status_line) do
      {code, _} -> code
      :error -> 0
    end
  end

  defp response_status_code(_), do: 0

  # Encodes and validates every name; the first invalid one aborts the whole bulk delete.
  defp object_paths(container, objects) do
    objects
    |> Enum.reduce_while({:ok, []}, fn object, {:ok, acc} ->
      case object_path(container, object) do
        {:ok, path} -> {:cont, {:ok, [path | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, paths} -> {:ok, Enum.reverse(paths)}
      error -> error
    end
  end
end
