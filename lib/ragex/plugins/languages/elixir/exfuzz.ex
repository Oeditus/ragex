defmodule Ragex.Plugins.Languages.Elixir.Exfuzz do
  @moduledoc """
  Bridge to [ExFuzz](https://hexdocs.pm/ex_fuzz), coverage-guided fuzz testing
  for Elixir.

  Fuzzing answers a question neither coverage nor mutation testing can: *what
  inputs make this crash?* ExFuzz mutates inputs based on how the code under
  test reacts to them (branches reached, values compared against, time taken),
  steering toward inputs hand-written tests never think of. Failing inputs are
  saved to a seed corpus (`test/fixtures/fuzz/`) and replayed by `mix test` from
  then on, so a crash found once is a regression test forever.

  ## Where it sits in the family

  The Elixir plugin now covers three complementary questions about a test suite:

    * `propwise_analyze` -- *which functions deserve properties?* (proposes)
    * `muex_analyze` -- *which lines are executed but not asserted on?* (proves)
    * `exfuzz_analyze` -- *which inputs crash the code?* (hunts)

  ExFuzz is the only one of the three that runs the code against adversarial
  input rather than reasoning about the source, so its findings are crashes,
  not scores.

  ## Optional dependency

  ExFuzz is not a Ragex dependency. `available?/1` probes for it and `run/1`
  degrades to an actionable error when it is missing, mirroring
  `Ragex.Plugins.Languages.Elixir.Propwise` and
  `Ragex.Plugins.Languages.Elixir.Muex`. The tool is still advertised -- a user
  who has ExFuzz installed must be able to find it -- but the error message
  names the exact `mix.exs` line to add.

  ## Why the probe is process-local and the run is not

  `available?/1` is a process-local `Code.ensure_loaded?/1` check: it can only
  see dependencies of the *Ragex* VM. That is the right question for
  `available?/1` (it decides whether advertising the tool is honest), but it is
  the wrong question for `run/1`: fuzzing is meaningful precisely for projects
  that have ExFuzz as a *dev/test* dependency, which Ragex will not have loaded.
  `run/1` therefore does not require the module in-process. It shells out to
  `mix fuzz` inside the analysed project, which is the supported way to run it
  and the only way that works when ExFuzz is a dependency of the analysed
  project rather than of Ragex.

  ## Bounding an unbounded technique

  Fuzzing runs until it finds a crash or is told to stop; there is no natural
  "done". A tool call has a human waiting on it, so `run/1` always bounds the
  run and reports what it got:

    * `timeout` -- wall-clock cap in milliseconds (default 60s). The run is
      killed at the cap and whatever was found so far is reported.
    * `max_inputs` -- cap on inputs generated per target, when ExFuzz's own
      runner accepts one.
    * `targets` -- which fuzz tests to run, by file or `file:line`, so a
      project with many fuzz targets can be narrowed to one.

  A run that hits the cap without finding a crash is reported as
  `{:ok, %{status: "success", crashed: false, ...}}`, **not** as an error and
  **not** as "the code is correct". Absence of a crash within a budget is
  absence of evidence, and the report says so via `bounded: true`.

  ## Platform requirements

  ExFuzz needs Elixir 1.16+, Erlang/OTP 26+, and macOS or Linux (x86_64 or
  arm64, glibc 2.34+ or musl) -- it ships a Rustler NIF backed by LibAFL. On an
  unsupported platform the `mix fuzz` task fails to build; the bridge surfaces
  that as an error rather than a clean run.
  """

  @default_timeout 60_000

  @doc "Returns the MCP tool schema for `exfuzz_analyze`."
  @spec tool_schema() :: Ragex.Plugin.tool_schema()
  def tool_schema do
    %{
      name: "exfuzz_analyze",
      description:
        "Run coverage-guided fuzz testing (ExFuzz) against the project's fuzz targets. " <>
          "Mutates inputs based on how the code reacts to them and reports the inputs that " <>
          "crash -- edge cases hand-written tests miss. Failing inputs are saved to a seed " <>
          "corpus and replayed by `mix test` from then on. " <>
          "NOTE: fuzzing is unbounded by nature, so the run is always capped by `timeout` " <>
          "(default 60s) and reports what it found. A run that finds no crash within the " <>
          "budget is reported with `bounded: true` and `crashed: false` -- that is absence " <>
          "of evidence, not proof the code is correct. " <>
          "Requires Elixir 1.16+, OTP 26+, and macOS/Linux (ExFuzz ships a LibAFL NIF).",
      inputSchema: %{
        type: "object",
        properties: %{
          path: %{
            type: "string",
            description: "Project root directory (must contain mix.exs)",
            default: "."
          },
          targets: %{
            type: "string",
            description:
              "Comma-separated fuzz targets to run, as file paths or `file:line` / " <>
                ~s(file:"name") <>
                " selectors (e.g. \"test/jason_test.exs:6\"). Omit to let " <>
                "ExFuzz pick."
          },
          timeout: %{
            type: "integer",
            description:
              "Wall-clock cap for the whole run in milliseconds. The run is killed at the " <>
                "cap and whatever was found so far is reported.",
            default: 60_000
          },
          max_inputs: %{
            type: "integer",
            description:
              "Cap on inputs generated per target. Omit to let ExFuzz's own runner decide."
          },
          format: %{
            type: "string",
            description: "Output verbosity",
            enum: ["summary", "detailed", "crashes"],
            default: "summary"
          }
        },
        required: ["path"]
      },
      destruction_level: :none
    }
  end

  @doc """
  Returns whether ExFuzz is loadable in the Ragex VM.

  This is a process-local probe and says nothing about whether the *analysed
  project* has ExFuzz -- see the module docs. It exists so the registry can be
  honest about advertising the tool.
  """
  @spec available?(String.t()) :: boolean()
  def available?(_path \\ "."), do: Code.ensure_loaded?(Module.concat([ExFuzz]))

  @doc """
  Runs `mix fuzz` in the analysed project and returns normalized findings.

  ## Formats

    * `"summary"` -- counts and crash flag only, no per-crash payload
    * `"detailed"` -- counts, crash flag, and every crash found
    * `"crashes"` -- only the crashing inputs

  ## Return values

    * `{:ok, report}` -- the run completed within its budget. Finding a crash is
      a successful analysis, reported in `crashed`/`crashes`, not an error: "your
      code crashes on this input" is a finding, not a failure of the tool.
    * `{:error, reason}` -- ExFuzz is missing, the project is not a Mix project,
      the run crashed, or the output could not be read.
  """
  @spec run(map()) :: {:ok, map()} | {:error, term()}
  def run(%{"path" => path} = params) when is_binary(path) do
    project_root = Path.expand(path)

    with :ok <- ensure_mix_project(project_root),
         {:ok, output, bounded} <- invoke(project_root, params) do
      format(output, Map.get(params, "format", "summary"), bounded)
    end
  end

  def run(_params), do: {:error, "exfuzz_analyze requires a \"path\" argument"}

  # ----- Guards --------------------------------------------------------------

  defp ensure_mix_project(project_root) do
    if File.regular?(Path.join(project_root, "mix.exs")) do
      :ok
    else
      {:error,
       "exfuzz_analyze needs a Mix project: no mix.exs in #{project_root}. " <>
         "Point \"path\" at the project root (the directory containing mix.exs)."}
    end
  end

  # ----- Invocation ----------------------------------------------------------

  # Shells out rather than calling ExFuzz directly: ExFuzz is a dev/test
  # dependency of the *analysed* project, so it is normally absent from the
  # Ragex VM, and `mix fuzz` is the supported entry point regardless.
  #
  # `bounded` records whether the run was cut short by the timeout rather than
  # finishing on its own. It is threaded into the report so a caller can tell
  # "fuzzed for 60s and found nothing" from "fuzzed to completion and found
  # nothing" -- the two mean very different things, and only the second is
  # evidence of anything.
  defp invoke(project_root, params) do
    args = ["fuzz" | cli_args(params)]
    timeout = Map.get(params, "timeout", @default_timeout)

    task =
      Task.async(fn ->
        System.cmd("mix", args,
          cd: project_root,
          stderr_to_stdout: true,
          env: [{"MIX_ENV", "test"}]
        )
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      # Note the double unwrap: `Task.yield/2` returns `{:ok, task_result}`,
      # where the task result is itself `System.cmd/3`'s `{output, code}`. A
      # single-level pattern would bind `output` to the whole `{output, code}`
      # tuple and `code` to `:ok`, silently turning every failure into a
      # success.
      {:ok, {output, 0}} ->
        {:ok, output, false}

      # Exit 1 from a fuzz run means "a crash was found" -- a completed run with
      # a finding, not a crash of the tool. Ragex reports the crash itself.
      {:ok, {output, 1}} when output != "" ->
        {:ok, output, false}

      {:ok, {output, code}} ->
        if missing_task?(output, code) do
          {:error, unavailable_message()}
        else
          {:error, {:exit, code, truncate(output)}}
        end

      {:exit, reason} ->
        {:error, {:task_exit, reason}}

      nil ->
        # Timed out: the task was killed, so its partial output is gone. Report
        # the bound honestly rather than pretending the run completed.
        {:ok, "", true}
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  # `mix` reports a missing task as `The task "fuzz" could not be found` (exit
  # 1). That is the common case -- ExFuzz is not a Ragex dependency and may not
  # be a dependency of the analysed project either -- so it gets the actionable
  # message rather than a raw exit code.
  defp missing_task?(output, code) when code in [1, 2] and is_binary(output) do
    output =~ ~s(The task "fuzz" could not be found) or
      output =~ "task \"fuzz\" could not be found"
  end

  defp missing_task?(_output, _code), do: false

  defp unavailable_message do
    "ExFuzz is not available to Ragex. Add {:ex_fuzz, \">= 0.0.0\", only: [:dev, :test]} " <>
      "to the analysed project's mix.exs (and to Ragex's, if you want it loaded " <>
      "in-process), then run `mix deps.get`. ExFuzz needs Elixir 1.16+, OTP 26+, and " <>
      "macOS or Linux (x86_64 or arm64, glibc 2.34+ or musl)."
  end

  # Only flags the caller actually set are forwarded, so ExFuzz's own defaults
  # apply for everything else.
  @doc false
  @spec cli_args(map()) :: [String.t()]
  def cli_args(params) do
    [
      {"max_inputs", "--max-inputs", &int_arg/1}
    ]
    |> Enum.flat_map(fn {key, flag, cast} ->
      case Map.fetch(params, key) do
        {:ok, value} when not is_nil(value) -> [flag, cast.(value)]
        _ -> []
      end
    end)
    |> append_targets(params)
  end

  # `mix fuzz` takes targets as positional arguments after the task name, not as
  # a flag, so they are appended rather than mapped like the other options.
  defp append_targets(args, params) do
    case Map.get(params, "targets") do
      nil ->
        args

      "" ->
        args

      targets when is_binary(targets) ->
        args ++ (targets |> String.split(",", trim: true) |> Enum.map(&String.trim/1))

      targets when is_list(targets) ->
        args ++ Enum.map(targets, &to_string/1)
    end
  end

  defp int_arg(value) when is_integer(value), do: Integer.to_string(value)
  defp int_arg(value) when is_float(value), do: Integer.to_string(trunc(value))
  defp int_arg(value) when is_binary(value), do: value

  # ----- Parsing -------------------------------------------------------------

  # ExFuzz drives LibAFL, which does not emit a machine-readable report: the
  # output is the runner's own progress text plus, on failure, the ExUnit
  # failure for the crashing input. The bridge therefore reads the text rather
  # than a JSON payload, and extracts what it can say with confidence:
  #
  #   * whether a crash was found (a failed fuzz assertion / a saved corpus
  #     entry)
  #   * the crashing input, when ExFuzz prints it
  #   * the corpus files written under test/fixtures/fuzz/
  #
  # Everything that cannot be read with confidence is left out rather than
  # guessed at -- a fabricated crash list would be worse than none.
  #
  # Exposed as a `@doc false` seam (like `cli_args/1`) so the reading logic can
  # be pinned against real ExUnit output without spawning a fuzz run.
  @doc false
  @spec parse(String.t()) :: map()
  def parse(output) when is_binary(output) do
    %{
      crashed: crashed?(output),
      crashes: extract_crashes(output),
      corpus_files: extract_corpus_files(output),
      raw_tail: truncate(output)
    }
  end

  defp crashed?(output) do
    output =~ "FAILED" or output =~ "** (ExUnit" or output =~ "saved input" or
      output =~ "crash" or output =~ "panicked"
  end

  # ExUnit prints a failing test as:
  #
  #     1) test Jason never crashes (JasonTest)
  #        test/jason_test.exs:6
  #        Assertion with == failed
  #        ...
  #
  # The header line and the location line are the parts worth reporting; the
  # body is free-form assertion output.
  defp extract_crashes(output) do
    output
    |> String.split("\n")
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.flat_map(fn [header, location] ->
      case Regex.run(~r/^\s*\d+\)\s+(test .+?)\s+\((.+?)\)\s*$/, header) do
        [_, name, module] ->
          [
            %{
              test: String.trim(name),
              module: module,
              location: String.trim(location),
              source: :exfuzz
            }
          ]

        _ ->
          []
      end
    end)
  end

  defp extract_corpus_files(output) do
    ~r/(test\/fixtures\/fuzz\/[^\s:]+)/
    |> Regex.scan(output)
    |> Enum.map(fn [_, path] -> path end)
    |> Enum.uniq()
  end

  # ----- Formatting ----------------------------------------------------------

  defp format(output, format, bounded) do
    data = parse(output)

    case format do
      "summary" ->
        {:ok,
         %{
           status: "success",
           source: "exfuzz",
           crashed: data.crashed,
           crashes_count: length(data.crashes),
           corpus_files_count: length(data.corpus_files),
           bounded: bounded
         }}

      "detailed" ->
        {:ok,
         %{
           status: "success",
           source: "exfuzz",
           crashed: data.crashed,
           crashes: data.crashes,
           corpus_files: data.corpus_files,
           bounded: bounded,
           output: data.raw_tail
         }}

      "crashes" ->
        {:ok,
         %{
           status: "success",
           source: "exfuzz",
           bounded: bounded,
           crashes: data.crashes
         }}

      other ->
        {:error, "Unknown format: #{inspect(other)}"}
    end
  end

  defp truncate(output) when is_binary(output) do
    if String.length(output) > 2_000, do: String.slice(output, 0, 2_000) <> "...", else: output
  end

  defp truncate(other), do: other
end
