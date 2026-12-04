defmodule Trenino.Firmware.BoardDetection do
  @moduledoc """
  Works out which firmware environment (board) a device needs, so a firmware
  update does not have to ask for it.

  Two sources, most reliable first:

    1. `:device` - firmware that reports its board in IdentityResponse. This is
       the environment the running image was built for.
    2. `:usb` - the USB vendor and product id of the port, for boards whose id
       names one environment. On the ATmega32U4 boards (Leonardo, Micro,
       Pro Micro) the id comes from the running sketch, so it names the
       environment last flashed. On the Uno and Mega it is the USB chip's.
       USB-serial chips shared by many boards (CH340, FTDI, as on the Nano)
       name nothing and are left unknown.

  Returns the environment as a string, matching the release manifest.
  """

  @type source :: :device | :usb

  # Sketch (not bootloader) ids. Bootloader ids are ignored on purpose: a board
  # sitting in its bootloader says nothing about the image it will run.
  @usb_environments %{
    {0x2341, 0x8036} => "leonardo",
    {0x2A03, 0x8036} => "leonardo",
    {0x2341, 0x8037} => "micro",
    {0x2A03, 0x8037} => "micro",
    {0x1B4F, 0x9206} => "sparkfun_promicro16",
    {0x2341, 0x0043} => "uno",
    {0x2341, 0x0001} => "uno",
    {0x2A03, 0x0043} => "uno",
    {0x2341, 0x0010} => "megaatmega2560",
    {0x2341, 0x0042} => "megaatmega2560",
    {0x2A03, 0x0010} => "megaatmega2560",
    {0x2A03, 0x0042} => "megaatmega2560"
  }

  @doc """
  The environment a device reports in IdentityResponse, or nil when it
  reported none or an id this app does not know.
  """
  @spec from_identity(atom() | nil) :: String.t() | nil
  def from_identity(board) when board in [nil, :unknown, :unrecognized], do: nil
  def from_identity(board) when is_atom(board), do: Atom.to_string(board)

  # Sketch ids of boards we do not build for, still never a bootloader.
  @other_sketch_ids [{0x1B4F, 0x9204}]

  @doc """
  True if the USB id is a running sketch (not a bootloader) of a 32U4, Uno or
  Mega board.
  """
  @spec sketch_usb_ids?({integer(), integer()} | nil) :: boolean()
  def sketch_usb_ids?(usb_ids),
    do: Map.has_key?(@usb_environments, usb_ids) or usb_ids in @other_sketch_ids

  @doc """
  The environment named by a port's USB vendor and product id, or nil.
  """
  @spec from_usb_ids({integer(), integer()} | nil) :: String.t() | nil
  def from_usb_ids({vendor_id, product_id}),
    do: Map.get(@usb_environments, {vendor_id, product_id})

  def from_usb_ids(_), do: nil

  @doc """
  Picks the most reliable source: the device's own report, then its USB id.

  A board id this app does not know (newer firmware for a newer board) is
  never second-guessed from the USB id: boards share USB ids, so the guess
  could name the wrong one.
  """
  @spec detect(atom() | nil, {integer(), integer()} | nil) ::
          {String.t(), source()} | nil
  def detect(:unrecognized, _usb_ids), do: nil

  def detect(identity_board, usb_ids) do
    case {from_identity(identity_board), from_usb_ids(usb_ids)} do
      {env, _} when is_binary(env) -> {env, :device}
      {nil, env} when is_binary(env) -> {env, :usb}
      _ -> nil
    end
  end

  @doc """
  USB vendor and product id from a `Circuits.UART.enumerate/0` entry, if listed.
  """
  @spec usb_ids(map()) :: {integer(), integer()} | nil
  def usb_ids(%{vendor_id: vendor_id, product_id: product_id})
      when is_integer(vendor_id) and is_integer(product_id),
      do: {vendor_id, product_id}

  def usb_ids(_info), do: nil
end
