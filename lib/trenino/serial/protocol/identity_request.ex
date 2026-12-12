defmodule Trenino.Serial.Protocol.IdentityRequest do
  @moduledoc """
  Identity request: `[0][request_id u32]`, plus a flags byte when any flag is
  set.

    * bit 0, `report_board`: append the board id to the response (3.6.0).
    * bit 1, `resend_state`: send every input's current state after the
      response (3.7.0).
    * bit 2, `report_serial`: append the board id and the device serial
      (3.7.0).

  Firmware has always ignored bytes after `request_id` and ignores flag bits
  it does not know, so the flags are safe to send to any version.
  """

  import Bitwise

  alias Trenino.Serial.Protocol.Message

  @behaviour Message

  @flag_board 0x01
  @flag_resend_state 0x02
  @flag_serial 0x04

  @type t() :: %__MODULE__{
          request_id: integer(),
          report_board: boolean(),
          resend_state: boolean(),
          report_serial: boolean()
        }

  defstruct [:request_id, report_board: false, resend_state: false, report_serial: false]

  @impl Message
  def encode(%__MODULE__{request_id: request_id} = request) do
    case flags(request) do
      0 -> {:ok, <<0x00, request_id::little-32-unsigned>>}
      flags -> {:ok, <<0x00, request_id::little-32-unsigned, flags::8-unsigned>>}
    end
  end

  defp flags(%__MODULE__{} = request) do
    flag(request.report_board, @flag_board) ||| flag(request.resend_state, @flag_resend_state) |||
      flag(request.report_serial, @flag_serial)
  end

  defp flag(true, bit), do: bit
  defp flag(false, _bit), do: 0

  @impl Message
  def decode_body(<<request_id::little-32-unsigned>>) do
    {:ok, %__MODULE__{request_id: request_id}}
  end

  def decode_body(<<request_id::little-32-unsigned, flags::8-unsigned>>) do
    {:ok,
     %__MODULE__{
       request_id: request_id,
       report_board: (flags &&& @flag_board) != 0,
       resend_state: (flags &&& @flag_resend_state) != 0,
       report_serial: (flags &&& @flag_serial) != 0
     }}
  end

  def decode_body(_), do: {:error, :invalid_message}
end
