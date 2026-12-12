defmodule Trenino.Serial.DeviceIdentity do
  @moduledoc """
  Helpers for telling connected devices apart.

  A device is known by its port while connected and by its configuration id
  (stored on the device) across connections. Two boards that were given the
  same configuration report the same id; firmware 3.7.0 also reports a random
  serial made once per board, which tells them apart.
  """

  alias Trenino.Serial.Connection.DeviceConnection

  @doc """
  True if `device` is connected with a configuration that another connected
  device in `devices` also reports.
  """
  @spec duplicate_configuration?(DeviceConnection.t() | map(), [DeviceConnection.t() | map()]) ::
          boolean()
  def duplicate_configuration?(%{status: :connected, device_config_id: id, port: port}, devices)
      when is_integer(id) and id != 0 do
    Enum.any?(devices, fn other ->
      other.port != port and Map.get(other, :status) == :connected and
        Map.get(other, :device_config_id) == id
    end)
  end

  def duplicate_configuration?(_device, _devices), do: false

  @doc "The serial as 8 upper-case hex digits, or nil."
  @spec format_serial(non_neg_integer() | nil) :: String.t() | nil
  def format_serial(serial) when is_integer(serial),
    do: serial |> Integer.to_string(16) |> String.pad_leading(8, "0")

  def format_serial(_serial), do: nil
end
