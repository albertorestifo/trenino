defmodule Trenino.Serial.Protocol.IdentityRequest do
  @moduledoc """
  Identity request: `[0][request_id u32]`, plus a flags byte when
  `report_board` is set.

  Flag bit 0 asks the firmware to append its board id to the response.
  Firmware has always ignored bytes after `request_id`, so the flag is safe to
  send to any version; firmware that does not know it answers without a board.
  """

  import Bitwise

  alias Trenino.Serial.Protocol.Message

  @behaviour Message

  @flag_board 0x01

  @type t() :: %__MODULE__{
          request_id: integer(),
          report_board: boolean()
        }

  defstruct [:request_id, report_board: false]

  @impl Message
  def encode(%__MODULE__{request_id: request_id, report_board: false}) do
    {:ok, <<0x00, request_id::little-32-unsigned>>}
  end

  def encode(%__MODULE__{request_id: request_id, report_board: true}) do
    {:ok, <<0x00, request_id::little-32-unsigned, @flag_board::8-unsigned>>}
  end

  @impl Message
  def decode_body(<<request_id::little-32-unsigned>>) do
    {:ok, %__MODULE__{request_id: request_id}}
  end

  def decode_body(<<request_id::little-32-unsigned, flags::8-unsigned>>) do
    {:ok,
     %__MODULE__{request_id: request_id, report_board: (flags &&& @flag_board) == @flag_board}}
  end

  def decode_body(_), do: {:error, :invalid_message}
end
