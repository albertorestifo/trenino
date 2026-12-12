defmodule Trenino.Serial.ProtocolTest do
  use ExUnit.Case, async: true

  alias Trenino.Serial.Protocol.{
    ConfigurationError,
    ConfigurationStored,
    Configure,
    Heartbeat,
    IdentityRequest,
    IdentityResponse,
    InputValue,
    Message,
    SetOutput
  }

  describe "IdentityRequest" do
    test "encode encodes request_id correctly" do
      request = %IdentityRequest{request_id: 0x12345678}
      {:ok, encoded} = IdentityRequest.encode(request)

      # Type (0x00) + request_id (0x12345678 little endian)
      assert encoded == <<0x00, 0x78, 0x56, 0x34, 0x12>>
    end

    test "decode_body decodes valid message body" do
      # request_id (0x12345678 little endian) - no type byte
      body = <<0x78, 0x56, 0x34, 0x12>>
      {:ok, decoded} = IdentityRequest.decode_body(body)

      assert decoded == %IdentityRequest{request_id: 0x12345678}
    end

    test "decode_body returns error for incomplete message" do
      assert IdentityRequest.decode_body(<<0x78, 0x56>>) == {:error, :invalid_message}
    end

    test "roundtrip encode/decode" do
      original = %IdentityRequest{request_id: 0xDEADBEEF}
      {:ok, encoded} = IdentityRequest.encode(original)
      {:ok, decoded} = Message.decode(encoded)

      assert decoded == original
    end

    test "report_board adds the flags byte, which old firmware ignores" do
      {:ok, encoded} = IdentityRequest.encode(%IdentityRequest{request_id: 1, report_board: true})
      assert encoded == <<0x00, 0x01, 0x00, 0x00, 0x00, 0x01>>

      assert {:ok, %IdentityRequest{request_id: 1, report_board: true}} = Message.decode(encoded)
    end

    test "resend_state and report_serial set flag bits 1 and 2" do
      request = %IdentityRequest{
        request_id: 2,
        report_board: true,
        resend_state: true,
        report_serial: true
      }

      {:ok, encoded} = IdentityRequest.encode(request)
      assert encoded == <<0x00, 0x02, 0x00, 0x00, 0x00, 0x07>>
      assert {:ok, ^request} = Message.decode(encoded)

      {:ok, encoded} = IdentityRequest.encode(%IdentityRequest{request_id: 2, resend_state: true})
      assert encoded == <<0x00, 0x02, 0x00, 0x00, 0x00, 0x02>>
    end
  end

  describe "IdentityResponse serial" do
    test "decodes the 17-byte form with board and serial" do
      body =
        <<0x01::little-32, 3, 7, 0, 42::little-32, 1, 0xD4, 0xC3, 0xB2, 0xA1>>

      assert {:ok, %IdentityResponse{board: :sparkfun_promicro16, serial: 0xA1B2C3D4}} =
               IdentityResponse.decode_body(body)
    end

    test "has no serial in the 12- and 13-byte forms" do
      assert {:ok, %IdentityResponse{serial: nil, board: nil}} =
               IdentityResponse.decode_body(<<1::little-32, 3, 6, 0, 42::little-32>>)

      assert {:ok, %IdentityResponse{serial: nil, board: :uno}} =
               IdentityResponse.decode_body(<<1::little-32, 3, 6, 0, 42::little-32, 4>>)
    end

    test "round-trips the serial and ignores bytes after it" do
      response = %IdentityResponse{
        request_id: 9,
        version: "3.7.0",
        config_id: 5,
        board: :micro,
        serial: 0xFFFF0001
      }

      {:ok, encoded} = IdentityResponse.encode(response)
      assert byte_size(encoded) == 17
      assert {:ok, ^response} = Message.decode(encoded)
      assert {:ok, ^response} = Message.decode(encoded <> <<0xEE>>)
    end
  end

  describe "IdentityResponse" do
    test "encode encodes all fields correctly" do
      response = %IdentityResponse{
        request_id: 0x12345678,
        version: "1.2.3",
        config_id: 0xDEADBEEF
      }

      {:ok, encoded} = IdentityResponse.encode(response)

      # Type (0x01) + request_id (little endian) + major + minor + patch + config_id (little endian)
      assert encoded == <<0x01, 0x78, 0x56, 0x34, 0x12, 0x01, 0x02, 0x03, 0xEF, 0xBE, 0xAD, 0xDE>>
    end

    test "decode_body decodes valid message body" do
      # Body without type byte
      body = <<0x78, 0x56, 0x34, 0x12, 0x01, 0x02, 0x03, 0xEF, 0xBE, 0xAD, 0xDE>>
      {:ok, decoded} = IdentityResponse.decode_body(body)

      assert decoded == %IdentityResponse{
               request_id: 0x12345678,
               version: "1.2.3",
               config_id: 0xDEADBEEF
             }
    end

    test "decode_body returns error for incomplete message" do
      assert IdentityResponse.decode_body(<<0x78, 0x56>>) == {:error, :invalid_message}
    end

    test "roundtrip encode/decode" do
      original = %IdentityResponse{
        request_id: 0x12345678,
        version: "1.2.3",
        config_id: 0xDEADBEEF
      }

      {:ok, encoded} = IdentityResponse.encode(original)
      {:ok, decoded} = Message.decode(encoded)

      assert decoded == original
    end

    test "decodes the 13-byte form with the board" do
      body = <<0x78, 0x56, 0x34, 0x12, 0x03, 0x06, 0x00, 0xEF, 0xBE, 0xAD, 0xDE, 0x05>>

      assert {:ok, %IdentityResponse{board: :nanoatmega328new, version: "3.6.0"}} =
               IdentityResponse.decode_body(body)
    end

    test "board id 0 decodes as :unknown, an id this app does not know as :unrecognized" do
      base = <<0x78, 0x56, 0x34, 0x12, 0x03, 0x06, 0x00, 0xEF, 0xBE, 0xAD, 0xDE>>

      assert {:ok, %IdentityResponse{board: :unknown}} =
               IdentityResponse.decode_body(base <> <<0>>)

      assert {:ok, %IdentityResponse{board: :unrecognized}} =
               IdentityResponse.decode_body(base <> <<200>>)
    end

    test "ignores bytes after the board, so the response can grow" do
      body = <<0x78, 0x56, 0x34, 0x12, 0x03, 0x06, 0x00, 0xEF, 0xBE, 0xAD, 0xDE, 0x05, 0x00>>

      assert {:ok, %IdentityResponse{board: :nanoatmega328new}} =
               IdentityResponse.decode_body(body)
    end

    test "roundtrip with every board" do
      for board <- [
            :sparkfun_promicro16,
            :leonardo,
            :micro,
            :uno,
            :nanoatmega328new,
            :megaatmega2560,
            :due,
            :esp32dev
          ] do
        original = %IdentityResponse{request_id: 7, version: "3.6.0", config_id: 9, board: board}
        {:ok, encoded} = IdentityResponse.encode(original)
        assert byte_size(encoded) == 13
        assert {:ok, ^original} = Message.decode(encoded)
      end
    end
  end

  describe "Configure" do
    test "encode encodes all fields correctly" do
      configure = %Configure{
        config_id: 0x12345678,
        total_parts: 0x05,
        part_number: 0x02,
        input_type: :analog,
        pin: 0x0A,
        hysteresis: 3,
        smoothing: 5
      }

      {:ok, encoded} = Configure.encode(configure)

      # Type + config_id (LE) + total_parts + part_number + input_type + pin + hysteresis + smoothing
      assert encoded == <<0x02, 0x78, 0x56, 0x34, 0x12, 0x05, 0x02, 0x00, 0x0A, 0x03, 0x05>>
    end

    test "decode_body decodes valid message body" do
      # Body without type byte
      body = <<0x78, 0x56, 0x34, 0x12, 0x05, 0x02, 0x00, 0x0A, 0x03, 0x05>>
      {:ok, decoded} = Configure.decode_body(body)

      assert decoded == %Configure{
               config_id: 0x12345678,
               total_parts: 0x05,
               part_number: 0x02,
               input_type: :analog,
               pin: 0x0A,
               hysteresis: 3,
               smoothing: 5
             }
    end

    test "decode_body returns error for incomplete message" do
      assert Configure.decode_body(<<0x78, 0x56>>) == {:error, :invalid_message}
    end

    test "roundtrip encode/decode" do
      original = %Configure{
        config_id: 0x12345678,
        total_parts: 0x05,
        part_number: 0x02,
        input_type: :analog,
        pin: 0x0A,
        hysteresis: 3,
        smoothing: 5
      }

      {:ok, encoded} = Configure.encode(original)
      {:ok, decoded} = Message.decode(encoded)

      assert decoded == original
    end
  end

  describe "Configure - Button type" do
    test "encode encodes button configuration correctly" do
      configure = %Configure{
        config_id: 0x12345678,
        total_parts: 0x05,
        part_number: 0x02,
        input_type: :button,
        pin: 0x0A,
        debounce: 0x32
      }

      {:ok, encoded} = Configure.encode(configure)

      # Type (0x02) + config_id + total_parts + part_number + input_type (0x01 = button) + pin + debounce
      assert encoded == <<0x02, 0x78, 0x56, 0x34, 0x12, 0x05, 0x02, 0x01, 0x0A, 0x32>>
    end

    test "decode_body decodes button configuration" do
      # Body without type byte
      body = <<0x78, 0x56, 0x34, 0x12, 0x05, 0x02, 0x01, 0x0A, 0x32>>
      {:ok, decoded} = Configure.decode_body(body)

      assert decoded == %Configure{
               config_id: 0x12345678,
               total_parts: 0x05,
               part_number: 0x02,
               input_type: :button,
               pin: 0x0A,
               debounce: 0x32
             }
    end

    test "roundtrip encode/decode button" do
      original = %Configure{
        config_id: 0x12345678,
        total_parts: 0x05,
        part_number: 0x02,
        input_type: :button,
        pin: 0x0A,
        debounce: 0x32
      }

      {:ok, encoded} = Configure.encode(original)
      {:ok, decoded} = Message.decode(encoded)

      assert decoded == original
    end
  end

  describe "Configure - Matrix type" do
    test "encode encodes matrix configuration correctly" do
      configure = %Configure{
        config_id: 0x12345678,
        total_parts: 0x03,
        part_number: 0x01,
        input_type: :matrix,
        row_pins: [2, 3, 4],
        col_pins: [5, 6]
      }

      {:ok, encoded} = Configure.encode(configure)

      # Header + input_type (0x02) + num_rows (3) + num_cols (2) + row_pins + col_pins
      assert encoded ==
               <<0x02, 0x78, 0x56, 0x34, 0x12, 0x03, 0x01, 0x02, 0x03, 0x02, 2, 3, 4, 5, 6>>
    end

    test "decode_body decodes matrix configuration" do
      # Body without type byte
      body = <<0x78, 0x56, 0x34, 0x12, 0x03, 0x01, 0x02, 0x03, 0x02, 2, 3, 4, 5, 6>>
      {:ok, decoded} = Configure.decode_body(body)

      assert decoded == %Configure{
               config_id: 0x12345678,
               total_parts: 0x03,
               part_number: 0x01,
               input_type: :matrix,
               row_pins: [2, 3, 4],
               col_pins: [5, 6]
             }
    end

    test "decode_body returns error for matrix with incorrect pin count" do
      # Says 3 rows + 2 cols = 5 pins, but only provides 4 bytes of pin data
      body = <<0x78, 0x56, 0x34, 0x12, 0x03, 0x01, 0x02, 0x03, 0x02, 2, 3, 4, 5>>
      assert Configure.decode_body(body) == {:error, :invalid_message}
    end

    test "roundtrip encode/decode matrix" do
      original = %Configure{
        config_id: 0x12345678,
        total_parts: 0x03,
        part_number: 0x01,
        input_type: :matrix,
        row_pins: [2, 3, 4, 5],
        col_pins: [6, 7, 8]
      }

      {:ok, encoded} = Configure.encode(original)
      {:ok, decoded} = Message.decode(encoded)

      assert decoded == original
    end

    test "roundtrip encode/decode empty matrix" do
      original = %Configure{
        config_id: 0x12345678,
        total_parts: 0x01,
        part_number: 0x00,
        input_type: :matrix,
        row_pins: [],
        col_pins: []
      }

      {:ok, encoded} = Configure.encode(original)
      {:ok, decoded} = Message.decode(encoded)

      assert decoded == original
    end
  end

  describe "ConfigurationStored" do
    test "encode encodes config_id correctly" do
      stored = %ConfigurationStored{config_id: 0x12345678}
      {:ok, encoded} = ConfigurationStored.encode(stored)

      # Type (0x03) + config_id (little endian)
      assert encoded == <<0x03, 0x78, 0x56, 0x34, 0x12>>
    end

    test "decode_body decodes valid message body" do
      # Body without type byte
      body = <<0x78, 0x56, 0x34, 0x12>>
      {:ok, decoded} = ConfigurationStored.decode_body(body)

      assert decoded == %ConfigurationStored{config_id: 0x12345678}
    end

    test "decode_body returns error for incomplete message" do
      assert ConfigurationStored.decode_body(<<0x78, 0x56>>) == {:error, :invalid_message}
    end

    test "roundtrip encode/decode" do
      original = %ConfigurationStored{config_id: 0xDEADBEEF}
      {:ok, encoded} = ConfigurationStored.encode(original)
      {:ok, decoded} = Message.decode(encoded)

      assert decoded == original
    end
  end

  describe "ConfigurationError" do
    test "encode encodes config_id correctly" do
      error = %ConfigurationError{config_id: 0x12345678}
      {:ok, encoded} = ConfigurationError.encode(error)

      # Type (0x04) + config_id (little endian)
      assert encoded == <<0x04, 0x78, 0x56, 0x34, 0x12>>
    end

    test "decode_body decodes valid message body" do
      # Body without type byte
      body = <<0x78, 0x56, 0x34, 0x12>>
      {:ok, decoded} = ConfigurationError.decode_body(body)

      assert decoded == %ConfigurationError{config_id: 0x12345678}
    end

    test "decode_body returns error for incomplete message" do
      assert ConfigurationError.decode_body(<<0x78, 0x56>>) == {:error, :invalid_message}
    end

    test "roundtrip encode/decode" do
      original = %ConfigurationError{config_id: 0xDEADBEEF}
      {:ok, encoded} = ConfigurationError.encode(original)
      {:ok, decoded} = Message.decode(encoded)

      assert decoded == original
    end
  end

  describe "InputValue" do
    test "encode encodes positive value correctly" do
      input = %InputValue{pin: 0x0A, value: 0x1234}
      {:ok, encoded} = InputValue.encode(input)

      # Type (0x05) + pin + value (little endian signed)
      assert encoded == <<0x05, 0x0A, 0x34, 0x12>>
    end

    test "encode encodes negative value correctly" do
      input = %InputValue{pin: 0x0A, value: -1}
      {:ok, encoded} = InputValue.encode(input)

      # -1 in two's complement little endian: 0xFF, 0xFF
      assert encoded == <<0x05, 0x0A, 0xFF, 0xFF>>
    end

    test "decode_body decodes positive value" do
      # Body without type byte
      body = <<0x0A, 0x34, 0x12>>
      {:ok, decoded} = InputValue.decode_body(body)

      assert decoded == %InputValue{pin: 0x0A, value: 0x1234}
    end

    test "decode_body decodes negative value" do
      # -1 in two's complement little endian: 0xFF, 0xFF
      body = <<0x0A, 0xFF, 0xFF>>
      {:ok, decoded} = InputValue.decode_body(body)

      assert decoded == %InputValue{pin: 0x0A, value: -1}
    end

    test "decode_body returns error for incomplete message" do
      assert InputValue.decode_body(<<0x0A>>) == {:error, :invalid_message}
    end

    test "roundtrip encode/decode with positive value" do
      original = %InputValue{pin: 0x0A, value: 0x1234}
      {:ok, encoded} = InputValue.encode(original)
      {:ok, decoded} = Message.decode(encoded)

      assert decoded == original
    end

    test "roundtrip encode/decode with negative value" do
      original = %InputValue{pin: 0x0A, value: -32_768}
      {:ok, encoded} = InputValue.encode(original)
      {:ok, decoded} = Message.decode(encoded)

      assert decoded == original
    end
  end

  describe "Heartbeat" do
    test "encode encodes message correctly" do
      heartbeat = %Heartbeat{}
      {:ok, encoded} = Heartbeat.encode(heartbeat)

      assert encoded == <<0x06>>
    end

    test "decode_body decodes valid empty body" do
      # Heartbeat has no body
      {:ok, decoded} = Heartbeat.decode_body(<<>>)

      assert decoded == %Heartbeat{}
    end

    test "decode_body returns error for non-empty body" do
      # Heartbeat should have no body, extra bytes are invalid
      assert Heartbeat.decode_body(<<0x01>>) == {:error, :invalid_message}
    end

    test "roundtrip encode/decode" do
      original = %Heartbeat{}
      {:ok, encoded} = Heartbeat.encode(original)
      {:ok, decoded} = Message.decode(encoded)

      assert decoded == original
    end
  end

  describe "SetOutput" do
    test "encode encodes :high value correctly" do
      output = %SetOutput{pin: 0x05, value: :high}
      {:ok, encoded} = SetOutput.encode(output)

      assert encoded == <<0x07, 0x05, 0x01>>
    end

    test "encode encodes :low value correctly" do
      output = %SetOutput{pin: 0x05, value: :low}
      {:ok, encoded} = SetOutput.encode(output)

      assert encoded == <<0x07, 0x05, 0x00>>
    end

    test "encode returns error for invalid value" do
      output = %SetOutput{pin: 0x05, value: :invalid}
      assert {:error, :invalid_value} = SetOutput.encode(output)
    end

    test "decode_body decodes valid :high body" do
      # Body without type byte
      body = <<0x05, 0x01>>
      {:ok, decoded} = SetOutput.decode_body(body)

      assert decoded == %SetOutput{pin: 0x05, value: :high}
    end

    test "decode_body decodes valid :low body" do
      # Body without type byte
      body = <<0x05, 0x00>>
      {:ok, decoded} = SetOutput.decode_body(body)

      assert decoded == %SetOutput{pin: 0x05, value: :low}
    end

    test "decode_body returns error for invalid value" do
      body = <<0x05, 0x02>>
      assert {:error, :invalid_message} = SetOutput.decode_body(body)
    end

    test "decode_body returns error for incomplete message" do
      assert SetOutput.decode_body(<<0x05>>) == {:error, :invalid_message}
    end

    test "roundtrip encode/decode :high" do
      original = %SetOutput{pin: 0x10, value: :high}
      {:ok, encoded} = SetOutput.encode(original)
      {:ok, decoded} = Message.decode(encoded)

      assert decoded == original
    end

    test "roundtrip encode/decode :low" do
      original = %SetOutput{pin: 0xFF, value: :low}
      {:ok, encoded} = SetOutput.encode(original)
      {:ok, decoded} = Message.decode(encoded)

      assert decoded == original
    end
  end

  describe "Message.decode/1" do
    test "decodes IdentityRequest" do
      binary = <<0x00, 0x78, 0x56, 0x34, 0x12>>
      {:ok, decoded} = Message.decode(binary)

      assert decoded == %IdentityRequest{request_id: 0x12345678}
    end

    test "decodes IdentityResponse" do
      binary = <<0x01, 0x78, 0x56, 0x34, 0x12, 0x01, 0x02, 0x03, 0xEF, 0xBE, 0xAD, 0xDE>>
      {:ok, decoded} = Message.decode(binary)

      assert decoded == %IdentityResponse{
               request_id: 0x12345678,
               version: "1.2.3",
               config_id: 0xDEADBEEF
             }
    end

    test "decodes Configure" do
      binary = <<0x02, 0x78, 0x56, 0x34, 0x12, 0x05, 0x02, 0x00, 0x0A, 0x03, 0x05>>
      {:ok, decoded} = Message.decode(binary)

      assert decoded == %Configure{
               config_id: 0x12345678,
               total_parts: 0x05,
               part_number: 0x02,
               input_type: :analog,
               pin: 0x0A,
               hysteresis: 3,
               smoothing: 5
             }
    end

    test "decodes ConfigurationStored" do
      binary = <<0x03, 0x78, 0x56, 0x34, 0x12>>
      {:ok, decoded} = Message.decode(binary)

      assert decoded == %ConfigurationStored{config_id: 0x12345678}
    end

    test "decodes ConfigurationError" do
      binary = <<0x04, 0x78, 0x56, 0x34, 0x12>>
      {:ok, decoded} = Message.decode(binary)

      assert decoded == %ConfigurationError{config_id: 0x12345678}
    end

    test "decodes InputValue" do
      binary = <<0x05, 0x0A, 0x34, 0x12>>
      {:ok, decoded} = Message.decode(binary)

      assert decoded == %InputValue{pin: 0x0A, value: 0x1234}
    end

    test "decodes InputValue with negative value" do
      binary = <<0x05, 0x0A, 0xFF, 0xFF>>
      {:ok, decoded} = Message.decode(binary)

      assert decoded == %InputValue{pin: 0x0A, value: -1}
    end

    test "decodes Heartbeat" do
      binary = <<0x06>>
      {:ok, decoded} = Message.decode(binary)

      assert decoded == %Heartbeat{}
    end

    test "decodes SetOutput" do
      binary = <<0x07, 0x05, 0x01>>
      {:ok, decoded} = Message.decode(binary)

      assert decoded == %SetOutput{pin: 0x05, value: :high}
    end

    test "decodes Configure with button type" do
      binary = <<0x02, 0x78, 0x56, 0x34, 0x12, 0x05, 0x02, 0x01, 0x0A, 0x32>>
      {:ok, decoded} = Message.decode(binary)

      assert decoded == %Configure{
               config_id: 0x12345678,
               total_parts: 0x05,
               part_number: 0x02,
               input_type: :button,
               pin: 0x0A,
               debounce: 0x32
             }
    end

    test "decodes Configure with matrix type" do
      binary = <<0x02, 0x78, 0x56, 0x34, 0x12, 0x03, 0x01, 0x02, 0x02, 0x02, 2, 3, 5, 6>>
      {:ok, decoded} = Message.decode(binary)

      assert decoded == %Configure{
               config_id: 0x12345678,
               total_parts: 0x03,
               part_number: 0x01,
               input_type: :matrix,
               row_pins: [2, 3],
               col_pins: [5, 6]
             }
    end

    test "decodes RetryCalibration" do
      binary = <<0x08, 0x0A>>
      {:ok, decoded} = Message.decode(binary)

      alias Trenino.Serial.Protocol.RetryCalibration
      assert decoded == %RetryCalibration{pin: 0x0A}
    end

    test "returns error for unknown message type" do
      binary = <<0xFF>>
      assert Message.decode(binary) == {:error, :unknown_message_type}
    end

    test "returns error for insufficient data" do
      assert Message.decode(<<>>) == {:error, :insufficient_data}
    end

    test "returns error for invalid input" do
      assert Message.decode(nil) == {:error, :invalid_input}
      assert Message.decode(123) == {:error, :invalid_input}
    end

    test "roundtrip through Message.decode for all message types" do
      messages = [
        %IdentityRequest{request_id: 0x12345678},
        %IdentityResponse{
          request_id: 0x12345678,
          version: "1.2.3",
          config_id: 0xDEADBEEF
        },
        %Configure{
          config_id: 0x12345678,
          total_parts: 0x05,
          part_number: 0x02,
          input_type: :analog,
          pin: 0x0A,
          hysteresis: 3,
          smoothing: 5
        },
        %Configure{
          config_id: 0x12345678,
          total_parts: 0x05,
          part_number: 0x02,
          input_type: :button,
          pin: 0x0A,
          debounce: 0x32
        },
        %Configure{
          config_id: 0x12345678,
          total_parts: 0x03,
          part_number: 0x01,
          input_type: :matrix,
          row_pins: [2, 3, 4],
          col_pins: [5, 6]
        },
        %ConfigurationStored{config_id: 0x12345678},
        %ConfigurationError{config_id: 0x12345678},
        %InputValue{pin: 0x0A, value: 0x1234},
        %Heartbeat{},
        %SetOutput{pin: 0x10, value: :high}
      ]

      for message <- messages do
        module = message.__struct__
        {:ok, encoded} = module.encode(message)
        {:ok, decoded} = Message.decode(encoded)

        assert decoded == message
      end
    end
  end
end
