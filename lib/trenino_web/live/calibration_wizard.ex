defmodule TreninoWeb.CalibrationWizard do
  @moduledoc """
  LiveComponent for calibrating an input through a step-by-step wizard.

  The wizard guides the user through:
  1. Noise check (firmware 3.5.0 or newer) - Hands off; the noise is measured and the
     input's filtering chosen
  2. Collecting minimum samples - Hold input at minimum position
  3. Sweeping - Move through full range
  4. Collecting maximum samples - Hold input at maximum position
  5. Analysis and saving

  A calibration that chose filtering ends on a result step that shows it; the parent
  passes that step in as `session_state` (`current_step: :complete`).

  ## Usage

      <.live_component
        module={TreninoWeb.CalibrationWizard}
        id="calibration-wizard"
        input={@calibrating_input}
        port={@port}
      />
  """

  use TreninoWeb, :live_component

  require Logger

  alias Trenino.Hardware
  alias Trenino.Hardware.AnalogFilter
  alias Trenino.Hardware.AngleSensor
  alias Trenino.Hardware.Calibration.Session
  alias Trenino.Hardware.Input
  alias Trenino.Hardware.Input.Calibration

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:session_pid, nil)
     |> assign(:session_state, nil)}
  end

  @impl true
  def update(%{input: input, port: port} = assigns, socket) do
    socket = assign(socket, assigns)

    # Update session_state if passed from parent
    socket =
      if Map.has_key?(assigns, :session_state) and assigns.session_state do
        assign(socket, :session_state, assigns.session_state)
      else
        socket
      end

    # Start session if we don't have one yet
    if is_nil(socket.assigns.session_pid) do
      Session.subscribe(input.id)

      case Hardware.start_calibration_session(input, port) do
        {:ok, pid} ->
          state = Session.get_public_state(pid)

          {:ok,
           socket
           |> assign(:session_pid, pid)
           |> assign(:session_state, state)}

        {:error, reason} ->
          send(self(), {:calibration_error, reason})
          {:ok, socket}
      end
    else
      {:ok, socket}
    end
  end

  @impl true
  def handle_event("advance_step", _params, socket) do
    case Session.advance_step(socket.assigns.session_pid) do
      :ok ->
        {:noreply, socket}

      {:error, :insufficient_samples} ->
        {:noreply, put_flash(socket, :error, "Need more samples. Keep the input steady.")}

      {:error, :insufficient_sweep_samples} ->
        {:noreply, put_flash(socket, :error, "Need more movement. Sweep through the full range.")}

      {:error, :no_reading} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "No reading from the sensor yet. Move the lever, and check the sensor's cable."
         )}

      {:error, reason} ->
        Logger.error("Calibration step could not advance: #{inspect(reason)}")

        {:noreply,
         put_flash(
           socket,
           :error,
           "This step could not continue. Cancel and start the calibration again."
         )}
    end
  end

  @impl true
  def handle_event("cancel", _params, socket) do
    if socket.assigns.session_pid do
      Session.cancel(socket.assigns.session_pid)
    end

    send(self(), :calibration_cancelled)
    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="fixed inset-0 z-50 flex items-center justify-center">
      <div class="absolute inset-0 bg-black/50" phx-click="cancel" phx-target={@myself} />
      <div class="relative bg-base-200 rounded-xl shadow-xl w-full max-w-lg mx-4 p-6">
        <.wizard_header input={@input} target={@myself} />

        <.loading_state :if={is_nil(@session_state)} />

        <div :if={@session_state}>
          <.step_indicator
            current_step={@session_state.current_step}
            raw_stream={Map.get(@session_state, :raw_stream, false)}
          />

          <.step_content
            session_state={@session_state}
            input={@input}
            myself={@myself}
          />
        </div>
      </div>
    </div>
    """
  end

  # Components

  attr :input, :map, required: true
  attr :target, :any, required: true, doc: "The LiveComponent to target for events"

  defp wizard_header(assigns) do
    ~H"""
    <div class="flex items-center justify-between mb-6">
      <div>
        <h2 class="text-xl font-semibold">Calibrate Input</h2>
        <p class="text-sm text-muted">{Input.location_label(@input)}</p>
      </div>
      <button
        phx-click="cancel"
        phx-target={@target}
        class="btn btn-ghost btn-sm btn-circle"
        aria-label="Close"
      >
        <.icon name="hero-x-mark" class="w-5 h-5" />
      </button>
    </div>
    """
  end

  defp loading_state(assigns) do
    ~H"""
    <div class="flex flex-col items-center justify-center py-12">
      <span class="loading loading-spinner loading-lg"></span>
      <p class="mt-4 text-muted">Starting calibration session...</p>
    </div>
    """
  end

  attr :current_step, :atom, required: true
  attr :raw_stream, :boolean, default: false

  defp step_indicator(assigns) do
    # :ready is a pre-step. With the raw stream the noise check comes first.
    steps = [:collecting_min, :sweeping, :collecting_max, :analyzing]
    steps = if assigns.raw_stream, do: [:measuring_noise | steps], else: steps

    current_index =
      case assigns.current_step do
        :ready -> -1
        :complete -> length(steps)
        step -> Enum.find_index(steps, &(&1 == step)) || 0
      end

    assigns =
      assigns
      |> assign(:steps, steps)
      |> assign(:current_index, current_index)

    ~H"""
    <div class="flex items-center justify-center gap-2 mb-8">
      <div :for={{step, index} <- Enum.with_index(@steps)} class="flex items-center">
        <div class={[
          "w-8 h-8 rounded-full flex items-center justify-center text-sm font-medium transition-colors",
          step_class(index, @current_index)
        ]}>
          <.icon :if={index < @current_index} name="hero-check" class="w-4 h-4" />
          <span :if={index >= @current_index}>{index + 1}</span>
        </div>
        <div
          :if={index < length(@steps) - 1}
          class={[
            "w-8 h-0.5 mx-1",
            if(index < @current_index, do: "bg-primary", else: "bg-base-300")
          ]}
        />
      </div>
    </div>
    """
  end

  defp step_class(index, current_index) when index < current_index do
    "bg-primary text-primary-content"
  end

  defp step_class(index, current_index) when index == current_index do
    "bg-primary text-primary-content outline-2 outline-offset-2 outline-primary"
  end

  defp step_class(_index, _current_index) do
    "bg-base-200 border border-base-300 text-muted"
  end

  attr :session_state, :map, required: true
  attr :input, :map, required: true
  attr :myself, :any, required: true

  defp step_content(assigns) do
    ~H"""
    <div class="space-y-6">
      <.ready_step :if={@session_state.current_step == :ready} state={@session_state} />
      <.noise_step
        :if={@session_state.current_step == :measuring_noise}
        state={@session_state}
      />
      <.collecting_min_step
        :if={@session_state.current_step == :collecting_min}
        state={@session_state}
      />
      <.sweeping_step :if={@session_state.current_step == :sweeping} state={@session_state} />
      <.collecting_max_step
        :if={@session_state.current_step == :collecting_max}
        state={@session_state}
      />
      <.analyzing_step :if={@session_state.current_step == :analyzing} />
      <.complete_step
        :if={@session_state.current_step == :complete}
        state={@session_state}
        myself={@myself}
      />

      <.live_reading
        :if={
          @session_state.current_step in [
            :ready,
            :measuring_noise,
            :collecting_min,
            :sweeping,
            :collecting_max
          ]
        }
        value={@session_state.current_value}
        input={@input}
        raw_stream={Map.get(@session_state, :raw_stream, false)}
      />

      <.action_buttons
        :if={@session_state.current_step not in [:analyzing, :complete]}
        session_state={@session_state}
        myself={@myself}
      />
    </div>
    """
  end

  attr :state, :map, required: true

  defp ready_step(assigns) do
    ~H"""
    <div class="text-center">
      <div class="w-16 h-16 mx-auto mb-4 rounded-full bg-base-300 flex items-center justify-center">
        <.icon name="hero-play" class="w-8 h-8 text-base-content" />
      </div>
      <h3 class="text-xl font-semibold mb-2">Ready to Calibrate</h3>
      <p :if={@state.circular} class="text-muted mb-4">
        First check the sensor: move the lever end to end. The angle below should change
        smoothly. If it stays still or jumps, check the magnet and the gap.
        Then move the lever to the end you want as <strong>0%</strong>
        and press <strong>Start</strong>.
      </p>
      <p :if={!@state.circular && !raw_stream?(@state)} class="text-muted mb-4">
        Move the input to the end you want as <strong>0%</strong>, then press <strong>Start</strong>
        to begin collecting samples.
      </p>
      <p :if={!@state.circular && raw_stream?(@state)} class="text-muted mb-4">
        Press <strong>Start</strong>. First the input's noise is measured, so keep your hand
        off the lever until you are asked to move it.
      </p>
      <p :if={!raw_stream?(@state)} id="calibration-firmware-hint" class="text-xs text-muted">
        Update the controller firmware to {Hardware.analog_filter_firmware_version()} or newer
        and calibration also measures this input's noise and chooses its filtering.
      </p>
    </div>
    """
  end

  attr :state, :map, required: true

  # Hands-off: the session moves on by itself once 2 s of samples are still.
  defp noise_step(assigns) do
    ~H"""
    <div id="calibration-noise-step" class="text-center">
      <div class="w-16 h-16 mx-auto mb-4 rounded-full bg-base-300 flex items-center justify-center">
        <.icon name="hero-hand-raised" class="w-8 h-8 text-base-content" />
      </div>
      <h3 class="text-xl font-semibold mb-2">Noise check</h3>
      <p class="text-muted mb-4">
        Take your hand off the lever. If it stays where you leave it, leave it near the middle.
      </p>
      <div
        :if={@state.noise_attempt > 1}
        id="calibration-noise-retry"
        class="alert alert-soft alert-warning mb-4"
        role="status"
      >
        <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
        <span>The lever moved, measuring again</span>
      </div>
      <div class="bg-base-100 rounded-lg p-4 space-y-2">
        <progress
          class="progress progress-primary w-full"
          value={@state.noise_sample_count}
          max={@state.noise_required}
          aria-label="Noise check progress"
        ></progress>
        <div class="text-sm text-muted flex items-center justify-center gap-2">
          <.icon name="hero-arrow-path-mini" class="w-4 h-4 motion-safe:animate-spin" />
          <span>Measuring…</span>
        </div>
      </div>
    </div>
    """
  end

  attr :state, :map, required: true

  defp collecting_min_step(assigns) do
    ~H"""
    <div class="text-center">
      <div class="w-16 h-16 mx-auto mb-4 rounded-full bg-base-300 flex items-center justify-center">
        <.icon name="hero-arrow-down-circle" class="w-8 h-8 text-base-content" />
      </div>
      <h3 class="text-xl font-semibold mb-2">Set Minimum Position</h3>
      <p class="text-muted mb-4">
        Hold the input at the end you want as <strong>0%</strong>.
      </p>

      <.held_reading
        :if={@state.circular && !raw_stream?(@state)}
        ready={@state.min_sample_count > 0}
      />
      <.sample_counter
        :if={!@state.circular || raw_stream?(@state)}
        count={@state.min_sample_count}
        unique={@state.min_unique_count}
        min_required={hold_required(@state)}
        min_unique={if(raw_stream?(@state), do: nil, else: 3)}
      />
    </div>
    """
  end

  attr :state, :map, required: true

  defp sweeping_step(assigns) do
    ~H"""
    <div class="text-center">
      <div class="w-16 h-16 mx-auto mb-4 rounded-full bg-base-300 flex items-center justify-center">
        <.icon name="hero-arrows-right-left" class="w-8 h-8 text-base-content" />
      </div>
      <h3 class="text-xl font-semibold mb-2">Sweep Through Range</h3>
      <p class="text-muted mb-4">
        Slowly move the input to the <strong>other end</strong>.
      </p>

      <div class="bg-base-100 rounded-lg p-4">
        <div class="text-2xl font-semibold font-mono">{@state.sweep_sample_count}</div>
        <div class="text-sm text-muted">samples collected</div>
      </div>
    </div>
    """
  end

  attr :state, :map, required: true

  defp collecting_max_step(assigns) do
    ~H"""
    <div class="text-center">
      <div class="w-16 h-16 mx-auto mb-4 rounded-full bg-base-300 flex items-center justify-center">
        <.icon name="hero-arrow-up-circle" class="w-8 h-8 text-base-content" />
      </div>
      <h3 class="text-xl font-semibold mb-2">Set Maximum Position</h3>
      <p class="text-muted mb-4">
        Hold the input at the other end, the one you want as <strong>100%</strong>.
      </p>

      <.held_reading
        :if={@state.circular && !raw_stream?(@state)}
        ready={@state.max_sample_count > 0}
      />
      <.sample_counter
        :if={!@state.circular || raw_stream?(@state)}
        count={@state.max_sample_count}
        unique={@state.max_unique_count}
        min_required={hold_required(@state)}
        min_unique={if(raw_stream?(@state), do: nil, else: 3)}
      />
    </div>
    """
  end

  defp analyzing_step(assigns) do
    ~H"""
    <div class="text-center py-8">
      <span class="loading loading-spinner loading-lg"></span>
      <p class="mt-4 text-muted">Analyzing calibration data...</p>
    </div>
    """
  end

  attr :state, :map, required: true
  attr :myself, :any, required: true

  defp complete_step(assigns) do
    assigns = assign(assigns, :filtering, filtering_result(assigns.state.result))

    ~H"""
    <div class="text-center">
      <div :if={match?({:ok, _}, @state.result)} class="space-y-4">
        <div class="w-16 h-16 mx-auto rounded-full bg-success/10 flex items-center justify-center">
          <.icon name="hero-check-circle" class="w-8 h-8 text-success" />
        </div>
        <h3 class="text-xl font-semibold">Calibration saved</h3>
        <p class="text-muted">
          The input is calibrated and ready to use.
        </p>
        <div :if={@filtering} id="calibration-filtering-result" class="space-y-3">
          <p>
            <span class="text-muted">Filtering:</span>
            <span class="font-medium tabular-nums">
              {@filtering.label} · noise ±{@filtering.noise}
            </span>
          </p>
          <div
            :if={@filtering.noisy or @filtering.saturated}
            class="alert alert-soft alert-warning text-left"
            role="status"
          >
            <.icon name="hero-exclamation-triangle" class="w-5 h-5 shrink-0" />
            <div>
              <p :if={@filtering.noisy}>
                This input is noisy. Check its wiring: a loose ground, a long unshielded cable
                or a potentiometer above 10 kΩ.
              </p>
              <p :if={@filtering.saturated}>
                Even the heaviest filtering cannot hide all of this noise, so the value may
                still flicker at rest.
              </p>
            </div>
          </div>
        </div>
        <div class="flex justify-end pt-4 border-t border-base-300">
          <button phx-click="cancel" phx-target={@myself} class="btn btn-primary">
            Done
          </button>
        </div>
      </div>

      <div :if={match?({:error, _}, @state.result)} class="space-y-4">
        <div class="w-16 h-16 mx-auto rounded-full bg-error/10 flex items-center justify-center">
          <.icon name="hero-exclamation-circle" class="w-8 h-8 text-error" />
        </div>
        <h3 class="text-xl font-semibold">Calibration Failed</h3>
        <p class="text-muted">
          {error_message(@state.result)}
        </p>
      </div>
    </div>
    """
  end

  attr :ready, :boolean, required: true

  # An angle sensor at rest may send one reading in 2 s: one fresh reading is enough.
  defp held_reading(assigns) do
    ~H"""
    <div class="bg-base-100 rounded-lg p-4 flex items-center justify-center gap-2">
      <span :if={!@ready} class="loading loading-spinner loading-sm"></span>
      <span :if={!@ready} class="text-sm text-muted">Reading sensor…</span>
      <.icon :if={@ready} name="hero-check" class="w-4 h-4 text-success" />
      <span :if={@ready} class="text-sm">Position read</span>
    </div>
    """
  end

  attr :value, :integer, default: nil
  attr :input, :map, required: true
  attr :raw_stream, :boolean, default: false

  # The live raw reading, and for an angle sensor its angle, so the user sees the
  # sensor respond before and while calibrating.
  defp live_reading(assigns) do
    assigns = assign(assigns, :spec, Input.angle_sensor(assigns.input))

    ~H"""
    <div class="text-center text-sm" aria-live="polite">
      <%!-- A potentiometer only sends when it moves, so only a sensor (or the raw
           stream, which sends all the time) waits visibly. --%>
      <span :if={is_nil(@value) && (@spec || @raw_stream)} class="text-muted">
        Waiting for the sensor…
      </span>
      <span :if={@value} class="font-mono tabular-nums">
        <span class="text-muted">Raw</span>
        {@value}
        <span :if={@spec}>· {AngleSensor.format_degrees(@spec, @value)}</span>
      </span>
    </div>
    """
  end

  attr :count, :integer, required: true
  attr :unique, :integer, required: true
  attr :min_required, :integer, required: true
  attr :min_unique, :integer, default: nil, doc: "nil when distinct values are not needed"

  defp sample_counter(assigns) do
    count_ok = assigns.count >= assigns.min_required
    unique_ok = is_nil(assigns.min_unique) or assigns.unique >= assigns.min_unique

    assigns =
      assigns
      |> assign(:count_ok, count_ok)
      |> assign(:unique_ok, unique_ok)

    ~H"""
    <div class="bg-base-100 rounded-lg p-4 space-y-2">
      <div class="flex items-center justify-between">
        <span class="text-sm text-muted">Samples</span>
        <span class={[
          "font-mono font-bold",
          if(@count_ok, do: "text-success", else: "text-base-content")
        ]}>
          {@count} / {@min_required}
          <.icon :if={@count_ok} name="hero-check" class="w-4 h-4 inline ml-1" />
        </span>
      </div>
      <div :if={@min_unique} class="flex items-center justify-between">
        <span class="text-sm text-muted">Unique values</span>
        <span class={[
          "font-mono font-bold",
          if(@unique_ok, do: "text-success", else: "text-base-content")
        ]}>
          {@unique} / {@min_unique}
          <.icon :if={@unique_ok} name="hero-check" class="w-4 h-4 inline ml-1" />
        </span>
      </div>
    </div>
    """
  end

  attr :session_state, :map, required: true
  attr :myself, :any, required: true

  # The noise check moves on by itself: it only offers Cancel.
  defp action_buttons(%{session_state: %{current_step: :measuring_noise}} = assigns) do
    ~H"""
    <div class="flex justify-between gap-4 pt-4 border-t border-base-300">
      <button phx-click="cancel" phx-target={@myself} class="btn btn-ghost">
        Cancel
      </button>
    </div>
    """
  end

  defp action_buttons(assigns) do
    ~H"""
    <div class="flex justify-between gap-4 pt-4 border-t border-base-300">
      <button
        phx-click="cancel"
        phx-target={@myself}
        class="btn btn-ghost"
      >
        Cancel
      </button>
      <button
        phx-click="advance_step"
        phx-target={@myself}
        disabled={!@session_state.can_advance}
        class="btn btn-primary"
      >
        {advance_button_text(@session_state.current_step)}
        <.icon name="hero-arrow-right" class="w-4 h-4" />
      </button>
    </div>
    """
  end

  defp advance_button_text(:ready), do: "Start"
  defp advance_button_text(:collecting_min), do: "Next: Sweep"
  defp advance_button_text(:sweeping), do: "Next: Set Max"
  defp advance_button_text(:collecting_max), do: "Finish"
  defp advance_button_text(_), do: "Continue"

  defp raw_stream?(state), do: Map.get(state, :raw_stream, false)

  defp hold_required(state), do: Map.get(state, :hold_required, 10)

  # What the result step says about the filtering a noise check chose, or nil.
  defp filtering_result({:ok, %Calibration{filter_level: level} = calibration})
       when is_integer(level) do
    %{
      label: AnalogFilter.label(level),
      noise: AnalogFilter.noise_amplitude(calibration.noise_peak_to_peak || 0),
      noisy: level >= 8,
      saturated: calibration.filter_saturated
    }
  end

  defp filtering_result(_result), do: nil

  @doc "Human-readable text for a failed calibration result."
  @spec error_message({:error, term()}) :: String.t()
  def error_message({:error, :range_too_small}),
    do: "The lever moved less than 5°. Check that the magnet turns with the shaft."

  def error_message({:error, :range_too_large}),
    do: "The sensor turned almost a full circle, so the two ends can't be told apart."

  def error_message({:error, reason}) when is_atom(reason) do
    summary =
      reason
      |> Atom.to_string()
      |> String.replace("_", " ")
      |> String.capitalize()

    summary <> ". Cancel and start the calibration again."
  end

  def error_message({:error, _reason}),
    do: "Calibration failed. Cancel and start the calibration again."
end
