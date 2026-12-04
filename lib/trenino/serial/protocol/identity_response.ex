defmodule Trenino.Serial.Protocol.IdentityResponse do
  @moduledoc """
  Identity response. 12 bytes, or 13 when the request set `report_board` and
  the firmware knows the flag: the last byte is then the board the firmware
  was built for.

  `board` is nil for the 12-byte form, the board's PlatformIO environment as
  an atom for a known id, and `:unknown` for id 0 or an id this app does not
  know yet.
  """

  alias Trenino.Serial.Protocol.Message

  @behaviour Message

  # Board ids from the firmware's protocol.h (Protocol::BOARD_*). Never reuse an id.
  @boards %{
    1 => :sparkfun_promicro16,
    2 => :leonardo,
    3 => :micro,
    4 => :uno,
    5 => :nanoatmega328new,
    6 => :megaatmega2560,
    7 => :due,
    8 => :esp32dev
  }
  @board_ids Map.new(@boards, fn {id, board} -> {board, id} end)

  @type board() ::
          :sparkfun_promicro16
          | :leonardo
          | :micro
          | :uno
          | :nanoatmega328new
          | :megaatmega2560
          | :due
          | :esp32dev
          | :unknown

  @type t() :: %__MODULE__{
          request_id: integer(),
          version: String.t(),
          config_id: integer(),
          board: board() | nil
        }

  defstruct [:request_id, :version, :config_id, :board]

  @impl Message
  def encode(%__MODULE__{
        request_id: request_id,
        version: version,
        config_id: config_id,
        board: board
      }) do
    {major, minor, patch} = parse_version(version)

    base =
      <<0x01, request_id::little-32-unsigned, major::8-unsigned, minor::8-unsigned,
        patch::8-unsigned, config_id::little-32-unsigned>>

    case board do
      nil -> {:ok, base}
      board -> {:ok, <<base::binary, Map.get(@board_ids, board, 0)::8-unsigned>>}
    end
  end

  @impl Message
  def decode_body(
        <<request_id::little-32-unsigned, major::8-unsigned, minor::8-unsigned, patch::8-unsigned,
          config_id::little-32-unsigned, rest::binary>>
      )
      when byte_size(rest) <= 1 do
    {:ok,
     %__MODULE__{
       request_id: request_id,
       version: "#{major}.#{minor}.#{patch}",
       config_id: config_id,
       board: decode_board(rest)
     }}
  end

  def decode_body(_), do: {:error, :invalid_message}

  defp decode_board(<<id::8-unsigned>>), do: Map.get(@boards, id, :unknown)
  defp decode_board(<<>>), do: nil

  defp parse_version(version) when is_binary(version) do
    [major, minor, patch] =
      version
      |> String.split(".")
      |> Enum.map(&String.to_integer/1)

    {major, minor, patch}
  end
end
