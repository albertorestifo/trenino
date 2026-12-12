defmodule Trenino.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    Logger.add_handlers(:trenino)

    children =
      [
        TreninoWeb.Telemetry,
        Trenino.Repo,
        {Ecto.Migrator,
         repos: Application.fetch_env!(:trenino, :ecto_repos), skip: skip_migrations?()},
        Trenino.Firmware.DeviceRegistry,
        {DNSCluster, query: Application.get_env(:trenino, :dns_cluster_query) || :ignore},
        {Phoenix.PubSub, name: Trenino.PubSub},
        {Registry, keys: :unique, name: Trenino.Registry},
        {Registry, keys: :unique, name: Trenino.MCP.SessionRegistry},
        {Task.Supervisor, name: Trenino.TaskSupervisor},
        {DynamicSupervisor,
         name: Trenino.Simulator.Backend.SimRail.StreamSupervisor, strategy: :one_for_one},
        {Registry, keys: :unique, name: Trenino.Serial.PortRegistry},
        {DynamicSupervisor, name: Trenino.Serial.PortSupervisor, strategy: :one_for_one},
        Trenino.Serial.Connection,
        Trenino.Hardware.ConfigurationManager,
        Trenino.Hardware.Calibration.SessionSupervisor,
        Trenino.Firmware.UploadManager,
        Trenino.Train.Detection,
        Trenino.Train.Calibration.SessionSupervisor,
        # Start to serve requests, typically the last entry
        TreninoWeb.Endpoint
      ]
      |> List.flatten()
      |> Kernel.++(
        simulator_connection_child() ++
          simulator_watcher_child() ++
          lever_controller_child() ++
          button_controller_child() ++
          selector_controller_child() ++
          output_controller_child() ++
          display_controller_child() ++
          gauge_controller_child() ++
          script_runner_child() ++
          update_checker_child() ++
          app_version_checker_child()
      )

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Trenino.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    TreninoWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp skip_migrations? do
    # Skip migrations in dev/test (when not in a release).
    # Run migrations automatically when using a release (including Burrito desktop builds).
    # RELEASE_NAME is set by Mix releases, BURRITO is set by the Tauri sidecar launcher.
    System.get_env("RELEASE_NAME") == nil and System.get_env("BURRITO") == nil
  end

  # Returns the Simulator.Connection child spec only in non-test environments.
  # In test, this GenServer would interfere with the Ecto Sandbox since it
  # queries the database during initialization via Settings.api_key/0.
  defp simulator_connection_child do
    if Application.get_env(:trenino, :start_simulator_connection, true) do
      [Trenino.Simulator.Connection]
    else
      []
    end
  end

  # Returns the Simulator.Watcher child spec only in non-test environments.
  # In test it would poll for every process that watches values; tests that
  # need it start it themselves.
  defp simulator_watcher_child do
    if Application.get_env(:trenino, :start_simulator_watcher, true) do
      [Trenino.Simulator.Watcher]
    else
      []
    end
  end

  # Returns the LeverController child spec only in non-test environments.
  # In test, this GenServer subscribes to multiple pubsub topics and
  # interacts with other GenServers that may not be running.
  defp lever_controller_child do
    if Application.get_env(:trenino, :start_lever_controller, true) do
      [Trenino.Train.LeverController]
    else
      []
    end
  end

  # Returns the ButtonController child spec only in non-test environments.
  # In test, this GenServer subscribes to multiple pubsub topics and
  # interacts with other GenServers that may not be running.
  defp button_controller_child do
    if Application.get_env(:trenino, :start_button_controller, true) do
      [Trenino.Train.ButtonController]
    else
      []
    end
  end

  # Returns the SelectorController child spec only in non-test environments.
  # In test, this GenServer subscribes to multiple pubsub topics and
  # interacts with other GenServers that may not be running.
  defp selector_controller_child do
    if Application.get_env(:trenino, :start_selector_controller, true) do
      [Trenino.Train.SelectorController]
    else
      []
    end
  end

  # Returns the OutputController child spec only in non-test environments.
  # In test, this GenServer subscribes to multiple pubsub topics and
  # interacts with other GenServers that may not be running.
  defp output_controller_child do
    if Application.get_env(:trenino, :start_output_controller, true) do
      [Trenino.Train.OutputController]
    else
      []
    end
  end

  # Returns the DisplayController child spec only in non-test environments.
  # In test, this GenServer subscribes to pubsub topics and interacts
  # with other GenServers that may not be running.
  defp display_controller_child do
    if Application.get_env(:trenino, :start_display_controller, true) do
      [Trenino.Train.DisplayController]
    else
      []
    end
  end

  defp gauge_controller_child do
    if Application.get_env(:trenino, :start_gauge_controller, true),
      do: [Trenino.Train.GaugeController],
      else: []
  end

  # Returns the ScriptRunner child spec only in non-test environments.
  # In test, this GenServer subscribes to pubsub topics and interacts
  # with other GenServers that may not be running.
  defp script_runner_child do
    if Application.get_env(:trenino, :start_script_runner, true) do
      [Trenino.Train.ScriptRunner]
    else
      []
    end
  end

  # Returns the UpdateChecker child spec only in non-test environments.
  # In test, this GenServer performs automatic periodic checks and retains
  # state across tests, making it difficult to test in isolation. Tests that
  # need UpdateChecker can start it manually with proper setup/cleanup.
  defp update_checker_child do
    if Application.get_env(:trenino, :start_update_checker, true) do
      [Trenino.Firmware.UpdateChecker]
    else
      []
    end
  end

  # Returns the AppVersion.UpdateChecker child spec only in non-test environments.
  # In test, this GenServer performs automatic periodic checks that could
  # interfere with test isolation.
  defp app_version_checker_child do
    if Application.get_env(:trenino, :start_app_version_checker, true) do
      [Trenino.AppVersion.UpdateChecker]
    else
      []
    end
  end
end
