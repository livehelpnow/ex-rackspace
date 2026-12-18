defmodule Rackspace.Api.Identity do
  use Rackspace.Api.Base, service: :cloud_auth_service

  alias Rackspace.Config
  require Logger

  def request do
    auth =
      Rackspace.Config.get()
      |> validate_auth

    json =
      case auth[:password] do
        nil ->
          %{
            "auth" => %{
              "RAX-KSKEY:apiKeyCredentials" => %{
                "username" => auth[:username],
                "apiKey" => auth[:api_key]
              }
            }
          }

        passwd ->
          %{
            "auth" => %{
              "passwordCredentials" => %{
                "username" => to_string(auth[:username]),
                "password" => passwd
              }
            }
          }
      end
      |> Jason.encode!()

    # Never log the request body: it carries the password or api key.
    Logger.debug(
      "Rackspace identity: authenticating #{inspect(auth[:username])} " <>
        "with #{if auth[:password], do: "password", else: "api key"}"
    )

    resp =
      Req.post("https://identity.api.rackspacecloud.com/v2.0/tokens",
        body: json,
        headers: %{"user-agent" => "rackspace-ex", "content_type" => "application/json"},
        retry: false
      )

    case validate_resp(resp) do
      {:ok, resp} ->
        body =
          resp
          |> Map.get(:body)

        # Never log the response body: it carries the auth token and full service catalog.
        Logger.debug(
          "Rackspace identity: authenticated, token expires #{body["access"]["token"]["expires"]}, " <>
            "default region #{inspect(body["access"]["user"]["RAX-AUTH:defaultRegion"])}"
        )

        %{token: body["access"]["token"]["id"], expires_at: body["access"]["token"]["expires"]}
        |> Config.set()

        account = [id: body["access"]["user"]["id"], name: body["access"]["user"]["name"]]
        Application.put_env(:rackspace, :account, account)

        Application.put_env(
          :rackspace,
          :default_region,
          body["access"]["user"]["RAX-AUTH:defaultRegion"]
        )

        Enum.each(body["access"]["serviceCatalog"], fn %{"name" => name} = service ->
          Application.put_env(
            :rackspace,
            String.to_atom(Macro.underscore(name)),
            Enum.reduce(service, [], fn {k, v}, acc ->
              Keyword.put(acc, String.to_atom(k), v)
            end)
          )
        end)

        {:ok}

      {:error, error} ->
        {:error, error}
    end
  end

  def validate_auth(auth) do
    # Allowlist what is logged: after the first auth this map also holds :token.
    Logger.debug(
      "Rackspace auth config: username=#{inspect(auth[:username])} " <>
        "password_set=#{auth[:password] != nil} api_key_set=#{auth[:api_key] != nil}"
    )

    if auth[:username] == nil and
         (auth[:password] == nil or auth[:api_key] == nil) do
      raise """
        Rackspace config missing password or api key.
      """
    else
      auth
    end
  end
end
