defmodule TreninoWeb.InputFaultView do
  @moduledoc """
  Inputs disabled for the session by a wiring fault, ready to show: which input on
  which controller, what is wrong in plain words, and what to check.

  The faults come from `Trenino.Hardware.ConfigurationManager` (see
  `Trenino.Hardware.InputFaults`); this module adds the names from the database.
  """

  alias Trenino.Hardware
  alias Trenino.Hardware.Input
  alias Trenino.Hardware.InputFaults.Fault

  defmodule Item do
    @moduledoc "One disabled input."

    @type t :: %__MODULE__{
            port: String.t(),
            pin: integer(),
            reason: Fault.reason(),
            recovered: boolean(),
            config_id: integer() | nil,
            device_name: String.t() | nil,
            input_id: integer() | nil,
            name: String.t(),
            place: String.t()
          }

    @enforce_keys [:port, :pin, :reason, :name, :place]
    defstruct [
      :port,
      :pin,
      :reason,
      :config_id,
      :device_name,
      :input_id,
      :name,
      :place,
      recovered: false
    ]
  end

  @doc """
  The disabled inputs of the connected `devices` (`Trenino.Serial.Connection`'s
  device list), from faults by port and pin. Ordered by controller, then pin.
  """
  @spec items(%{String.t() => %{integer() => Fault.t()}}, [map()]) :: [Item.t()]
  def items(faults_by_port, devices) when faults_by_port == %{} or devices == [], do: []

  def items(faults_by_port, devices) do
    config_ids = Map.new(devices, &{&1.port, Map.get(&1, :device_config_id)})

    faults_by_port
    |> Enum.sort_by(fn {port, _} -> port end)
    |> Enum.flat_map(fn {port, faults} ->
      port_items(port, Map.get(config_ids, port), faults)
    end)
  end

  defp port_items(port, config_id, faults) do
    {device_name, inputs} = device_inputs(config_id)

    faults
    |> Enum.sort_by(fn {pin, _} -> pin end)
    |> Enum.map(fn {pin, %Fault{} = fault} ->
      input = Enum.find(inputs, &(&1.pin == pin))

      %Item{
        port: port,
        pin: pin,
        reason: fault.reason,
        recovered: fault.recovered,
        config_id: config_id,
        device_name: device_name,
        input_id: input && input.id,
        name: input_name(input, pin),
        place: input_place(input, pin)
      }
    end)
  end

  defp device_inputs(nil), do: {nil, []}

  defp device_inputs(config_id) do
    case Hardware.get_device_by_config_id(config_id) do
      {:ok, device} -> {device.name, device.inputs}
      {:error, _} -> {nil, []}
    end
  end

  defp input_name(%Input{name: name}, _pin) when is_binary(name) and name != "", do: name
  defp input_name(%Input{} = input, _pin), do: "Input #{input_place(input, input.pin)}"
  defp input_name(nil, pin), do: "Input on pin #{pin}"

  defp input_place(%Input{} = input, pin) do
    if Input.angle_sensor?(input), do: Input.location_label(input), else: "on pin #{pin}"
  end

  defp input_place(nil, pin), do: "on pin #{pin}"

  @doc "The items of one port, by pin."
  @spec for_port([Item.t()], String.t() | nil) :: %{integer() => Item.t()}
  def for_port(_items, nil), do: %{}

  def for_port(items, port) do
    for %Item{port: ^port} = item <- items, into: %{}, do: {item.pin, item}
  end

  @doc "What is wrong, in one sentence."
  @spec cause(Item.t()) :: String.t()
  def cause(%Item{reason: :open}), do: "Nothing is connected to its signal pin."

  def cause(%Item{reason: :stuck_high}),
    do: "It reads the very top of the range, past the end it was calibrated to."

  def cause(%Item{reason: :stuck_low}),
    do: "It reads 0, past the end it was calibrated to."

  def cause(%Item{reason: :no_response}), do: "The sensor stopped answering."
  def cause(%Item{}), do: "The controller reported a fault on this input."

  @doc "What to check, in one or two sentences."
  @spec check(Item.t()) :: String.t()
  def check(%Item{reason: :open} = item),
    do:
      "Check the potentiometer's middle (wiper) wire and its connector #{item.place}; it is probably loose or broken."

  def check(%Item{reason: :stuck_high}),
    do:
      "Its ground (GND) wire is probably loose. Check the GND wire between the potentiometer and the board."

  def check(%Item{reason: :stuck_low}),
    do:
      "Its 5V wire is probably loose, or the signal wire touches ground. Check the 5V and signal wires of the potentiometer."

  def check(%Item{reason: :no_response}),
    do: "Check its 4-wire cable (5V, GND, SDA, SCL) at both ends."

  def check(%Item{}), do: "Check its wiring."

  @doc "Where the input stands: ignored, or ready to be used again."
  @spec status(Item.t()) :: String.t()
  def status(%Item{recovered: true}),
    do: "The signal looks right again. Re-enable the input to use it."

  def status(%Item{reason: reason}) when reason in [:stuck_high, :stuck_low],
    do:
      "Its values are ignored for now. If the wiring is fine and the lever really reaches this far, recalibrate it, or re-enable it to use it as it is."

  def status(%Item{reason: :open}),
    do:
      "Its values are ignored until you reconnect the controller. Once the signal looks right again you can re-enable it here. A lever left at its top end only reads as fixed once you move it away from that end."

  def status(%Item{}),
    do:
      "Its values are ignored until you reconnect the controller. Once the signal looks right again you can re-enable it here."

  @doc "The user can re-enable it now: it looks right again, or the fault was read from its values."
  @spec reenablable?(Item.t()) :: boolean()
  def reenablable?(%Item{recovered: true}), do: true
  def reenablable?(%Item{reason: reason}), do: reason in [:stuck_high, :stuck_low]

  @doc "The label of its badge."
  @spec badge(Item.t()) :: String.t()
  def badge(%Item{recovered: true}), do: "Ready to re-enable"
  def badge(%Item{}), do: "Disabled"
end
