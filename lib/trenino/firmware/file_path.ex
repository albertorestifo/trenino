defmodule Trenino.Firmware.FilePath do
  @moduledoc """
  Utilities for firmware file path management.

  Provides predictable file paths based on release version and board type,
  eliminating the need to track file paths in the database.
  """

  alias Trenino.Firmware.{BoardConfig, FirmwareFile, FirmwareRelease}

  # Read at compile time: Mix is not available in a running release.
  @mix_env Mix.env()

  @doc """
  Get the firmware cache directory.

  In a release (built with `MIX_ENV=prod`) it is a `firmware` folder in the
  platform's user cache directory, never inside the installed app:

    * macOS: `~/Library/Caches/Trenino/firmware`
    * Windows: `%LOCALAPPDATA%\\Trenino\\Cache\\firmware`
    * Linux: `$XDG_CACHE_HOME/trenino/firmware` (`~/.cache/trenino/firmware`)

  Otherwise it is `priv/firmware_cache`.
  """
  @spec cache_dir() :: String.t()
  def cache_dir, do: cache_dir(@mix_env, :os.type())

  @doc false
  @spec cache_dir(atom(), {atom(), atom()}) :: String.t()
  def cache_dir(:prod, os_type) do
    # Lower case on Linux, as for the data directory in config/runtime.exs.
    name = if match?({:unix, os} when os != :darwin, os_type), do: "trenino", else: "Trenino"
    Path.join(:filename.basedir(:user_cache, name, %{os: basedir_os(os_type)}), "firmware")
  end

  def cache_dir(_mix_env, _os_type), do: Application.app_dir(:trenino, "priv/firmware_cache")

  defp basedir_os({:win32, _}), do: :windows
  defp basedir_os({:unix, :darwin}), do: :darwin
  defp basedir_os({:unix, _}), do: :linux

  @doc """
  Ensure the firmware cache directory exists.

  Creates the directory if needed.
  """
  @spec ensure_cache_dir() :: :ok | {:error, {:cache_dir_error, term()}}
  def ensure_cache_dir do
    case File.mkdir_p(cache_dir()) do
      :ok -> :ok
      {:error, reason} -> {:error, {:cache_dir_error, reason}}
    end
  end

  @doc """
  Get the expected file path for a firmware file.

  Generates a predictable path based on version and board type:
  `cache_dir/v1.0.1_sparkfun_pro_micro.hex`

  Prefers the environment field over board_type when available.

  ## Examples

      iex> file = %FirmwareFile{
      ...>   firmware_release: %FirmwareRelease{version: "1.0.1"},
      ...>   board_type: :sparkfun_pro_micro
      ...> }
      iex> FilePath.firmware_path(file)
      "/path/to/cache/v1.0.1_sparkfun_pro_micro.hex"

      iex> FilePath.firmware_path("1.0.1", :arduino_uno)
      "/path/to/cache/v1.0.1_arduino_uno.hex"
  """
  @spec firmware_path(FirmwareFile.t()) :: String.t()
  def firmware_path(%FirmwareFile{firmware_release: %FirmwareRelease{} = release} = file) do
    # Prefer environment over board_type for forward compatibility
    identifier = file.environment || file.board_type
    firmware_path(release.version, identifier)
  end

  @spec firmware_path(String.t(), BoardConfig.board_type() | String.t()) :: String.t()
  def firmware_path(version, identifier) when is_binary(version) do
    # Convert atom to string if needed
    identifier_str = if is_atom(identifier), do: Atom.to_string(identifier), else: identifier
    filename = "v#{version}_#{identifier_str}.hex"
    Path.join(cache_dir(), filename)
  end

  @doc """
  Check if firmware is downloaded for a given file.

  Returns `true` if the file exists on disk, `false` otherwise.

  ## Examples

      iex> file = %FirmwareFile{
      ...>   firmware_release: %FirmwareRelease{version: "1.0.1"},
      ...>   board_type: :arduino_uno
      ...> }
      iex> FilePath.downloaded?(file)
      false
  """
  @spec downloaded?(FirmwareFile.t()) :: boolean()
  def downloaded?(%FirmwareFile{} = file) do
    file
    |> firmware_path()
    |> File.exists?()
  end

  @spec downloaded?(String.t(), BoardConfig.board_type() | String.t()) :: boolean()
  def downloaded?(version, identifier) when is_binary(version) do
    version
    |> firmware_path(identifier)
    |> File.exists?()
  end

  @doc """
  List all downloaded firmware files in the cache.

  Returns a list of `{version, board_type, path}` tuples for all .hex files
  that match the expected naming pattern.
  """
  @spec list_downloaded() :: [{String.t(), BoardConfig.board_type(), String.t()}]
  def list_downloaded do
    case File.ls(cache_dir()) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".hex"))
        |> Enum.map(&parse_filename/1)
        |> Enum.filter(&(&1 != nil))
        |> Enum.map(fn {version, board_type} ->
          {version, board_type, firmware_path(version, board_type)}
        end)

      {:error, _} ->
        []
    end
  end

  # Parse a filename like "v1.0.1_arduino_uno.hex" into {version, board_type}
  defp parse_filename(filename) do
    case Regex.run(~r/^v([0-9.]+)_([a-z_]+)\.hex$/, filename) do
      [_, version, board_type_str] ->
        # Validate board type is known
        board_type = String.to_atom(board_type_str)

        if board_type in BoardConfig.board_types() do
          {version, board_type}
        else
          nil
        end

      _ ->
        nil
    end
  end
end
