defmodule Trenino.Serial.Protocol.SetRawStream do
  @moduledoc """
  Turns the raw sample stream of an analog input on or off (firmware >= 3.5.0).

  Format: [type=0x14][pin:u8][enable:u8], exactly 3 bytes.

  While the stream is on, the device sends a `RawSample` for every 4 ms tick of the
  input, in parallel with its normal filtered `InputValue` reports. Enabling again
  renews the stream; the device turns it off by itself 5 s after the last enable, so a
  host that goes away cannot leave it on. The device ignores pins that are not analog or
  MT6701 inputs. Fire-and-forget: the device never replies.
  """

  alias Trenino.Serial.Protocol.Message

  @behaviour Message

  @type t() :: %__MODULE__{pin: integer(), enable: boolean()}

  defstruct [:pin, enable: true]

  @impl Message
  def encode(%__MODULE__{pin: pin, enable: enable}) when pin in 0..255 and is_boolean(enable),
    do: {:ok, <<0x14, pin::8-unsigned, if(enable, do: 1, else: 0)::8-unsigned>>}

  def encode(%__MODULE__{}), do: {:error, :invalid_message}

  @impl Message
  def decode_body(<<pin::8-unsigned, enable::8-unsigned>>) when enable in 0..1,
    do: {:ok, %__MODULE__{pin: pin, enable: enable == 1}}

  def decode_body(_), do: {:error, :invalid_message}
end
