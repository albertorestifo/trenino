defmodule Trenino.DevMode do
  @moduledoc """
  Tools for working on Trenino itself, such as flashing firmware built from
  the latest trenino_firmware master. On only when the app runs in the dev
  environment (`mix phx.server`): `config :trenino, :dev_mode, true` is set in
  `config/dev.exs` and nowhere else, so releases never show them.
  """

  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:trenino, :dev_mode, false) == true
end
