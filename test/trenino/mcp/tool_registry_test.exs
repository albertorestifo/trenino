defmodule Trenino.MCP.ToolRegistryTest do
  use Trenino.DataCase, async: true

  alias Trenino.MCP.ToolRegistry
  alias Trenino.MCP.Tools.TrainTools

  describe "list_tools/0" do
    test "returns all tools" do
      tools = ToolRegistry.list_tools()
      assert length(tools) == 62
    end

    test "all tools have required fields" do
      for tool <- ToolRegistry.list_tools() do
        assert Map.has_key?(tool, :name)
        assert Map.has_key?(tool, :description)
        assert Map.has_key?(tool, :input_schema)
        assert is_binary(tool.name)
        assert is_binary(tool.description)
        assert is_map(tool.input_schema)
      end
    end

    test "tool names are unique" do
      names = ToolRegistry.list_tools() |> Enum.map(& &1.name)
      assert length(names) == length(Enum.uniq(names))
    end
  end

  describe "call_tool/2" do
    test "dispatches to the correct tool module" do
      assert {:ok, %{trains: []}} = ToolRegistry.call_tool("list_trains", %{})
    end

    test "returns error for unknown tool" do
      assert {:error, "Unknown tool: fake_tool"} = ToolRegistry.call_tool("fake_tool", %{})
    end

    test "returns error when a required argument is missing" do
      assert {:error, "Missing required argument(s) for get_train: train_id"} =
               ToolRegistry.call_tool("get_train", %{})
    end

    test "lists every missing required argument" do
      assert {:error, "Missing required argument(s) for create_element: train_id, name, type"} =
               ToolRegistry.call_tool("create_element", %{})
    end

    test "accepts calls that leave out arguments the tool treats as optional" do
      {:ok, train} =
        Trenino.Train.create_train(%{name: "Registry Train", identifiers: [%{identifier: "reg"}]})

      # create_sequence without commands creates an empty sequence.
      assert {:ok, %{sequence: %{name: "Startup"}}} =
               ToolRegistry.call_tool("create_sequence", %{
                 "train_id" => train.id,
                 "name" => "Startup"
               })

      # mode defaults to simple and format_string to "{value}" in their schemas.
      refute "mode" in required_for("create_button_binding")
      refute "format_string" in required_for("create_display_binding")
    end

    test "returns error when arguments are not a map" do
      assert {:error, "Invalid arguments for get_train: expected an object"} =
               ToolRegistry.call_tool("get_train", [1])

      assert {:error, "Invalid arguments for get_train: expected an object"} =
               ToolRegistry.call_tool("get_train", "1")
    end

    test "treats nil arguments as an empty object" do
      assert {:ok, %{trains: []}} = ToolRegistry.call_tool("list_trains", nil)

      assert {:error, "Missing required argument(s) for get_train: train_id"} =
               ToolRegistry.call_tool("get_train", nil)
    end

    test "returns error when the tool's execute/2 clause does not match" do
      stub(TrainTools, :execute, fn _name, _args ->
        raise FunctionClauseError, module: TrainTools, function: :execute, arity: 2
      end)

      assert {:error, "Invalid arguments for get_train"} =
               ToolRegistry.call_tool("get_train", %{"train_id" => 1})
    end

    test "re-raises a FunctionClauseError from deeper inside the tool" do
      stub(TrainTools, :execute, fn _name, _args ->
        raise FunctionClauseError, module: Trenino.Train, function: :get_train, arity: 2
      end)

      assert_raise FunctionClauseError, fn ->
        ToolRegistry.call_tool("get_train", %{"train_id" => 1})
      end
    end
  end

  defp required_for(name) do
    ToolRegistry.list_tools()
    |> Enum.find(&(&1.name == name))
    |> get_in([:input_schema, :required])
    |> Enum.map(&to_string/1)
  end
end
