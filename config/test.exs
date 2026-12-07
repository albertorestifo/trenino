import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :trenino, Trenino.Repo,
  database: Path.expand("../trenino_test.db", __DIR__),
  pool_size: 10,
  pool: Ecto.Adapters.SQL.Sandbox,
  # Prevent "Database busy" errors with async tests
  # SQLite has limited write concurrency; increase timeout to handle heavy load
  busy_timeout: 30_000,
  # Enable WAL mode for better concurrent access (reduces lock contention)
  journal_mode: :wal,
  cache_size: -64000,
  temp_store: :memory,
  # Use normal sync for speed in tests (durability not critical)
  synchronous: :normal

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :trenino, TreninoWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "NvZHOhdHQPBJ0Es1QVYQfVjXzJ9sSiQLWARJBAYZBR4yh+YZ3u0/M0d6grAy8QMQ",
  server: false

# Print only warnings and errors during test. ExUnit.start(capture_log: true)
# captures per-test-process logs and shows them on failure; tests that
# intentionally trigger noisy background-GenServer logs (e.g. DeviceRegistry
# fallbacks) wrap their calls in ExUnit.CaptureLog.capture_log/1 explicitly.
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true,
  test_warnings: [missing_form_id: :raise]

# Disable Simulator.Connection GenServer in tests to avoid database conflicts
# with Ecto.Adapters.SQL.Sandbox. Tests that need this GenServer can start it
# manually with proper sandbox access.
config :trenino, :start_simulator_connection, false

# Disable Simulator.Watcher in tests; tests that need it start it themselves.
config :trenino, :start_simulator_watcher, false

# Disable LeverController GenServer in tests to avoid pubsub conflicts.
config :trenino, :start_lever_controller, false

# Disable ButtonController GenServer in tests to avoid pubsub conflicts.
config :trenino, :start_button_controller, false

# Disable SelectorController in tests (tests start it explicitly)
config :trenino, :start_selector_controller, false

# Disable OutputController GenServer in tests to avoid pubsub conflicts.
config :trenino, :start_output_controller, false

# Disable DisplayController GenServer in tests to avoid pubsub conflicts.
config :trenino, :start_display_controller, false
config :trenino, :start_gauge_controller, false

# Disable ScriptRunner GenServer in tests to avoid pubsub conflicts.
config :trenino, :start_script_runner, false

# Disable UpdateChecker GenServer in tests to avoid state pollution across tests.
# The GenServer performs automatic periodic checks and retains state, making it
# difficult to test in isolation. Tests can start it manually if needed.
config :trenino, :start_update_checker, false

# Disable AppVersion.UpdateChecker GenServer in tests for the same reasons.
config :trenino, :start_app_version_checker, false

# Use fast grace period expiry for detection tests (200ms instead of 30s)
config :trenino, :detection_grace_period_ms, 200

# Skip initial connection delay in tests (1s in production)
config :trenino, :connection_initial_delay_ms, 0

# No settling delays when lever sweeps run against stubbed simulators
config :trenino, :lever_analyzer, settling_time_ms: 0, push_delay_ms: 0

# Shorter call timeout in tests so port-timeout tests don't wait the full
# production 5s. Production default stays 5000ms via Application.get_env.
config :trenino, :serial_connection_call_timeout_ms, 500

# Skip the post-open settle delay in discovery tests (production waits 3s
# for boards that reset into their bootloader when the port opens).
config :trenino, :serial_discovery_settle_ms, 0

# Lever write retries. The budget (three retries) matches production; the
# delays are shorter. LeverControllerTest sizes its refute windows from these.
config :trenino, :lever_retry_delays_ms, [100, 100, 100]

# Bootloader polling after a 1200bps touch, a fifth of production. The reset
# grace stays many poll intervals long, so tests that count enumerations still
# see the original port drop and come back before it runs out.
config :trenino, :bootloader_timing,
  initial_wait_ms: 20,
  poll_interval_ms: 20,
  reset_grace_ms: 400,
  port_settle_ms: 100

# Beta features are on in tests; tests for the gated-off state switch to
# :setting (see Trenino.Beta)
config :trenino, :beta_features, :all

# Live values reach the pages on a timer; tests flush by hand instead of racing it.
config :trenino, :input_value_display_interval_ms, 60_000
