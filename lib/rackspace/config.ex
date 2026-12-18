defmodule Rackspace.Config do
  @moduledoc """
  Holds the Rackspace credentials and the current auth token.

  It is a GenServer rather than an Agent so that `format_status` can redact the
  password, API key and token from crash reports, `:sys.get_status/1` and Observer.
  `get/0` still returns the real values, because the API modules need them.
  """
  use GenServer
  require Logger

  @secret_keys [:password, :api_key, :token]
  @redacted "[REDACTED]"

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
    GenServer.call(__MODULE__, :get)
  end

  @doc """
  Set Auth configuration values. Accepts a map or keyword list, merged into the current values.
  """
  def set(value) when is_list(value), do: set(Map.new(value))

  def set(value) when is_map(value) do
    GenServer.call(__MODULE__, {:set, value})
  end

  @doc """
  Get Auth configuration values in tuple format.
  """
  def get_tuples do
    case Rackspace.Config.get() do
      nil -> []
      tuples -> tuples |> Enum.map(fn {k, v} -> {k, to_charlist(v)} end)
    end
  end

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call(:get, _from, state), do: {:reply, state, state}
  def handle_call({:set, value}, _from, state), do: {:reply, :ok, Map.merge(state, value)}
  # Catch-all: a FunctionClauseError here would put the raw state, secrets included,
  # into the crash reason's stacktrace, where format_status cannot reach it.
  def handle_call(_request, _from, state), do: {:reply, {:error, :unknown_call}, state}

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
