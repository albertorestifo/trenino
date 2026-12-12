defmodule TreninoWeb.LeverSetupWizard do
  @moduledoc """
  Unified wizard for setting up train lever elements.

  Guides users through the complete lever configuration flow:
  1. Select calibrated hardware lever
  2. Find simulator endpoint (via API explorer or auto-detect)
  3. Explain auto-calibration requirements
  4. Run auto-calibration to detect notches (using LeverAnalyzer)
  5. Map notch positions to hardware ranges (with visual wobble capture)
  6. Test the mapping with live position feedback

  ## Usage

      <.live_component
        module={TreninoWeb.LeverSetupWizard}
        id="lever-setup-wizard"
        element={@element}
        client={@simulator_client}
      />

  ## Events sent to parent

  - `{:lever_setup_complete, element_id}` - When setup is complete
  - `{:lever_setup_cancelled, element_id}` - When user cancels
  """

  use TreninoWeb, :live_component

  require Logger

  alias Trenino.Hardware
  alias Trenino.Simulator.Control
  alias Trenino.Simulator.ControlDetector
  alias Trenino.Simulator.LeverMetadata
  alias Trenino.Simulator.SimRailLevers
  alias Trenino.Train
  alias Trenino.Train.Calibration.NotchMappingSession
  alias Trenino.Train.Element
  alias Trenino.Train.LeverSetup
  alias Trenino.Train.NotchDesign
  alias TreninoWeb.ComponentFlash
  alias TreninoWeb.LeverVisualization

  # Steps for new lever setup (includes explanation step)
  @steps_new [
    :select_lever_type,
    :select_input,
    :find_endpoint,
    :explain_calibration,
    :run_calibration,
    :map_notches
  ]

  # Steps for editing existing lever (skips explanation step)
  @steps_edit [
    :select_lever_type,
    :select_input,
    :find_endpoint,
    :run_calibration,
    :map_notches
  ]

  # Steps when the simulator reports its controls (SimRail): picking the lever
  # saves its notches from the game's notch table, so there is no calibration.
  @steps_catalog [
    :select_lever_type,
    :select_input,
    :find_endpoint,
    :map_notches
  ]

  @impl true
  def mount(socket) do
    {:ok, assign(socket, :initialized, false)}
  end

  @impl true
  def update(%{element: %Element{} = element} = assigns, socket) do
    socket =
      socket
      |> assign(:element, element)
      |> assign(:client, assigns.client)

    # Initialize on first mount
    socket =
      if socket.assigns.initialized do
        socket
      else
        socket
        |> initialize_wizard(element)
        |> apply_initial_step(Map.get(assigns, :initial_step))
      end

    # Handle forwarded events from parent
    socket = handle_explorer_event(assigns, socket)

    {:ok, socket}
  end

  def update(%{mapping_state_update: state}, socket) do
    # Forward mapping state updates from parent
    {:ok, assign(socket, :mapping_state, state)}
  end

  def update(%{calibration_result: result}, socket) do
    # Handle calibration result from parent
    {:ok, apply_calibration_result(socket, result)}
  end

  def update(assigns, socket) do
    socket = handle_explorer_event(assigns, socket)
    {:ok, socket}
  end

  # Initialize wizard state
  defp initialize_wizard(socket, %Element{} = element) do
    available_inputs =
      Hardware.list_all_inputs()
      |> Enum.filter(&(&1.input_type == :analog))

    # Check for existing lever config
    existing_config = element.lever_config
    existing_binding = get_existing_input_binding(existing_config)
    existing_input_id = get_existing_input_id(existing_binding)
    existing_endpoints = get_existing_endpoints(existing_config)

    # Determine if we're in editing mode (existing config allows non-linear navigation)
    editing_mode = has_existing_config?(existing_config)
    # The profile decides the flow: a SimRail profile picks from the game's
    # controls, a TSW profile browses and sweeps.
    catalog = train_simulator(element) == :simrail

    steps =
      cond do
        catalog -> @steps_catalog
        editing_mode -> @steps_edit
        true -> @steps_new
      end

    socket
    |> assign(:current_step, :select_lever_type)
    |> assign(:catalog, catalog)
    |> assign(:catalog_levers, [])
    |> assign(:catalog_status, :idle)
    |> assign(:catalog_control_id, nil)
    |> assign(:catalog_error, nil)
    |> assign(:available_inputs, available_inputs)
    |> assign(:selected_input_id, existing_input_id)
    |> assign(:selected_input, get_existing_input(existing_binding, available_inputs))
    |> assign(:detected_endpoints, existing_endpoints)
    |> assign(:show_auto_detect, false)
    |> assign(:calibration_status, :idle)
    |> assign(:calibration_progress, 0.0)
    |> assign(:calibration_error, nil)
    |> assign(:calibration_warnings, [])
    |> assign(:suggestions, [])
    |> assign(:suggestions_status, :idle)
    |> assign(:ai_prompt, ai_prompt(element))
    |> assign(:selected_lever_type, nil)
    |> assign(:lever_type, get_existing_lever_type(existing_config))
    |> assign(:notches, get_existing_notches(existing_config))
    |> assign(:mapping_session_pid, nil)
    |> assign(:mapping_lever_config_id, nil)
    |> assign(:mapping_state, nil)
    # Edit mode tracking
    |> assign(:editing_mode, editing_mode)
    |> assign(:steps, steps)
    |> assign(:original_input_id, existing_input_id)
    |> assign(:original_endpoints, existing_endpoints)
    |> assign(:needs_redo, MapSet.new())
    |> assign(:steps_configured, compute_configured_steps(existing_config, existing_input_id))
    |> assign(:initialized, true)
  end

  defp train_simulator(%Element{train_id: train_id}) do
    case Train.get_train(train_id) do
      {:ok, train} -> train.simulator
      _ -> :tsw
    end
  end

  # Deep links (`?lever=ID&step=STEP`) open the wizard at a later step. A
  # step that is not available for this lever is ignored. Calibration is never
  # started from a link, because it moves the lever in the game.
  @linkable_steps [:select_input, :find_endpoint, :map_notches]

  defp apply_initial_step(socket, step) when step in @linkable_steps do
    if step in socket.assigns.steps do
      socket = assign(socket, selected_lever_type: :analog, current_step: step)

      case step do
        :map_notches -> start_notch_mapping(socket)
        :find_endpoint -> maybe_load_suggestions(socket)
        _ -> socket
      end
    else
      socket
    end
  end

  defp apply_initial_step(socket, _step), do: socket

  defp get_existing_lever_type(nil), do: nil
  defp get_existing_lever_type(%{lever_type: lever_type}), do: lever_type

  defp get_existing_input_binding(nil), do: nil
  defp get_existing_input_binding(%{input_binding: %Ecto.Association.NotLoaded{}}), do: nil
  defp get_existing_input_binding(%{input_binding: binding}), do: binding

  defp get_existing_input_id(nil), do: nil
  defp get_existing_input_id(%{input_id: id}), do: id

  defp get_existing_input(nil, _), do: nil
  defp get_existing_input(%{input_id: id}, inputs), do: Enum.find(inputs, &(&1.id == id))

  defp get_existing_endpoints(nil), do: nil

  defp get_existing_endpoints(config) do
    if config.value_endpoint do
      %{
        min_endpoint: config.min_endpoint,
        max_endpoint: config.max_endpoint,
        value_endpoint: config.value_endpoint,
        notch_count_endpoint: config.notch_count_endpoint,
        notch_index_endpoint: config.notch_index_endpoint
      }
    else
      nil
    end
  end

  defp get_existing_notches(nil), do: []
  defp get_existing_notches(%{notches: %Ecto.Association.NotLoaded{}}), do: []
  defp get_existing_notches(%{notches: notches}) when is_list(notches), do: notches
  defp get_existing_notches(_), do: []

  # Check if lever has an existing configuration (editing mode)
  # Edit mode is enabled when the lever has been at least partially configured
  # (endpoints set OR calibration done), allowing non-linear navigation
  defp has_existing_config?(nil), do: false

  defp has_existing_config?(config) do
    # Consider it "existing" if either:
    # - Endpoints have been configured (value_endpoint set), OR
    # - Calibration has been done (lever_type set)
    config.value_endpoint != nil or config.lever_type != nil
  end

  # Compute which steps are already configured when entering edit mode
  defp compute_configured_steps(nil, _input_id), do: MapSet.new()

  defp compute_configured_steps(config, input_id) do
    steps = MapSet.new()

    # Step 0: select_lever_type - always configured in edit mode (we don't change type)
    steps = MapSet.put(steps, :select_lever_type)

    # Step 1: select_input - configured if we have an input bound
    steps = if input_id != nil, do: MapSet.put(steps, :select_input), else: steps

    # Step 2: find_endpoint - configured if we have value_endpoint
    steps = if config.value_endpoint != nil, do: MapSet.put(steps, :find_endpoint), else: steps

    # Step 3: explain_calibration - always configured (it's informational)
    steps = MapSet.put(steps, :explain_calibration)

    # Step 4: run_calibration - configured if lever_type is set
    steps = if config.lever_type != nil, do: MapSet.put(steps, :run_calibration), else: steps

    # Step 5: map_notches - configured if notches have input ranges
    steps =
      if has_mapped_notches?(config.notches), do: MapSet.put(steps, :map_notches), else: steps

    steps
  end

  defp has_mapped_notches?(%Ecto.Association.NotLoaded{}), do: false
  defp has_mapped_notches?(nil), do: false
  defp has_mapped_notches?([]), do: false

  defp has_mapped_notches?(notches) when is_list(notches) do
    Enum.all?(notches, fn n -> n.input_min != nil and n.input_max != nil end)
  end

  # Check if navigation to a step is allowed
  # Can navigate to a step if no earlier step needs redo (can't skip over steps that need work)
  defp can_navigate_to?(assigns, target_step) do
    steps = assigns.steps
    needs_redo = assigns.needs_redo
    target_idx = Enum.find_index(steps, &(&1 == target_step))

    if target_idx do
      steps
      |> Enum.take(target_idx)
      |> Enum.all?(fn step -> not MapSet.member?(needs_redo, step) end)
    else
      false
    end
  end

  # Handle forwarded events from parent
  defp handle_explorer_event(%{explorer_event: {:auto_configure, endpoints}}, socket) do
    socket
    |> assign(:detected_endpoints, endpoints)
    |> maybe_invalidate_for_endpoint_change(endpoints)
    |> assign(:explorer_event, nil)
  end

  defp handle_explorer_event(%{explorer_event: {:select, field, path}}, socket) do
    endpoints = socket.assigns.detected_endpoints || %{}
    updated_endpoints = Map.put(endpoints, field, path)

    socket
    |> assign(:detected_endpoints, updated_endpoints)
    |> maybe_invalidate_for_endpoint_change(updated_endpoints)
    |> assign(:explorer_event, nil)
  end

  defp handle_explorer_event(%{explorer_event: {:auto_detect_result, _change}}, socket) do
    socket
    |> assign(:show_auto_detect, false)
    |> assign(:explorer_event, nil)
  end

  defp handle_explorer_event(%{explorer_event: :auto_detect_cancelled}, socket) do
    socket
    |> assign(:show_auto_detect, false)
    |> assign(:explorer_event, nil)
  end

  defp handle_explorer_event(%{explorer_event: :close}, socket) do
    send(self(), {:lever_setup_cancelled, socket.assigns.element.id})
    assign(socket, :explorer_event, nil)
  end

  defp handle_explorer_event(_assigns, socket), do: socket

  # Invalidate downstream steps when endpoints change
  defp maybe_invalidate_for_endpoint_change(socket, new_endpoints) do
    if socket.assigns.editing_mode and
         endpoints_changed?(socket.assigns.original_endpoints, new_endpoints) do
      socket
      |> update(:needs_redo, &MapSet.put(&1, :run_calibration))
      |> update(:needs_redo, &MapSet.put(&1, :map_notches))
    else
      # If reverting back to original endpoints, clear the invalidations
      if socket.assigns.editing_mode and
           not endpoints_changed?(socket.assigns.original_endpoints, new_endpoints) do
        socket
        |> update(:needs_redo, &MapSet.delete(&1, :run_calibration))
        |> update(:needs_redo, &MapSet.delete(&1, :map_notches))
      else
        socket
      end
    end
  end

  defp endpoints_changed?(nil, _new), do: true
  defp endpoints_changed?(_old, nil), do: true

  defp endpoints_changed?(old, new) do
    old[:min_endpoint] != new[:min_endpoint] or
      old[:max_endpoint] != new[:max_endpoint] or
      old[:value_endpoint] != new[:value_endpoint]
  end

  # Event handlers

  @impl true
  def handle_event("select_lever_type", %{"lever_type" => lever_type}, socket) do
    lever_type_atom = String.to_existing_atom(lever_type)

    socket =
      socket
      |> assign(:selected_lever_type, lever_type_atom)
      |> assign(:current_step, next_step_after_type_selection(lever_type_atom))

    {:noreply, socket}
  end

  @impl true
  def handle_event("select_input", %{"input-id" => input_id_str}, socket) do
    input_id = String.to_integer(input_id_str)
    selected_input = Enum.find(socket.assigns.available_inputs, &(&1.id == input_id))

    # In edit mode, if input changed from original, invalidate mapping step
    socket =
      if socket.assigns.editing_mode and input_id != socket.assigns.original_input_id do
        update(socket, :needs_redo, &MapSet.put(&1, :map_notches))
      else
        # If reverting back to original input, clear the invalidation
        if socket.assigns.editing_mode and input_id == socket.assigns.original_input_id do
          update(socket, :needs_redo, &MapSet.delete(&1, :map_notches))
        else
          socket
        end
      end

    {:noreply,
     socket
     |> assign(:selected_input_id, input_id)
     |> assign(:selected_input, selected_input)}
  end

  @impl true
  def handle_event("next_step", _params, socket) do
    current_step = socket.assigns.current_step
    steps = socket.assigns.steps
    next_step = get_next_step(current_step, steps)

    socket =
      case next_step do
        # Only the explanation step's "Start Calibration" button starts the
        # sweep straight away. Reaching the step any other way waits for the
        # user to press Start, because the sweep moves the lever in the game.
        :run_calibration when current_step == :explain_calibration ->
          request_calibration(socket)

        :map_notches ->
          start_notch_mapping(socket)

        _ ->
          socket
      end

    {:noreply, socket |> assign(:current_step, next_step) |> maybe_load_suggestions()}
  end

  @impl true
  def handle_event("prev_step", _params, socket) do
    current_step = socket.assigns.current_step
    steps = socket.assigns.steps
    prev_step = get_prev_step(current_step, steps)

    socket =
      case current_step do
        :map_notches ->
          stop_notch_mapping(socket)

        _ ->
          socket
      end

    {:noreply, socket |> assign(:current_step, prev_step) |> maybe_load_suggestions()}
  end

  @impl true
  def handle_event("use_suggestion", %{"path" => path}, socket) do
    if Enum.any?(socket.assigns.suggestions, &(&1.lever.control_path == path)) do
      endpoints = path |> LeverSetup.endpoints_for() |> Map.put(:node_path, path)

      {:noreply,
       socket
       |> assign(:detected_endpoints, endpoints)
       |> maybe_invalidate_for_endpoint_change(endpoints)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("use_catalog_lever", %{"path" => path, "control-id" => control_id}, socket) do
    if Enum.any?(socket.assigns.catalog_levers, &(&1.id == control_id and &1.path == path)) do
      element_id = socket.assigns.element.id

      case LeverSetup.configure_from_catalog(element_id, path, control_id: control_id) do
        {:ok, %{lever_config: _config} = result} ->
          endpoints = SimRailLevers.endpoints(path)

          {:noreply,
           socket
           |> assign(:catalog_control_id, control_id)
           |> assign(:catalog_error, nil)
           |> maybe_invalidate_for_endpoint_change(endpoints)
           |> assign(:detected_endpoints, endpoints)
           |> apply_calibration_result({:ok, result})}

        {:error, reason} ->
          Logger.warning("Configuring #{path} from the simulator failed: #{inspect(reason)}")
          {:noreply, assign(socket, :catalog_error, catalog_error_message(reason))}
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("open_auto_detect", _params, socket) do
    {:noreply, assign(socket, :show_auto_detect, true)}
  end

  @impl true
  def handle_event("close_auto_detect", _params, socket) do
    {:noreply, assign(socket, :show_auto_detect, false)}
  end

  @impl true
  def handle_event("start_calibration", _params, socket) do
    if socket.assigns.calibration_status == :running do
      {:noreply, socket}
    else
      {:noreply, request_calibration(socket)}
    end
  end

  @impl true
  def handle_event("skip_calibration", _params, socket) do
    # Skip to map_notches step, user will add notches manually
    {:noreply, assign(socket, :current_step, :map_notches)}
  end

  @impl true
  def handle_event("go_to_step", %{"step" => step_name}, socket) do
    step = String.to_existing_atom(step_name)

    if socket.assigns.editing_mode and can_navigate_to?(socket.assigns, step) do
      socket =
        socket
        |> maybe_stop_mapping_session_if_leaving()
        |> assign(:current_step, step)
        |> maybe_start_step_resources(step)
        |> maybe_load_suggestions()

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("start_capturing", _params, socket) do
    if socket.assigns.mapping_session_pid do
      NotchMappingSession.start_capturing(socket.assigns.mapping_session_pid)
    end

    {:noreply, socket}
  end

  @impl true
  def handle_event("stop_capturing", _params, socket) do
    if socket.assigns.mapping_session_pid do
      NotchMappingSession.stop_capturing(socket.assigns.mapping_session_pid)
    end

    {:noreply, socket}
  end

  @impl true
  def handle_event("capture_range", _params, socket) do
    if socket.assigns.mapping_session_pid do
      case NotchMappingSession.capture_range(socket.assigns.mapping_session_pid) do
        :ok ->
          {:noreply, socket}

        {:error, :no_samples} ->
          {:noreply,
           ComponentFlash.put(socket, :error, "No samples collected. Move the lever first.")}

        {:error, :no_range_detected} ->
          {:noreply, ComponentFlash.put(socket, :error, "No range detected. Move the lever.")}

        {:error, reason}
        when reason in [
               :target_not_mapped,
               :inner_not_mapped,
               :inside_dead_zone,
               :past_next_position
             ] ->
          {:noreply,
           ComponentFlash.put(socket, :error, wall_error(socket.assigns.mapping_state, reason))}

        {:error, reason} ->
          Logger.error("Notch capture failed: #{inspect(reason)}")

          {:noreply,
           ComponentFlash.put(
             socket,
             :error,
             "This position could not be captured. Move the lever through the notch and try again."
           )}
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("reset_samples", _params, socket) do
    if socket.assigns.mapping_session_pid do
      NotchMappingSession.reset_samples(socket.assigns.mapping_session_pid)
    end

    {:noreply, socket}
  end

  @impl true
  def handle_event("go_to_notch", %{"index" => index_str}, socket) do
    index = String.to_integer(index_str)

    if socket.assigns.mapping_session_pid do
      NotchMappingSession.go_to_notch(socket.assigns.mapping_session_pid, index)
    end

    {:noreply, socket}
  end

  @impl true
  def handle_event("set_direction", %{"direction" => direction}, socket) do
    with pid when is_pid(pid) <- socket.assigns.mapping_session_pid,
         {:ok, direction} <- parse_direction(direction) do
      NotchMappingSession.set_direction_override(pid, direction)
    end

    {:noreply, socket}
  end

  @impl true
  def handle_event("save_and_finish", _params, socket) do
    if socket.assigns.mapping_session_pid do
      case NotchMappingSession.save_mapping(socket.assigns.mapping_session_pid) do
        :ok ->
          # Save succeeded, stop the session so it doesn't block future setups,
          # then close the wizard
          socket = stop_notch_mapping(socket)
          send(self(), {:lever_setup_complete, socket.assigns.element.id})
          {:noreply, socket}

        {:error, :incomplete_ranges} ->
          {:noreply, ComponentFlash.put(socket, :error, "Capture every notch before saving.")}

        {:error, reason} ->
          Logger.error("Saving notch mapping failed: #{inspect(reason)}")

          {:noreply,
           ComponentFlash.put(
             socket,
             :error,
             "The lever mapping could not be saved. Try again; if it keeps failing, restart the setup."
           )}
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("finish", _params, socket) do
    socket = stop_notch_mapping(socket)
    send(self(), {:lever_setup_complete, socket.assigns.element.id})
    {:noreply, socket}
  end

  @impl true
  def handle_event("cancel", _params, socket) do
    stop_notch_mapping(socket)
    send(self(), {:lever_setup_cancelled, socket.assigns.element.id})
    {:noreply, socket}
  end

  defp parse_direction("auto"), do: {:ok, :auto}
  defp parse_direction("same"), do: {:ok, :same}
  defp parse_direction("reversed"), do: {:ok, :reversed}
  defp parse_direction(_), do: :error

  # Note: NotchMappingSession events are forwarded from parent LiveView via assigns
  # since LiveComponents don't support handle_info

  # Private helpers

  defp next_step_after_type_selection(_), do: :select_input

  defp filter_inputs_for_type(inputs, _), do: Enum.filter(inputs, &(&1.input_type == :analog))

  # Suggest simulator levers for this element when the user reaches the
  # "Find in Simulator" step. Reading every lever takes a few seconds, so it
  # runs in the background and only once per wizard.
  # A simulator that reports its controls lists the train's levers instead.
  defp maybe_load_suggestions(
         %{assigns: %{catalog: true, current_step: :find_endpoint, catalog_status: :idle}} =
           socket
       ) do
    socket
    |> assign(:catalog_status, :loading)
    |> start_async(:catalog_levers, fn ->
      with {:ok, controls} <- Trenino.Simulator.controls(),
           do: {:ok, SimRailLevers.distinct(controls)}
    end)
  end

  defp maybe_load_suggestions(%{assigns: %{catalog: true}} = socket), do: socket

  defp maybe_load_suggestions(
         %{
           assigns: %{
             current_step: :find_endpoint,
             suggestions_status: :idle,
             client: %Trenino.Simulator.Client{}
           }
         } = socket
       ) do
    client = socket.assigns.client
    name = socket.assigns.element.name

    socket
    |> assign(:suggestions_status, :loading)
    |> start_async(:lever_suggestions, fn -> ControlDetector.suggest_levers(client, name) end)
  end

  defp maybe_load_suggestions(socket), do: socket

  @impl true
  def handle_async(:lever_suggestions, {:ok, {:ok, suggestions}}, socket) do
    {:noreply, assign(socket, suggestions: suggestions, suggestions_status: :loaded)}
  end

  def handle_async(:lever_suggestions, result, socket) do
    Logger.warning("Lever suggestions failed: #{inspect(result)}")
    {:noreply, assign(socket, suggestions: [], suggestions_status: :failed)}
  end

  def handle_async(:catalog_levers, {:ok, {:ok, levers}}, socket) do
    {:noreply, assign(socket, catalog_levers: levers, catalog_status: :loaded)}
  end

  def handle_async(:catalog_levers, result, socket) do
    Logger.warning("Reading the simulator's levers failed: #{inspect(result)}")
    {:noreply, assign(socket, catalog_levers: [], catalog_status: :failed)}
  end

  # A prompt for the user's AI assistant (connected through Trenino's MCP
  # server) to take over the endpoint and calibration steps.
  defp ai_prompt(element) do
    train_name =
      case Train.get_train(element.train_id) do
        {:ok, train} -> train.name
        _ -> "this train"
      end

    ~s(In Trenino, set up the lever "#{element.name}" of the train "#{train_name}" ) <>
      "(train_id #{element.train_id}, element_id #{element.id}). Use list_simulator_levers " <>
      ~s(with match "#{element.name}" to find the simulator lever, then set_lever_endpoint. ) <>
      "Ask me before calibrate_lever, because it moves the lever in the game, and tell me " <>
      "any warnings it returns. Then call open_lever_setup so I can finish in Trenino."
  end

  defp selected_path?(%{value_endpoint: endpoint}, path) when is_binary(endpoint),
    do: endpoint == path <> ".InputValue"

  defp selected_path?(_endpoints, _path), do: false

  # Stop mapping session if leaving :map_notches step
  defp maybe_stop_mapping_session_if_leaving(socket) do
    if socket.assigns.current_step == :map_notches do
      stop_notch_mapping(socket)
    else
      socket
    end
  end

  # Start resources needed for a step when navigating to it. Calibration is
  # not one of them: it waits for the Start button on its step.
  defp maybe_start_step_resources(socket, :map_notches) do
    # When navigating to mapping step, start the mapping session
    start_notch_mapping(socket)
  end

  defp maybe_start_step_resources(socket, _step), do: socket

  defp get_next_step(current, steps) do
    current_index = Enum.find_index(steps, &(&1 == current))
    Enum.at(steps, current_index + 1, current)
  end

  defp get_prev_step(current, steps) do
    current_index = Enum.find_index(steps, &(&1 == current))
    Enum.at(steps, max(current_index - 1, 0), current)
  end

  defp request_calibration(socket) do
    element = socket.assigns.element
    endpoints = socket.assigns.detected_endpoints

    # Get the control path from detected endpoints
    value_endpoint = endpoints[:value_endpoint]
    control_path = derive_control_path(endpoints, value_endpoint)

    config_params = %{
      min_endpoint: endpoints[:min_endpoint],
      max_endpoint: endpoints[:max_endpoint],
      value_endpoint: value_endpoint,
      notch_count_endpoint: endpoints[:notch_count_endpoint],
      notch_index_endpoint: endpoints[:notch_index_endpoint]
    }

    # Send message to parent to run calibration asynchronously
    send(self(), {:run_lever_calibration, element.id, control_path, config_params})

    # Set running state immediately so UI shows loading spinner
    assign(socket, :calibration_status, :running)
  end

  defp apply_calibration_result(socket, {:ok, %{lever_config: config, analysis: analysis}}) do
    socket
    |> apply_calibration_result({:ok, config})
    |> assign(:calibration_warnings, analysis.warnings)
  end

  defp apply_calibration_result(socket, {:ok, updated_config}) do
    config_with_notches = Trenino.Repo.preload(updated_config, :notches, force: true)

    socket
    |> assign(:calibration_status, :complete)
    |> assign(:calibration_warnings, [])
    |> assign(:notches, config_with_notches.notches)
    |> assign(:lever_type, updated_config.lever_type)
    # Clear run_calibration from needs_redo since calibration completed
    |> update(:needs_redo, &MapSet.delete(&1, :run_calibration))
  end

  defp apply_calibration_result(socket, {:error, reason}) do
    socket
    |> assign(:calibration_status, :error)
    |> assign(:calibration_error, format_calibration_error(reason))
  end

  # Derive the control path from detected endpoints or value_endpoint
  defp derive_control_path(%{node_path: node_path}, _value_endpoint) when is_binary(node_path) do
    node_path
  end

  defp derive_control_path(_detected, value_endpoint) when is_binary(value_endpoint) do
    # Value endpoint is like "CurrentDrivableActor/MasterController.InputValue"
    # Extract the control path by removing the ".InputValue" suffix
    case String.split(value_endpoint, ".") do
      [path | _rest] -> path
      _ -> value_endpoint
    end
  end

  defp derive_control_path(_detected, _value_endpoint), do: nil

  defp start_notch_mapping(socket) do
    element = socket.assigns.element
    selected_input = socket.assigns.selected_input
    lever_config = get_fresh_lever_config(element.id)
    port = selected_input && find_port_for_device(selected_input.device.config_id)
    calibration = selected_input && selected_input.calibration

    with {:config, config} when not is_nil(config) <- {:config, lever_config},
         {:input, input} when not is_nil(input) <- {:input, selected_input},
         {:port, p} when not is_nil(p) <- {:port, port},
         {:calibration, cal} when not is_nil(cal) <- {:calibration, calibration},
         {:ok, _} <- ensure_input_bound(lever_config.id, selected_input.id) do
      Train.subscribe_notch_mapping(lever_config.id)
      start_mapping_session(socket, lever_config, selected_input, port)
    else
      {:config, nil} ->
        ComponentFlash.put(
          socket,
          :error,
          "This lever has no calibration yet. Go back and run auto-calibration first."
        )

      {:input, nil} ->
        ComponentFlash.put(socket, :error, "No hardware input is selected. Go back and pick one.")

      {:port, nil} ->
        ComponentFlash.put(
          socket,
          :error,
          "Controller disconnected. Check the USB cable and reconnect."
        )

      {:calibration, nil} ->
        ComponentFlash.put(
          socket,
          :error,
          "This input is not calibrated. Calibrate it on the Devices page first."
        )

      {:error, reason} ->
        Logger.error("Binding input to lever failed: #{inspect(reason)}")

        ComponentFlash.put(
          socket,
          :error,
          "The input could not be linked to this lever. Try again; if it keeps failing, reload the page."
        )
    end
  end

  defp start_mapping_session(socket, lever_config, selected_input, port) do
    opts = [
      lever_config: Trenino.Repo.preload(lever_config, :notches),
      port: port,
      pin: selected_input.pin,
      calibration: selected_input.calibration
    ]

    case start_mapping_with_stale_cleanup(lever_config.id, opts) do
      {:ok, pid} ->
        NotchMappingSession.start_mapping(pid)
        state = NotchMappingSession.get_public_state(pid)

        socket
        |> assign(:mapping_session_pid, pid)
        |> assign(:mapping_lever_config_id, lever_config.id)
        |> assign(:mapping_state, state)

      {:error, reason} ->
        Logger.error("Starting notch mapping failed: #{inspect(reason)}")

        ComponentFlash.put(
          socket,
          :error,
          "Position mapping could not start. Close the setup and open it again."
        )
    end
  end

  # A stale mapping session (leftover from an earlier wizard attempt that was
  # not closed cleanly, e.g. after navigation or a crash) blocks starting a new
  # one for the same lever. Stop it and retry once.
  defp start_mapping_with_stale_cleanup(lever_config_id, opts) do
    case Train.start_notch_mapping(opts) do
      {:error, :already_running} ->
        Train.stop_notch_mapping(lever_config_id)
        Train.start_notch_mapping(opts)

      result ->
        result
    end
  end

  defp stop_notch_mapping(socket) do
    if lever_config_id = socket.assigns.mapping_lever_config_id do
      # Synchronous stop so the session is gone before any subsequent start
      Train.stop_notch_mapping(lever_config_id)
    end

    socket
    |> assign(:mapping_session_pid, nil)
    |> assign(:mapping_lever_config_id, nil)
    |> assign(:mapping_state, nil)
  end

  defp get_fresh_lever_config(element_id) do
    case Train.get_element(element_id, preload: [lever_config: :notches]) do
      {:ok, element} -> element.lever_config
      _ -> nil
    end
  end

  defp ensure_input_bound(lever_config_id, input_id) do
    Train.bind_input(lever_config_id, input_id)
  end

  defp find_port_for_device(config_id) when is_integer(config_id) do
    alias Trenino.Serial.Connection, as: SerialConnection

    SerialConnection.list_devices()
    |> Enum.find_value(fn device_conn ->
      if device_conn.device_config_id == config_id and device_conn.status == :connected do
        device_conn.port
      end
    end)
  end

  defp find_port_for_device(_), do: nil

  defp step_number(step, steps) do
    Enum.find_index(steps, &(&1 == step)) + 1
  end

  defp step_label(:select_lever_type), do: "Lever Type"
  defp step_label(:select_input), do: "Select Input"
  defp step_label(:find_endpoint), do: "Find in Simulator"
  defp step_label(:explain_calibration), do: "Calibration Info"
  defp step_label(:run_calibration), do: "Detect Notches"
  defp step_label(:map_notches), do: "Map Positions"

  defp can_proceed_from?(:select_lever_type, assigns), do: assigns.selected_lever_type != nil

  defp can_proceed_from?(:select_input, assigns), do: assigns.selected_input_id != nil

  defp can_proceed_from?(:find_endpoint, assigns) do
    endpoints = assigns.detected_endpoints

    endpoints != nil and
      endpoints[:min_endpoint] != nil and
      endpoints[:max_endpoint] != nil and
      endpoints[:value_endpoint] != nil
  end

  # A lever calibrated earlier can move on without detecting again.
  defp can_proceed_from?(:run_calibration, assigns) do
    assigns.calibration_status == :complete or
      (assigns.calibration_status == :idle and assigns.lever_type != nil)
  end

  defp can_proceed_from?(:map_notches, assigns) do
    state = assigns.mapping_state
    state != nil and state[:all_captured] == true
  end

  # Render

  @impl true
  def render(assigns) do
    ~H"""
    <div class="fixed inset-0 z-50 flex items-center justify-center p-4">
      <div class="absolute inset-0 bg-black/50" phx-click="cancel" phx-target={@myself} />
      <div class="relative bg-base-200 rounded-xl shadow-xl w-full max-w-4xl max-h-[90vh] flex flex-col">
        <.wizard_header
          element={@element}
          current_step={@current_step}
          steps={@steps}
          editing_mode={@editing_mode}
          needs_redo={@needs_redo}
          steps_configured={@steps_configured}
          myself={@myself}
        />

        <div class="flex-1 overflow-hidden flex flex-col">
          <.step_content
            current_step={@current_step}
            socket_assigns={assigns}
            myself={@myself}
          />
        </div>
      </div>
    </div>
    """
  end

  # Header with step indicators
  attr :element, Element, required: true
  attr :current_step, :atom, required: true
  attr :steps, :list, required: true
  attr :editing_mode, :boolean, required: true
  attr :needs_redo, :any, required: true
  attr :steps_configured, :any, required: true
  attr :myself, :any, required: true

  defp wizard_header(assigns) do
    ~H"""
    <div class="p-4 border-b border-base-300">
      <div class="flex items-center justify-between">
        <div>
          <h2 class="text-xl font-semibold">Configure Lever</h2>
          <p class="text-sm text-muted">{@element.name}</p>
        </div>
        <button
          type="button"
          phx-click="cancel"
          phx-target={@myself}
          class="btn btn-ghost btn-sm btn-circle"
        >
          <.icon name="hero-x-mark" class="w-5 h-5" />
        </button>
      </div>

      <div class="flex items-center gap-1 mt-4 overflow-x-auto">
        <.step_indicator
          :for={step <- @steps}
          step={step}
          steps={@steps}
          current_step={@current_step}
          editing_mode={@editing_mode}
          needs_redo={@needs_redo}
          steps_configured={@steps_configured}
          myself={@myself}
        />
      </div>
    </div>
    """
  end

  attr :step, :atom, required: true
  attr :steps, :list, required: true
  attr :current_step, :atom, required: true
  attr :editing_mode, :boolean, required: true
  attr :needs_redo, :any, required: true
  attr :steps_configured, :any, required: true
  attr :myself, :any, required: true

  defp step_indicator(assigns) do
    steps = assigns.steps
    step_num = step_number(assigns.step, steps)
    total_steps = length(steps)
    is_active = assigns.step == assigns.current_step
    needs_redo = MapSet.member?(assigns.needs_redo, assigns.step)

    # In edit mode, use steps_configured to show completion status
    # In new mode, only show completed for steps before current
    is_configured =
      if assigns.editing_mode do
        MapSet.member?(assigns.steps_configured, assigns.step)
      else
        current_num = step_number(assigns.current_step, steps)
        step_num < current_num
      end

    # In edit mode, check if this step is navigable
    is_navigable =
      assigns.editing_mode and
        assigns.step != assigns.current_step and
        can_navigate_to?(assigns, assigns.step)

    assigns =
      assigns
      |> assign(:step_num, step_num)
      |> assign(:total_steps, total_steps)
      |> assign(:is_active, is_active)
      |> assign(:is_configured, is_configured)
      |> assign(:needs_redo, needs_redo)
      |> assign(:is_navigable, is_navigable)
      |> assign(:label, step_label(assigns.step))

    ~H"""
    <div class="flex items-center">
      <div
        class={[
          "flex items-center gap-1.5",
          @is_navigable && "cursor-pointer hover:opacity-80"
        ]}
        phx-click={@is_navigable && "go_to_step"}
        phx-value-step={@is_navigable && @step}
        phx-target={@is_navigable && @myself}
      >
        <div class={[
          "w-6 h-6 rounded-full flex items-center justify-center text-xs font-medium transition-colors",
          @is_active && "bg-primary text-primary-content",
          @is_configured && not @is_active && not @needs_redo && "bg-success text-success-content",
          @needs_redo && "bg-warning text-warning-content",
          (not @is_active and not @is_configured and not @needs_redo) &&
            "bg-base-200 border border-base-300 text-muted"
        ]}>
          <.icon
            :if={@is_configured and not @is_active and not @needs_redo}
            name="hero-check"
            class="w-4 h-4"
          />
          <.icon :if={@needs_redo} name="hero-exclamation-triangle" class="w-4 h-4" />
          <span :if={@is_active or (not @is_configured and not @needs_redo)}>{@step_num}</span>
        </div>
        <span class={[
          "text-xs whitespace-nowrap",
          @is_active && "font-medium",
          @is_configured && not @is_active && not @needs_redo && "text-success",
          @needs_redo && "text-warning font-medium",
          (not @is_active and not @is_configured and not @needs_redo) && "text-muted"
        ]}>
          {@label}
        </span>
      </div>
      <div :if={@step_num < @total_steps} class="w-4 h-px bg-base-300 mx-1" />
    </div>
    """
  end

  # Step content dispatcher
  attr :current_step, :atom, required: true
  attr :socket_assigns, :map, required: true
  attr :myself, :any, required: true

  defp step_content(%{current_step: :select_lever_type} = assigns) do
    ~H"""
    <.step_select_lever_type
      selected_lever_type={@socket_assigns.selected_lever_type}
      can_proceed={can_proceed_from?(:select_lever_type, @socket_assigns)}
      myself={@myself}
    />
    """
  end

  defp step_content(%{current_step: :select_input} = assigns) do
    ~H"""
    <.step_select_input
      available_inputs={
        filter_inputs_for_type(@socket_assigns.available_inputs, @socket_assigns.selected_lever_type)
      }
      selected_input_id={@socket_assigns.selected_input_id}
      can_proceed={can_proceed_from?(:select_input, @socket_assigns)}
      myself={@myself}
    />
    """
  end

  defp step_content(%{current_step: :find_endpoint, socket_assigns: %{catalog: true}} = assigns) do
    ~H"""
    <.step_pick_catalog_lever
      levers={@socket_assigns.catalog_levers}
      status={@socket_assigns.catalog_status}
      selected_id={@socket_assigns.catalog_control_id}
      error={@socket_assigns.catalog_error}
      warnings={@socket_assigns.calibration_warnings}
      notches={@socket_assigns.notches}
      can_proceed={can_proceed_from?(:find_endpoint, @socket_assigns)}
      myself={@myself}
    />
    """
  end

  # The TSW tools below need a Train Sim World connection: with another
  # simulator (or none) connected they would be handed the wrong client.
  defp step_content(%{current_step: :find_endpoint, socket_assigns: %{client: client}} = assigns)
       when not is_struct(client, Trenino.Simulator.Client) do
    ~H"""
    <div class="flex-1 overflow-y-auto p-4">
      <div id="find-endpoint-needs-tsw" role="status" class="alert alert-soft alert-warning">
        <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
        <span>
          This train profile is for Train Sim World. Connect Train Sim World in Settings to find this lever.
        </span>
      </div>
    </div>
    <.step_footer can_proceed={false} show_back={true} myself={@myself} />
    """
  end

  defp step_content(%{current_step: :find_endpoint} = assigns) do
    ~H"""
    <.step_find_endpoint
      client={@socket_assigns.client}
      detected_endpoints={@socket_assigns.detected_endpoints}
      show_auto_detect={@socket_assigns.show_auto_detect}
      suggestions={@socket_assigns.suggestions}
      suggestions_status={@socket_assigns.suggestions_status}
      ai_prompt={@socket_assigns.ai_prompt}
      element_id={@socket_assigns.element.id}
      can_proceed={can_proceed_from?(:find_endpoint, @socket_assigns)}
      myself={@myself}
    />
    """
  end

  defp step_content(%{current_step: :explain_calibration} = assigns) do
    ~H"""
    <.step_explain_calibration myself={@myself} />
    """
  end

  defp step_content(%{current_step: :run_calibration} = assigns) do
    ~H"""
    <.step_run_calibration
      calibration_status={@socket_assigns.calibration_status}
      calibration_progress={@socket_assigns.calibration_progress}
      calibration_error={@socket_assigns.calibration_error}
      calibration_warnings={@socket_assigns.calibration_warnings}
      lever_type={@socket_assigns.lever_type}
      notches={@socket_assigns.notches}
      notch_disk_url={notch_disk_url(@socket_assigns)}
      can_proceed={can_proceed_from?(:run_calibration, @socket_assigns)}
      myself={@myself}
    />
    """
  end

  defp step_content(%{current_step: :map_notches} = assigns) do
    ~H"""
    <.step_map_notches
      mapping_state={@socket_assigns.mapping_state}
      can_proceed={can_proceed_from?(:map_notches, @socket_assigns)}
      myself={@myself}
    />
    """
  end

  # Step 0: Select Lever Type
  attr :selected_lever_type, :atom, default: nil
  attr :can_proceed, :boolean, required: true
  attr :myself, :any, required: true

  defp step_select_lever_type(assigns) do
    ~H"""
    <div class="flex-1 overflow-y-auto p-6">
      <div class="max-w-lg mx-auto">
        <h3 class="text-xl font-semibold mb-2">Select Lever Type</h3>
        <p class="text-sm text-muted mb-4">
          Choose the type of lever hardware you want to use.
        </p>

        <div class="space-y-3">
          <label class={[
            "flex items-start gap-4 p-4 rounded-lg border-2 cursor-pointer transition-colors",
            @selected_lever_type == :analog && "border-primary bg-primary/10",
            @selected_lever_type != :analog && "border-base-300 hover:border-base-content/30"
          ]}>
            <input
              type="radio"
              name="lever_type"
              value="analog"
              checked={@selected_lever_type == :analog}
              phx-click="select_lever_type"
              phx-value-lever_type="analog"
              phx-target={@myself}
              class="radio radio-primary mt-1"
            />
            <div class="flex-1">
              <div class="font-medium">Analog Potentiometer</div>
              <p class="text-sm text-muted mt-1">
                Traditional analog lever using a potentiometer for position sensing
              </p>
              <p class="text-xs text-muted mt-2">
                Requires calibrated analog input pin
              </p>
            </div>
          </label>
        </div>
      </div>
    </div>

    <.step_footer can_proceed={@can_proceed} show_back={false} myself={@myself} />
    """
  end

  # Step 1: Select Input
  attr :available_inputs, :list, required: true
  attr :selected_input_id, :integer, default: nil
  attr :can_proceed, :boolean, required: true
  attr :myself, :any, required: true

  defp step_select_input(assigns) do
    ~H"""
    <div class="flex-1 overflow-y-auto p-6">
      <div class="max-w-lg mx-auto">
        <h3 class="text-xl font-semibold mb-2">Select Hardware Input</h3>
        <p class="text-sm text-muted mb-4">
          Choose a calibrated lever to control this element. Only calibrated analog inputs are shown.
        </p>

        <div :if={Enum.empty?(@available_inputs)} class="alert alert-soft alert-warning">
          <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
          <div>
            <p class="font-medium">No calibrated levers available</p>
            <p class="text-sm">Calibrate a lever in Device Settings first.</p>
          </div>
        </div>

        <div :if={not Enum.empty?(@available_inputs)} class="space-y-2">
          <label
            :for={input <- @available_inputs}
            class={[
              "flex items-center gap-3 p-4 rounded-lg border cursor-pointer transition-colors",
              @selected_input_id == input.id && "border-primary bg-primary/10",
              @selected_input_id != input.id && "border-base-300 hover:border-base-content/30"
            ]}
          >
            <input
              type="radio"
              name="input-id"
              value={input.id}
              checked={@selected_input_id == input.id}
              phx-click="select_input"
              phx-value-input-id={input.id}
              phx-target={@myself}
              class="radio radio-primary"
            />
            <div class="flex-1">
              <div class="font-medium">{input.name || "Unnamed Input"}</div>
              <div class="text-sm text-muted">
                {input.device.name} · <span class="font-mono">Pin {input.pin}</span>
                <span :if={input.calibration} class="text-success">
                  — Calibrated
                </span>
              </div>
            </div>
          </label>
        </div>
      </div>
    </div>

    <.step_footer can_proceed={@can_proceed} show_back={false} myself={@myself} />
    """
  end

  # Step 2: Find Endpoint
  attr :client, :any, required: true
  attr :detected_endpoints, :map, default: nil
  attr :show_auto_detect, :boolean, default: false
  attr :suggestions, :list, default: []
  attr :suggestions_status, :atom, default: :idle
  attr :ai_prompt, :string, required: true
  attr :element_id, :integer, required: true
  attr :can_proceed, :boolean, required: true
  attr :myself, :any, required: true

  defp step_find_endpoint(assigns) do
    ~H"""
    <div class="flex-1 flex flex-col overflow-hidden">
      <div class="p-4 border-b border-base-300 bg-base-200/50">
        <div class="flex items-center justify-between">
          <div class="flex items-center gap-2">
            <.icon name="hero-sparkles" class="w-5 h-5" />
            <span class="font-medium">Quick Setup</span>
          </div>
          <button
            type="button"
            phx-click="open_auto_detect"
            phx-target={@myself}
            class="btn btn-primary btn-sm"
          >
            <.icon name="hero-cursor-arrow-rays" class="w-4 h-4" /> Auto-Detect Control
          </button>
        </div>
        <p class="text-xs text-muted mt-1">
          Move the lever in the simulator to detect it, or browse the API tree below
        </p>
      </div>

      <div id="lever-suggestions" class="px-4 py-3 border-b border-base-300 space-y-2">
        <div class="flex items-center justify-between gap-2">
          <h6 class="text-sm font-medium">Suggested levers</h6>
          <div class="flex items-center gap-2">
            <button
              id={"ask-ai-#{@element_id}"}
              type="button"
              phx-hook="CopyToClipboard"
              phx-update="ignore"
              data-copy-text={@ai_prompt}
              data-copied-label="Prompt copied"
              class="btn btn-ghost btn-xs text-xs"
            >
              <.icon name="hero-chat-bubble-left-right" class="w-4 h-4" />
              <span data-label>Ask AI</span>
            </button>
          </div>
        </div>

        <p :if={@suggestions_status == :loading} class="text-xs text-muted flex items-center gap-2">
          <.icon name="hero-arrow-path-mini" class="w-4 h-4 motion-safe:animate-spin" />
          Reading the train's levers…
        </p>

        <p
          :if={@suggestions_status in [:loaded, :failed] and @suggestions == []}
          class="text-xs text-muted"
        >
          No lever matches this element's name. Use Auto-Detect or browse below.
        </p>

        <div :if={@suggestions != []} class="grid gap-2">
          <button
            :for={%{lever: lever} <- @suggestions}
            type="button"
            phx-click="use_suggestion"
            phx-value-path={lever.control_path}
            phx-target={@myself}
            aria-pressed={to_string(selected_path?(@detected_endpoints, lever.control_path))}
            class={[
              "text-left rounded-lg border px-3 py-2 transition-colors",
              if(selected_path?(@detected_endpoints, lever.control_path),
                do: "border-primary bg-primary/10",
                else: "border-base-300 hover:border-base-content/30"
              )
            ]}
          >
            <div class="flex items-center justify-between gap-2">
              <span class="font-mono text-sm truncate">{lever.node_name}</span>
              <span :if={lever.role} class="badge badge-ghost badge-sm text-xs">{lever.role}</span>
            </div>
            <p :if={LeverMetadata.label_summary(lever) != ""} class="text-xs text-muted truncate">
              {LeverMetadata.label_summary(lever)}
            </p>
          </button>
        </div>

        <details class="text-xs">
          <summary class="text-muted cursor-pointer">
            Let your AI assistant set this lever up
          </summary>
          <p class="text-muted mt-1">
            Ask AI copies this prompt. Paste it into an assistant connected to Trenino's MCP
            server; it picks the lever, calibrates it after asking you, and brings you back here.
          </p>
          <p class="mt-1 p-2 bg-base-200 rounded select-all">{@ai_prompt}</p>
        </details>
      </div>

      <div class="flex-1 overflow-hidden flex flex-col">
        <.live_component
          module={TreninoWeb.ApiExplorerComponent}
          id="lever-wizard-api-explorer"
          field={:endpoint}
          client={@client}
          mode={:lever}
          embedded={true}
        />
      </div>

      <div :if={@detected_endpoints} class="p-4 border-t border-base-300 bg-base-200/50">
        <h4 class="text-sm font-medium mb-2">Detected Endpoints</h4>
        <div class="grid grid-cols-3 gap-2 text-xs font-mono">
          <div class="truncate" title={@detected_endpoints[:min_endpoint]}>
            <span class="text-muted">Min:</span> {@detected_endpoints[:min_endpoint] || "—"}
          </div>
          <div class="truncate" title={@detected_endpoints[:max_endpoint]}>
            <span class="text-muted">Max:</span> {@detected_endpoints[:max_endpoint] || "—"}
          </div>
          <div class="truncate" title={@detected_endpoints[:value_endpoint]}>
            <span class="text-muted">Value:</span> {@detected_endpoints[:value_endpoint] ||
              "—"}
          </div>
        </div>
      </div>

      <.live_component
        :if={@show_auto_detect}
        module={TreninoWeb.AutoDetectComponent}
        id="lever-wizard-auto-detect"
        client={@client}
      />
    </div>

    <.step_footer can_proceed={@can_proceed} show_back={true} myself={@myself} />
    """
  end

  # Step 3 for simulators that report their controls (SimRail): pick the lever.
  attr :levers, :list, required: true
  attr :status, :atom, required: true
  attr :selected_id, :string, default: nil
  attr :error, :string, default: nil
  attr :warnings, :list, default: []
  attr :notches, :list, default: []
  attr :can_proceed, :boolean, required: true
  attr :myself, :any, required: true

  defp step_pick_catalog_lever(assigns) do
    ~H"""
    <div id="catalog-levers" class="flex-1 overflow-y-auto p-4 space-y-3">
      <div>
        <h6 class="text-sm font-medium">Choose the lever in the cab</h6>
        <p class="text-xs text-muted">
          The game reports each lever's notches, so Trenino sets them up from your pick. Nothing moves in the game.
        </p>
      </div>

      <p :if={@status == :loading} class="text-xs text-muted flex items-center gap-2">
        <.icon name="hero-arrow-path-mini" class="w-4 h-4 motion-safe:animate-spin" />
        Reading the train's levers…
      </p>

      <div :if={@status == :failed} role="status" class="alert alert-soft alert-warning">
        <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
        <span>Could not read the train's levers. Check that you are in the cab, then reopen this step.</span>
      </div>

      <p :if={@status == :loaded and @levers == []} class="text-xs text-muted">
        This train has no levers with notches. Sit in the driver's cab and reopen this step.
      </p>

      <div :if={@levers != []} class="grid gap-2">
        <button
          :for={lever <- @levers}
          type="button"
          phx-click="use_catalog_lever"
          phx-value-path={lever.path}
          phx-value-control-id={lever.id}
          phx-target={@myself}
          aria-pressed={to_string(lever.id == @selected_id)}
          class={[
            "text-left rounded-lg border px-3 py-2 transition-colors",
            if(lever.id == @selected_id,
              do: "border-primary bg-primary/10",
              else: "border-base-300 hover:border-base-content/30"
            )
          ]}
        >
          <div class="flex items-center justify-between gap-2">
            <span class="font-mono text-sm truncate" title={lever.path}>{lever.path}</span>
            <span class="badge badge-ghost badge-sm text-xs whitespace-nowrap">
              {position_summary(lever)}
            </span>
          </div>
          <p class="text-xs text-muted truncate" title={lever.id}>{lever_detail(lever, @levers)}</p>
        </button>
      </div>

      <div :if={@error} role="alert" class="alert alert-soft alert-error">
        <.icon name="hero-exclamation-circle" class="w-5 h-5" />
        <span>{@error}</span>
      </div>

      <p :if={@selected_id && @notches != []} class="text-xs text-muted">
        Set up {length(@notches)} notches from the game. Map them to your lever next.
      </p>

      <div :for={warning <- @warnings} role="status" class="alert alert-soft alert-warning">
        <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
        <span>{warning}</span>
      </div>
    </div>

    <.step_footer can_proceed={@can_proceed} show_back={true} myself={@myself} />
    """
  end

  # "8 positions", plus whether some are smooth or spring back when released.
  defp position_summary(%{positions: positions}) do
    count = length(positions)
    smooth = Enum.any?(positions, & &1.smooth)
    springing = Enum.count(positions, &Control.momentary?/1)

    [
      "#{count} #{if count == 1, do: "position", else: "positions"}",
      smooth && "smooth",
      springing > 0 && "#{springing} spring back"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  # "Stepped" or "Smooth", plus the cab when another listed lever has the same
  # path and variant (cabs whose notch tables differ).
  defp lever_detail(lever, levers) do
    variant = SimRailLevers.variant(lever)

    twins =
      Enum.count(levers, &(&1.path == lever.path and SimRailLevers.variant(&1) == variant))

    case {twins > 1, SimRailLevers.cab(lever)} do
      {true, cab} when is_binary(cab) -> "#{variant} · #{cab}"
      _ -> variant
    end
  end

  defp catalog_error_message({:wrong_simulator, _profile, _connected}),
    do: "This train profile is for another simulator. Create a SimRail profile for this train."

  defp catalog_error_message(:not_connected),
    do: "SimRail is not connected. Start it with the TreninoBridge mod, then try again."

  defp catalog_error_message(:too_few_positions),
    do: "This control has fewer than two positions, so it is not a lever."

  defp catalog_error_message(_reason),
    do: "Could not set up this lever from the game. Pick it again, or reopen this step."

  # Step 3: Explain Calibration
  attr :myself, :any, required: true

  defp step_explain_calibration(assigns) do
    ~H"""
    <div class="flex-1 overflow-y-auto p-6">
      <div class="max-w-lg mx-auto text-center">
        <div class="w-16 h-16 mx-auto mb-4 rounded-full bg-base-200 flex items-center justify-center">
          <.icon name="hero-cog-6-tooth" class="w-8 h-8" />
        </div>

        <h3 class="text-xl font-semibold mb-2">Auto-Calibration</h3>
        <p class="text-muted mb-6">
          The system will detect notch positions by stepping through the lever range and reading simulator values.
        </p>

        <div class="text-left bg-base-200 rounded-lg p-4 space-y-3">
          <h4 class="font-medium">Before continuing, ensure:</h4>
          <ul class="space-y-2">
            <li class="flex items-start gap-2">
              <.icon name="hero-check-circle" class="w-5 h-5 text-success flex-shrink-0 mt-0.5" />
              <span>The train is loaded and stationary</span>
            </li>
            <li class="flex items-start gap-2">
              <.icon name="hero-check-circle" class="w-5 h-5 text-success flex-shrink-0 mt-0.5" />
              <span>The lever can move freely (no physics locks)</span>
            </li>
            <li class="flex items-start gap-2">
              <.icon name="hero-check-circle" class="w-5 h-5 text-success flex-shrink-0 mt-0.5" />
              <span>
                Train key is in and the reverser is out of neutral (if applicable), or
                power notches may be blocked
              </span>
            </li>
          </ul>
        </div>

        <div
          id="lever-calibration-movement-warning"
          role="alert"
          class="alert alert-soft alert-warning text-left text-sm mt-4"
        >
          <.icon name="hero-exclamation-triangle" class="w-5 h-5 shrink-0" />
          <span>
            The lever sweep applies power and will move the train. Apply the train brake if
            it has a separate one, and make sure the line ahead is clear.
          </span>
        </div>

        <div class="mt-6">
          <p class="text-sm text-muted">
            This process takes about 5-10 seconds.
          </p>
        </div>
      </div>
    </div>

    <div class="p-4 border-t border-base-300 flex justify-between">
      <button phx-click="prev_step" phx-target={@myself} class="btn btn-ghost">
        <.icon name="hero-arrow-left" class="w-4 h-4" /> Back
      </button>
      <div class="flex gap-2">
        <button phx-click="skip_calibration" phx-target={@myself} class="btn btn-ghost">
          Skip (Manual)
        </button>
        <button phx-click="next_step" phx-target={@myself} class="btn btn-primary">
          Start Calibration <.icon name="hero-arrow-right" class="w-4 h-4" />
        </button>
      </div>
    </div>
    """
  end

  # Step 4: Run Calibration
  attr :calibration_status, :atom, required: true
  attr :calibration_progress, :float, required: true
  attr :calibration_error, :string, default: nil
  attr :calibration_warnings, :list, default: []
  attr :lever_type, :atom, default: nil
  attr :notches, :list, default: []
  attr :notch_disk_url, :string, default: nil
  attr :can_proceed, :boolean, required: true
  attr :myself, :any, required: true

  @doc false
  def step_run_calibration(assigns) do
    ~H"""
    <div class="flex-1 overflow-y-auto p-6">
      <div class="max-w-lg mx-auto text-center">
        <div :if={@calibration_status == :idle}>
          <div class="w-16 h-16 mx-auto mb-4 rounded-full bg-base-200 flex items-center justify-center">
            <.icon name="hero-cog-6-tooth" class="w-8 h-8" />
          </div>
          <h3 class="text-xl font-semibold mb-2">Detect Notches</h3>
          <p :if={@lever_type == nil} class="text-muted mb-4">
            Trenino sweeps the lever through its range in the game and saves each notch it finds.
          </p>
          <p :if={@lever_type != nil} class="text-muted mb-4">
            This lever already has {length(@notches)} notches. Detect them again to replace them.
          </p>
          <p class="text-sm text-muted mb-6">
            The lever sweep applies power and will move the train. Make sure the line
            ahead is clear.
          </p>
          <button phx-click="start_calibration" phx-target={@myself} class="btn btn-primary">
            <.icon name="hero-play" class="w-4 h-4" />
            {if @lever_type == nil, do: "Start Detection", else: "Detect Again"}
          </button>
          <div :if={@lever_type != nil && @notch_disk_url}>
            <a
              id="lever-notch-disk-link"
              href={@notch_disk_url}
              target="_blank"
              rel="noopener noreferrer"
              class="btn btn-ghost btn-sm mt-3"
            >
              <.icon name="hero-arrow-top-right-on-square" class="w-4 h-4" /> Design a notch disk
            </a>
          </div>
        </div>

        <div :if={@calibration_status == :running}>
          <div class="w-16 h-16 mx-auto mb-4 rounded-full bg-base-200 flex items-center justify-center">
            <span class="loading loading-spinner loading-lg"></span>
          </div>
          <h3 class="text-xl font-semibold mb-2">Analyzing Lever...</h3>
          <p class="text-muted mb-4">
            Sweeping through lever positions and reading values.
          </p>
          <p class="text-sm text-muted mt-2">
            This can take up to a minute. The lever moves in the game and the train
            will move. The lever is put back where it was at the end.
          </p>
        </div>

        <div :if={@calibration_status == :complete}>
          <div class="w-16 h-16 mx-auto mb-4 rounded-full bg-success/10 flex items-center justify-center">
            <.icon name="hero-check-circle" class="w-8 h-8 text-success" />
          </div>
          <h3 class="text-xl font-semibold mb-2">Analysis Complete!</h3>
          <p class="text-muted mb-2">
            Detected as <span class="font-semibold">{format_lever_type(@lever_type)}</span> lever
          </p>
          <p class="text-muted text-sm mb-4">
            Found {length(@notches)} notches
          </p>

          <div class="text-left bg-base-200 rounded-lg p-4 max-h-48 overflow-y-auto">
            <div
              :for={{notch, idx} <- Enum.with_index(@notches)}
              class="flex items-center justify-between py-2 border-b border-base-300 last:border-0"
            >
              <div class="flex items-center gap-2">
                <span class={[
                  "w-6 h-6 rounded-full flex items-center justify-center text-xs font-medium",
                  "bg-base-300 text-base-content"
                ]}>
                  {if notch.type == :gate, do: "G", else: "L"}
                </span>
                <span class="font-medium">{notch.description || "Notch #{idx}"}</span>
              </div>
              <span class="font-mono text-sm text-muted">
                {format_notch_value(notch)}
              </span>
            </div>
          </div>

          <a
            :if={@notch_disk_url}
            id="lever-notch-disk-link"
            href={@notch_disk_url}
            target="_blank"
            rel="noopener noreferrer"
            class="btn btn-ghost btn-sm mt-3"
          >
            <.icon name="hero-arrow-top-right-on-square" class="w-4 h-4" /> Design a notch disk
          </a>

          <div
            :for={warning <- @calibration_warnings}
            role="alert"
            class="alert alert-warning text-left text-sm mt-3"
          >
            <.icon name="hero-exclamation-triangle" class="w-5 h-5 shrink-0" />
            <span>{warning}</span>
          </div>
        </div>

        <div :if={@calibration_status == :error}>
          <div class="w-16 h-16 mx-auto mb-4 rounded-full bg-error/10 flex items-center justify-center">
            <.icon name="hero-exclamation-circle" class="w-8 h-8 text-error" />
          </div>
          <h3 class="text-xl font-semibold mb-2">Calibration Failed</h3>
          <p class="text-error mb-4">{@calibration_error}</p>
          <button phx-click="start_calibration" phx-target={@myself} class="btn btn-primary">
            <.icon name="hero-arrow-path" class="w-4 h-4" /> Try Again
          </button>
        </div>
      </div>
    </div>

    <.step_footer
      can_proceed={@can_proceed}
      show_back={@calibration_status != :running}
      myself={@myself}
    />
    """
  end

  # The notch disk generator link for the detected notches, or nil
  defp notch_disk_url(%{notches: notches, element: %Element{name: name}}) when is_list(notches) do
    case NotchDesign.from_notches(notches, name) do
      {:ok, design} -> NotchDesign.generator_url(design)
      {:error, _reason} -> nil
    end
  end

  defp notch_disk_url(_assigns), do: nil

  defp format_notch_value(%{type: :gate, value: value}) when is_number(value) do
    Float.round(value, 2)
  end

  defp format_notch_value(%{type: :linear, min_value: min, max_value: max})
       when is_number(min) and is_number(max) do
    "#{Float.round(min, 2)} – #{Float.round(max, 2)}"
  end

  defp format_notch_value(_), do: "—"

  defp format_lever_type(:discrete), do: "Discrete"
  defp format_lever_type(:continuous), do: "Continuous"
  defp format_lever_type(:hybrid), do: "Hybrid"
  defp format_lever_type(_), do: "Unknown"

  defp format_calibration_error(:no_client),
    do: "Train Sim World is not connected. Start the game, then go back and try again."

  defp format_calibration_error(:no_control_path),
    do: "Trenino could not find this lever in the simulator. Go back and pick the endpoint again."

  defp format_calibration_error(:calibration_running),
    do: "This lever is already being calibrated. Wait for it to finish, then try again."

  defp format_calibration_error(:insufficient_samples),
    do:
      "Not enough readings were collected. Make sure you are in the cab, then go back and try again."

  defp format_calibration_error({:http_error, code, msg} = reason) do
    Logger.error("Lever calibration simulator error: #{inspect(reason)}")
    "The simulator returned an error (#{code}: #{msg}). Go back and try again."
  end

  defp format_calibration_error(%Ecto.Changeset{} = cs) do
    Ecto.Changeset.traverse_errors(cs, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Enum.map_join("; ", fn {field, errors} -> "#{field}: #{Enum.join(errors, ", ")}" end)
  end

  defp format_calibration_error(reason) do
    Logger.error("Lever calibration failed: #{inspect(reason)}")

    "Something unexpected happened. Go back and try again; if it continues, check the log and report it."
  end

  # Step 5: Map Notches
  #
  # Public (but undocumented) so it can be render-tested without hardware.
  # `mapping_state` is the public state from NotchMappingSession; its optional
  # `:preview` key drives the "Your lever" strip and the review summary.
  @doc false
  attr :mapping_state, :map, default: nil
  attr :can_proceed, :boolean, required: true
  attr :myself, :any, required: true

  def step_map_notches(assigns) do
    assigns = assign(assigns, :preview, assigns.mapping_state && assigns.mapping_state[:preview])

    ~H"""
    <div class="flex-1 overflow-y-auto p-6">
      <div :if={is_nil(@mapping_state)} class="flex items-center justify-center h-full">
        <span class="loading loading-spinner loading-lg"></span>
      </div>

      <%!-- While a notch is being mapped the overall progress sits on the
           left and the current notch's live readings on the right, so the
           readings stay in view without scrolling. --%>
      <div
        :if={@mapping_state}
        id="map-notches-layout"
        class={[
          "mx-auto",
          if(@mapping_state.current_notch,
            do: "grid gap-6 items-start md:grid-cols-[minmax(0,1fr)_20rem]",
            else: "max-w-2xl"
          )
        ]}
      >
        <div id="map-notches-overview" class="min-w-0">
          <h3 class="text-xl font-semibold mb-2">Map Hardware Positions</h3>
          <p class="text-sm text-muted mb-4">
            Move your physical lever to capture the range for each notch.
            <%= if @preview do %>
              The “Your lever” strip shows where each captured notch sits on your
              hardware, and whether your lever runs the same way as the simulator.
            <% else %>
              Lever direction is worked out from the notches you capture.
            <% end %>
          </p>

          <%!-- Simulator-order bar (x-axis is notch order, not hardware travel) --%>
          <.live_component
            module={LeverVisualization}
            id="lever-viz"
            notches={@mapping_state.notches}
            captured_ranges={@mapping_state.captured_ranges}
            total_travel={@mapping_state.total_travel}
            current_notch_index={@mapping_state.current_notch_index}
            event_target={@myself}
          />

          <%!-- Physical-order strip with live marker --%>
          <LeverVisualization.hardware_strip
            :if={@preview}
            preview={@preview}
            current_value={@mapping_state.current_value}
            total_travel={@mapping_state.total_travel}
            current_notch_index={@mapping_state.current_notch_index}
            event_target={@myself}
          />
        </div>

        <%!-- Current notch mapping panel --%>
        <div
          :if={@mapping_state.current_notch}
          id="current-notch-panel"
          class="bg-base-100 rounded-lg p-4 md:sticky md:top-0"
        >
          <div class="flex items-start justify-between gap-4 mb-4">
            <div class="min-w-0">
              <p
                :if={Enum.any?(@mapping_state.notches, &is_integer(&1[:springs_back_to]))}
                class="text-xs text-muted"
                data-role="mapping-stage"
              >
                {if is_integer(@mapping_state.current_notch[:springs_back_to]),
                  do: "Step 2 of 2: spring-back positions",
                  else: "Step 1 of 2: resting positions"}
              </p>
              <h4 class="font-semibold break-words">
                Notch {@mapping_state.current_notch_index + 1} of {length(@mapping_state.notches)}: {notch_display_name(
                  @mapping_state.current_notch,
                  @mapping_state.current_notch_index
                )}
              </h4>
              <p class="text-xs text-muted mt-0.5">
                Train output: {format_notch_output(@mapping_state.current_notch)}
              </p>
              <p class="text-sm text-muted mt-2">
                {capture_instruction(
                  @mapping_state.current_notch,
                  @mapping_state.current_notch_index,
                  @mapping_state.notches
                )}
              </p>
            </div>
            <span class={[
              "badge badge-ghost shrink-0"
            ]}>
              {notch_kind(@mapping_state.current_notch)}
            </span>
          </div>

          <div :if={@mapping_state.is_capturing} class="space-y-4">
            <div class="grid grid-cols-3 gap-4 text-center">
              <.hardware_reading
                label="Lowest"
                value={@mapping_state.current_min}
                total_travel={@mapping_state.total_travel}
              />
              <div>
                <.hardware_reading
                  label="Now"
                  value={@mapping_state.current_value}
                  total_travel={@mapping_state.total_travel}
                  primary
                />
                <.live_notch_hint preview={@preview} />
              </div>
              <.hardware_reading
                label="Highest"
                value={@mapping_state.current_max}
                total_travel={@mapping_state.total_travel}
              />
            </div>

            <div class="flex items-center justify-center gap-4 text-sm text-muted">
              {@mapping_state.sample_count} samples collected
            </div>

            <div class="flex justify-center gap-2">
              <button phx-click="reset_samples" phx-target={@myself} class="btn btn-ghost btn-sm">
                Reset
              </button>
              <button phx-click="stop_capturing" phx-target={@myself} class="btn btn-ghost btn-sm">
                Stop
              </button>
              <button
                phx-click="capture_range"
                phx-target={@myself}
                disabled={not @mapping_state.can_capture}
                class="btn btn-primary btn-sm"
              >
                <.icon name="hero-check" class="w-4 h-4" /> Capture
              </button>
            </div>
          </div>

          <div :if={not @mapping_state.is_capturing} class="text-center">
            <div class="mb-4">
              <.hardware_reading
                label="Now"
                value={@mapping_state.current_value}
                total_travel={@mapping_state.total_travel}
                primary
              />
              <.live_notch_hint preview={@preview} />
            </div>
            <button phx-click="start_capturing" phx-target={@myself} class="btn btn-primary">
              <.icon name="hero-play" class="w-4 h-4" /> Start Capturing
            </button>
          </div>
        </div>

        <%!-- Review step (when all captured) --%>
        <div :if={@mapping_state.current_step == :preview} class="mt-6">
          <div class="text-center">
            <div class="w-12 h-12 mx-auto mb-4 rounded-full bg-success/10 flex items-center justify-center">
              <.icon name="hero-check-circle" class="w-6 h-6 text-success" />
            </div>
            <h4 class="font-semibold mb-2">All notches mapped</h4>
            <p
              :if={@preview && @preview[:low_end] && @preview[:high_end]}
              class="text-sm text-base-content/80"
            >
              Low end of your lever → {end_display_name(@preview.low_end)} (sim {format_sim(
                @preview.low_end.sim_input
              )}). High end → {end_display_name(@preview.high_end)} (sim {format_sim(
                @preview.high_end.sim_input
              )}).
            </p>
            <p
              :if={
                @preview && @preview[:direction_known] && @preview[:inverted] &&
                  @preview[:direction_source] != :manual
              }
              class="text-sm text-muted mt-1"
            >
              Your lever runs opposite to the simulator — that's fine, it's handled automatically.
            </p>
            <p
              :if={@preview && @preview[:direction_source] == :manual}
              class="text-sm text-muted mt-1"
            >
              You set the direction manually: {if @preview[:inverted],
                do: "your lever runs opposite to the simulator.",
                else: "your lever runs the same way as the simulator."}
            </p>
            <p
              :if={!(@preview && @preview[:low_end] && @preview[:high_end])}
              class="text-sm text-muted"
            >
              Review the mapping above, then save to continue.
            </p>
          </div>

          <div
            :if={@preview && (@preview[:hardware_ranges] || []) != []}
            class="mt-4 overflow-x-auto"
          >
            <table class="table table-sm">
              <thead>
                <tr>
                  <th>Lever range</th>
                  <th>Notch</th>
                  <th>Sends to sim</th>
                  <th>Output</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={range <- @preview.hardware_ranges} data-notch-index={range.notch_index}>
                  <td class="font-mono whitespace-nowrap">
                    {format_pct_range(range.min_pct, range.max_pct)}
                  </td>
                  <td class="break-words">
                    {end_display_name(range)}
                    <span :if={spring_note(@mapping_state.notches, range)} class="text-xs text-muted">
                      ({spring_note(@mapping_state.notches, range)})
                    </span>
                  </td>
                  <td class="font-mono whitespace-nowrap">
                    {format_value_range(range.sim_at_min, range.sim_at_max, &format_sim/1)}
                  </td>
                  <td class="font-mono whitespace-nowrap">
                    {format_value_range(range.sim_output_min, range.sim_output_max, &format_number/1)}
                  </td>
                </tr>
              </tbody>
            </table>
          </div>

          <p :if={@preview} class="text-sm text-center mt-4">
            <span class="text-muted">Lever now →</span>
            <%= if @preview[:live] do %>
              <span class="font-medium">{end_display_name(@preview.live)}</span>, sim {format_sim(
                @preview.live.sim_input
              )}
            <% else %>
              <span class="text-muted">
                {format_hardware_pct(@mapping_state.current_value, @mapping_state.total_travel)} (not in a captured notch)
              </span>
            <% end %>
          </p>

          <div class="flex flex-wrap items-center justify-center gap-2 mt-4">
            <button
              :if={@preview && @preview[:direction_overridable]}
              type="button"
              phx-click="set_direction"
              phx-value-direction={if @preview[:inverted], do: "same", else: "reversed"}
              phx-target={@myself}
              class="btn btn-ghost focus:outline-none focus-visible:ring-2 focus-visible:ring-primary/50"
            >
              <.icon name="hero-arrows-right-left" class="w-4 h-4" /> Change direction
            </button>
            <button phx-click="save_and_finish" phx-target={@myself} class="btn btn-primary">
              <.icon name="hero-check" class="w-4 h-4" /> Save Mapping
            </button>
          </div>
        </div>
      </div>
    </div>

    <.step_footer can_proceed={false} show_back={true} myself={@myself} />
    """
  end

  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :total_travel, :any, default: nil
  attr :primary, :boolean, default: false

  defp hardware_reading(assigns) do
    ~H"""
    <div>
      <div class={[
        "font-mono font-bold",
        @primary && "text-2xl",
        !@primary && "text-xl"
      ]}>
        {format_hardware_pct(@value, @total_travel)}
      </div>
      <div class="text-xs text-muted">{@label}</div>
      <div class="text-xs font-mono text-muted">raw {format_calibrated(@value)}</div>
    </div>
    """
  end

  attr :preview, :map, default: nil

  defp live_notch_hint(assigns) do
    ~H"""
    <div :if={@preview && @preview[:live]} class="text-xs text-base-content/80 mt-1">
      → {end_display_name(@preview.live)}, sim {format_sim(@preview.live.sim_input)}
    </div>
    """
  end

  defp notch_display_name(notch, index),
    do: LeverVisualization.display_name(Map.get(notch, :description), index)

  defp end_display_name(%{notch_index: index} = info),
    do: LeverVisualization.display_name(Map.get(info, :description), index)

  defp capture_instruction(%{springs_back_to: target} = notch, index, notches)
       when is_integer(target) do
    "Push the lever from #{target_name(notches, target)} towards " <>
      "#{notch_display_name(notch, index)} until you feel the wall, hold it there, " <>
      "then let it spring back. Capture once it's back."
  end

  defp capture_instruction(notch, index, _notches), do: capture_instruction(notch, index)

  defp capture_instruction(%{type: :gate} = notch, index) do
    "Move your lever to where #{notch_display_name(notch, index)} should be, " <>
      "then wiggle it within that position."
  end

  defp capture_instruction(notch, index) do
    "Sweep your lever across the whole #{notch_display_name(notch, index)} range — " <>
      "either direction is fine."
  end

  defp notch_kind(%{springs_back_to: target}) when is_integer(target), do: "Springs back"
  defp notch_kind(%{type: :gate}), do: "Gate"
  defp notch_kind(_notch), do: "Linear"

  # The display name of the notch with `index` (a notch index, not a list position).
  defp target_name(notches, index) do
    case Enum.find_index(notches, &(&1.index == index)) do
      nil -> "its resting position"
      pos -> notch_display_name(Enum.at(notches, pos), pos)
    end
  end

  defp spring_note(notches, %{springs_back_to: target}) when is_integer(target),
    do: "springs back to #{target_name(notches, target)}"

  defp spring_note(_notches, _range), do: nil

  # The message for a spring-back capture refused by SpringZones.check_wall/5.
  defp wall_error(%{current_notch: %{springs_back_to: target}, notches: notches}, reason) do
    target = target_name(notches, target)

    case reason do
      :target_not_mapped -> "Map #{target} first: this area starts at its edge."
      :inner_not_mapped -> "Map the spring-back position nearer #{target} first."
      :inside_dead_zone -> "That's inside #{target}'s dead zone. Push further, up to the wall."
      :past_next_position -> "That reaches the next position. Stop at the wall."
    end
  end

  defp format_notch_output(%{type: :gate, value: value}) when is_number(value),
    do: format_number(value)

  defp format_notch_output(%{type: :linear, min_value: min, max_value: max})
       when is_number(min) and is_number(max),
       do: "#{format_number(min)} → #{format_number(max)}"

  defp format_notch_output(_), do: "—"

  defp format_hardware_pct(value, total) when is_number(value) and is_number(total) and total > 0,
    do: "#{round(value / total * 100)}%"

  defp format_hardware_pct(_, _), do: "—"

  defp format_pct_range(min, max) when is_number(min) and is_number(max) do
    if round(min) == round(max), do: "#{round(min)}%", else: "#{round(min)}–#{round(max)}%"
  end

  defp format_pct_range(_, _), do: "—"

  defp format_value_range(a, b, formatter) when is_number(a) and is_number(b) do
    if formatter.(a) == formatter.(b),
      do: formatter.(a),
      else: "#{formatter.(a)} → #{formatter.(b)}"
  end

  # sim_at_min/sim_at_max are nil only when the mapper can't resolve a
  # zero-width linear capture (nothing to interpolate); gates always resolve
  defp format_value_range(a, nil, formatter) when is_number(a), do: formatter.(a)
  defp format_value_range(nil, b, formatter) when is_number(b), do: formatter.(b)
  defp format_value_range(_, _, _), do: "—"

  # Simulator InputValue: always two decimals so small differences are visible
  defp format_sim(value) when is_number(value),
    do: :erlang.float_to_binary(Float.round(value / 1, 2), decimals: 2)

  defp format_sim(_), do: "—"

  # Train output values: compact (100 rather than 100.0)
  defp format_number(value) when is_number(value) do
    rounded = Float.round(value / 1, 2)

    if rounded == trunc(rounded),
      do: Integer.to_string(trunc(rounded)),
      else: Float.to_string(rounded)
  end

  defp format_number(_), do: "—"

  defp format_calibrated(nil), do: "—"
  defp format_calibrated(value) when is_integer(value), do: Integer.to_string(value)

  defp format_calibrated(value) when is_float(value),
    do: :erlang.float_to_binary(value, decimals: 0)

  # Step footer
  attr :can_proceed, :boolean, required: true
  attr :show_back, :boolean, default: true
  attr :myself, :any, required: true

  defp step_footer(assigns) do
    ~H"""
    <div class="p-4 border-t border-base-300 flex justify-between">
      <button
        :if={@show_back}
        phx-click="prev_step"
        phx-target={@myself}
        class="btn btn-ghost"
      >
        <.icon name="hero-arrow-left" class="w-4 h-4" /> Back
      </button>
      <div :if={not @show_back}></div>
      <button
        phx-click="next_step"
        phx-target={@myself}
        disabled={not @can_proceed}
        class="btn btn-primary"
      >
        Continue <.icon name="hero-arrow-right" class="w-4 h-4" />
      </button>
    </div>
    """
  end
end
