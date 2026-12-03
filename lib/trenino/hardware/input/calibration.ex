defmodule Trenino.Hardware.Input.Calibration do
  @moduledoc """
  Calibration of an analog input: the raw values at the two ends of its travel.

  `circular` is set for magnetic angle sensors, which report a full turn: their raw
  values are positions on a circle, so the travel may cross the sensor's 0/max point
  anywhere and readings past either end clamp to the nearer end round the circle.
  ADC inputs are not circular and keep `has_rollover` for the 1023/0 wrap.

  With firmware 3.5.0 calibration also measures the input's noise at rest:
  `noise_sigma` (robust sigma in counts, 2 places), `noise_peak_to_peak`, the chosen
  `filter_level` (1..10, see `Trenino.Hardware.AnalogFilter`) and `filter_saturated`
  (even level 10 was not silent). They are `nil` (and `false`) for calibrations made
  with older firmware.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Trenino.Hardware.Input

  @type t :: %__MODULE__{
          id: integer() | nil,
          max_hardware_value: integer() | nil,
          min_value: integer() | nil,
          max_value: integer() | nil,
          has_rollover: boolean(),
          is_inverted: boolean(),
          circular: boolean(),
          noise_sigma: float() | nil,
          noise_peak_to_peak: non_neg_integer() | nil,
          filter_level: 1..10 | nil,
          filter_saturated: boolean(),
          input_id: integer() | nil,
          input: Input.t() | Ecto.Association.NotLoaded.t(),
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "device_input_calibrations" do
    field :max_hardware_value, :integer
    field :min_value, :integer
    field :max_value, :integer
    field :has_rollover, :boolean, default: false
    field :is_inverted, :boolean, default: false
    field :circular, :boolean, default: false
    field :noise_sigma, :float
    field :noise_peak_to_peak, :integer
    field :filter_level, :integer
    field :filter_saturated, :boolean, default: false

    belongs_to :input, Input

    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(calibration, attrs) do
    calibration
    |> cast(attrs, [
      :max_hardware_value,
      :min_value,
      :max_value,
      :has_rollover,
      :is_inverted,
      :circular,
      :noise_sigma,
      :noise_peak_to_peak,
      :filter_level,
      :filter_saturated,
      :input_id
    ])
    |> validate_required([
      :max_hardware_value,
      :min_value,
      :max_value,
      :has_rollover,
      :is_inverted,
      :input_id
    ])
    |> validate_number(:filter_level, greater_than_or_equal_to: 1, less_than_or_equal_to: 10)
    |> validate_number(:noise_peak_to_peak, greater_than_or_equal_to: 0)
    |> update_change(:noise_sigma, &Float.round(&1 / 1, 2))
  end
end
