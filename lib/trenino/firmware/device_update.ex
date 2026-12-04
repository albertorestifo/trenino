defmodule Trenino.Firmware.DeviceUpdate do
  @moduledoc """
  What a firmware update means for one device: which board it is, whether it
  runs an older version than a release, and which firmware file fits it.

  The board comes from `Trenino.Firmware.BoardDetection` via the device
  connection. A board is only used when the release has a file for it, so a
  device is never flashed with an image for a board the release lacks.
  """

  alias Trenino.Firmware
  alias Trenino.Firmware.{DeviceRegistry, FirmwareFile, FirmwareRelease}
  alias Trenino.Serial.Connection.DeviceConnection

  @type t :: %__MODULE__{
          port: String.t(),
          version: String.t() | nil,
          board: String.t() | nil,
          board_name: String.t() | nil,
          board_source: Trenino.Firmware.BoardDetection.source() | nil,
          outdated?: boolean(),
          no_firmware?: boolean(),
          file: FirmwareFile.t() | nil
        }

  # no_firmware? is true when the board is known but the release has no image
  # for it: the device cannot be updated to this release at all.
  defstruct [
    :port,
    :version,
    :board,
    :board_name,
    :board_source,
    :file,
    outdated?: false,
    no_firmware?: false
  ]

  @doc """
  Plans the update of `device` to `release` (nil when there is no release).
  `release` must have its `firmware_files` loaded.
  """
  @spec plan(DeviceConnection.t(), FirmwareRelease.t() | nil) :: t()
  def plan(%DeviceConnection{} = device, release) do
    file = release && board_file(release, device.board)

    %__MODULE__{
      port: device.port,
      version: device.device_version,
      board: file && device.board,
      board_name: device.board && board_name(device.board),
      board_source: file && device.board_source,
      outdated?: outdated?(device.device_version, release),
      no_firmware?: release != nil and device.board != nil and file == nil,
      file: file
    }
  end

  @doc "True when the board is known, so the update needs no question."
  @spec board_known?(t()) :: boolean()
  def board_known?(%__MODULE__{file: file}), do: file != nil

  @doc "Display name of an environment, falling back to the environment itself."
  @spec board_name(String.t()) :: String.t()
  def board_name(environment) when is_binary(environment) do
    case DeviceRegistry.get_device_config(environment) do
      {:ok, config} -> config.display_name
      {:error, :unknown_device} -> environment
    end
  end

  defp board_file(_release, nil), do: nil

  defp board_file(%FirmwareRelease{firmware_files: files} = release, board) when is_list(files) do
    case Enum.find(files, &(&1.environment == board)) do
      nil -> nil
      %FirmwareFile{} = file -> %FirmwareFile{file | firmware_release: release}
    end
  end

  defp outdated?(nil, _release), do: false
  defp outdated?(_version, nil), do: false

  defp outdated?(version, %FirmwareRelease{version: latest}) do
    Firmware.compare_versions(latest, version) == :gt
  rescue
    # A version string Version cannot parse never blocks the page.
    Version.InvalidVersionError -> false
  end
end
