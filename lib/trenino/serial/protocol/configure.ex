defmodule Trenino.Serial.Protocol.Configure do
  @moduledoc """
  Configuration message sent to device to configure an input.

  Protocol v2.0.0 - Discriminated union format:
  - Common header: [type=0x02][config_id:u32][total_parts:u8][part_number:u8][input_type:u8]
  - Analog payload (0x00), firmware >= 3.5.0: [pin:u8][hysteresis:u8][smoothing:u8]
    (hysteresis 1..64 counts, smoothing 0..6, see `Trenino.Hardware.AnalogFilter`).
    Legacy payload for older firmware: [pin:u8][sensitivity:u8] (`legacy: true`; the
    byte is always 5; it had no practical effect and firmware 3.5.0 ignores it).
  - Button payload (0x01): [pin:u8][debounce:u8]
  - Matrix payload (0x02): [num_row_pins:u8][num_col_pins:u8][row_pins...][col_pins...]
  - HT16K33 payload (0x04): [i2c_address:u8][brightness:u8][num_digits:u8]
  - X27 gauge payload (0x07, firmware >= 3.3.0), exactly 12 bytes:
    [driver:u8][pins:u8[4]][travel:u16 LE][max_speed:u16 LE][acceleration:u16 LE][flags:u8]
    driver 0 = VID6606 (pins STEP, DIR, RESET_N or 0xFF, 0xFF), 1 = direct (X27 contacts 1-4);
    flags bit 0 reverses the direction.
  - MT6701 payload (0x08), firmware >= 3.5.0, exactly 4 bytes:
    [i2c_address:u8][pin:u8][hysteresis:u8][smoothing:u8]; `pin` is the report pin of its
    InputValue messages. Legacy payload for firmware 3.4.x (`legacy: true`), exactly 3 bytes:
    [i2c_address:u8][pin:u8][sensitivity:u8].
  - Note: type IDs 0x03 (BLDC), 0x05 and 0x06 (I2C input chips) are reserved
  """

  alias Trenino.Serial.Protocol.Message

  @behaviour Message

  @type input_type :: :analog | :button | :matrix | :ht16k33 | :gauge | :mt6701 | :empty

  @type gauge_driver :: :vid6606 | :direct

  @type t() :: %__MODULE__{
          config_id: integer(),
          total_parts: integer(),
          part_number: integer(),
          input_type: input_type(),
          # Analog/MT6701/Button fields
          pin: integer() | nil,
          hysteresis: integer() | nil,
          smoothing: integer() | nil,
          legacy: boolean(),
          debounce: integer() | nil,
          # Matrix fields
          row_pins: [integer()] | nil,
          col_pins: [integer()] | nil,
          # HT16K33 fields
          i2c_address: integer() | nil,
          brightness: integer() | nil,
          num_digits: integer() | nil,
          # Gauge fields
          driver: gauge_driver() | nil,
          pins: [integer()] | nil,
          travel: integer() | nil,
          max_speed: integer() | nil,
          acceleration: integer() | nil,
          reverse: boolean() | nil
        }

  defstruct [
    :config_id,
    :total_parts,
    :part_number,
    :input_type,
    :pin,
    :hysteresis,
    :smoothing,
    :debounce,
    :row_pins,
    :col_pins,
    :i2c_address,
    :brightness,
    :num_digits,
    :driver,
    :pins,
    :travel,
    :max_speed,
    :acceleration,
    :reverse,
    legacy: false
  ]

  @gauge_drivers %{vid6606: 0, direct: 1}

  # The byte sent where firmware older than 3.5.0 expects a sensitivity (1-10).
  @legacy_sensitivity 5

  defguardp valid_filter(hysteresis, smoothing)
            when hysteresis in 1..64 and smoothing in 0..6

  # Encode - Analog (input_type = 0x00)
  @impl Message
  def encode(%__MODULE__{input_type: :empty, config_id: id, total_parts: 0, part_number: 0})
      when is_integer(id) and id in 0..0xFFFFFFFF,
      do: {:ok, <<2, id::little-32, 0, 0, 255>>}

  def encode(%__MODULE__{input_type: :empty}), do: {:error, :invalid_empty_configuration}

  def encode(%__MODULE__{
        config_id: config_id,
        total_parts: total_parts,
        part_number: part_number,
        input_type: :analog,
        pin: pin,
        legacy: true
      })
      when pin in 0..255 do
    {:ok,
     <<0x02, config_id::little-32-unsigned, total_parts::8-unsigned, part_number::8-unsigned,
       0x00::8-unsigned, pin::8-unsigned, @legacy_sensitivity::8-unsigned>>}
  end

  def encode(%__MODULE__{
        config_id: config_id,
        total_parts: total_parts,
        part_number: part_number,
        input_type: :analog,
        pin: pin,
        hysteresis: hysteresis,
        smoothing: smoothing
      })
      when pin in 0..255 and valid_filter(hysteresis, smoothing) do
    {:ok,
     <<0x02, config_id::little-32-unsigned, total_parts::8-unsigned, part_number::8-unsigned,
       0x00::8-unsigned, pin::8-unsigned, hysteresis::8-unsigned, smoothing::8-unsigned>>}
  end

  def encode(%__MODULE__{input_type: :analog}), do: {:error, :invalid_analog_configuration}

  # Encode - Button (input_type = 0x01)
  def encode(%__MODULE__{
        config_id: config_id,
        total_parts: total_parts,
        part_number: part_number,
        input_type: :button,
        pin: pin,
        debounce: debounce
      }) do
    {:ok,
     <<0x02, config_id::little-32-unsigned, total_parts::8-unsigned, part_number::8-unsigned,
       0x01::8-unsigned, pin::8-unsigned, debounce::8-unsigned>>}
  end

  # Encode - Matrix (input_type = 0x02)
  def encode(%__MODULE__{
        config_id: config_id,
        total_parts: total_parts,
        part_number: part_number,
        input_type: :matrix,
        row_pins: row_pins,
        col_pins: col_pins
      })
      when is_list(row_pins) and is_list(col_pins) do
    num_row_pins = length(row_pins)
    num_col_pins = length(col_pins)
    row_pins_binary = :binary.list_to_bin(row_pins)
    col_pins_binary = :binary.list_to_bin(col_pins)

    {:ok,
     <<0x02, config_id::little-32-unsigned, total_parts::8-unsigned, part_number::8-unsigned,
       0x02::8-unsigned, num_row_pins::8-unsigned, num_col_pins::8-unsigned,
       row_pins_binary::binary, col_pins_binary::binary>>}
  end

  # Encode - HT16K33 (input_type = 0x04)
  def encode(%__MODULE__{
        config_id: config_id,
        total_parts: total_parts,
        part_number: part_number,
        input_type: :ht16k33,
        i2c_address: i2c_address,
        brightness: brightness,
        num_digits: num_digits
      }) do
    {:ok,
     <<0x02, config_id::little-32-unsigned, total_parts::8-unsigned, part_number::8-unsigned,
       0x04::8-unsigned, i2c_address::8-unsigned, brightness::8-unsigned, num_digits::8-unsigned>>}
  end

  # Encode - X27 gauge (input_type = 0x07)
  def encode(%__MODULE__{
        config_id: config_id,
        total_parts: total_parts,
        part_number: part_number,
        input_type: :gauge,
        driver: driver,
        pins: [p0, p1, p2, p3],
        travel: travel,
        max_speed: max_speed,
        acceleration: acceleration,
        reverse: reverse
      })
      when is_map_key(@gauge_drivers, driver) and is_boolean(reverse) do
    {:ok,
     <<0x02, config_id::little-32-unsigned, total_parts::8-unsigned, part_number::8-unsigned,
       0x07, Map.fetch!(@gauge_drivers, driver)::8, p0::8, p1::8, p2::8, p3::8,
       travel::little-16-unsigned, max_speed::little-16-unsigned,
       acceleration::little-16-unsigned, if(reverse, do: 1, else: 0)::8>>}
  end

  def encode(%__MODULE__{input_type: :gauge}), do: {:error, :invalid_gauge_configuration}

  # Encode - MT6701 over I2C (input_type = 0x08)
  def encode(%__MODULE__{
        config_id: config_id,
        total_parts: total_parts,
        part_number: part_number,
        input_type: :mt6701,
        i2c_address: i2c_address,
        pin: pin,
        legacy: true
      })
      when i2c_address in 0..0x7F and pin in 0..255 do
    {:ok,
     <<0x02, config_id::little-32-unsigned, total_parts::8-unsigned, part_number::8-unsigned,
       0x08, i2c_address::8, pin::8, @legacy_sensitivity::8>>}
  end

  def encode(%__MODULE__{
        config_id: config_id,
        total_parts: total_parts,
        part_number: part_number,
        input_type: :mt6701,
        i2c_address: i2c_address,
        pin: pin,
        hysteresis: hysteresis,
        smoothing: smoothing
      })
      when i2c_address in 0..0x7F and pin in 0..255 and valid_filter(hysteresis, smoothing) do
    {:ok,
     <<0x02, config_id::little-32-unsigned, total_parts::8-unsigned, part_number::8-unsigned,
       0x08, i2c_address::8, pin::8, hysteresis::8, smoothing::8>>}
  end

  def encode(%__MODULE__{input_type: :mt6701}), do: {:error, :invalid_mt6701_configuration}

  # Decode body - Analog (input_type = 0x00)
  @impl Message
  def decode_body(<<id::little-32, 0, 0, 255>>),
    do: {:ok, %__MODULE__{config_id: id, total_parts: 0, part_number: 0, input_type: :empty}}

  def decode_body(
        <<config_id::little-32-unsigned, total_parts::8-unsigned, part_number::8-unsigned, 0x00,
          pin::8-unsigned, hysteresis::8-unsigned, smoothing::8-unsigned>>
      ) do
    {:ok,
     %__MODULE__{
       config_id: config_id,
       total_parts: total_parts,
       part_number: part_number,
       input_type: :analog,
       pin: pin,
       hysteresis: hysteresis,
       smoothing: smoothing
     }}
  end

  # Legacy analog payload: the sensitivity byte carries nothing.
  def decode_body(
        <<config_id::little-32-unsigned, total_parts::8-unsigned, part_number::8-unsigned, 0x00,
          pin::8-unsigned, _sensitivity::8-unsigned>>
      ) do
    {:ok,
     %__MODULE__{
       config_id: config_id,
       total_parts: total_parts,
       part_number: part_number,
       input_type: :analog,
       pin: pin,
       legacy: true
     }}
  end

  # Decode body - Button (input_type = 0x01)
  def decode_body(
        <<config_id::little-32-unsigned, total_parts::8-unsigned, part_number::8-unsigned, 0x01,
          pin::8-unsigned, debounce::8-unsigned>>
      ) do
    {:ok,
     %__MODULE__{
       config_id: config_id,
       total_parts: total_parts,
       part_number: part_number,
       input_type: :button,
       pin: pin,
       debounce: debounce
     }}
  end

  # Decode body - Matrix (input_type = 0x02)
  def decode_body(
        <<config_id::little-32-unsigned, total_parts::8-unsigned, part_number::8-unsigned, 0x02,
          num_row_pins::8-unsigned, num_col_pins::8-unsigned, rest::binary>>
      ) do
    expected_size = num_row_pins + num_col_pins

    if byte_size(rest) == expected_size do
      <<row_pins_binary::binary-size(^num_row_pins), col_pins_binary::binary-size(^num_col_pins)>> =
        rest

      row_pins = :binary.bin_to_list(row_pins_binary)
      col_pins = :binary.bin_to_list(col_pins_binary)

      {:ok,
       %__MODULE__{
         config_id: config_id,
         total_parts: total_parts,
         part_number: part_number,
         input_type: :matrix,
         row_pins: row_pins,
         col_pins: col_pins
       }}
    else
      {:error, :invalid_message}
    end
  end

  # Decode body - X27 gauge (input_type = 0x07), exact 12-byte payload
  def decode_body(
        <<config_id::little-32-unsigned, total_parts::8-unsigned, part_number::8-unsigned, 0x07,
          driver::8, p0::8, p1::8, p2::8, p3::8, travel::little-16-unsigned,
          max_speed::little-16-unsigned, acceleration::little-16-unsigned, flags::8>>
      )
      when driver in 0..1 and flags in 0..1 do
    {:ok,
     %__MODULE__{
       config_id: config_id,
       total_parts: total_parts,
       part_number: part_number,
       input_type: :gauge,
       driver: if(driver == 0, do: :vid6606, else: :direct),
       pins: [p0, p1, p2, p3],
       travel: travel,
       max_speed: max_speed,
       acceleration: acceleration,
       reverse: flags == 1
     }}
  end

  # Decode body - MT6701 (input_type = 0x08), exact 4-byte payload
  def decode_body(
        <<config_id::little-32-unsigned, total_parts::8-unsigned, part_number::8-unsigned, 0x08,
          i2c_address::8, pin::8, hysteresis::8, smoothing::8>>
      ) do
    {:ok,
     %__MODULE__{
       config_id: config_id,
       total_parts: total_parts,
       part_number: part_number,
       input_type: :mt6701,
       i2c_address: i2c_address,
       pin: pin,
       hysteresis: hysteresis,
       smoothing: smoothing
     }}
  end

  # Legacy MT6701 payload (firmware 3.4.x), exact 3 bytes
  def decode_body(
        <<config_id::little-32-unsigned, total_parts::8-unsigned, part_number::8-unsigned, 0x08,
          i2c_address::8, pin::8, _sensitivity::8>>
      ) do
    {:ok,
     %__MODULE__{
       config_id: config_id,
       total_parts: total_parts,
       part_number: part_number,
       input_type: :mt6701,
       i2c_address: i2c_address,
       pin: pin,
       legacy: true
     }}
  end

  def decode_body(_), do: {:error, :invalid_message}
end
