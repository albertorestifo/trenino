defmodule Trenino.Serial.Protocol.RawStreamMessagesTest do
  use ExUnit.Case, async: true

  alias Trenino.Serial.Protocol.{Message, RawSample, SetRawStream}

  describe "SetRawStream (20)" do
    test "encodes enable and disable as exactly 3 bytes" do
      assert {:ok, <<0x14, 5, 1>>} = SetRawStream.encode(%SetRawStream{pin: 5, enable: true})
      assert {:ok, <<0x14, 241, 0>>} = SetRawStream.encode(%SetRawStream{pin: 241, enable: false})
    end

    test "round-trips through Message.decode/1" do
      msg = %SetRawStream{pin: 14, enable: true}
      {:ok, bin} = SetRawStream.encode(msg)
      assert {:ok, ^msg} = Message.decode(bin)
    end

    test "refuses invalid fields and payloads" do
      assert {:error, :invalid_message} = SetRawStream.encode(%SetRawStream{pin: 256})
      assert {:error, :invalid_message} = SetRawStream.encode(%SetRawStream{pin: 1, enable: 1})
      assert {:error, :invalid_message} = SetRawStream.decode_body(<<5, 2>>)
      assert {:error, :invalid_message} = SetRawStream.decode_body(<<5>>)
      assert {:error, :invalid_message} = SetRawStream.decode_body(<<5, 1, 0>>)
    end
  end

  describe "RawSample (21)" do
    test "decodes pin and a little-endian signed value" do
      assert {:ok, %RawSample{pin: 3, value: 1023}} = Message.decode(<<0x15, 3, 0xFF, 0x03>>)

      assert {:ok, %RawSample{pin: 240, value: 16_383}} =
               Message.decode(<<0x15, 240, 0xFF, 0x3F>>)

      assert {:ok, %RawSample{pin: 1, value: -1}} = Message.decode(<<0x15, 1, 0xFF, 0xFF>>)
    end

    test "round-trips" do
      msg = %RawSample{pin: 7, value: 512}
      assert {:ok, <<0x15, 7, 0x00, 0x02>> = bin} = RawSample.encode(msg)
      assert {:ok, ^msg} = Message.decode(bin)
    end

    test "refuses a short payload" do
      assert {:error, :invalid_message} = RawSample.decode_body(<<3, 0xFF>>)
    end
  end
end
