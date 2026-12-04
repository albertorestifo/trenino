defmodule Trenino.Firmware.BoardDetectionTest do
  use ExUnit.Case, async: true

  alias Trenino.Firmware.BoardDetection
  alias Trenino.Serial.Connection.DeviceConnection
  alias Trenino.Serial.Protocol.IdentityResponse

  describe "detect/2" do
    test "the device's own report wins over its USB id" do
      assert BoardDetection.detect(:nanoatmega328new, {0x2341, 0x8036}) ==
               {"nanoatmega328new", :device}
    end

    test "falls back to a USB id that names one board" do
      assert BoardDetection.detect(nil, {0x1B4F, 0x9206}) == {"sparkfun_promicro16", :usb}
      assert BoardDetection.detect(:unknown, {0x2341, 0x8037}) == {"micro", :usb}
      assert BoardDetection.detect(nil, {0x2341, 0x0043}) == {"uno", :usb}
      assert BoardDetection.detect(nil, {0x2341, 0x0042}) == {"megaatmega2560", :usb}
    end

    test "a board id the app does not know is not second-guessed from the USB id" do
      assert BoardDetection.detect(:unrecognized, {0x2341, 0x8036}) == nil
    end

    test "leaves shared USB-serial chips and bootloaders unknown" do
      # CH340, as on most Nano clones
      assert BoardDetection.detect(nil, {0x1A86, 0x7523}) == nil
      # Leonardo bootloader
      assert BoardDetection.detect(nil, {0x2341, 0x0036}) == nil
      assert BoardDetection.detect(nil, nil) == nil
    end
  end

  test "usb_ids/1 reads an enumerate entry" do
    assert BoardDetection.usb_ids(%{vendor_id: 0x2341, product_id: 0x8036}) == {0x2341, 0x8036}
    assert BoardDetection.usb_ids(%{description: "Bluetooth"}) == nil
    assert BoardDetection.usb_ids(nil) == nil
  end

  describe "DeviceConnection board" do
    test "comes from the USB id until the device reports its own" do
      conn =
        "COM3"
        |> DeviceConnection.new(self())
        |> DeviceConnection.put_usb_ids({0x2341, 0x8036})

      assert {conn.board, conn.board_source} == {"leonardo", :usb}

      connected =
        conn
        |> DeviceConnection.mark_discovering()
        |> DeviceConnection.mark_connected(%IdentityResponse{
          request_id: 1,
          version: "3.6.0",
          config_id: 1,
          board: :micro
        })

      assert {connected.board, connected.board_source} == {"micro", :device}
    end

    test "stays from the USB id when the firmware reports none" do
      connected =
        "COM3"
        |> DeviceConnection.new(self())
        |> DeviceConnection.put_usb_ids({0x1B4F, 0x9206})
        |> DeviceConnection.mark_discovering()
        |> DeviceConnection.mark_connected(%IdentityResponse{
          request_id: 1,
          version: "3.5.0",
          config_id: 1
        })

      assert {connected.board, connected.board_source} == {"sparkfun_promicro16", :usb}
    end
  end
end
