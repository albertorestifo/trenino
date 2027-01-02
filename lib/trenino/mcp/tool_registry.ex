defmodule Trenino.MCP.ToolRegistry do
  @moduledoc """
  Collects all MCP tool definitions and dispatches tool calls.

  Each tool module exports a `tools/0` function returning a list of tool
  definitions, and an `execute/2` function that handles a specific tool call.
  """

  alias Trenino.Beta

  alias Trenino.MCP.Tools.{
    ButtonBindingTools,
    DetectionTools,
    DeviceTools,
    DialCalibrationTools,
    DisplayBindingTools,
    ElementTools,
    GaugeBindingTools,
    GaugeRuntimeTools,
    GaugeTools,
    LeverTools,
    OutputBindingTools,
    ScriptTools,
    SelectorTools,
    SequenceTools,
    SimulatorTools,
    TrainTools
  }

  @tool_modules [
    SimulatorTools,
    TrainTools,
    ElementTools,
    LeverTools,
    DeviceTools,
    OutputBindingTools,
    ButtonBindingTools,
    SelectorTools,
    SequenceTools,
    ScriptTools,
    DetectionTools,
    DisplayBindingTools,
    GaugeTools,
    GaugeBindingTools,
    GaugeRuntimeTools,
    DialCalibrationTools
  ]

  # Tool modules hidden unless their beta feature is enabled (see Trenino.Beta)
  @beta_tool_modules %{
    GaugeTools => :gauges,
    GaugeBindingTools => :gauges,
    GaugeRuntimeTools => :gauges,
    DialCalibrationTools => :gauges,
    SelectorTools => :selectors
  }

  @type tool_def :: %{
          name: String.t(),
          description: String.t(),
          input_schema: map()
        }

  @spec list_tools() :: [tool_def()]
  def list_tools do
    Enum.flat_map(tool_modules(), & &1.tools())
  end

  @doc """
  Calls the tool `name` with `arguments`.

  Omitted (`nil`) arguments are treated as an empty object. Non-map arguments and
  arguments missing a key listed in the tool's `input_schema` `required` list are
  rejected with an error instead of reaching the tool module.
  """
  @spec call_tool(String.t(), map() | nil) :: {:ok, term()} | {:error, String.t()}
  def call_tool(name, nil), do: call_tool(name, %{})

  def call_tool(name, arguments) do
    with {:ok, module, tool} <- find_tool(name),
         :ok <- validate_arguments(tool, arguments) do
      execute(module, name, arguments)
    end
  end

  defp execute(module, name, arguments) do
    module.execute(name, arguments)
  rescue
    e in FunctionClauseError ->
      if e.module == module and e.function == :execute and e.arity == 2 do
        {:error, "Invalid arguments for #{name}"}
      else
        reraise e, __STACKTRACE__
      end
  end

  defp validate_arguments(%{name: name}, arguments) when not is_map(arguments) do
    {:error, "Invalid arguments for #{name}: expected an object"}
  end

  defp validate_arguments(%{name: name, input_schema: schema}, arguments) do
    missing =
      schema
      |> required_keys()
      |> Enum.map(&to_string/1)
      |> Enum.reject(&Map.has_key?(arguments, &1))

    case missing do
      [] -> :ok
      _ -> {:error, "Missing required argument(s) for #{name}: #{Enum.join(missing, ", ")}"}
    end
  end

  defp required_keys(%{required: required}) when is_list(required), do: required
  defp required_keys(%{"required" => required}) when is_list(required), do: required
  defp required_keys(_schema), do: []

  defp tool_modules do
    Enum.filter(@tool_modules, fn module ->
      case Map.fetch(@beta_tool_modules, module) do
        {:ok, feature} -> Beta.enabled?(feature)
        :error -> true
      end
    end)
  end

  defp find_tool(name) do
    Enum.find_value(tool_modules(), {:error, "Unknown tool: #{name}"}, fn module ->
      case Enum.find(module.tools(), &(&1.name == name)) do
        nil -> nil
        tool -> {:ok, module, tool}
      end
    end)
  end
end
