defmodule Trenino.Serial.Protocol.InputFaultTest do
  use ExUnit.Case, async: true

  alias Trenino.Serial.Protocol.InputFault
  alias Trenino.Serial.Protocol.Message

  test "encodes each reason" do
    assert {:ok, <<0x16, 18, 0>>} = InputFault.encode(%InputFault{pin: 18, reason: :ok})
    assert {:ok, <<0x16, 18, 1>>} = InputFault.encode(%InputFault{pin: 18, reason: :open})

    assert {:ok, <<0x16, 240, 2>>} =
             InputFault.encode(%InputFault{pin: 240, reason: :no_response})
  end

  test "refuses invalid fields" do
    assert {:error, :invalid_message} = InputFault.encode(%InputFault{pin: 18, reason: :unknown})
    assert {:error, :invalid_message} = InputFault.encode(%InputFault{pin: 256, reason: :open})
    assert {:error, :invalid_message} = InputFault.encode(%InputFault{})
  end

  test "decodes through Message" do
    assert {:ok, %InputFault{pin: 18, reason: :open}} = Message.decode(<<0x16, 18, 1>>)
    assert {:ok, %InputFault{pin: 240, reason: :no_response}} = Message.decode(<<0x16, 240, 2>>)
    assert {:ok, %InputFault{pin: 18, reason: :ok}} = Message.decode(<<0x16, 18, 0>>)
  end

  test "a code from newer firmware decodes as unknown" do
    assert {:ok, %InputFault{pin: 3, reason: :unknown}} = Message.decode(<<0x16, 3, 9>>)
  end

  test "refuses a body of the wrong size" do
    assert {:error, :invalid_message} = InputFault.decode_body(<<18>>)
    assert {:error, :invalid_message} = InputFault.decode_body(<<18, 1, 0>>)
  end
end
