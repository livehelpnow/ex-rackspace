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
         {:ok, _auth} <- get_auth() do
      region = opts[:region] || Application.get_env(:rackspace, :default_region)
      url = "#{base_url(region)}/#{path}?format=json"
      resp = request_get(url, opts)

      case validate_resp(resp) do
        {:ok, resp} ->
          resp
          |> Map.get(:body)
          |> Enum.reduce([], fn object, acc ->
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

        {:error, error} ->
          error
      end
    else
      {:error, error} -> error
    end
  end

  def get(container, object, opts \\ []) do
    with {:ok, path} <- object_path(container, object),
         {:ok, _auth} <- get_auth() do
      region = opts[:region] || Application.get_env(:rackspace, :default_region)
      url = "#{base_url(region)}/#{path}?format=json"
      resp = request_get(url, opts)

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

  def delete_multiple_objects(container, objects, opts \\ []) do
    with {:ok, paths} <- object_paths(container, objects),
         {:ok, _auth} <- get_auth() do
      region = opts[:region] || Application.get_env(:rackspace, :default_region)
      body = Enum.join(paths, "\n")
      url = "#{base_url(region)}?format=json&bulk-delete=true"
      resp = request_delete(url, [], %{content_type: "text/plain"}, body)

      case validate_resp(resp) do
        {:ok, resp} ->
          case resp.body do
            {:ok, body} -> {:ok, body["Number Deleted"]}
            {_, error} -> {:error, error}
          end

        {:error, error} ->
          error
      end
    else
      {:error, error} -> error
    end
  end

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
