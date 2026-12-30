defmodule Ragex.Editor.Formatter do
  @moduledoc """
  Automatic code formatting integration.

  Provides language-specific formatters that can be run after successful edits.
  Formatters are detected based on file extension and project structure.
  """

  alias Ragex.Cure.Loader, as: CureLoader
  require Logger

  @doc """
  Formats a file using the appropriate language formatter.

  ## Parameters
  - `path`: Path to the file to format
  - `opts`: Options
    - `:language` - Explicit language override
    - `:formatter` - Explicit formatter command

  ## Returns
  - `:ok` if formatting succeeded or no formatter available
  - `{:error, reason}` if formatting failed

  ## Examples

      iex> Formatter.format("lib/module.ex")
      :ok
      
      iex> Formatter.format("script", language: :python)
      :ok
  """
  @spec format(String.t(), keyword()) :: :ok | {:error, term()}
  def format(path, opts \\ []) do
    language = Keyword.get(opts, :language) || detect_language(path)
    formatter = Keyword.get(opts, :formatter) || detect_formatter(language, path)

    case formatter do
      nil ->
        Logger.debug("No formatter available for #{path}")
        :ok

      {command, args, cmd_opts} ->
        run_formatter(command, args, path, cmd_opts)
    end
  end

  @doc """
  Checks if a formatter is available for the given file or language.

  Returns `false` when the language has no known formatter or when the
  formatter's executable is not on `PATH`.

  ## Examples

      # true only when `mix` is installed and the file is Elixir
      iex> Formatter.available?("lib/module.ex")
      true

      # unsupported extension
      iex> Formatter.available?("file.txt")
      false
  """
  @spec available?(String.t(), keyword()) :: boolean()
  def available?(path, opts \\ []) do
    language = Keyword.get(opts, :language) || detect_language(path)
    formatter = Keyword.get(opts, :formatter) || detect_formatter(language, path)

    case formatter do
      nil -> false
      {command, _args, _cmd_opts} -> command_exists?(command)
    end
  end

  # Private functions

  defp detect_language(path) do
    case Ragex.LanguageSupport.detect_language(path) do
      :unknown -> nil
      lang -> lang
    end
  end

  # Every `detect_formatter/2` clause returns `{command, args, cmd_opts}` or
  # `nil`. `cmd_opts` is passed straight to `System.cmd/3`.

  defp detect_formatter(:elixir, path) do
    # `mix format` must run from the Mix project root: outside a Mix project it
    # fails outright, and inside one it resolves `.formatter.exs` relative to
    # the working directory.
    project_root = find_project_root(path, "mix.exs")
    abs_path = Path.expand(path)
    cwd = project_root || Path.dirname(abs_path)

    {"mix", ["format"], [cd: cwd]}
  end

  defp detect_formatter(:erlang, path) do
    cond do
      command_exists?("erlfmt") ->
        {"erlfmt", ["-w"], []}

      find_project_root(path, "rebar.config") && command_exists?("rebar3") ->
        {"rebar3", ["fmt", "-w"], []}

      true ->
        nil
    end
  end

  defp detect_formatter(:python, _path) do
    # Try black first, then autopep8
    cond do
      command_exists?("black") ->
        {"black", ["--quiet", "--"], []}

      command_exists?("autopep8") ->
        {"autopep8", ["--in-place", "--"], []}

      true ->
        nil
    end
  end

  defp detect_formatter(:javascript, _path) do
    cond do
      command_exists?("prettier") ->
        {"prettier", ["--write", "--"], []}

      command_exists?("eslint") ->
        {"eslint", ["--fix", "--"], []}

      true ->
        nil
    end
  end

  defp detect_formatter(:ruby, _path) do
    cond do
      command_exists?("rubocop") ->
        {"rubocop", ["--autocorrect", "--"], []}

      command_exists?("standardrb") ->
        {"standardrb", ["--fix", "--"], []}

      command_exists?("rufo") ->
        {"rufo", [], []}

      true ->
        nil
    end
  end

  defp detect_formatter(:typescript, path) do
    # TypeScript uses same formatters as JavaScript
    detect_formatter(:javascript, path)
  end

  defp detect_formatter(:cure, path) do
    cond do
      command_exists?("cure") ->
        {"cure", ["fmt"], []}

      is_binary(bin = CureLoader.find_executable()) ->
        {bin, ["fmt"], []}

      true ->
        case find_project_root(path, "cure") do
          nil ->
            nil

          root ->
            bin = Path.join(root, "cure")
            if File.exists?(bin), do: {bin, ["fmt"], []}, else: nil
        end
    end
  end

  defp detect_formatter(:cpp, _path) do
    if command_exists?("clang-format") do
      {"clang-format", ["-i"], []}
    else
      nil
    end
  end

  defp detect_formatter(:dart, _path) do
    if command_exists?("dart") do
      {"dart", ["format"], []}
    else
      nil
    end
  end

  defp detect_formatter(_language, _path), do: nil

  defp run_formatter(command, args, path, opts) do
    target =
      case Keyword.get(opts, :cd) do
        nil -> path
        cd -> Path.relative_to(Path.expand(path), cd)
      end

    # Build full argument list
    full_args = args ++ [target]

    Logger.debug("Running formatter: #{command} #{Enum.join(full_args, " ")}")

    cmd_opts = [stderr_to_stdout: true] ++ opts

    case System.cmd(command, full_args, cmd_opts) do
      {_output, 0} ->
        Logger.debug("Successfully formatted #{path}")
        :ok

      {output, exit_code} ->
        error_msg = "Formatter failed (exit #{exit_code}): #{String.trim(output)}"
        Logger.warning(error_msg)
        {:error, error_msg}
    end
  rescue
    e in ErlangError ->
      if e.original == :enoent do
        Logger.warning("Formatter command '#{command}' not found")
        {:error, "Formatter '#{command}' not available"}
      else
        Logger.error("Formatter error: #{Exception.message(e)}")
        {:error, Exception.message(e)}
      end

    e ->
      Logger.error("Formatter error: #{Exception.message(e)}")
      {:error, Exception.message(e)}
  end

  defp find_project_root(path, marker_file) do
    path
    |> Path.expand()
    |> Path.dirname()
    |> find_project_root_recursive(marker_file)
  end

  defp find_project_root_recursive("/", _marker_file), do: nil

  defp find_project_root_recursive(dir, marker_file) do
    marker_path = Path.join(dir, marker_file)

    if File.exists?(marker_path) do
      dir
    else
      parent = Path.dirname(dir)
      find_project_root_recursive(parent, marker_file)
    end
  end

  defp command_exists?(command) do
    case System.cmd("which", [command], stderr_to_stdout: true) do
      {_output, 0} -> true
      _ -> false
    end
  rescue
    _ -> false
  end
end
