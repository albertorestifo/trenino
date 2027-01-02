defmodule TreninoWeb.ConfigurationEditLive do
  @moduledoc """
  LiveView for editing a configuration.

  Supports both creating new configurations and editing existing ones.
  Configurations can be applied to any connected device.
  """

  use TreninoWeb, :live_view

  require Logger

  import TreninoWeb.NavComponents
  import TreninoWeb.SharedComponents
  import TreninoWeb.ConfigurationEditLive.Modals
  import TreninoWeb.ConfigurationEditLive.Sections

  alias Trenino.Hardware
  alias Trenino.Hardware.AngleSensor
  alias Trenino.Hardware.Calibration.Session
  alias Trenino.Hardware.{ConfigId, Device, HT16K33, Input, Matrix, Output}
  alias Trenino.Hardware.ConfigurationManager
  alias Trenino.Hardware.Input.Calibration
  alias Trenino.Serial.Connection
  alias TreninoWeb.ConfigurationEditLive.SensorHealth
  alias TreninoWeb.ConfigurationEditLive.ValueThrottle
  alias TreninoWeb.InputFaultView
  alias TreninoWeb.MatrixTestWizard

  @sensor_check_ms 1_000

  @impl true
  def mount(%{"config_id" => "new"}, _session, socket) do
    mount_new(socket)
  end

  @impl true
  def mount(%{"config_id" => config_id_str}, _session, socket) do
    case ConfigId.parse(config_id_str) do
      {:ok, config_id} ->
        mount_existing(socket, config_id)

      {:error, :invalid} ->
        {:ok,
         socket
         |> put_flash(
           :error,
           "That configuration link is not valid. Pick a configuration from Devices."
         )
         |> redirect(to: ~p"/")}
    end
  end

  @impl true
  def handle_params(%{"config_id" => "new"}, _uri, socket) do
    # Already in new mode, no changes needed
    {:noreply, socket}
  end

  @impl true
  def handle_params(%{"config_id" => config_id_str}, _uri, socket) do
    if socket.assigns.new_mode do
      handle_params_transition_from_new(socket, config_id_str)
    else
      # Already in existing mode, no changes needed
      {:noreply, socket}
    end
  end

  defp handle_params_transition_from_new(socket, config_id_str) do
    with {:ok, config_id} <- ConfigId.parse(config_id_str),
         true <- socket.assigns.device.config_id == config_id,
         {:ok, inputs} <- Hardware.list_inputs(socket.assigns.device.id),
         {:ok, matrices} <- Hardware.list_matrices(socket.assigns.device.id),
         {:ok, outputs} <- Hardware.list_outputs(socket.assigns.device.id) do
      {:noreply,
       socket
       |> assign(:page_title, socket.assigns.device.name)
       |> assign(:new_mode, false)
       |> assign(:inputs, inputs)
       |> assign(:matrices, matrices)
       |> assign(:outputs, outputs)}
    else
      {:error, :invalid} ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           "That configuration link is not valid. Pick a configuration from Devices."
         )
         |> redirect(to: ~p"/")}

      false ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           "That configuration changed while it was opening. Pick it again from Devices."
         )
         |> redirect(to: ~p"/")}
    end
  end

  defp mount_new(socket) do
    if connected?(socket) do
      Hardware.subscribe_configuration()
      Process.send_after(self(), :check_sensors, @sensor_check_ms)
    end

    {:ok, device} = Hardware.create_device(%{name: "New Configuration"})
    changeset = Device.changeset(device, %{})

    {:ok,
     socket
     |> assign(:page_title, "New configuration")
     |> assign(:device, device)
     |> assign(:device_form, to_form(changeset))
     |> assign(:inputs, [])
     |> assign(:matrices, [])
     |> assign(:outputs, [])
     |> assign(:input_values, %{})
     |> assign(:throttled_pins, MapSet.new())
     |> assign(:new_mode, true)
     |> assign(:active_port, nil)
     |> assign(:modal_open, false)
     |> assign(:form, to_form(Input.changeset(%Input{}, %{input_type: :analog})))
     |> assign(:matrix_modal_open, false)
     |> assign(:matrix_row_pins_input, "")
     |> assign(:matrix_col_pins_input, "")
     |> assign(:matrix_errors, %{})
     |> assign(:testing_matrix, nil)
     |> assign(:matrix_tested_buttons, MapSet.new())
     |> assign(:output_modal_open, false)
     |> assign(:output_form, to_form(Output.changeset(%Output{}, %{})))
     |> assign(:output_states, %{})
     |> assign(:applying, false)
     |> assign(:calibrating_input, nil)
     |> assign(:calibration_session, nil)
     |> assign(:calibration_session_state, nil)
     |> assign(:show_apply_modal, false)
     |> assign(:show_delete_modal, false)
     |> assign(:i2c_modules, [])
     |> assign(:gauges, [])
     |> assign(:i2c_modal_open, false)
     |> assign(:i2c_modal_module, nil)
     |> assign_sensor_health()}
  end

  defp mount_existing(socket, config_id) do
    case Hardware.get_device_by_config_id(config_id) do
      {:ok, device} ->
        maybe_subscribe_on_connect(socket)

        {:ok, inputs} = Hardware.list_inputs(device.id)
        {:ok, matrices} = Hardware.list_matrices(device.id)
        {:ok, outputs} = Hardware.list_outputs(device.id)
        i2c_modules = Hardware.list_i2c_modules(device.id)
        active_port = find_active_port(config_id)
        socket = if connected?(socket), do: watch_port(socket, active_port), else: socket
        input_values = if active_port, do: Hardware.get_input_values(active_port), else: %{}
        changeset = Device.changeset(device, %{})

        {:ok,
         socket
         |> assign(:page_title, device.name)
         |> assign(:device, device)
         |> assign(:device_form, to_form(changeset))
         |> assign(:inputs, inputs)
         |> assign(:matrices, matrices)
         |> assign(:outputs, outputs)
         |> assign(:input_values, input_values)
         |> assign(:throttled_pins, MapSet.new())
         |> assign(:new_mode, false)
         |> assign(:active_port, active_port)
         |> assign(:modal_open, false)
         |> assign(
           :form,
           to_form(Input.changeset(%Input{}, %{input_type: :analog}))
         )
         |> assign(:matrix_modal_open, false)
         |> assign(:matrix_row_pins_input, "")
         |> assign(:matrix_col_pins_input, "")
         |> assign(:matrix_errors, %{})
         |> assign(:testing_matrix, nil)
         |> assign(:matrix_tested_buttons, MapSet.new())
         |> assign(:output_modal_open, false)
         |> assign(:output_form, to_form(Output.changeset(%Output{}, %{})))
         |> assign(:output_states, %{})
         |> assign(:applying, false)
         |> assign(:calibrating_input, nil)
         |> assign(:calibration_session, nil)
         |> assign(:calibration_session_state, nil)
         |> assign(:show_apply_modal, false)
         |> assign(:show_delete_modal, false)
         |> assign(:i2c_modules, i2c_modules)
         |> assign(:gauges, Hardware.list_gauges(device.id))
         |> assign(:i2c_modal_open, false)
         |> assign(:i2c_modal_module, nil)
         |> assign_sensor_health()}

      {:error, :not_found} ->
        {:ok,
         socket
         |> put_flash(
           :error,
           "That configuration no longer exists. Pick another one from Devices."
         )
         |> redirect(to: ~p"/")}
    end
  end

  defp find_active_port(config_id) do
    Connection.list_devices()
    |> Enum.find(&(&1.device_config_id == config_id && &1.status == :connected))
    |> then(fn
      nil -> nil
      device -> device.port
    end)
  end

  defp maybe_subscribe_on_connect(socket) do
    if connected?(socket) do
      Hardware.subscribe_configuration()
      # Gauges saved elsewhere (MCP, another tab) show up here too.
      Phoenix.PubSub.subscribe(Trenino.PubSub, "train:gauges:configuration")
      Process.send_after(self(), :check_sensors, @sensor_check_ms)
    end
  end

  # Input values come from one controller at a time. Subscribing twice to a port would
  # deliver every value twice, so the page keeps a single subscription and moves it.
  defp watch_port(socket, nil), do: socket

  defp watch_port(socket, port) do
    case socket.private[:watched_port] do
      ^port ->
        socket

      previous ->
        if previous, do: Hardware.unsubscribe_input_values(previous)
        Hardware.subscribe_input_values(port)
        put_private(socket, :watched_port, port)
    end
  end

  # Values held for a controller that changed or went away must not show up later.
  defp reset_value_throttle(socket) do
    socket
    |> put_private(:value_throttle, ValueThrottle.reset(value_throttle(socket)))
    |> assign(:throttled_pins, MapSet.new())
  end

  # Buttons and matrix buttons change rarely. Anything else is throttled: analog inputs
  # (angle sensors too, which report on virtual pins) and a pin the page no longer
  # lists but the controller still sends.
  defp button_pin?(socket, pin) do
    case Enum.find(socket.assigns.inputs, &(&1.pin == pin)) do
      %Input{input_type: type} -> type != :analog
      nil -> pin >= 128 and pin - 128 < matrix_button_count(socket.assigns.matrices)
    end
  end

  # Matrix buttons are not in the inputs list; they use virtual pins from 128.
  defp matrix_button_count(matrices),
    do: matrices |> Enum.map(&(Matrix.num_rows(&1) * Matrix.num_cols(&1))) |> Enum.sum()

  # Angle sensors are watched from now: each gets the full silence window first.
  defp assign_sensor_health(socket) do
    socket
    |> assign(:sensor_health, SensorHealth.new(now_ms()))
    |> assign(:unresponsive_pins, MapSet.new())
  end

  defp refresh_unresponsive(%{assigns: %{active_port: nil}} = socket),
    do: assign(socket, :unresponsive_pins, MapSet.new())

  defp refresh_unresponsive(socket) do
    # A sensor added since the last Apply isn't on the device yet: it can't answer.
    if config_status(socket.assigns) == :unapplied do
      assign(socket, :unresponsive_pins, MapSet.new())
    else
      pins = for input <- socket.assigns.inputs, Input.angle_sensor?(input), do: input.pin

      assign(
        socket,
        :unresponsive_pins,
        SensorHealth.unresponsive(socket.assigns.sensor_health, pins, now_ms())
      )
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  # The throttle lives in the socket's private data: changing it must not re-render.
  defp value_throttle(socket), do: socket.private[:value_throttle] || ValueThrottle.new()

  defp throttle_input_value(socket, pin, value) do
    case ValueThrottle.push(value_throttle(socket), pin, value) do
      {:show, throttle} ->
        Process.send_after(self(), :flush_input_values, ValueThrottle.interval_ms())

        {:noreply,
         socket |> put_private(:value_throttle, throttle) |> show_input_values(%{pin => value})}

      {:hold, throttle} ->
        {:noreply, put_private(socket, :value_throttle, throttle)}
    end
  end

  defp show_input_values(socket, values) when values == %{}, do: socket

  defp show_input_values(socket, values) do
    now = now_ms()
    pins = Map.keys(values)

    socket
    |> assign(:input_values, Map.merge(socket.assigns.input_values, values))
    |> update(:sensor_health, fn health ->
      Enum.reduce(pins, health, &SensorHealth.seen(&2, &1, now))
    end)
    |> then(fn socket ->
      if Enum.any?(pins, &MapSet.member?(socket.assigns.unresponsive_pins, &1)),
        do: update(socket, :unresponsive_pins, &MapSet.difference(&1, MapSet.new(pins))),
        else: socket
    end)
  end

  # Nav component events
  @impl true
  def handle_event("nav_toggle_dropdown", _, socket) do
    {:noreply, assign(socket, :nav_dropdown_open, !socket.assigns.nav_dropdown_open)}
  end

  @impl true
  def handle_event("nav_close_dropdown", _, socket) do
    {:noreply, assign(socket, :nav_dropdown_open, false)}
  end

  @impl true
  def handle_event("nav_scan_devices", _, socket) do
    Connection.scan()
    {:noreply, assign(socket, :nav_scanning, true)}
  end

  @impl true
  def handle_event("nav_disconnect_device", %{"port" => port}, socket) do
    Connection.disconnect(port)
    {:noreply, socket}
  end

  @impl true
  def handle_event("nav_retry_simulator", _, socket) do
    Trenino.Simulator.retry_connection()
    {:noreply, socket}
  end

  # Device name/description editing
  @impl true
  def handle_event("validate_device", %{"device" => params}, socket) do
    # Auto-save on change
    case Hardware.update_device(socket.assigns.device, params) do
      {:ok, device} ->
        changeset = Device.changeset(device, %{})

        socket =
          socket
          |> assign(:device, device)
          |> assign(:device_form, to_form(changeset))

        # Redirect from /new to the actual config page on first save
        socket =
          if socket.assigns.new_mode do
            push_patch(socket, to: ~p"/configurations/#{device.config_id}")
          else
            socket
          end

        {:noreply, socket}

      {:error, changeset} ->
        {:noreply, assign(socket, :device_form, to_form(changeset))}
    end
  end

  # Input management
  @impl true
  def handle_event("open_add_input_modal", _params, socket) do
    {:noreply, assign(socket, :modal_open, true)}
  end

  @impl true
  def handle_event("close_add_input_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:modal_open, false)
     |> assign(:form, to_form(Input.changeset(%Input{}, %{input_type: :analog})))
     |> assign(:matrix_row_pins_input, "")
     |> assign(:matrix_col_pins_input, "")
     |> assign(:matrix_errors, %{})}
  end

  @impl true
  def handle_event("validate_input", %{"input" => params}, socket) do
    params = default_sensor_address(params, socket.assigns.inputs)

    changeset =
      %Input{}
      |> Input.changeset(Map.put(params, "device_id", socket.assigns.device.id))
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :form, to_form(changeset))}
  end

  @impl true
  def handle_event("validate_matrix_pins", params, socket) do
    # Handle partial updates - use existing value if not provided
    row_pins = Map.get(params, "row_pins", socket.assigns.matrix_row_pins_input)
    col_pins = Map.get(params, "col_pins", socket.assigns.matrix_col_pins_input)

    errors = validate_matrix_pins(row_pins, col_pins)

    {:noreply,
     socket
     |> assign(:matrix_row_pins_input, row_pins)
     |> assign(:matrix_col_pins_input, col_pins)
     |> assign(:matrix_errors, errors)}
  end

  @impl true
  def handle_event("add_input", %{"input" => params}, socket) do
    add_regular_input(socket, params)
  end

  # Matrix modal
  @impl true
  def handle_event("open_add_matrix_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:matrix_modal_open, true)
     |> assign(:matrix_row_pins_input, "")
     |> assign(:matrix_col_pins_input, "")
     |> assign(:matrix_errors, %{})}
  end

  @impl true
  def handle_event("close_add_matrix_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:matrix_modal_open, false)
     |> assign(:matrix_row_pins_input, "")
     |> assign(:matrix_col_pins_input, "")
     |> assign(:matrix_errors, %{})}
  end

  @impl true
  def handle_event("add_matrix", _params, socket) do
    add_matrix_input(socket, %{})
  end

  @impl true
  def handle_event("delete_input", %{"id" => id}, socket) do
    case Hardware.delete_input(String.to_integer(id)) do
      {:ok, _input} ->
        {:ok, inputs} = Hardware.list_inputs(socket.assigns.device.id)
        {:noreply, assign(socket, :inputs, inputs)}

      {:error, _reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "The input could not be deleted. Try again; if it keeps failing, reload the page."
         )}
    end
  end

  # Output management
  @impl true
  def handle_event("open_add_output_modal", _params, socket) do
    {:noreply, assign(socket, :output_modal_open, true)}
  end

  @impl true
  def handle_event("close_add_output_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:output_modal_open, false)
     |> assign(:output_form, to_form(Output.changeset(%Output{}, %{})))}
  end

  @impl true
  def handle_event("validate_output", %{"output" => params}, socket) do
    changeset =
      %Output{}
      |> Output.changeset(Map.put(params, "device_id", socket.assigns.device.id))
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :output_form, to_form(changeset))}
  end

  @impl true
  def handle_event("add_output", %{"output" => params}, socket) do
    case Hardware.create_output(socket.assigns.device.id, params) do
      {:ok, _output} ->
        {:ok, outputs} = Hardware.list_outputs(socket.assigns.device.id)

        {:noreply,
         socket
         |> assign(:outputs, outputs)
         |> assign(:output_modal_open, false)
         |> assign(:output_form, to_form(Output.changeset(%Output{}, %{})))}

      {:error, changeset} ->
        {:noreply, assign(socket, :output_form, to_form(changeset))}
    end
  end

  @impl true
  def handle_event("delete_output", %{"id" => id}, socket) do
    case Hardware.delete_output(String.to_integer(id)) do
      {:ok, _output} ->
        {:ok, outputs} = Hardware.list_outputs(socket.assigns.device.id)
        {:noreply, assign(socket, :outputs, outputs)}

      {:error, _reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "The output could not be deleted. Try again; if it keeps failing, reload the page."
         )}
    end
  end

  @impl true
  def handle_event("toggle_output", %{"id" => id}, socket) do
    output_id = String.to_integer(id)
    output = Enum.find(socket.assigns.outputs, &(&1.id == output_id))

    if output && socket.assigns.active_port do
      # Get current state (default to false/off)
      current_state = Map.get(socket.assigns.output_states, output_id, false)
      new_state = !current_state

      # Send the command to the device
      value = if new_state, do: :high, else: :low

      case Hardware.set_output(socket.assigns.active_port, output.pin, value) do
        :ok ->
          output_states = Map.put(socket.assigns.output_states, output_id, new_state)
          {:noreply, assign(socket, :output_states, output_states)}

        {:error, _reason} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             "The device did not respond. Check that it is still connected, then try again."
           )}
      end
    else
      {:noreply, socket}
    end
  end

  # I2C module management
  @impl true
  def handle_event("open_add_i2c_modal", _params, socket) do
    {:noreply, socket |> assign(:i2c_modal_open, true) |> assign(:i2c_modal_module, nil)}
  end

  @impl true
  def handle_event("open_edit_i2c_modal", %{"id" => id_str}, socket) do
    case Hardware.get_i2c_module(String.to_integer(id_str)) do
      {:ok, mod} ->
        {:noreply, socket |> assign(:i2c_modal_open, true) |> assign(:i2c_modal_module, mod)}

      {:error, :not_found} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "That I2C module no longer exists. Reload the page to see the current list."
         )}
    end
  end

  @impl true
  def handle_event("close_i2c_modal", _params, socket) do
    {:noreply, socket |> assign(:i2c_modal_open, false) |> assign(:i2c_modal_module, nil)}
  end

  @impl true
  def handle_event("delete_i2c_module", %{"id" => id_str}, socket) do
    case Hardware.get_i2c_module(String.to_integer(id_str)) do
      {:ok, mod} ->
        case Hardware.delete_i2c_module(mod) do
          {:ok, _} ->
            i2c_modules = Hardware.list_i2c_modules(socket.assigns.device.id)
            {:noreply, assign(socket, :i2c_modules, i2c_modules)}

          {:error, _reason} ->
            {:noreply,
             put_flash(
               socket,
               :error,
               "The I2C module could not be deleted. Try again; if it keeps failing, reload the page."
             )}
        end

      {:error, :not_found} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "That I2C module no longer exists. Reload the page to see the current list."
         )}
    end
  end

  @impl true
  def handle_event("test_display", %{"id" => id_str}, socket) do
    mod = Enum.find(socket.assigns.i2c_modules, &(&1.id == String.to_integer(id_str)))

    if mod && socket.assigns.active_port do
      port = socket.assigns.active_port
      texts = display_test_texts(mod.params.num_digits)
      first = List.first(texts)
      bytes = HT16K33.encode_string(first, mod.params)
      Hardware.write_segments(port, mod.i2c_address, bytes)

      texts
      |> Enum.drop(1)
      |> Enum.with_index(1)
      |> Enum.each(fn {_text, step} ->
        Process.send_after(self(), {:display_test_step, mod.id, step}, step * 1000)
      end)
    end

    {:noreply, socket}
  end

  # Apply configuration
  @impl true
  def handle_event("show_apply_modal", _params, socket) do
    {:noreply, assign(socket, :show_apply_modal, true)}
  end

  @impl true
  def handle_event("close_apply_modal", _params, socket) do
    {:noreply, assign(socket, :show_apply_modal, false)}
  end

  @impl true
  def handle_event("apply_to_device", %{"port" => port}, socket) do
    socket = assign(socket, :show_apply_modal, false)

    case start_apply(socket, port) do
      {:ok, socket} ->
        {:noreply, socket}

      {:error, reason, socket} ->
        {:noreply, put_flash(socket, :error, apply_start_failure_message(port, reason))}
    end
  end

  # Delete configuration
  @impl true
  def handle_event("show_delete_modal", _params, socket) do
    {:noreply, assign(socket, :show_delete_modal, true)}
  end

  @impl true
  def handle_event("close_delete_modal", _params, socket) do
    {:noreply, assign(socket, :show_delete_modal, false)}
  end

  @impl true
  def handle_event("confirm_delete", _params, socket) do
    device = socket.assigns.device

    case Hardware.delete_device(device) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Configuration \"#{device.name}\" deleted")
         |> redirect(to: ~p"/")}

      {:error, :configuration_active} ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           "This configuration is active on a connected controller. Disconnect the controller, then delete it."
         )
         |> assign(:show_delete_modal, false)}

      {:error, reason} ->
        Logger.error("Failed to delete configuration #{device.id}: #{inspect(reason)}")

        {:noreply,
         socket
         |> put_flash(
           :error,
           "The configuration could not be deleted. Try again; if it keeps failing, reload the page."
         )
         |> assign(:show_delete_modal, false)}
    end
  end

  # Calibration
  @impl true
  def handle_event("reenable_input", %{"pin" => pin}, socket) do
    with port when is_binary(port) <- socket.assigns.active_port,
         {pin, ""} <- Integer.parse(pin),
         :ok <- ConfigurationManager.reenable_input(port, pin) do
      {:noreply, socket}
    else
      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "The input still looks faulty, so it stays disabled. Check its wiring and try again."
         )}
    end
  end

  def handle_event("start_calibration", %{"id" => id}, socket) do
    input = Enum.find(socket.assigns.inputs, &(&1.id == String.to_integer(id)))

    if input && socket.assigns.active_port do
      {:noreply, start_calibration(close_calibration(socket), input)}
    else
      {:noreply, put_flash(socket, :error, "Apply configuration to a device before calibrating")}
    end
  end

  # Matrix Test
  @impl true
  def handle_event("start_matrix_test", %{"id" => id}, socket) do
    matrix = Enum.find(socket.assigns.matrices, &(&1.id == String.to_integer(id)))

    if matrix && socket.assigns.active_port do
      {:noreply, assign(socket, :testing_matrix, MatrixTestWizard.matrix_spec(matrix))}
    else
      {:noreply, put_flash(socket, :error, "Apply configuration to a device before testing")}
    end
  end

  # Delete matrix
  @impl true
  def handle_event("delete_matrix", %{"id" => id}, socket) do
    case Hardware.delete_matrix(String.to_integer(id)) do
      {:ok, _matrix} ->
        {:ok, matrices} = Hardware.list_matrices(socket.assigns.device.id)
        {:noreply, assign(socket, :matrices, matrices)}

      {:error, _reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "The matrix could not be deleted. Try again; if it keeps failing, reload the page."
         )}
    end
  end

  # Inline name editing
  @impl true
  def handle_event("update_input_name", %{"id" => id, "value" => name}, socket) do
    input = Enum.find(socket.assigns.inputs, &(&1.id == String.to_integer(id)))

    if input do
      case Hardware.update_input(input, %{name: name}) do
        {:ok, _updated} ->
          {:ok, inputs} = Hardware.list_inputs(socket.assigns.device.id)
          {:noreply, assign(socket, :inputs, inputs)}

        {:error, _changeset} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             "The input name could not be saved. Try again; if it keeps failing, reload the page."
           )}
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("update_output_name", %{"id" => id, "value" => name}, socket) do
    output = Enum.find(socket.assigns.outputs, &(&1.id == String.to_integer(id)))

    if output do
      case Hardware.update_output(output, %{name: name}) do
        {:ok, _updated} ->
          {:ok, outputs} = Hardware.list_outputs(socket.assigns.device.id)
          {:noreply, assign(socket, :outputs, outputs)}

        {:error, _changeset} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             "The output name could not be saved. Try again; if it keeps failing, reload the page."
           )}
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("update_matrix_name", %{"id" => id, "value" => name}, socket) do
    matrix = Enum.find(socket.assigns.matrices, &(&1.id == String.to_integer(id)))

    if matrix do
      case Hardware.update_matrix(matrix, %{name: name}) do
        {:ok, _updated} ->
          {:ok, matrices} = Hardware.list_matrices(socket.assigns.device.id)
          {:noreply, assign(socket, :matrices, matrices)}

        {:error, _changeset} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             "The matrix name could not be saved. Try again; if it keeps failing, reload the page."
           )}
      end
    else
      {:noreply, socket}
    end
  end

  # Private helpers for input creation

  # Picking a magnetic sensor fills in the first address no other sensor here uses.
  defp default_sensor_address(%{"sensor" => sensor} = params, inputs) do
    with %AngleSensor{} = spec <- AngleSensor.get(sensor),
         blank when blank in [nil, ""] <- params["i2c_address"],
         address when is_integer(address) <- first_free_address(spec, inputs) do
      Map.put(params, "i2c_address", Integer.to_string(address))
    else
      _ -> params
    end
  end

  defp default_sensor_address(params, _inputs), do: params

  defp first_free_address(spec, inputs) do
    used = for %Input{i2c_address: address} when is_integer(address) <- inputs, do: address
    Enum.find(AngleSensor.addresses(spec), &(&1 not in used))
  end

  # The connected controller's firmware can't read magnetic sensors yet.
  @doc false
  @spec angle_sensor_firmware_warning(String.t() | nil) :: String.t() | nil
  def angle_sensor_firmware_warning(nil), do: nil

  def angle_sensor_firmware_warning(port) do
    floor = AngleSensor.firmware_version()

    case Enum.find(Connection.connected_devices(), &(&1.port == port)) do
      %{device_version: version} when is_binary(version) ->
        unless Hardware.firmware_at_least?(version, floor),
          do:
            "This controller has firmware #{version}. Magnetic sensors need #{floor} or newer: update it before applying."

      _ ->
        nil
    end
  end

  defp add_regular_input(socket, params) do
    case Hardware.create_input(socket.assigns.device.id, params) do
      {:ok, _input} ->
        {:ok, inputs} = Hardware.list_inputs(socket.assigns.device.id)

        {:noreply,
         socket
         |> assign(:inputs, inputs)
         |> assign(:modal_open, false)
         |> assign(
           :form,
           to_form(Input.changeset(%Input{}, %{input_type: :analog}))
         )}

      {:error, changeset} ->
        {:noreply, assign(socket, :form, to_form(changeset))}
    end
  end

  defp add_matrix_input(socket, _params) do
    row_pins_input = socket.assigns.matrix_row_pins_input
    col_pins_input = socket.assigns.matrix_col_pins_input

    errors = validate_matrix_pins(row_pins_input, col_pins_input)

    if map_size(errors) > 0 do
      {:noreply, assign(socket, :matrix_errors, errors)}
    else
      row_pins = Matrix.parse_pins(row_pins_input)
      col_pins = Matrix.parse_pins(col_pins_input)

      # Create matrix with row/col pins - this also creates the virtual button inputs
      case Hardware.create_matrix(socket.assigns.device.id, %{
             name: "Matrix",
             row_pins: row_pins,
             col_pins: col_pins
           }) do
        {:ok, _matrix} ->
          {:ok, inputs} = Hardware.list_inputs(socket.assigns.device.id)
          {:ok, matrices} = Hardware.list_matrices(socket.assigns.device.id)

          {:noreply,
           socket
           |> assign(:inputs, inputs)
           |> assign(:matrices, matrices)
           |> assign(:matrix_modal_open, false)
           |> assign(:matrix_row_pins_input, "")
           |> assign(:matrix_col_pins_input, "")
           |> assign(:matrix_errors, %{})}

        {:error, changeset} ->
          error_message = format_changeset_errors(changeset)
          {:noreply, assign(socket, :matrix_errors, %{general: error_message})}
      end
    end
  end

  defp format_changeset_errors(changeset) do
    message =
      Enum.map_join(changeset.errors, ", ", fn {field, {msg, _opts}} ->
        "#{field}: #{msg}"
      end)

    if message == "", do: "Failed to create matrix", else: message
  end

  defp validate_matrix_pins(row_pins_str, col_pins_str) do
    row_pins = Matrix.parse_pins(row_pins_str)
    col_pins = Matrix.parse_pins(col_pins_str)

    %{}
    |> validate_pins_required(:row_pins, row_pins, "At least one row pin is required")
    |> validate_pins_required(:col_pins, col_pins, "At least one column pin is required")
    |> validate_pins_range(:row_pins, row_pins)
    |> validate_pins_range(:col_pins, col_pins)
    |> validate_pins_unique(:row_pins, row_pins)
    |> validate_pins_unique(:col_pins, col_pins)
    |> validate_pins_no_overlap(row_pins, col_pins)
  end

  defp validate_pins_required(errors, key, pins, message) do
    if Enum.empty?(pins), do: Map.put(errors, key, message), else: errors
  end

  defp validate_pins_range(errors, key, pins) do
    if Enum.any?(pins, &(&1 < 0 or &1 > 127)) do
      Map.put(errors, key, "Pins must be between 0 and 127")
    else
      errors
    end
  end

  defp validate_pins_unique(errors, key, pins) do
    if length(pins) != length(Enum.uniq(pins)) do
      Map.put(errors, key, "Duplicate pins are not allowed")
    else
      errors
    end
  end

  defp validate_pins_no_overlap(errors, row_pins, col_pins) do
    overlap = MapSet.intersection(MapSet.new(row_pins), MapSet.new(col_pins))

    if MapSet.size(overlap) > 0,
      do: Map.put(errors, :general, "Row and column pins cannot overlap"),
      else: errors
  end

  # Sends the saved configuration; completion arrives as :configuration_applied or
  # :configuration_failed.
  defp start_apply(socket, port) do
    socket = assign(socket, :applying, true)

    case Hardware.apply_configuration(port, socket.assigns.device.id) do
      {:ok, _config_id} -> {:ok, socket}
      {:error, reason} -> {:error, reason, assign(socket, :applying, false)}
    end
  end

  # The controller dropped off before the configuration could be sent: the same
  # unplug as an in-flight :disconnected, so it gets the same message and no error log.
  @doc false
  @spec apply_start_failure_message(String.t(), term()) :: String.t()
  def apply_start_failure_message(_port, reason)
      when reason == :unknown_port or
             (is_tuple(reason) and tuple_size(reason) == 2 and elem(reason, 0) == :not_connected),
      do: configuration_failure_message(:disconnected)

  def apply_start_failure_message(_port, reason)
      when reason in [
             :no_inputs,
             :busy,
             :firmware_update_required,
             :gauge_pin_conflict,
             :too_many_modules
           ],
      do: configuration_failure_message(reason)

  def apply_start_failure_message(port, reason) do
    Logger.error("Failed to apply configuration to #{port}: #{inspect(reason)}")

    "The configuration could not be applied. Check the USB cable and reconnect, then apply again."
  end

  # This LiveView owns the session: it subscribes once, starts it (the session stops when
  # this process exits) and only listens to events of that session.
  defp start_calibration(socket, %Input{} = input) do
    Session.subscribe(input.id)

    case Hardware.start_calibration_session(input, socket.assigns.active_port) do
      {:ok, pid} ->
        socket
        |> assign(:calibrating_input, input)
        |> assign(:calibration_session, pid)
        |> assign(:calibration_session_state, Session.get_public_state(pid))

      {:error, reason} ->
        Session.unsubscribe(input.id)
        put_flash(socket, :error, calibration_start_failure_message(reason))
    end
  end

  defp close_calibration(%{assigns: %{calibrating_input: nil}} = socket), do: socket

  defp close_calibration(socket) do
    if pid = socket.assigns.calibration_session, do: Session.cancel(pid)
    Session.unsubscribe(socket.assigns.calibrating_input.id)

    socket
    |> assign(:calibrating_input, nil)
    |> assign(:calibration_session, nil)
    |> assign(:calibration_session_state, nil)
  end

  defp current_session?(socket, session),
    do: session != nil and session == socket.assigns.calibration_session

  # A calibration that chose new filter values sends them to the controller right away,
  # when it runs firmware that uses them. If that can't start, the page shows the usual
  # "apply needed" state.
  defp after_calibration(socket, %Input{} = before, %Input{} = after_input) do
    port = socket.assigns.active_port

    if Input.filter_params(before) != Input.filter_params(after_input) and port != nil and
         not socket.assigns.applying and Hardware.analog_filter_port?(port) do
      case start_apply(socket, port) do
        {:ok, socket} ->
          put_flash(
            socket,
            :info,
            "Calibration saved. Sending the new filtering to the controller."
          )

        {:error, reason, socket} ->
          Logger.info("Automatic apply after calibration did not start: #{inspect(reason)}")

          put_flash(
            socket,
            :info,
            "Calibration saved. Apply the configuration to send the new filtering to the controller."
          )
      end
    else
      put_flash(socket, :info, "Calibration saved")
    end
  end

  defp after_calibration(socket, _before, _after_input),
    do: put_flash(socket, :info, "Calibration saved")

  # A noise check chose the filtering: the wizard stays open on its result step until
  # Done. Without one (older firmware) it closes, as it always has. Either way the
  # session is over, so a repeated result is ignored.
  defp show_calibration_result(socket, %Calibration{filter_level: level} = calibration)
       when is_integer(level) do
    state =
      (socket.assigns.calibration_session_state || %{})
      |> Map.merge(%{current_step: :complete, result: {:ok, calibration}, can_advance: false})

    socket
    |> assign(:calibration_session, nil)
    |> assign(:calibration_session_state, state)
  end

  defp show_calibration_result(socket, _calibration), do: close_calibration(socket)

  defp handle_calibration_result(socket, {:ok, %Calibration{} = calibration}) do
    {:ok, inputs} = Hardware.list_inputs(socket.assigns.device.id)
    before = socket.assigns.calibrating_input
    after_input = Enum.find(inputs, &(&1.id == before.id))

    socket
    |> assign(:inputs, inputs)
    |> show_calibration_result(calibration)
    |> after_calibration(before, after_input)
  end

  defp handle_calibration_result(socket, {:error, reason}) do
    socket
    |> close_calibration()
    |> put_flash(:error, calibration_failure_message(reason))
  end

  defp calibration_failure_message(:range_too_small),
    do:
      "The lever moved less than 5°. Check that the magnet turns with the shaft, then calibrate again."

  defp calibration_failure_message(:range_too_large),
    do:
      "The sensor turned almost a full circle, so the two ends can't be told apart. Check that the lever stops at both ends, then calibrate again."

  defp calibration_failure_message(:superseded),
    do: "Calibration of this input was started again in another window, so this one stopped."

  defp calibration_failure_message(reason) do
    Logger.error("Calibration failed: #{inspect(reason)}")

    "Calibration failed. Start the calibration again; if it keeps failing, reconnect the controller."
  end

  @doc false
  @spec configuration_failure_message(term()) :: String.t()
  def configuration_failure_message(:timeout),
    do: "The controller did not respond. Check the USB cable and reconnect, then apply again."

  def configuration_failure_message(:device_rejected),
    do:
      "The controller rejected the configuration. Update the firmware, then apply again. " <>
        "With gauges, also check: at most #{Hardware.max_gauges_per_device()}, no shared pins except RESET_N, " <>
        "and direct drive only on AVR boards (Pro Micro, Leonardo, Micro, Uno, Nano, Mega)."

  def configuration_failure_message(:too_many_modules),
    do:
      "A controller stores at most 8 inputs, matrices, displays and gauges together. Move some to another controller, then apply again."

  def configuration_failure_message(:gauge_pin_conflict),
    do:
      "A gauge shares a pin with an input, matrix or output. Move one of them to a free pin, then apply again."

  def configuration_failure_message(:no_inputs),
    do:
      "This configuration is empty. Add at least one input, matrix, output, display or gauge, then apply again."

  def configuration_failure_message(:busy),
    do:
      "This configuration is still being applied to a controller. Wait for it to finish, then apply again."

  def configuration_failure_message(:firmware_update_required),
    do:
      "This configuration needs newer controller firmware: #{Hardware.gauge_firmware_version()} or newer for gauges, #{AngleSensor.firmware_version()} or newer for magnetic sensors. Update the firmware, then apply again."

  # The device was unplugged (or dropped off USB) while the apply was in flight:
  # expected user/hardware behaviour, not an app error, so nothing goes to Sentry.
  def configuration_failure_message(:disconnected),
    do:
      "The controller disconnected while the configuration was being applied. Reconnect it, then apply again."

  def configuration_failure_message(reason) do
    Logger.error("Configuration apply failed: #{inspect(reason)}")
    "The configuration could not be applied. Check the USB cable and reconnect, then apply again."
  end

  defp calibration_start_failure_message(reason) do
    Logger.error("Calibration could not start: #{inspect(reason)}")
    "Calibration could not start. Check that the controller is connected, then try again."
  end

  # handle_info callbacks

  @impl true
  def handle_info(:close_matrix_test, socket) do
    {:noreply, assign(socket, :testing_matrix, nil)}
  end

  # PubSub Event Handlers

  @impl true
  def handle_info({:calibration_result, session, result}, socket) do
    if current_session?(socket, session),
      do: {:noreply, handle_calibration_result(socket, result)},
      else: {:noreply, socket}
  end

  @impl true
  def handle_info(:calibration_cancelled, socket) do
    {:noreply, close_calibration(socket)}
  end

  @impl true
  def handle_info({event, %{session: session} = state}, socket)
      when event in [:session_started, :step_changed, :sample_collected] do
    if current_session?(socket, session),
      do: {:noreply, assign(socket, :calibration_session_state, state)},
      else: {:noreply, socket}
  end

  @impl true
  # Apply events are broadcast for every configuration; only react to this page's own.
  def handle_info({:configuration_applied, port, %{id: id} = device, _config_id}, socket)
      when id == socket.assigns.device.id do
    refresh_gauges(socket, :applied)

    # Values held from before the apply belong to the old pin layout.
    {:noreply,
     socket
     |> reset_value_throttle()
     |> watch_port(port)
     |> assign(:device, device)
     |> assign(:new_mode, false)
     |> assign(:active_port, port)
     |> assign(:applying, false)
     |> assign_sensor_health()
     |> put_flash(:info, "Configuration applied")}
  end

  @impl true
  def handle_info({:configuration_failed, _port, device_id, reason}, socket)
      when device_id == socket.assigns.device.id do
    {:noreply,
     socket
     |> assign(:applying, false)
     |> put_flash(:error, configuration_failure_message(reason))}
  end

  @impl true
  def handle_info({:input_value_updated, port, pin, value}, socket)
      when port == socket.assigns.active_port do
    # Track tested buttons for matrix (virtual pins >= 128) when pressed.
    socket =
      if pin >= 128 and value == 1 and socket.assigns.testing_matrix do
        update(socket, :matrix_tested_buttons, &MapSet.put(&1, pin))
      else
        socket
      end

    # A button shows every press and release; everything else can flood the page.
    if button_pin?(socket, pin) do
      {:noreply, show_input_values(socket, %{pin => value})}
    else
      throttle_input_value(socket, pin, value)
    end
  end

  # A value from a controller this page no longer shows.
  def handle_info({:input_value_updated, _port, _pin, _value}, socket), do: {:noreply, socket}

  @impl true
  def handle_info(:flush_input_values, socket) do
    {values, throttled_pins, throttle} = ValueThrottle.flush(value_throttle(socket), now_ms())

    if ValueThrottle.running?(throttle),
      do: Process.send_after(self(), :flush_input_values, ValueThrottle.interval_ms())

    socket =
      socket
      |> put_private(:value_throttle, throttle)
      |> show_input_values(values)

    socket =
      if throttled_pins == socket.assigns.throttled_pins,
        do: socket,
        else: assign(socket, :throttled_pins, throttled_pins)

    {:noreply, socket}
  end

  @impl true
  def handle_info(:reset_matrix_test, socket) do
    {:noreply, assign(socket, :matrix_tested_buttons, MapSet.new())}
  end

  @impl true
  def handle_info({:simulator_status_changed, status}, socket) do
    {:noreply, assign(socket, :nav_simulator_status, status)}
  end

  @impl true
  def handle_info({:devices_updated, devices}, socket) do
    socket = assign(socket, :nav_devices, devices)
    refresh_gauges(socket)

    # Update active port if configuration is applied to a device
    config_id = socket.assigns.device.config_id
    active_port = find_active_port_in_list(devices, config_id)

    socket =
      if active_port != socket.assigns.active_port do
        socket = reset_value_throttle(socket)

        if active_port do
          socket
          |> assign(:active_port, active_port)
          |> assign_sensor_health()
        else
          socket
          |> assign(:active_port, nil)
          |> assign(:input_values, %{})
        end
      else
        socket
      end

    {:noreply, watch_port(socket, active_port)}
  end

  @impl true
  def handle_info(:i2c_module_saved, socket) do
    i2c_modules = Hardware.list_i2c_modules(socket.assigns.device.id)

    {:noreply,
     socket
     |> assign(:i2c_modules, i2c_modules)
     |> assign(:i2c_modal_open, false)
     |> assign(:i2c_modal_module, nil)}
  end

  @impl true
  def handle_info({:display_test_step, mod_id, step}, socket) do
    mod = Enum.find(socket.assigns.i2c_modules, &(&1.id == mod_id))

    if mod && socket.assigns.active_port do
      texts = display_test_texts(mod.params.num_digits)

      case Enum.at(texts, step) do
        nil ->
          :ok

        text ->
          bytes = HT16K33.encode_string(text, mod.params)
          Hardware.write_segments(socket.assigns.active_port, mod.i2c_address, bytes)
      end
    end

    {:noreply, socket}
  end

  @impl true
  def handle_info({:gauge_saved, _gauge}, socket),
    do: {:noreply, assign(socket, :gauges, Hardware.list_gauges(socket.assigns.device.id))}

  def handle_info({:gauge_bindings_changed, _}, %{assigns: %{new_mode: false}} = socket) do
    refresh_gauges(socket)
    {:noreply, assign(socket, :gauges, Hardware.list_gauges(socket.assigns.device.id))}
  end

  def handle_info({:dial_calibration_saved, _calibration}, socket) do
    # Re-render the gauge cards so they show the saved dial status.
    refresh_gauges(socket)
    {:noreply, socket}
  end

  # The device found a gauge it could not start (a pin the board lacks). The firmware does
  # not say which one, so the message names the device.
  def handle_info({:gauge_start_failed, port}, socket) do
    if port == socket.assigns[:active_port] do
      {:noreply,
       put_flash(
         socket,
         :error,
         "A gauge on this controller failed to start. Check that its pins exist on this board, then apply again."
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_info(:check_sensors, socket) do
    Process.send_after(self(), :check_sensors, @sensor_check_ms)
    {:noreply, refresh_unresponsive(socket)}
  end

  # An I2C sensor or display on this page's controller did not answer when the
  # configuration started. The badge shows for every report; the flash only right after
  # an Apply, since the firmware repeats boot-time errors at every connect.
  def handle_info({:i2c_module_failed, port, address, after_apply?}, socket) do
    if port == socket.assigns[:active_port] do
      sensor =
        Enum.find(
          socket.assigns.inputs,
          &(Input.angle_sensor?(&1) and &1.i2c_address == address)
        )

      {:noreply,
       socket
       |> mark_sensor_failed(sensor)
       |> maybe_flash_module_failure(after_apply?, sensor, address)}
    else
      {:noreply, socket}
    end
  end

  # Messages the calibration wizard cannot show itself (see TreninoWeb.ComponentFlash).
  def handle_info({:component_flash, kind, message}, socket),
    do: {:noreply, put_flash(socket, kind, message)}

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp mark_sensor_failed(socket, nil), do: socket

  defp mark_sensor_failed(socket, %Input{pin: pin}) do
    # A reading held from before the failure must not bring the sensor back.
    socket
    |> put_private(:value_throttle, ValueThrottle.discard(value_throttle(socket), pin))
    |> update(:sensor_health, &SensorHealth.failed(&1, pin))
    |> refresh_unresponsive()
  end

  defp maybe_flash_module_failure(socket, false, _sensor, _address), do: socket

  defp maybe_flash_module_failure(socket, true, sensor, address),
    do: put_flash(socket, :error, module_failure_message(sensor, address))

  @doc false
  @spec module_failure_message(Input.t() | nil, integer()) :: String.t()
  def module_failure_message(%Input{} = sensor, address) do
    second_board =
      if address == 0x46,
        do:
          " A second board must be set to 0x46 first with the MT6701 setup sketch (in the train-lever repository).",
        else: ""

    "The #{Input.location_label(sensor)} did not answer. Check its 4-wire cable " <>
      "(5V, GND, SDA, SCL).#{second_board} It is retried on its own, so the warning " <>
      "clears once the sensor answers."
  end

  def module_failure_message(nil, address) do
    "The I2C display at #{AngleSensor.format_address(address)} did not answer. " <>
      "Check its wiring and address, then apply again."
  end

  # The gauge section shows whether gauges can be moved now (connected, firmware, applied).
  # `:applied` tells an open calibration panel the gauge just re-zeroed.
  defp refresh_gauges(socket, reason \\ :changed)

  defp refresh_gauges(%{assigns: %{new_mode: false, beta_gauges: true}}, reason),
    do: send_update(TreninoWeb.GaugeSectionComponent, id: "gauge-setup", refresh: reason)

  defp refresh_gauges(_socket, _reason), do: :ok

  defp display_test_texts(4), do: ["8888", "1234", "ABCD", "    "]
  defp display_test_texts(8), do: ["88888888", "12345678", "ABCDEFGH", "        "]
  defp display_test_texts(_), do: ["8888", "1234", "ABCD", "    "]

  defp find_active_port_in_list(devices, config_id) do
    devices
    |> Enum.find(&(&1.device_config_id == config_id && &1.status == :connected))
    |> then(fn
      nil -> nil
      device -> device.port
    end)
  end

  # Render

  @impl true
  def render(assigns) do
    connected_devices =
      assigns.nav_devices
      |> Enum.filter(&(&1.status == :connected))

    assigns =
      assigns
      |> assign(:connected_devices, connected_devices)
      |> assign(:has_parts, has_parts?(assigns))
      |> assign(:apply_needed, apply_needed?(assigns))
      |> assign(:apply_unknown, apply_unknown?(assigns))
      |> assign(:nav_items, nav_items(assigns))

    ~H"""
    <.breadcrumb items={[
      %{label: "Configurations", path: ~p"/"},
      %{label: @device.name || "New Configuration"}
    ]} />

    <main class="flex-1 p-4 sm:p-8">
      <div class="max-w-2xl mx-auto">
        <.device_header
          device={@device}
          device_form={@device_form}
          active_port={@active_port}
          new_mode={@new_mode}
          can_apply={@has_parts and not Enum.empty?(@connected_devices)}
          has_parts={@has_parts}
          device_connected={not Enum.empty?(@connected_devices)}
          apply_needed={@apply_needed}
          apply_unknown={@apply_unknown}
          applying={@applying}
        />

        <.section_nav
          :if={not @new_mode}
          label="Hardware configuration sections"
          items={@nav_items}
          class="mt-6"
        />

        <.section_group id="controls-group" title="Controls">
          <.inputs_section
            inputs={@inputs}
            input_values={@input_values}
            throttled_pins={@throttled_pins}
            active_port={@active_port}
            unresponsive_pins={@unresponsive_pins}
            faults={InputFaultView.for_port(assigns[:nav_input_fault_items] || [], @active_port)}
          />

          <.matrices_section matrices={@matrices} active_port={@active_port} />
        </.section_group>

        <.section_group id="feedback-group" title="Feedback">
          <.outputs_section
            outputs={@outputs}
            active_port={@active_port}
            output_states={@output_states}
          />

          <.i2c_modules_section
            i2c_modules={@i2c_modules}
            new_mode={@new_mode}
            active_port={@active_port}
          />

          <.new_gauges_section :if={@beta_gauges and @new_mode} />

          <.live_component
            :if={@beta_gauges and not @new_mode}
            module={TreninoWeb.GaugeSectionComponent}
            id="gauge-setup"
            device_id={@device.id}
          />
        </.section_group>

        <.danger_zone
          :if={not @new_mode}
          action_label="Delete configuration"
          action_description="Permanently remove this configuration and all associated data"
          on_action="show_delete_modal"
          disabled={@active_port != nil}
          disabled_reason="Cannot delete while configuration is active on a device"
        />
      </div>
    </main>

    <.add_input_modal
      :if={@modal_open}
      form={@form}
      firmware_warning={angle_sensor_firmware_warning(@active_port)}
    />

    <.add_matrix_modal
      :if={@matrix_modal_open}
      matrix_row_pins_input={@matrix_row_pins_input}
      matrix_col_pins_input={@matrix_col_pins_input}
      matrix_errors={@matrix_errors}
    />

    <.add_output_modal :if={@output_modal_open} form={@output_form} />

    <.apply_modal
      :if={@show_apply_modal}
      device={@device}
      connected_devices={@connected_devices}
      device_names={@nav_device_names}
    />

    <.delete_modal
      :if={@show_delete_modal}
      device={@device}
      active={@active_port != nil}
    />

    <%!-- I2C module modal --%>
    <.i2c_display_modal
      :if={@i2c_modal_open}
      i2c_modal_module={@i2c_modal_module}
      device_id={@device.id}
    />

    <.live_component
      :if={@calibrating_input}
      module={TreninoWeb.CalibrationWizard}
      id="calibration-wizard"
      input={@calibrating_input}
      session_pid={@calibration_session}
      session_state={@calibration_session_state}
    />

    <.live_component
      :if={@testing_matrix}
      module={TreninoWeb.MatrixTestWizard}
      id="matrix-test-wizard"
      spec={@testing_matrix}
      port={@active_port}
      input_values={@input_values}
      tested_buttons={@matrix_tested_buttons}
    />
    """
  end

  # Anchor nav entries, one per section, each counting what its section's badge counts.
  defp nav_items(assigns) do
    [
      %{id: "inputs", label: "Inputs", count: length(assigns.inputs)},
      %{id: "matrices", label: "Matrices", count: length(assigns.matrices)},
      %{id: "outputs", label: "Outputs", count: length(assigns.outputs)},
      %{id: "displays", label: "Displays", count: length(assigns.i2c_modules)}
    ] ++
      if(assigns.beta_gauges,
        do: [%{id: "gauges", label: "Gauges", count: length(assigns.gauges)}],
        else: []
      )
  end

  defp has_parts?(assigns) do
    assigns.inputs != [] or assigns.matrices != [] or assigns.outputs != [] or
      assigns.i2c_modules != [] or assigns.gauges != []
  end

  # The device only learns the configuration on Apply, so compare what is saved now
  # against the fingerprint recorded when the device last confirmed one.
  defp apply_needed?(assigns), do: config_status(assigns) in [:unapplied, :unknown]

  # With no recorded fingerprint (older or never-applied configuration) we cannot tell
  # whether the device matches, so the banner says so instead of claiming a difference.
  defp apply_unknown?(assigns), do: config_status(assigns) == :unknown

  defp config_status(%{new_mode: true}), do: :applied

  defp config_status(assigns) do
    current =
      Hardware.config_fingerprint(
        assigns.inputs,
        assigns.matrices,
        assigns.i2c_modules,
        assigns.gauges
      )

    case Hardware.config_status(assigns.device, current) do
      :unknown -> if has_parts?(assigns), do: :unknown, else: :applied
      status -> status
    end
  end
end
