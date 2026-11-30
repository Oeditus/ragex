defmodule Ragex.Editor.Validators.Cpp do
  @moduledoc """
  C++ code validator.

  Uses a system C++ compiler (`clang++`, `g++`, or `c++`) in syntax-only mode
  (`-fsyntax-only`) to validate C++ source and header files without producing
  object files.

  ## Include Paths

  Honors `config :metastatic, :cpp_include_paths` (passing each entry via `-I`)
  so validation resolves the same project headers as `Metastatic.Adapters.Cpp`.

  ## Diagnostics

  Parses standard GCC/Clang `file:line:col: error: message` (and `fatal error`)
  diagnostics. Warnings (`-w`) and `note:` follow-up lines are suppressed so
  only actionable errors are reported.

  ## Requirements

  `clang++`, `g++`, or `c++` on `PATH`. When none is found, validation degrades
  to a warning rather than failing the edit.
  """

  @behaviour Ragex.Editor.Validator

  alias Ragex.Editor.Types
  alias Ragex.Editor.Validators.Subprocess
  alias Ragex.LanguageSupport

  @extensions [".cpp", ".cxx", ".cc", ".hpp", ".hxx", ".ipp", ".hh", ".h"]
  @compilers ["clang++", "g++", "c++"]
  @diagnostic_regex ~r/^.+?:(\d+)(?::(\d+))?:\s*(?:fatal\s+)?error:\s*(.+)$/

  @impl true
  def validate(content, _opts \\ []) do
    Subprocess.validate(content, spec())
  end

  @impl true
  def can_validate?(path) when is_binary(path) do
    Path.extname(path) in @extensions
  end

  def can_validate?(_), do: false

  @doc """
  Parses GCC/Clang `-fsyntax-only` output into validation errors.

  Exposed for testing so diagnostic parsing can be exercised without a C++
  compiler installed.
  """
  @spec parse_diagnostics(String.t(), integer()) :: Subprocess.validation_result()
  def parse_diagnostics(output, exit_code) when is_binary(output) do
    errors =
      output
      |> String.split("\n", trim: true)
      |> Enum.flat_map(&parse_line/1)

    case {errors, exit_code} do
      {[], 0} ->
        {:ok, :valid}

      {[], _} ->
        trimmed = String.trim(output)

        if trimmed == "" do
          {:ok, :valid}
        else
          {:error, [Types.validation_error(trimmed, severity: :error)]}
        end

      {errors, _} ->
        {:error, errors}
    end
  end

  # Private

  defp spec do
    compiler = find_compiler()

    [
      extension: ".cpp",
      bin: compiler,
      missing_message:
        "No C++ compiler (clang++, g++, c++) found. Install a C++ toolchain to validate C++ files.",
      command: fn path, _content -> {compiler, compiler_args(path), [stderr_to_stdout: true]} end,
      parse: &parse_diagnostics/2
    ]
  end

  defp find_compiler do
    Enum.find_value(@compilers, "c++", fn bin ->
      if LanguageSupport.find_executable(bin), do: bin
    end)
  end

  defp compiler_args(path) do
    include_args =
      Application.get_env(:metastatic, :cpp_include_paths, [])
      |> Enum.flat_map(fn dir -> ["-I", dir] end)

    ["-fsyntax-only", "-x", "c++", "-std=c++17", "-w"] ++ include_args ++ [path]
  end

  defp parse_line(line) do
    case Regex.run(@diagnostic_regex, line) do
      [_, line_str, "", message] ->
        [
          Types.validation_error(String.trim(message),
            line: parse_int(line_str),
            severity: :error
          )
        ]

      [_, line_str, col_str, message] ->
        [
          Types.validation_error(String.trim(message),
            line: parse_int(line_str),
            column: parse_int(col_str),
            severity: :error
          )
        ]

      _ ->
        []
    end
  end

  defp parse_int(str) when is_binary(str) do
    case Integer.parse(str) do
      {num, _} -> num
      :error -> nil
    end
  end
end
