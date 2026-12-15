defmodule Ragex.Plugins.Languages.Elixir do
  @moduledoc """
  Elixir language plugin.

  Contributes Elixir-specific tooling to Ragex. Unlike the generic plugins
  (`:graph_analytics`, `:code_quality`, ...), this one declares
  `language: :elixir`, so its tools are only advertised when the workspace
  actually contains Elixir sources.

  ## Tools

    * `propwise_analyze` -- property-based-testing candidates, backed by
      [PropWise](https://hexdocs.pm/propwise). Requires PropWise to be a
      dependency of the analysed project; otherwise the tool reports a clear
      `{:error, reason}` instead of being advertised as usable.

    * `muex_analyze` -- mutation testing, backed by
      [Muex](https://hexdocs.pm/muex). Measures whether the test suite actually
      *asserts* on the code it covers, by introducing deliberate defects and
      reporting the mutants the tests failed to catch. Complements
      `propwise_analyze`: PropWise proposes properties worth writing, Muex
      shows which lines currently have no assertion guarding them at all.

    * `exfuzz_analyze` -- coverage-guided fuzz testing, backed by
      [ExFuzz](https://hexdocs.pm/ex_fuzz). Mutates inputs based on how the code
      reacts to them and reports the inputs that crash. The third question in
      the family: PropWise proposes properties, Muex proves which lines are
      unasserted, ExFuzz hunts the inputs that crash the code.

  ## Post-processing

  This plugin implements no `post_process/2` hook: the Elixir abstraction
  defects it used to compensate for (`@moduledoc` mistyped as a function call,
  raw AST leaking out of type expressions) are fixed in Metastatic itself, so
  there is nothing left to repair here.
  """

  @behaviour Ragex.Plugin
  @behaviour Ragex.Plugin.Language

  alias Ragex.Plugins.Languages.Elixir.Exfuzz
  alias Ragex.Plugins.Languages.Elixir.Muex
  alias Ragex.Plugins.Languages.Elixir.Propwise

  @impl true
  def info do
    %{
      id: :elixir_language,
      name: "Elixir Language Support",
      version: "0.3.0",
      description:
        "Elixir-specific analysis: property-based-testing candidates via PropWise, " <>
          "mutation testing via Muex, and coverage-guided fuzzing via ExFuzz.",
      category: :analyzer,
      language: :elixir,
      dependencies: [],
      priority: 40,
      capabilities: [:property_testing, :mutation_testing, :fuzz_testing]
    }
  end

  @impl true
  def languages, do: [:elixir]

  # Availability is per-tool, not per-plugin: PropWise, Muex and ExFuzz are
  # independent optional dependencies, so a plugin is usable when *any* is
  # present. The individual tools still degrade to an actionable error when
  # their own backing library is missing (see `Propwise.run/1`, `Muex.run/1` and
  # `Exfuzz.run/1`), which is why the registry advertises all three regardless
  # -- a user who has one installed must be able to discover it.
  @impl true
  def available?(path) when is_binary(path),
    do: Propwise.available?(path) or Muex.available?(path) or Exfuzz.available?(path)

  @impl true
  def tools, do: [Propwise.tool_schema(), Muex.tool_schema(), Exfuzz.tool_schema()]

  @impl true
  def language_tools(:elixir), do: tools()
  def language_tools(_language), do: []

  @impl true
  def execute("propwise_analyze", args), do: Propwise.run(args)
  def execute("muex_analyze", args), do: Muex.run(args)
  def execute("exfuzz_analyze", args), do: Exfuzz.run(args)

  def execute(tool_name, _args) do
    {:error, "Unknown tool '#{tool_name}' for the Elixir language plugin"}
  end
end
