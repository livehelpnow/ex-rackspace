defmodule Rackspace.Config do
  @moduledoc """
  Holds the Rackspace credentials and the current auth token.

  It is a GenServer rather than an Agent so that `format_status` can redact the
  password, API key and token from crash reports, `:sys.get_status/1` and Observer.
  `get/0` still returns the real values, because the API modules need them.

  It also owns token refresh. `token/0` runs inside this process, so when a token
  expires under load, one caller authenticates and the others queue behind it and
  get the new token, instead of every process calling the identity API at once.
  """
  use GenServer
  require Logger

  @secret_keys [:password, :api_key, :token]
  @redacted "[REDACTED]"

  # Refresh this long before the token's stated expiry, so requests in flight don't
  # reach Rackspace with a token that expired on the way.
  @refresh_margin_seconds 300
  # After a failed refresh, give callers that same error for this long instead of
  # calling the identity API again, so an outage doesn't become a queue of retries.
  @failure_backoff_ms 1_000
  # Long enough to cover the identity request's own connect and receive timeouts.
  @call_timeout 60_000

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, opts},
      type: :worker,
      restart: :permanent
    }
  end

  def start_link() do
    config = Application.get_env(:rackspace, :api)
    username = config[:username] || System.get_env("RS_USERNAME")
    password = config[:password] || System.get_env("RS_PASSWORD")
    api_key = config[:api_key] || System.get_env("RS_API_KEY")

    GenServer.start_link(
      __MODULE__,
      %{username: username, password: password, api_key: api_key},
      name: __MODULE__
    )
  end

  @doc """
  Get Auth configuration values.
  """
  def get do
    GenServer.call(__MODULE__, :get, @call_timeout)
  end

  @doc """
  Set Auth configuration values. Accepts a map or keyword list, merged into the current values.
  """
  def set(value) when is_list(value), do: set(Map.new(value))

  def set(value) when is_map(value) do
    GenServer.call(__MODULE__, {:set, value}, @call_timeout)
  end

  @doc """
  Returns `{:ok, token}`, authenticating first if there is no token or it expires
  within #{@refresh_margin_seconds} seconds. Returns `{:error, %Rackspace.Error{}}`
  if authentication fails. Never raises.
  """
  def token, do: call(:token)

  @doc """
  Authenticates now, even if the current token is still valid.
  Returns `{:ok}` or `{:error, %Rackspace.Error{}}`.
  """
  def refresh do
    case call(:refresh) do
      {:ok, _token} -> {:ok}
      error -> error
    end
  end

  @doc """
  Drops `token` after Rackspace rejected it with a 401, so the next `token/0` call
  authenticates again. Does nothing if the token has already been replaced, so many
  processes reporting the same rejected token trigger only one refresh.
  """
  def invalidate_token(token), do: call({:invalidate_token, token})

  # Every call can wait behind an identity request running in this process, so none
  # use GenServer's default 5s timeout. These return an error instead of exiting.
  defp call(request) do
    GenServer.call(__MODULE__, request, @call_timeout)
  catch
    :exit, reason ->
      {:error, %Rackspace.Error{code: 0, message: "auth unavailable: #{inspect(reason)}"}}
  end

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call(:get, _from, state), do: {:reply, state, state}
  def handle_call({:set, value}, _from, state), do: {:reply, :ok, Map.merge(state, value)}

  def handle_call(:token, _from, state) do
    cond do
      token_fresh?(state) -> {:reply, {:ok, state.token}, state}
      error = recent_failure(state) -> {:reply, {:error, error}, state}
      true -> authenticate(state)
    end
  end

  def handle_call(:refresh, _from, state), do: authenticate(state)

  def handle_call({:invalidate_token, token}, _from, state) do
    if state[:token] == token,
      do: {:reply, :ok, Map.put(state, :token, nil)},
      else: {:reply, :ok, state}
  end

  # Catch-all: a FunctionClauseError here would put the raw state, secrets included,
  # into the crash reason's stacktrace, where format_status cannot reach it.
  def handle_call(_request, _from, state), do: {:reply, {:error, :unknown_call}, state}

  # Runs the identity request in this process, so concurrent callers wait for it.
  # Identity.authenticate/1 must not call back into this module (it would deadlock),
  # and nothing it raises may crash this process, which would drop runtime credentials.
  defp authenticate(state) do
    result =
      try do
        Rackspace.Api.Identity.authenticate(state)
      rescue
        e -> {:error, %Rackspace.Error{code: 0, message: "auth failed: #{Exception.message(e)}"}}
      end

    case result do
      {:ok, %{token: token} = auth} when is_binary(token) ->
        state = state |> Map.merge(auth) |> Map.delete(:auth_failure)
        {:reply, {:ok, token}, state}

      {:ok, _no_token} ->
        failed(state, %Rackspace.Error{code: 0, message: "token_expired"})

      {:error, %Rackspace.Error{} = error} ->
        failed(state, error)

      {:error, other} ->
        failed(state, %Rackspace.Error{code: 0, message: inspect(other)})
    end
  end

  defp failed(state, error) do
    now = System.monotonic_time(:millisecond)
    {:reply, {:error, error}, Map.put(state, :auth_failure, {now, error})}
  end

  defp recent_failure(state) do
    with {failed_at, error} <- state[:auth_failure],
         true <- System.monotonic_time(:millisecond) - failed_at < @failure_backoff_ms do
      error
    else
      _ -> nil
    end
  end

  # A token set without an expiry (for example through set/1) is trusted as before.
  # An expiry that can't be parsed counts as expired, so it gets refreshed.
  defp token_fresh?(%{token: token} = state) when is_binary(token) do
    case state[:expires_at] do
      nil ->
        true

      expires_at ->
        case DateTime.from_iso8601(expires_at) do
          {:ok, expires, _offset} ->
            DateTime.diff(expires, DateTime.utc_now()) > @refresh_margin_seconds

          _ ->
            false
        end
    end
  end

  defp token_fresh?(_state), do: false

  # OTP 25+: covers crash reports, :sys.get_status/1 and Observer.
  @impl true
  def format_status(status) do
    status
    |> redact_field(:state, &redact/1)
    |> redact_field(:message, &redact_message/1)
    # The sys debug log can record raw messages and state.
    |> redact_field(:log, fn _ -> [] end)
  end

  # OTP < 25 fallback; ignored when format_status/1 is exported.
  @impl true
  def format_status(_reason, [_pdict, state]), do: [data: [{~c"State", redact(state)}]]

  defp redact_field(status, key, fun) do
    if Map.has_key?(status, key), do: Map.update!(status, key, fun), else: status
  end

  defp redact_message({:"$gen_call", from, {:set, value}}),
    do: {:"$gen_call", from, {:set, redact(value)}}

  defp redact_message(message), do: message

  # Unset secrets stay nil, so a report still shows which credentials are missing.
  defp redact(map) when is_map(map) do
    Map.new(map, fn
      {key, value} when key in @secret_keys and not is_nil(value) -> {key, @redacted}
      pair -> pair
    end)
  end

  defp redact(other), do: other
end
