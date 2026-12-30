defmodule Ragex.Editor.Validators.Dart do
  @moduledoc """
  Dart code validator.

  Uses `dart analyze --format=machine` to validate Dart (and Flutter) source
  files without compiling or running code.

  ## Diagnostics

  `dart analyze --format=machine` emits one pipe-delimited record per line:

      SEVERITY|TYPE|ERROR_CODE|FILE|LINE|COLUMN|LENGTH|MESSAGE

  Only `ERROR` records fail validation -- `WARNING` and `INFO` (lint) records
  are ignored so style hints do not block edits.

  ## Requirements

  `dart` on `PATH` (part of the Dart or Flutter SDK). When not found,
  validation degrades to a warning rather than failing the edit.
  """

  @behaviour Ragex.Editor.Validator

  alias Ragex.Editor.Types
  alias Ragex.Editor.Validators.Subprocess

  @impl true
  def validate(content, _opts \\ []) do
    Subprocess.validate(content, spec())
  end

  @impl true
  def can_validate?(path) when is_binary(path) do
    Path.extname(path) == ".dart"
  end

  def can_validate?(_), do: false

  @doc """
  Parses `dart analyze --format=machine` output into validation errors.

  Exposed for testing so diagnostic parsing can be exercised without a Dart SDK
  installed.
  """
  @spec parse_diagnostics(String.t(), integer()) :: Subprocess.validation_result()
  def parse_diagnostics(output, exit_code) when is_binary(output) do
    lines = String.split(output, "\n", trim: true)
    records = Enum.flat_map(lines, &parse_machine_line/1)
    errors = Enum.filter(records, &(&1.severity == :error))

    cond do
      errors != [] ->
        {:error, errors}

      exit_code == 0 or records != [] ->
        {:ok, :valid}

      true ->
        trimmed = String.trim(output)

        if trimmed == "" do
          {:ok, :valid}
        else
          {:error, [Types.validation_error(trimmed, severity: :error)]}
        end
    end
  end

  # Private

  defp spec do
    [
      extension: ".dart",
      bin: "dart",
      missing_message: "dart not found. Install the Dart or Flutter SDK to validate Dart files.",
      command: fn path, _content ->
        {"dart", ["analyze", "--format=machine", path], [stderr_to_stdout: true]}
      end,
      parse: &parse_diagnostics/2
    ]
  end

  defp parse_machine_line(line) do
    case String.split(line, "|", parts: 8) do
      [severity, _type, _code, _file, line_str, col_str, _length, message]
      when severity in ["ERROR", "WARNING", "INFO"] ->
        [
          Types.validation_error(String.trim(message),
            line: parse_int(line_str),
            column: parse_int(col_str),
            severity: normalize_severity(severity)
          )
        ]

      _ ->
        []
    end
  end

  defp normalize_severity("ERROR"), do: :error
  defp normalize_severity("WARNING"), do: :warning
  defp normalize_severity(_), do: :info

  defp parse_int(str) when is_binary(str) do
    case Integer.parse(str) do
      {num, _} -> num
      :error -> nil
    end
  end
end
