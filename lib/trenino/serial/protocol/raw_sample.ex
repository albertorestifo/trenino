defmodule Trenino.Serial.Protocol.RawSample do
  @moduledoc """
  One unfiltered tick value of an analog input (firmware >= 3.5.0).

  Format: [type=0x15][pin:u8][value:i16 LE]

  Sent once per 4 ms tick (about 250 per second) while the input's raw stream is on
  (see `SetRawStream`). The value is in the sensor's native counts (0-1023 for the ADC,
  0-16383 for an MT6701), before the device's filter.
  """

  alias Trenino.Serial.Protocol.Message

  @behaviour Message

  @type t() :: %__MODULE__{pin: integer(), value: integer()}

  defstruct [:pin, :value]

  @impl Message
  def encode(%__MODULE__{pin: pin, value: value})
      when pin in 0..255 and value in -32_768..32_767,
      do: {:ok, <<0x15, pin::8-unsigned, value::little-16-signed>>}

  def encode(%__MODULE__{}), do: {:error, :invalid_message}

  @impl Message
  def decode_body(<<pin::8-unsigned, value::little-16-signed>>),
    do: {:ok, %__MODULE__{pin: pin, value: value}}

  def decode_body(_), do: {:error, :invalid_message}
end
