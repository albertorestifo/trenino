defmodule Trenino.Repo.Migrations.ReplaceSensitivityWithAnalogFilter do
  @moduledoc """
  The per-input `sensitivity` (1-10) had no practical effect in the firmware and is
  replaced by an analog filter (firmware 3.5.0) whose strength calibration measures.

  `filter_hysteresis` / `filter_smoothing` stay `nil` until an input is calibrated with
  firmware 3.5.0 or newer; `nil` means the defaults (hysteresis 3, smoothing 5). The
  calibration keeps the measured noise and the chosen filter level. Existing
  calibrations stay valid.

  `down` cannot restore the old values: it resets the sensitivity of every analog input
  to 5 and drops the measured filter values.
  """
  use Ecto.Migration

  def up do
    alter table(:device_inputs) do
      remove :sensitivity
      add :filter_hysteresis, :integer
      add :filter_smoothing, :integer
    end

    alter table(:device_input_calibrations) do
      add :noise_sigma, :float
      add :noise_peak_to_peak, :integer
      add :filter_level, :integer
      add :filter_saturated, :boolean, null: false, default: false
    end
  end

  def down do
    alter table(:device_input_calibrations) do
      remove :noise_sigma
      remove :noise_peak_to_peak
      remove :filter_level
      remove :filter_saturated
    end

    alter table(:device_inputs) do
      remove :filter_hysteresis
      remove :filter_smoothing
      add :sensitivity, :integer
    end

    execute("UPDATE device_inputs SET sensitivity = 5 WHERE input_type = 'analog'")
  end
end
