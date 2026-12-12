defmodule Trenino.Firmware.FilePathTest do
  use ExUnit.Case, async: true

  alias Trenino.Firmware.FilePath

  describe "cache_dir/2 in a release" do
    test "uses the platform's user cache folder, outside the app" do
      for os_type <- [{:unix, :darwin}, {:unix, :linux}, {:win32, :nt}] do
        dir = FilePath.cache_dir(:prod, os_type)
        assert Path.basename(dir) == "firmware"
        refute String.starts_with?(dir, Application.app_dir(:trenino))
      end
    end

    test "macOS uses Library/Caches" do
      assert FilePath.cache_dir(:prod, {:unix, :darwin}) =~
               ~r{/Library/Caches/Trenino/firmware$}
    end

    test "Linux uses the XDG cache folder, lower case" do
      assert FilePath.cache_dir(:prod, {:unix, :linux}) =~ ~r{/trenino/firmware$}
      refute FilePath.cache_dir(:prod, {:unix, :linux}) =~ "Trenino"
    end

    test "Windows uses the local app data cache folder" do
      assert FilePath.cache_dir(:prod, {:win32, :nt}) =~ ~r{Trenino[/\\]Cache[/\\]firmware$}
    end
  end

  test "dev and test cache firmware in priv" do
    expected = Application.app_dir(:trenino, "priv/firmware_cache")
    assert FilePath.cache_dir(:dev, {:unix, :darwin}) == expected
    assert FilePath.cache_dir(:test, {:win32, :nt}) == expected
    assert FilePath.cache_dir() == expected
  end
end
