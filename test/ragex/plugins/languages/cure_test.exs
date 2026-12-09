defmodule Ragex.Plugins.Languages.CureTest do
  use ExUnit.Case, async: true

  alias Ragex.MCP.Handlers.Tools, as: MCPTools
  alias Ragex.Plugin.Registry, as: PluginRegistry
  alias Ragex.Plugins.Languages.Cure, as: CurePlugin

  @expected_tools ~w(
    compile_cure
    parse_cure
    type_check_cure
    validate_syntax
    get_syntax_help
    get_stdlib_docs
    get_proof_state
    try_tactic
    cure_doctor
  )

  describe "plugin contract" do
    test "declares :cure as its only language" do
      assert CurePlugin.languages() == [:cure]
      assert CurePlugin.info().language == :cure
    end

    test "info/0 metadata is complete" do
      info = CurePlugin.info()

      assert info.id == :cure_language
      assert info.category == :analyzer
      assert is_binary(info.version)
      assert is_binary(info.description)
      assert :proof_assistant in info.capabilities
      assert :type_checking in info.capabilities
    end

    test "tools/0 advertises all 8 Cure MCP tools plus cure_doctor" do
      tools = CurePlugin.tools()
      names = Enum.map(tools, & &1.name)

      assert names == @expected_tools

      for tool <- tools do
        assert tool.destruction_level == :none
        assert is_binary(tool.description)
        assert is_map(tool.inputSchema)
      end
    end

    test "every advertised tool has a dispatch clause" do
      for %{name: name} <- CurePlugin.tools() do
        case CurePlugin.execute(name, %{}) do
          {:error, msg} -> refute msg =~ "Unknown tool", "#{name} has no dispatch clause"
          {:ok, _} -> :ok
        end
      end
    end
  end

  describe "language scoping and default registration" do
    test "language_tools/1 returns tools only for :cure" do
      assert Enum.map(CurePlugin.language_tools(:cure), & &1.name) == @expected_tools
      assert CurePlugin.language_tools(:elixir) == []
      assert CurePlugin.language_tools(:python) == []
    end

    test "registered by default in Plugin.Registry and advertised in MCP tools/list" do
      plugins = PluginRegistry.list_plugins()
      assert Enum.any?(plugins, &(&1.id == :cure_language and &1.enabled == true))

      %{tools: mcp_tools} = MCPTools.list_tools()
      mcp_names = MapSet.new(mcp_tools, & &1.name)

      for name <- @expected_tools do
        assert MapSet.member?(mcp_names, name),
               "Expected Cure tool #{name} to be advertised by default in MCP tools/list"
      end
    end

    test "built-in MCP tools allow \"cure\" in their language enums" do
      %{tools: mcp_tools} = MCPTools.list_tools()
      by_name = Map.new(mcp_tools, &{&1.name, &1})

      for tool_name <- [
            "analyze_file",
            "cross_language_alternatives",
            "edit_file",
            "validate_edit",
            "validate_with_ai"
          ] do
        enum = get_in(by_name[tool_name], [:inputSchema, :properties, :language, :enum])
        assert "cure" in enum, "Expected \"cure\" in #{tool_name} language enum"
      end

      assert "cure" in get_in(by_name["metaast_search"], [
               :inputSchema,
               :properties,
               :source_language,
               :enum
             ])

      assert "cure" in get_in(by_name["find_metaast_pattern"], [
               :inputSchema,
               :properties,
               :languages,
               :items,
               :enum
             ])
    end
  end

  describe "argument validation" do
    test "rejects unknown tools" do
      assert {:error, msg} = CurePlugin.execute("nope", %{})
      assert msg =~ "Unknown tool 'nope'"
    end

    test "validates required parameters" do
      assert {:error, msg} = CurePlugin.execute("compile_cure", %{})
      assert msg =~ "source"

      assert {:error, msg} = CurePlugin.execute("get_syntax_help", %{})
      assert msg =~ "topic"

      assert {:error, msg} = CurePlugin.execute("get_stdlib_docs", %{})
      assert msg =~ "module"

      assert {:error, msg} = CurePlugin.execute("try_tactic", %{"source" => "mod M\n"})
      assert msg =~ "tactic"

      assert {:error, msg} = CurePlugin.execute("cure_doctor", %{"path" => 123})
      assert msg =~ "path"
    end
  end

  describe "live Cure tool execution" do
    @describetag :cure

    test "validate_syntax, parse_cure, type_check_cure, and compile_cure work on Cure v0.40 source" do
      source = """
      ###
      Modern Cure module for plugin verification.
      ###
      mod RagexCurePluginTest
        const limit : Int = 100
        fn add(x: Int, y: Int) -> Int = x + y
      """

      assert {:ok, %{ok: true, output: val_out}} =
               CurePlugin.execute("validate_syntax", %{"source" => source})

      assert val_out =~ "Syntax is valid"

      assert {:ok, %{ok: true, output: parse_out}} =
               CurePlugin.execute("parse_cure", %{"source" => source})

      assert parse_out =~ "RagexCurePluginTest"

      assert {:ok, %{ok: true, output: tc_out}} =
               CurePlugin.execute("type_check_cure", %{"source" => source})

      assert tc_out =~ "Type check passed"

      assert {:ok, %{ok: true, output: comp_out}} =
               CurePlugin.execute("compile_cure", %{"source" => source})

      assert comp_out =~ "Compiled successfully"
    end

    test "get_syntax_help and get_stdlib_docs return Cure documentation" do
      assert {:ok, %{ok: true, output: help_out}} =
               CurePlugin.execute("get_syntax_help", %{"topic" => "functions"})

      assert help_out =~ "fn "

      assert {:ok, %{ok: true, output: std_out}} =
               CurePlugin.execute("get_stdlib_docs", %{"module" => "Std.Core"})

      assert std_out =~ "Std.Core"
    end

    test "get_proof_state and try_tactic inspect and close proof holes" do
      source = """
      mod RagexProofTest
        fn refl_id(x: Int) -> Equivalent(Int, x, x) = ?goal
      """

      assert {:ok, %{ok: true, structured: state}} =
               CurePlugin.execute("get_proof_state", %{"source" => source})

      assert is_map(state)
      assert is_list(state["goals"])

      assert {:ok, %{ok: true, structured: tactic_res}} =
               CurePlugin.execute("try_tactic", %{"source" => source, "tactic" => "reflexive(x)"})

      assert tactic_res["closed"] == true
      assert tactic_res["status"] == "checked"
    end

    test "cure_doctor returns structured project diagnostics" do
      assert {:ok, %{tool: "cure_doctor", findings: findings, findings_count: count}} =
               CurePlugin.execute("cure_doctor", %{"path" => "."})

      assert is_list(findings)
      assert count == length(findings)
    end
  end
end
