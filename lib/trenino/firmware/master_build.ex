defmodule Trenino.Firmware.MasterBuild do
  @moduledoc """
  The firmware built from the latest trenino_firmware master, for testing
  upcoming changes in dev mode (see `Trenino.DevMode`).

  The firmware repository keeps a rolling prerelease tagged `nightly`, whose
  assets its nightly workflow replaces on every push to master. Its manifest
  is `nightly.json`: the same shape as a release's `release.json` (which the
  release scan in `Trenino.Firmware.Downloader` looks for, and must never find
  here), plus the built commit and each image's sha256.

  A master build is never stored as a `FirmwareRelease`: it would count as the
  newest release for update checks and notifications. Images are cached under
  their commit, and every image is checked against the manifest's sha256 so a
  download that catches the workflow replacing assets is refused rather than
  flashed.
  """

  require Logger

  alias Trenino.Firmware.FilePath

  @github_repo "albertorestifo/trenino_firmware"
  @release_url "https://api.github.com/repos/#{@github_repo}/releases/tags/nightly"
  @manifest_name "nightly.json"

  defmodule Image do
    @moduledoc "One board's image in a master build."

    @type t :: %__MODULE__{
            environment: String.t(),
            display_name: String.t(),
            filename: String.t(),
            download_url: String.t(),
            sha256: String.t()
          }

    @enforce_keys [:environment, :display_name, :filename, :download_url, :sha256]
    defstruct @enforce_keys
  end

  @type t :: %__MODULE__{
          version: String.t(),
          commit: String.t(),
          commit_title: String.t() | nil,
          commit_date: DateTime.t() | nil,
          build_date: DateTime.t() | nil,
          images: %{String.t() => Image.t()}
        }

  @enforce_keys [:version, :commit, :images]
  defstruct [:version, :commit, :commit_title, :commit_date, :build_date, images: %{}]

  @type error ::
          :not_published
          | :invalid_manifest
          | :no_image_for_board
          | :checksum_mismatch
          | {:http_error, integer()}
          | term()

  # A fetched build is reused for this long unless a fetch is forced, so
  # opening the Firmware page often stays within GitHub's unauthenticated
  # rate limit (60 requests an hour).
  @cache_ttl_ms :timer.minutes(5)
  @cache_key {__MODULE__, :fetched}

  @doc """
  The newest master build's manifest from GitHub. Reuses one fetched in the
  last few minutes unless `force: true`.
  """
  @spec fetch(keyword()) :: {:ok, t()} | {:error, error()}
  def fetch(opts \\ []) do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@cache_key, nil) do
      {%__MODULE__{} = build, at} when now - at < @cache_ttl_ms ->
        if Keyword.get(opts, :force, false), do: fetch_and_cache(now), else: {:ok, build}

      _ ->
        fetch_and_cache(now)
    end
  end

  defp fetch_and_cache(now) do
    with {:ok, build} <- fetch_from_github() do
      :persistent_term.put(@cache_key, {build, now})
      {:ok, build}
    end
  end

  defp fetch_from_github do
    with {:ok, release} <- get_json(@release_url, github_headers()),
         {:ok, asset_urls} <- asset_urls(release),
         {:ok, manifest_url} <- Map.fetch(asset_urls, @manifest_name) |> or_error(:not_published),
         {:ok, manifest} <- get_json(manifest_url, []) do
      parse_manifest(manifest, asset_urls)
    else
      {:error, {:http_error, 404}} -> {:error, :not_published}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Short form of a commit SHA, as GitHub shows it."
  @spec short_commit(t()) :: String.t()
  def short_commit(%__MODULE__{commit: commit}), do: String.slice(commit, 0, 7)

  @doc "Link to the built commit on GitHub."
  @spec commit_url(t()) :: String.t()
  def commit_url(%__MODULE__{commit: commit}),
    do: "https://github.com/#{@github_repo}/commit/#{commit}"

  @doc """
  Downloads the image for `environment` into the firmware cache, unless an
  intact copy is already there, and returns its path. The file is checked
  against the manifest's sha256 before it is put in place.
  """
  @spec download(t(), String.t()) :: {:ok, String.t()} | {:error, error()}
  def download(%__MODULE__{} = build, environment) when is_binary(environment) do
    with {:ok, %Image{} = image} <-
           Map.fetch(build.images, environment) |> or_error(:no_image_for_board),
         :ok <- FilePath.ensure_cache_dir() do
      path = image_path(build, image)

      if intact?(path, image.sha256) do
        {:ok, path}
      else
        fetch_image(image, path)
      end
    end
  end

  @doc "Cache path of a master build's image for one board."
  @spec image_path(t(), Image.t()) :: String.t()
  def image_path(%__MODULE__{} = build, %Image{} = image) do
    Path.join(
      FilePath.cache_dir(),
      "master-#{short_commit(build)}_#{image.environment}#{Path.extname(image.filename)}"
    )
  end

  @doc "A message for the user about a failed fetch or download."
  @spec error_message(error()) :: String.t()
  def error_message(:not_published),
    do:
      "No master build is published right now. If the firmware's nightly workflow is " <>
        "publishing one, fetch again in a minute."

  def error_message(:invalid_manifest), do: "The master build's manifest could not be read."

  def error_message(:no_image_for_board), do: "The master build has no image for this board."

  def error_message(:checksum_mismatch),
    do:
      "The download did not match the master build this page shows: master has moved on, " <>
        "or the nightly workflow is replacing it. Fetching the newest build; flash again, " <>
        "and if this repeats, wait a minute for the workflow to finish."

  def error_message({:http_error, 403}),
    do: "GitHub refused the request (HTTP 403), probably its rate limit. Try again later."

  def error_message({:http_error, 404}),
    do: "The master build's file is missing, probably being replaced. Fetch again in a minute."

  def error_message({:http_error, status}), do: "GitHub answered with HTTP #{status}."

  def error_message({:cache_dir_error, reason}),
    do: "Could not write to the firmware cache (#{inspect(reason)})."

  def error_message(_reason),
    do: "Could not reach GitHub. Check your internet connection and try again."

  # Fetching

  defp fetch_image(%Image{} = image, path) do
    Logger.info("Downloading master firmware #{image.filename}")

    with {:ok, body} <- get_binary(image.download_url),
         :ok <- verify(body, image.sha256) do
      partial = "#{path}.part-#{System.unique_integer([:positive])}"

      result =
        with :ok <- File.write(partial, body),
             :ok <- File.rename(partial, path) do
          remove_older_images(path, image)
          {:ok, path}
        else
          {:error, reason} -> {:error, {:cache_dir_error, reason}}
        end

      File.rm(partial)
      result
    end
  end

  # Master builds change with every push; keep only the newest per board.
  defp remove_older_images(path, %Image{environment: env}) do
    Path.join(FilePath.cache_dir(), "master-*_#{env}.*")
    |> Path.wildcard()
    |> Enum.reject(&(&1 == path or String.contains?(&1, ".part-")))
    |> Enum.each(&File.rm/1)
  end

  defp verify(body, sha256) do
    if sha256_hex(body) == String.downcase(sha256),
      do: :ok,
      else: {:error, :checksum_mismatch}
  end

  defp intact?(path, sha256) do
    case File.read(path) do
      {:ok, body} -> verify(body, sha256) == :ok
      {:error, _} -> false
    end
  end

  defp sha256_hex(body), do: :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)

  defp get_json(url, headers) do
    case Req.get(url, headers: headers) do
      {:ok, %{status: 200, body: body}} when is_map(body) ->
        {:ok, body}

      {:ok, %{status: 200, body: body}} when is_binary(body) ->
        case Jason.decode(body) do
          {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
          _ -> {:error, :invalid_manifest}
        end

      {:ok, %{status: 200}} ->
        {:error, :invalid_manifest}

      {:ok, %{status: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        Logger.warning("Fetching #{url} failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp get_binary(url) do
    case Req.get(url, decode_body: false) do
      {:ok, %{status: 200, body: body}} when is_binary(body) -> {:ok, body}
      {:ok, %{status: status}} -> {:error, {:http_error, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp github_headers do
    headers = [
      {"accept", "application/vnd.github.v3+json"},
      {"user-agent", "trenino/1.0"}
    ]

    case Application.get_env(:trenino, :github_token) do
      nil -> headers
      token -> [{"authorization", "token #{token}"} | headers]
    end
  end

  defp or_error({:ok, value}, _reason), do: {:ok, value}
  defp or_error(:error, reason), do: {:error, reason}

  # Manifest

  defp asset_urls(%{"assets" => assets}) when is_list(assets) do
    urls =
      for %{"name" => name, "browser_download_url" => url} <- assets,
          is_binary(name) and is_binary(url),
          into: %{},
          do: {name, url}

    {:ok, urls}
  end

  defp asset_urls(_release), do: {:error, :invalid_manifest}

  defp parse_manifest(
         %{"version" => version, "commit" => commit, "devices" => devices} = manifest,
         asset_urls
       )
       when is_binary(version) and is_binary(commit) and is_list(devices) do
    if Regex.match?(~r/\A[0-9a-f]{40}\z/, commit) do
      {:ok,
       %__MODULE__{
         version: version,
         commit: commit,
         commit_title: string_or_nil(manifest["commitTitle"]),
         commit_date: parse_datetime(manifest["commitDate"]),
         build_date: parse_datetime(manifest["buildDate"]),
         images: parse_images(devices, asset_urls)
       }}
    else
      {:error, :invalid_manifest}
    end
  end

  defp parse_manifest(_manifest, _asset_urls), do: {:error, :invalid_manifest}

  # A device without a valid checksum or a published file is left out, so it
  # can never be flashed unchecked.
  defp parse_images(devices, asset_urls) do
    for %{"environment" => env, "firmwareFile" => file, "sha256" => sha} = device <- devices,
        is_binary(env) and is_binary(file) and is_binary(sha),
        Regex.match?(~r/\A[a-z0-9_]+\z/, env),
        Regex.match?(~r/\A[0-9a-fA-F]{64}\z/, sha),
        url = Map.get(asset_urls, file),
        is_binary(url),
        into: %{} do
      {env,
       %Image{
         environment: env,
         display_name: string_or_nil(device["displayName"]) || env,
         filename: file,
         download_url: url,
         sha256: String.downcase(sha)
       }}
    end
  end

  defp string_or_nil(value) when is_binary(value) and value != "", do: value
  defp string_or_nil(_value), do: nil

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      _ -> nil
    end
  end

  defp parse_datetime(_value), do: nil
end
