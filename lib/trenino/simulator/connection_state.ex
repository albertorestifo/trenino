defmodule Trenino.Simulator.ConnectionState do
  @moduledoc """
  Represents the state of a simulator connection.

  This struct tracks the current connection status, any errors, the
  simulator backend (`Trenino.Simulator.Backend` implementation) and its
  handle when connected. The handle lives in `client` for historical
  reasons: for the TSW backend it is a `%Trenino.Simulator.Client{}`.
  """

  alias Trenino.Simulator.Backend
  alias Trenino.Simulator.Client

  @type status :: :disconnected | :connecting | :connected | :error | :needs_config
  @type error_reason :: :invalid_key | :connection_failed | :timeout | term()

  @type t :: %__MODULE__{
          status: status(),
          backend: module(),
          client: Backend.handle() | nil,
          last_error: error_reason() | nil,
          last_check: DateTime.t() | nil,
          info: map() | nil,
          health_failures: non_neg_integer(),
          retry_attempt: non_neg_integer(),
          next_retry_at: DateTime.t() | nil
        }

  defstruct status: :needs_config,
            backend: Backend.TSW,
            client: nil,
            last_error: nil,
            last_check: nil,
            info: nil,
            health_failures: 0,
            # Failed connection attempts in the current streak, and when the
            # next automatic attempt runs (nil unless retrying in :error).
            retry_attempt: 0,
            next_retry_at: nil

  @doc """
  Create a new connection state in needs_config status.
  """
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Mark the connection as connecting with a client instance.
  """
  @spec mark_connecting(t(), Client.t()) :: t()
  def mark_connecting(%__MODULE__{} = state, %Client{} = client) do
    mark_connecting(state, Backend.TSW, client)
  end

  @doc """
  Mark the connection as connecting with a backend and its handle.
  """
  @spec mark_connecting(t(), module(), Backend.handle()) :: t()
  def mark_connecting(%__MODULE__{} = state, backend, handle) when is_atom(backend) do
    %{
      state
      | status: :connecting,
        backend: backend,
        client: handle,
        last_error: nil,
        next_retry_at: nil
    }
  end

  @doc """
  Mark the connection as connected with API info.
  """
  @spec mark_connected(t(), map()) :: t()
  def mark_connected(%__MODULE__{} = state, info) when is_map(info) do
    %{
      state
      | status: :connected,
        last_check: DateTime.utc_now(),
        last_error: nil,
        info: info,
        health_failures: 0,
        retry_attempt: 0,
        next_retry_at: nil
    }
  end

  @doc """
  Mark the connection as disconnected.
  """
  @spec mark_disconnected(t()) :: t()
  def mark_disconnected(%__MODULE__{} = state) do
    %{
      state
      | status: :disconnected,
        client: nil,
        last_check: nil,
        info: nil,
        health_failures: 0,
        retry_attempt: 0,
        next_retry_at: nil
    }
  end

  @doc """
  Mark the connection as needing configuration.
  """
  @spec mark_needs_config(t()) :: t()
  def mark_needs_config(%__MODULE__{} = state) do
    %{
      state
      | status: :needs_config,
        client: nil,
        last_error: nil,
        last_check: nil,
        info: nil,
        health_failures: 0,
        retry_attempt: 0,
        next_retry_at: nil
    }
  end

  @doc """
  Record when the next automatic reconnect attempt runs and which attempt of
  the failure streak it is.
  """
  @spec mark_retry_scheduled(t(), non_neg_integer(), DateTime.t()) :: t()
  def mark_retry_scheduled(%__MODULE__{} = state, attempt, %DateTime{} = at) do
    %{state | retry_attempt: attempt, next_retry_at: at}
  end

  @doc """
  Mark the connection as errored with a reason.
  """
  @spec mark_error(t(), error_reason()) :: t()
  def mark_error(%__MODULE__{} = state, reason) do
    %{
      state
      | status: :error,
        last_error: reason,
        last_check: DateTime.utc_now(),
        health_failures: 0
    }
  end

  @doc """
  Record a transient health check failure without changing connection status.

  Increments the health_failures counter and records the error/timestamp,
  but keeps the current status (typically :connected) unchanged.
  """
  @spec record_health_failure(t(), error_reason()) :: t()
  def record_health_failure(%__MODULE__{} = state, reason) do
    %{
      state
      | health_failures: state.health_failures + 1,
        last_error: reason,
        last_check: DateTime.utc_now()
    }
  end
end
