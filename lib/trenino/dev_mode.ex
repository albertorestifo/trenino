defmodule Trenino.DevMode do
  @moduledoc """
  Tools for working on Trenino itself, such as flashing firmware built from
  the latest trenino_firmware master. On only when the app was compiled in
  the `dev` Mix environment (`mix phx.server`); releases are built with
  `MIX_ENV=prod` and never show them.
  """

  # Read at compile time: Mix is not available in a running release.
  @dev? Mix.env() == :dev

  @spec enabled?() :: boolean()
  def enabled?, do: @dev?
end
