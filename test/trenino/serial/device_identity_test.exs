defmodule Trenino.Serial.DeviceIdentityTest do
  use ExUnit.Case, async: true

  alias Trenino.Serial.DeviceIdentity

  defp device(port, status, config_id),
    do: %{port: port, status: status, device_config_id: config_id}

  test "flags connected devices that share a configuration" do
    a = device("COM1", :connected, 7)
    b = device("COM2", :connected, 7)
    c = device("COM3", :connected, 8)
    devices = [a, b, c]

    assert DeviceIdentity.duplicate_configuration?(a, devices)
    assert DeviceIdentity.duplicate_configuration?(b, devices)
    refute DeviceIdentity.duplicate_configuration?(c, devices)
  end

  test "ignores unconfigured, disconnected and lone devices" do
    refute DeviceIdentity.duplicate_configuration?(device("COM1", :connected, 0), [
             device("COM1", :connected, 0),
             device("COM2", :connected, 0)
           ])

    a = device("COM1", :connected, 7)
    refute DeviceIdentity.duplicate_configuration?(a, [a, device("COM2", :failed, 7)])
    refute DeviceIdentity.duplicate_configuration?(a, [a])
  end

  test "formats a serial as 8 hex digits" do
    assert DeviceIdentity.format_serial(0xBEEF) == "0000BEEF"
    assert DeviceIdentity.format_serial(0xA1B2C3D4) == "A1B2C3D4"
    assert DeviceIdentity.format_serial(nil) == nil
  end
end
