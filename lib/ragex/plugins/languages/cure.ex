defmodule Ragex.Plugins.Languages.Cure do
  @moduledoc """
  Cure language plugin.

  Contributes Cure-specific compiler, type-checker, proof-assistant,
  documentation, and project-health tools to Ragex. Registered in
  `Ragex.Plugin.Registry`'s default plugins so all Cure tools are enabled by
  default whenever Cure is active (or when language scoping is disabled).

  ## Tools

  Exposes all 8 tools from `Cure.MCP.Server` plus `cure_doctor`:

    * `compile_cure` -- compile Cure source code to BEAM bytecode
    * `parse_cure` -- parse Cure source code and return an AST summary
    * `type_check_cure` -- type-check Cure source code and report diagnostics
    * `validate_syntax` -- quick lex/parse syntax validation for Cure
    * `get_syntax_help` -- help on a Cure syntax topic
    * `get_stdlib_docs` -- documentation for a Cure standard library module
    * `get_proof_state` -- inspect kernel-checked open proof goals and hypotheses
    * `try_tactic` -- test a candidate tactic at a named hole with kernel checking
    * `cure_doctor` -- run Cure's structured project-health diagnostics
  """

  @behaviour Ragex.Plugin
  @behaviour Ragex.Plugin.Language

  alias Ragex.Cure.Loader

  @runtime_ready_key {__MODULE__, :runtime_ready}
  @runtime_lock {__MODULE__, :runtime_init}

  @mcp_tool_names ~w(
    compile_cure
    parse_cure
    type_check_cure
    validate_syntax
    get_syntax_help
    get_stdlib_docs
    get_proof_state
    try_tactic
  )

  @impl true
  def info do
    %{
      id: :cure_language,
      name: "Cure Language Support",
      version: "0.1.0",
      description:
        "Cure-specific compiler, type-checker, proof-assistant, documentation, " <>
          "and project-health tools backed by Cure's MCP server and Doctor.",
      category: :analyzer,
      language: :cure,
      dependencies: [],
      priority: 40,
      capabilities: [
        :compilation,
        :type_checking,
        :proof_assistant,
        :syntax_validation,
        :documentation,
        :project_health
      ]
    }
  end

  @impl true
  def languages, do: [:cure]

  @impl true
  def available?(_path \\ ".") do
    Loader.loaded?() or Loader.find_executable() != nil
  end

  @impl true
  def tools do
    [
      %{
        name: "compile_cure",
        description:
          "Compile Cure source code to BEAM bytecode. Returns the compiled module name " <>
            "and exports on success, or structured diagnostics on failure.",
        inputSchema: %{
          type: "object",
          properties: %{
            source: %{
              type: "string",
              description: "Cure source code to compile"
            }
          },
          required: ["source"]
        },
        destruction_level: :none
      },
      %{
        name: "parse_cure",
        description: "Parse Cure source code and return a summary of its AST structure.",
        inputSchema: %{
          type: "object",
          properties: %{
            source: %{
              type: "string",
              description: "Cure source code to parse"
            }
          },
          required: ["source"]
        },
        destruction_level: :none
      },
      %{
        name: "type_check_cure",
        description: "Type-check Cure source code and return errors and warnings.",
        inputSchema: %{
          type: "object",
          properties: %{
            source: %{
              type: "string",
              description: "Cure source code to type-check"
            }
          },
          required: ["source"]
        },
        destruction_level: :none
      },
      %{
        name: "validate_syntax",
        description: "Quick Cure syntax validation -- lex and parse only, no type checking.",
        inputSchema: %{
          type: "object",
          properties: %{
            source: %{
              type: "string",
              description: "Cure source code to validate"
            }
          },
          required: ["source"]
        },
        destruction_level: :none
      },
      %{
        name: "get_syntax_help",
        description:
          "Get help on a Cure syntax topic (functions, types, fsm, interfaces, " <>
            "pattern_matching, modules, records, proofs, etc.).",
        inputSchema: %{
          type: "object",
          properties: %{
            topic: %{
              type: "string",
              description: "Cure syntax topic name"
            }
          },
          required: ["topic"]
        },
        destruction_level: :none
      },
      %{
        name: "get_stdlib_docs",
        description:
          "Get documentation for a Cure standard library module (Std.Core, Std.List, Std.Math, etc.).",
        inputSchema: %{
          type: "object",
          properties: %{
            module: %{
              type: "string",
              description: "Cure stdlib module name, e.g. Std.List"
            }
          },
          required: ["module"]
        },
        destruction_level: :none
      },
      %{
        name: "get_proof_state",
        description:
          "Inspect kernel-checked open proof goals, targets, and local hypotheses for Cure " <>
            "source code (optionally at a 0-based line/character cursor position).",
        inputSchema: %{
          type: "object",
          properties: %{
            source: %{
              type: "string",
              description: "Cure source code"
            },
            line: %{
              type: "integer",
              description: "Optional 0-based cursor line"
            },
            character: %{
              type: "integer",
              description: "Optional 0-based cursor character"
            }
          },
          required: ["source"]
        },
        destruction_level: :none
      },
      %{
        name: "try_tactic",
        description:
          "Substitute a candidate tactic or proof expression at a named hole (e.g. ?goal) " <>
            "and kernel-check the result, returning closure status, remaining goals, " <>
            "diagnostics, and any simp? rule traces.",
        inputSchema: %{
          type: "object",
          properties: %{
            source: %{
              type: "string",
              description: "Cure source code containing a hole (e.g. ?goal)"
            },
            tactic: %{
              type: "string",
              description:
                "Candidate tactic or proof expression (e.g. 'by ring', 'by omega', 'simp?')"
            },
            hole: %{
              type: "string",
              description: "Optional hole token to replace (default: first ?name hole)"
            }
          },
          required: ["source", "tactic"]
        },
        destruction_level: :none
      },
      %{
        name: "cure_doctor",
        description:
          "Run Cure's structured project-health diagnostics (environment, Cure.toml, " <>
            "lockfile, open holes, undocumented public functions, formatting).",
        inputSchema: %{
          type: "object",
          properties: %{
            path: %{
              type: "string",
              description: "Cure project root directory to inspect",
              default: "."
            }
          }
        },
        destruction_level: :none
      }
    ]
  end

  @impl true
  def language_tools(:cure), do: tools()
  def language_tools(_language), do: []

  @impl true
  def execute(tool_name, args) when tool_name in @mcp_tool_names and is_map(args) do
    with :ok <- validate_mcp_args(tool_name, args),
         :ok <- ensure_cure_ready() do
      call_cure_mcp(tool_name, args)
    end
  end

  def execute("cure_doctor", args) when is_map(args) do
    path = Map.get(args, "path", ".")

    if is_binary(path) do
      with :ok <- ensure_cure_ready() do
        run_cure_doctor(path)
      end
    else
      {:error, "cure_doctor requires a string \"path\" argument"}
    end
  end

  def execute(tool_name, _args) do
    {:error, "Unknown tool '#{tool_name}' for the Cure language plugin"}
  end

  # -- Private helpers --------------------------------------------------------

  defp validate_mcp_args(tool, args)
       when tool in ["compile_cure", "parse_cure", "type_check_cure", "validate_syntax"] do
    if is_binary(Map.get(args, "source")),
      do: :ok,
      else: {:error, "#{tool} requires a \"source\" argument"}
  end

  defp validate_mcp_args("get_syntax_help", args) do
    if is_binary(Map.get(args, "topic")),
      do: :ok,
      else: {:error, "get_syntax_help requires a \"topic\" argument"}
  end

  defp validate_mcp_args("get_stdlib_docs", args) do
    if is_binary(Map.get(args, "module")),
      do: :ok,
      else: {:error, "get_stdlib_docs requires a \"module\" argument"}
  end

  defp validate_mcp_args("get_proof_state", args) do
    if is_binary(Map.get(args, "source")),
      do: :ok,
      else: {:error, "get_proof_state requires a \"source\" argument"}
  end

  defp validate_mcp_args("try_tactic", args) do
    if is_binary(Map.get(args, "source")) and is_binary(Map.get(args, "tactic")),
      do: :ok,
      else: {:error, "try_tactic requires \"source\" and \"tactic\" arguments"}
  end

  defp ensure_cure_ready do
    case Loader.ensure_loaded() do
      :ok ->
        ensure_cure_runtime()

      {:error, :cure_not_available} ->
        {:error,
         "Cure compiler is not available. Ensure the `cure` escript is on PATH, " <>
           "or set CURE_HOME / CURE_ESCRIPT."}
    end
  end

  # `Cure.Application` initializes ETS cache tables and the `Cure.Pipeline.Events.Registry`
  # required by `try_tactic` and elaboration. When Cure is loaded from an escript archive
  # rather than started as an OTP app, we start its supervisor once on demand and unlink it
  # from the calling process (which may be a short-lived `Task.Supervisor` worker).
  defp ensure_cure_runtime do
    cure_sup = Module.concat([Cure, Supervisor])

    if Process.whereis(cure_sup) != nil and :persistent_term.get(@runtime_ready_key, false) do
      :ok
    else
      :global.trans(
        {@runtime_lock, self()},
        fn -> start_cure_runtime_locked(cure_sup) end,
        [node()],
        :infinity
      )

      :ok
    end
  end

  defp start_cure_runtime_locked(cure_sup) do
    cure_app = Module.concat([Cure, Application])

    if Process.whereis(cure_sup) == nil and Code.ensure_loaded?(cure_app) and
         function_exported?(cure_app, :start, 2) do
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      case apply(cure_app, :start, [:normal, []]) do
        {:ok, pid} when is_pid(pid) ->
          Process.unlink(pid)
          :ok

        {:error, {:already_started, _pid}} ->
          :ok

        _ ->
          :ok
      end
    end

    unless :persistent_term.get(@runtime_ready_key, false) do
      preload_mod = Module.concat([Cure, Stdlib, Preload])

      if Code.ensure_loaded?(preload_mod) and function_exported?(preload_mod, :preload, 1) do
        # credo:disable-for-next-line Credo.Check.Refactor.Apply
        _ = apply(preload_mod, :preload, [[kind: :all]])
      end

      :persistent_term.put(@runtime_ready_key, true)
    end

    :ok
  end

  defp call_cure_mcp(tool_name, args) do
    server_mod = Module.concat([Cure, MCP, Server])

    if Code.ensure_loaded?(server_mod) and function_exported?(server_mod, :handle_request, 1) do
      request = %{
        "jsonrpc" => "2.0",
        "id" => System.unique_integer([:positive]),
        "method" => "tools/call",
        "params" => %{
          "name" => tool_name,
          "arguments" => args
        }
      }

      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      case apply(server_mod, :handle_request, [request]) do
        %{"result" => result} when is_map(result) ->
          {:ok, normalize_mcp_result(tool_name, result)}

        %{"error" => %{"message" => message}} ->
          {:error, message}

        other ->
          {:error, "Unexpected response from Cure.MCP.Server: #{inspect(other)}"}
      end
    else
      {:error,
       "Cure.MCP.Server is not available in the loaded Cure compiler. " <>
         "Upgrade to Cure v0.40.0+."}
    end
  end

  defp normalize_mcp_result(tool_name, result) do
    text =
      result
      |> Map.get("content", [])
      |> Enum.map_join("\n", fn
        %{"text" => t} when is_binary(t) -> t
        other -> inspect(other)
      end)

    is_error = Map.get(result, "isError", false)

    base = %{
      tool: tool_name,
      status: if(is_error, do: "error", else: "success"),
      ok: not is_error,
      output: text
    }

    case Map.get(result, "structuredContent") do
      nil -> base
      structured -> Map.put(base, :structured, structured)
    end
  end

  defp run_cure_doctor(path) do
    doctor_mod = Module.concat([Cure, Doctor])

    if Code.ensure_loaded?(doctor_mod) and function_exported?(doctor_mod, :run, 1) do
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      report = apply(doctor_mod, :run, [path])
      findings = Map.get(report, :findings, [])

      {:ok,
       %{
         tool: "cure_doctor",
         status: "success",
         ok: Map.get(report, :ok?, true),
         findings_count: length(findings),
         findings: findings
       }}
    else
      {:error, "Cure.Doctor is not available in the loaded Cure compiler."}
    end
  end
end
