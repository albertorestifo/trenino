defmodule Trenino.Migrations.ReplaceSensitivityWithAnalogFilterTest do
  # Runs migrations on its own SQLite file, outside the sandbox: no serial paths here.
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL
  alias Trenino.Repo
  alias Trenino.Test.MigrationModuleIsolation

  @previous_version 20_261_124_220_000
  @migration_version 20_261_203_120_000

  setup do
    database =
      Path.join(
        System.tmp_dir!(),
        "trenino-filter-migration-#{System.unique_integer([:positive])}.db"
      )

    {:ok, repo} =
      Repo.start_link(
        name: nil,
        database: database,
        pool: DBConnection.ConnectionPool,
        pool_size: 1
      )

    previous_repo = Repo.get_dynamic_repo()
    migrations = Application.app_dir(:trenino, "priv/repo/migrations")

    without_module_conflict_warnings(fn ->
      Ecto.Migrator.run(Repo, migrations, :up,
        to: @previous_version,
        dynamic_repo: repo,
        log: false
      )
    end)

    MigrationModuleIsolation.purge_loaded()

    on_exit(fn ->
      Repo.put_dynamic_repo(previous_repo)

      if Process.alive?(repo) do
        try do
          GenServer.stop(repo)
        catch
          :exit, _reason -> :ok
        end
      end

      File.rm(database)
      File.rm(database <> "-shm")
      File.rm(database <> "-wal")
    end)

    %{migrations: migrations, repo: repo}
  end

  test "drops sensitivity, keeps inputs and calibrations, leaves the filter unmeasured", ctx do
    SQL.query!(
      ctx.repo,
      "INSERT INTO devices (name, config_id, inserted_at, updated_at) VALUES ('Desk', 42, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)",
      []
    )

    [[device_id]] = SQL.query!(ctx.repo, "SELECT id FROM devices", []).rows

    SQL.query!(
      ctx.repo,
      "INSERT INTO device_inputs (device_id, pin, input_type, sensitivity, inserted_at, updated_at) VALUES (?, 3, 'analog', 8, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)",
      [device_id]
    )

    [[input_id]] = SQL.query!(ctx.repo, "SELECT id FROM device_inputs", []).rows

    SQL.query!(
      ctx.repo,
      "INSERT INTO device_input_calibrations (input_id, min_value, max_value, max_hardware_value, has_rollover, is_inverted, inserted_at, updated_at) VALUES (?, 10, 1000, 1023, 0, 0, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)",
      [input_id]
    )

    without_module_conflict_warnings(fn ->
      Ecto.Migrator.run(Repo, ctx.migrations, :up,
        to: @migration_version,
        dynamic_repo: ctx.repo,
        log: false
      )
    end)

    input_columns = columns(ctx.repo, "device_inputs")
    refute "sensitivity" in input_columns
    assert "filter_hysteresis" in input_columns
    assert "filter_smoothing" in input_columns

    assert [[3, nil, nil]] ==
             SQL.query!(
               ctx.repo,
               "SELECT pin, filter_hysteresis, filter_smoothing FROM device_inputs",
               []
             ).rows

    assert [[10, 1000, nil, nil, nil, 0]] ==
             SQL.query!(
               ctx.repo,
               "SELECT min_value, max_value, noise_sigma, noise_peak_to_peak, filter_level, filter_saturated FROM device_input_calibrations",
               []
             ).rows

    without_module_conflict_warnings(fn ->
      Ecto.Migrator.run(Repo, ctx.migrations, :down,
        step: 1,
        dynamic_repo: ctx.repo,
        log: false
      )
    end)

    assert [[5]] == SQL.query!(ctx.repo, "SELECT sensitivity FROM device_inputs", []).rows
    refute "filter_level" in columns(ctx.repo, "device_input_calibrations")
  end

  defp columns(repo, table) do
    repo
    |> SQL.query!("PRAGMA table_info(#{table})", [])
    |> Map.fetch!(:rows)
    |> Enum.map(&Enum.at(&1, 1))
  end

  defp without_module_conflict_warnings(fun) do
    compiler_options = Code.compiler_options()

    try do
      Code.compiler_options(ignore_module_conflict: true)
      fun.()
    after
      Code.compiler_options(compiler_options)
    end
  end
end
