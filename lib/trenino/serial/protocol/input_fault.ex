defmodule Trenino.Serial.Protocol.InputFault do
  @moduledoc """
  An input on the device went faulty, or works again (firmware with type 0x16).

  Format: [type=0x16][pin:u8][code:u8]

  `pin` is the pin the input reports `InputValue` under. While an input is faulty the
  device sends no `InputValue` or `RawSample` for it. Sent when the state changes, and
  for every faulty input again after each `IdentityRequest`.

  Reasons:
    * `:ok` (0) - the input works again
    * `:open` (1) - nothing on the analog pin: its signal wire is off
    * `:no_response` (2) - an I2C angle sensor does not answer
    * `:unknown` - a code this version does not know
  """

  alias Trenino.Serial.Protocol.Message

  @behaviour Message

  @type reason :: :ok | :open | :no_response | :unknown
  @type t() :: %__MODULE__{pin: integer(), reason: reason()}

  defstruct [:pin, :reason]

  @codes %{ok: 0, open: 1, no_response: 2}
  @reasons Map.new(@codes, fn {reason, code} -> {code, reason} end)

  @impl Message
  def encode(%__MODULE__{pin: pin, reason: reason})
      when pin in 0..255 and is_map_key(@codes, reason),
      do: {:ok, <<0x16, pin::8-unsigned, Map.fetch!(@codes, reason)::8-unsigned>>}

  def encode(%__MODULE__{}), do: {:error, :invalid_message}

  @impl Message
  def decode_body(<<pin::8-unsigned, code::8-unsigned>>),
    do: {:ok, %__MODULE__{pin: pin, reason: Map.get(@reasons, code, :unknown)}}

  def decode_body(_), do: {:error, :invalid_message}
end
