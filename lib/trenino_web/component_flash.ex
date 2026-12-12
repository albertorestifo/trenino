defmodule TreninoWeb.ComponentFlash do
  @moduledoc """
  Flash messages from a LiveComponent.

  A LiveComponent's own flash (`put_flash/3` on the component's socket) reaches
  the page only when the component redirects, so a message put there is never
  shown. `put/3` sends `{:component_flash, kind, message}` to the page instead;
  components run in the page's process, so `self()` is the page. The page
  handles it with `handle_info/2` and calls `put_flash/3` on its own socket.

  Pages hosting a component that uses this must handle the message. Today those
  are `TreninoWeb.TrainEditLive` and `TreninoWeb.ConfigurationEditLive`.
  """

  alias Phoenix.LiveView.Socket

  @spec put(Socket.t(), :info | :error, String.t()) :: Socket.t()
  def put(%Socket{} = socket, kind, message)
      when kind in [:info, :error] and is_binary(message) do
    send(self(), {:component_flash, kind, message})
    socket
  end
end
