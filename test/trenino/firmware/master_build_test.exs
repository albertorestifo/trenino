defmodule Trenino.Firmware.MasterBuildTest do
  use Trenino.DataCase, async: false

  alias Trenino.Firmware.{FilePath, MasterBuild}

  setup :set_mimic_global

  setup do
    :persistent_term.erase({MasterBuild, :fetched})
    on_exit(fn -> :persistent_term.erase({MasterBuild, :fetched}) end)
  end

  @commit String.duplicate("ab12cd34", 5)
  @release_url "https://api.github.com/repos/albertorestifo/trenino_firmware/releases/tags/nightly"
  @manifest_url "https://example.com/nightly.json"
  @uno_url "https://example.com/trenino-arduino-uno.firmware.hex"
  @image ":00000001FF\n"

  defp sha(body), do: :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)

  defp release do
    %{
      "tag_name" => "nightly",
      "assets" => [
        %{"name" => "nightly.json", "browser_download_url" => @manifest_url},
        %{"name" => "trenino-arduino-uno.firmware.hex", "browser_download_url" => @uno_url}
      ]
    }
  end

  defp manifest(overrides \\ %{}) do
    Map.merge(
      %{
        "version" => "3.6.0",
        "commit" => @commit,
        "commitTitle" => "Resend input state",
        "commitDate" => "2026-12-12T10:00:00Z",
        "buildDate" => "2026-12-12T10:05:00Z",
        "project" => "trenino",
        "devices" => [
          %{
            "environment" => "uno",
            "displayName" => "Arduino Uno",
            "firmwareFile" => "trenino-arduino-uno.firmware.hex",
            "sha256" => sha(@image),
            "uploadConfig" => %{
              "protocol" => "arduino",
              "mcu" => "atmega328p",
              "speed" => 115_200
            }
          },
          # Published in the manifest but not as an asset: left out.
          %{
            "environment" => "leonardo",
            "displayName" => "Arduino Leonardo",
            "firmwareFile" => "trenino-arduino-leonardo.firmware.hex",
            "sha256" => sha("other"),
            "uploadConfig" => %{"protocol" => "avr109", "mcu" => "atmega32u4", "speed" => 57_600}
          },
          # No checksum: left out, so it can never be flashed unchecked.
          %{
            "environment" => "nanoatmega328new",
            "displayName" => "Arduino Nano",
            "firmwareFile" => "trenino-arduino-uno.firmware.hex",
            "uploadConfig" => %{
              "protocol" => "arduino",
              "mcu" => "atmega328p",
              "speed" => 115_200
            }
          }
        ]
      },
      overrides
    )
  end

  defp stub_github(manifest, image \\ @image) do
    stub(Req, :get, fn
      @release_url, _opts -> {:ok, %Req.Response{status: 200, body: release()}}
      @manifest_url, _opts -> {:ok, %Req.Response{status: 200, body: Jason.encode!(manifest)}}
      @uno_url, _opts -> {:ok, %Req.Response{status: 200, body: image}}
    end)
  end

  defp build do
    stub_github(manifest())
    {:ok, build} = MasterBuild.fetch(force: true)
    build
  end

  describe "fetch/0" do
    test "reads the commit and only images with a checksum and a published file" do
      stub_github(manifest())

      assert {:ok, %MasterBuild{} = build} = MasterBuild.fetch()
      assert build.version == "3.6.0"
      assert build.commit == @commit
      assert MasterBuild.short_commit(build) == "ab12cd3"
      assert build.commit_title == "Resend input state"
      assert build.build_date == ~U[2026-12-12 10:05:00Z]
      assert Map.keys(build.images) == ["uno"]
      assert build.images["uno"].download_url == @uno_url
    end

    test "reuses a recent fetch unless forced" do
      stub_github(manifest())
      assert {:ok, build} = MasterBuild.fetch()

      stub(Req, :get, fn _url, _opts -> flunk("fetched again") end)
      assert {:ok, ^build} = MasterBuild.fetch()

      stub_github(manifest(%{"version" => "3.7.0"}))
      assert {:ok, %MasterBuild{version: "3.7.0"}} = MasterBuild.fetch(force: true)
    end

    test "reports a missing nightly release as not published" do
      stub(Req, :get, fn @release_url, _opts -> {:ok, %Req.Response{status: 404, body: %{}}} end)
      assert {:error, :not_published} = MasterBuild.fetch()
    end

    test "reports a release without nightly.json as not published" do
      stub(Req, :get, fn @release_url, _opts ->
        {:ok, %Req.Response{status: 200, body: %{"assets" => []}}}
      end)

      assert {:error, :not_published} = MasterBuild.fetch()
    end

    test "refuses a manifest without a full commit SHA" do
      stub_github(manifest(%{"commit" => "main"}))
      assert {:error, :invalid_manifest} = MasterBuild.fetch()
    end

    test "refuses a board name that is not a plain environment" do
      [uno | _] = manifest()["devices"]
      stub_github(manifest(%{"devices" => [%{uno | "environment" => "../uno"}]}))

      assert {:ok, build} = MasterBuild.fetch()
      assert build.images == %{}
    end
  end

  describe "download/2" do
    setup do
      on_exit(fn ->
        for path <- Path.wildcard(Path.join(FilePath.cache_dir(), "master-*")),
            do: File.rm(path)
      end)
    end

    test "downloads a matching image into the cache under its commit" do
      build = build()

      assert {:ok, path} = MasterBuild.download(build, "uno")
      assert Path.basename(path) == "master-ab12cd3_uno.hex"
      assert File.read!(path) == @image
    end

    test "removes the board's images of older master builds" do
      old = Path.join(FilePath.cache_dir(), "master-0000000_uno.hex")
      other_board = Path.join(FilePath.cache_dir(), "master-0000000_leonardo.hex")
      File.mkdir_p!(FilePath.cache_dir())
      File.write!(old, "old")
      File.write!(other_board, "old")

      assert {:ok, _path} = MasterBuild.download(build(), "uno")
      refute File.exists?(old)
      assert File.exists?(other_board)
    end

    test "uses an intact cached copy without downloading again" do
      build = build()
      assert {:ok, path} = MasterBuild.download(build, "uno")

      stub(Req, :get, fn _url, _opts -> flunk("downloaded again") end)
      assert {:ok, ^path} = MasterBuild.download(build, "uno")
    end

    test "replaces a cached copy that does not match its checksum" do
      build = build()
      path = MasterBuild.image_path(build, build.images["uno"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "corrupt")

      assert {:ok, ^path} = MasterBuild.download(build, "uno")
      assert File.read!(path) == @image
    end

    test "refuses an image that does not match its checksum and caches nothing" do
      build = build()
      stub_github(manifest(), ":00000001FE\n")

      assert {:error, :checksum_mismatch} = MasterBuild.download(build, "uno")
      refute File.exists?(MasterBuild.image_path(build, build.images["uno"]))
    end

    test "refuses a board the build has no image for" do
      assert {:error, :no_image_for_board} = MasterBuild.download(build(), "leonardo")
    end
  end
end
