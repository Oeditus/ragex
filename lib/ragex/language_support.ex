defmodule Ragex.LanguageSupport do
  @moduledoc """
  Shared language detection, adapter resolution, and parsing utilities.

  Consolidates duplicated `detect_language/1`, `get_adapter/1`, `parse_document/3`,
  and `find_source_files/2` helpers that were previously copy-pasted across
  Security, Smells, BusinessLogic, MetastaticBridge, Semantic, and other modules.

  ## Supported Languages

  - `:elixir` -- `.ex`, `.exs`
  - `:erlang` -- `.erl`, `.hrl`
  - `:lfe` -- `.lfe`
  - `:python` -- `.py`
  - `:ruby` -- `.rb`
  - `:haskell` -- `.hs`, `.lhs`
  - `:javascript` -- `.js`, `.jsx`, `.mjs`, `.cjs`
  - `:typescript` -- `.ts`, `.tsx`
  - `:java` -- `.java`
  - `:rust` -- `.rs`
  - `:go` -- `.go`
  - `:cpp` -- `.cpp`, `.cxx`, `.cc`, `.hpp`, `.hxx`, `.ipp`, `.hh`, `.h`
  - `:dart` -- `.dart`
  - `:sql` -- `.sql`
  - `:cure` -- `.cure`
  - `:agda` -- `.agda`, `.lagda`
  - `:markdown` -- `.md`, `.markdown`

  LFE (Lisp-Flavoured Erlang) is a first-class Metastatic language since
  Metastatic 0.40. Unlike the subprocess-bridged adapters (Haskell, Python,
  JavaScript) it parses in-process through LFE's own reader, so it is the
  cheapest adapter in the library. The LFE toolchain is not part of OTP:
  `Metastatic.Adapters.Lfe.parse/1` returns `{:error, reason}` (never raises)
  when it is unavailable, and Ragex then falls back to the native analyzer path
  like it does for any other parse failure. LFE is flagged `experimental` in
  the registry, exactly as Metastatic advertises it.

  Markdown is a first-class Metastatic language (since Metastatic 0.35): it is
  parsed into NL-MetaAST, so prose linting, readability metrics and semantic
  enrichment apply to documentation exactly as they do to code. Ragex treats
  Markdown as a *documentation* language rather than a source language -- see
  `documentation_language?/1` -- so documentation is discoverable and
  analyzable, but it is kept out of code-only passes (dead code, duplication,
  refactoring) that assume callable entities.

  Ruby round-trips through MetaAST since Metastatic 0.44: a qualified call
  carries its receiver in the `:receiver` meta key (so `User.find_by(id: 1)`
  resolves to `User`, not to a module literally named `obj`), and `case/when`,
  `begin/rescue/ensure` and module mixins reify instead of raising. That is what
  makes `Ragex.Editor.Refactor` usable on `.rb` files.

  Erlang round-trips through MetaAST since Metastatic 0.45: `Erlang.FromMeta`
  reifies modules, functions, imports/exports, maps, lambdas and `try/catch`,
  and `Erlang.unparse/1` prints full Erlang forms, making `Ragex.Editor.Refactor`
  usable on `.erl` files as well. Adapter toolchain availability can be probed
  uniformly via `available?/1` (backed by `Metastatic.Adapter.available?/1`).

  C++ is a first-class Metastatic language since Metastatic 0.47
  (`Metastatic.Adapters.Cpp`, libclang subprocess bridge with an in-process
  `FromMeta` unparser). `Ragex.Editor.Validators.Cpp` provides syntax-only
  validation via `clang++`/`g++`/`c++`, and `MetaASTExtractor` /
  `Refactor.MetaAST` handle C++ method-call `:attribute_access` receivers,
  `::`-qualified calls, and class constructors/destructors.

  Cure is aligned with Cure v0.40.0 via Metastatic 0.48 (`Metastatic.Adapters.Cure`),
  supporting lossless round-tripping of Cure v0.37-v0.40 syntax (`const`/`local const`,
  `termination_by`/`decreasing_by`, `obtain`, `conv lhs/rhs`, `induction ... generalizing`,
  fenced `### ... ###` doc comments, stacked decorators, graded/implicit parameters,
  `public use`, multi-use `use Std.{...}`, operator placeholder lambdas, and destructuring
  parameters). `Ragex.Plugins.Languages.Cure` is registered by default and exposes
  Cure's 8 MCP tools (`compile_cure`, `parse_cure`, `type_check_cure`, `validate_syntax`,
  `get_syntax_help`, `get_stdlib_docs`, `get_proof_state`, `try_tactic`) plus `cure_doctor`.

  Dart (and Flutter) is a first-class Metastatic language since Metastatic 0.48
  (`Metastatic.Adapters.Dart`, `package:analyzer` subprocess bridge compiled to a
  cached kernel snapshot with `package:dart_style` unparsing). It is flagged
  `experimental` in the registry (requiring the Dart SDK) and keeps its `scip-dart`
  entry for precise cross-file symbol indexing. `Ragex.Editor.Validators.Dart`
  validates syntax and types via `dart analyze --format=machine`,
  `Ragex.Editor.Formatter` formats with `dart format`, `MetaASTExtractor` extracts
  imports/exports/parts, static class receivers, and Flutter widget classifications
  (via `Metastatic.Adapters.Dart.Flutter`), and `Refactor.MetaAST` renames Dart
  functions, methods, classes, constructors, superclasses, and type annotations.

  Metastatic 0.49 consolidates the canonical MetaAST to 52 node types across all
  adapters (merging `:collection`, `:return`, `:try_catch`, `:rescue_clause`, and
  JS `:template_string` literals into `:list`, `:early_return`,
  `:exception_handling`, `:match_arm`, and `:string_interpolation`, and promoting
  Agda fixity/imports, C++ labels, Python `await`, and Ruby `yield`/splats out of
  `:language_specific`).

  ## Usage

      alias Ragex.LanguageSupport

      language = LanguageSupport.detect_language("lib/my_module.ex")
      # => :elixir

      {:ok, adapter} = LanguageSupport.get_adapter(:elixir)
      # => {:ok, Metastatic.Adapters.Elixir}

      {:ok, doc} = LanguageSupport.parse_document(source, :elixir)
  """

  alias Metastatic.{Adapter, Document}
  alias Ragex.Cure.Loader, as: CureLoader
  alias Ragex.Plugin.LanguageRunner

  # Language metadata (extensions, adapters, documentation flags) lives in
  # `Ragex.Languages`, which derives it from `Metastatic.Languages`. This module
  # keeps only the parsing helpers and delegates detection/lookup there.
  @type language :: atom() | :unknown

  @doc """
  Detects language from a file path extension.

  ## Examples

      iex> Ragex.LanguageSupport.detect_language("lib/my_module.ex")
      :elixir

      iex> Ragex.LanguageSupport.detect_language("script.py")
      :python

      iex> Ragex.LanguageSupport.detect_language("unknown.xyz")
      :unknown
  """
  @spec detect_language(String.t()) :: language()
  defdelegate detect_language(path), to: Ragex.Languages

  @doc """
  Returns the Metastatic adapter module for a language.

  ## Examples

      iex> Ragex.LanguageSupport.get_adapter(:elixir)
      {:ok, Metastatic.Adapters.Elixir}

      iex> Ragex.LanguageSupport.get_adapter(:javascript)
      {:ok, Metastatic.Adapters.JavaScript}
  """
  @spec get_adapter(language()) :: {:ok, module()} | {:error, {:unsupported_language, language()}}
  defdelegate get_adapter(language), to: Ragex.Languages

  @doc """
  Parses source code into a `Metastatic.Document` via the appropriate adapter.

  ## Parameters

  - `content` -- source code string
  - `language` -- language atom (or auto-detect via `:path` option)
  - `opts` -- keyword options
    - `:path` -- file path for auto-detection (used only if `language` is not provided)

  ## Examples

      {:ok, doc} = LanguageSupport.parse_document(source, :elixir)
  """
  @spec parse_document(String.t(), language(), keyword()) ::
          {:ok, Document.t()} | {:error, term()}
  def parse_document(content, language, opts \\ [])

  def parse_document(content, :cure, opts) when is_binary(content) do
    _ = CureLoader.ensure_loaded()
    do_parse_document(content, :cure, Keyword.put_new(opts, :preserve_comments, false))
  end

  def parse_document(content, language, opts)
      when is_binary(content) and language in [:javascript, :typescript] do
    case parse_vendored_js(content, language, opts) do
      {:ok, %Document{} = doc} ->
        {:ok, doc}

      _ ->
        do_parse_document(content, language, opts)
    end
  end

  def parse_document(content, language, opts) when is_binary(content) do
    do_parse_document(content, language, opts)
  end

  defp do_parse_document(content, language, opts) do
    with {:ok, adapter} <- get_adapter(language) do
      # Ensure Metastatic's semantic OpKind pattern tables are populated
      # (idempotent and cheap via `:persistent_term` guard).
      _ = ensure_semantic_patterns()

      res =
        if function_exported?(adapter, :abstract, 3) do
          # credo:disable-for-next-line Credo.Check.Refactor.Apply
          apply(adapter, :abstract, [content, language, opts])
        else
          Adapter.abstract(adapter, content, language)
        end

      case res do
        {:ok, %Document{} = doc} ->
          # Language plugins get a chance to repair or enrich the document
          # before any analyzer consumes it. The runner never fails: a broken
          # plugin degrades to an unmodified document rather than a lost file.
          {:ok, LanguageRunner.post_process(doc, language, opts)}

        {:error, _} = error ->
          error
      end
    end
  end

  @doc """
  Parses a file into a `Metastatic.Document`.

  Reads the file, detects the language, and parses.

  ## Options

  - `:language` -- override language detection (default: auto-detect from extension)

  ## Examples

      {:ok, doc} = LanguageSupport.parse_file("lib/my_module.ex")
  """
  @spec parse_file(String.t(), keyword()) :: {:ok, Document.t()} | {:error, term()}
  def parse_file(path, opts \\ []) do
    language = Keyword.get(opts, :language, detect_language(path))

    with {:ok, content} <- File.read(path) do
      parse_document(content, language)
    end
  end

  @default_exclude_patterns [
    "node_modules",
    ".git",
    ".hg",
    ".svn",
    "_build",
    "_build_hex",
    "deps",
    "deps_hex",
    "target",
    "dist",
    "build",
    "coverage",
    ".elixir_ls",
    "__pycache__",
    ".pytest_cache",
    ".mypy_cache",
    ".bundle",
    "vendor"
  ]

  @doc "Returns default directory exclusion patterns."
  @spec default_exclude_patterns() :: [String.t()]
  def default_exclude_patterns, do: @default_exclude_patterns

  @doc """
  Checks if a file path should be excluded based on relative path components
  from the root directory and configured exclusion patterns.
  """
  @spec should_exclude?(String.t(), String.t(), [String.t()]) :: boolean()
  def should_exclude?(file_path, root_dir, exclude_patterns \\ @default_exclude_patterns) do
    rel_path = Path.relative_to(file_path, root_dir)
    segments = Path.split(rel_path)

    Enum.any?(segments, fn segment ->
      segment in exclude_patterns or
        (String.starts_with?(segment, ".") and segment not in [".", ".."])
    end)
  end

  @doc """
  Finds supported source files in a directory.

  ## Options

  - `:recursive` -- recursively search subdirectories (default: `true`)
  - `:metastatic_only` -- only include languages with Metastatic adapters (default: `false`)
  - `:exclude_patterns` -- patterns/directories to exclude (default: common build/deps dirs)
  - `:include_documentation` -- include documentation languages such as Markdown
    (default: `true`). Pass `false` for code-only passes (dead code, duplication,
    refactoring) that assume callable entities.

  ## Examples

      {:ok, files} = LanguageSupport.find_source_files("lib/")
      {:ok, files} = LanguageSupport.find_source_files("lib/", metastatic_only: true)
      {:ok, code} = LanguageSupport.find_source_files("lib/", include_documentation: false)
  """
  @spec find_source_files(String.t(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def find_source_files(path, opts \\ []) do
    cond do
      File.regular?(path) ->
        {:ok, [path]}

      File.dir?(path) ->
        recursive = Keyword.get(opts, :recursive, true)
        metastatic_only = Keyword.get(opts, :metastatic_only, false)
        exclude_patterns = Keyword.get(opts, :exclude_patterns, @default_exclude_patterns)

        extensions =
          if metastatic_only do
            Ragex.Languages.metastatic_extensions()
          else
            Ragex.Languages.supported_extensions()
          end

        extensions =
          if Keyword.get(opts, :include_documentation, true) do
            extensions
          else
            Enum.reject(extensions, &documentation_extension?/1)
          end

        glob = Enum.map_join(extensions, ",", &String.trim_leading(&1, "."))

        pattern =
          if recursive do
            Path.join([path, "**", "*.{#{glob}}"])
          else
            Path.join([path, "*.{#{glob}}"])
          end

        files =
          Path.wildcard(pattern)
          |> Enum.reject(&should_exclude?(&1, path, exclude_patterns))

        {:ok, files}

      true ->
        {:error, {:not_found, path}}
    end
  rescue
    e -> {:error, {:wildcard_failed, e}}
  end

  @doc """
  Returns the list of all supported file extensions.
  """
  @spec supported_extensions() :: [String.t()]
  defdelegate supported_extensions(), to: Ragex.Languages

  @doc """
  Returns the list of file extensions with Metastatic adapter support.
  """
  @spec metastatic_extensions() :: [String.t()]
  defdelegate metastatic_extensions(), to: Ragex.Languages

  @doc """
  Returns whether a language has a Metastatic adapter.
  """
  @spec has_adapter?(language()) :: boolean()
  defdelegate has_adapter?(language), to: Ragex.Languages

  @doc """
  Returns whether the Metastatic adapter toolchain for `language` is available
  in the current environment.
  """
  @spec available?(language()) :: boolean()
  defdelegate available?(language), to: Ragex.Languages

  @doc """
  Returns whether a language describes documents rather than executable code.

  Documentation languages (currently `:markdown`) are fully parseable and
  analyzable -- prose linting, readability and semantic enrichment all apply --
  but they define no callable entities. Passes that reason about calls,
  definitions or refactorings must skip them.

  ## Examples

      iex> Ragex.LanguageSupport.documentation_language?(:markdown)
      true

      iex> Ragex.LanguageSupport.documentation_language?(:elixir)
      false
  """
  @spec documentation_language?(language()) :: boolean()
  defdelegate documentation_language?(language), to: Ragex.Languages

  @doc """
  Returns whether a file path points at a documentation-language file.

  ## Examples

      iex> Ragex.LanguageSupport.documentation_file?("README.md")
      true

      iex> Ragex.LanguageSupport.documentation_file?("lib/my_module.ex")
      false
  """
  @spec documentation_file?(String.t()) :: boolean()
  defdelegate documentation_file?(path), to: Ragex.Languages

  @doc """
  Returns whether a file extension belongs to a documentation language.

  ## Examples

      iex> Ragex.LanguageSupport.documentation_extension?(".md")
      true

      iex> Ragex.LanguageSupport.documentation_extension?(".ex")
      false
  """
  @spec documentation_extension?(String.t()) :: boolean()
  defdelegate documentation_extension?(extension), to: Ragex.Languages

  @semantic_ready_key {__MODULE__, :semantic_ready}

  @doc """
  Ensures Metastatic's semantic operation patterns are registered.

  Delegates to `Metastatic.Semantic.ensure_registered/0` (guarded by a
  `:persistent_term` flag so repeated calls on the parse hot path are a single
  lookup).
  """
  @spec ensure_semantic_patterns() :: :ok
  def ensure_semantic_patterns do
    if :persistent_term.get(@semantic_ready_key, false) do
      :ok
    else
      :ok = Metastatic.Semantic.ensure_registered()
      :persistent_term.put(@semantic_ready_key, true)
      :ok
    end
  end

  @doc """
  Clears the `ensure_semantic_patterns/0` guard so the next call re-registers.

  Intended for tests that clear Metastatic's pattern tables.
  """
  @spec reset_semantic_patterns() :: :ok
  def reset_semantic_patterns do
    :persistent_term.erase(@semantic_ready_key)
    :ok
  end

  defp parse_vendored_js(content, language, _opts) do
    parser_script = vendored_js_parser_path()
    node_bin = find_executable("node")

    if parser_script && File.exists?(parser_script) && node_bin != nil do
      parser_dir = Path.dirname(parser_script)
      _ = ensure_js_dependencies(parser_dir)

      temp_path =
        Path.join(
          System.tmp_dir!(),
          "ragex_js_#{System.unique_integer([:positive, :monotonic])}.js"
        )

      File.write!(temp_path, content)

      try do
        case System.cmd(node_bin, [parser_script, temp_path],
               cd: parser_dir,
               env: subprocess_env(parser_dir),
               stderr_to_stdout: true
             ) do
          {output, 0} ->
            decode_vendored_js_output(output, language, content)

          {err_output, exit_code} ->
            {:error, {:node_error, exit_code, err_output}}
        end
      rescue
        e -> {:error, {:exception, Exception.message(e)}}
      after
        File.rm(temp_path)
      end
    else
      {:error, :vendored_parser_unavailable}
    end
  end

  defp decode_vendored_js_output(output, language, content) do
    case Ragex.JSON.decode(output) do
      {:ok, %{"ok" => true, "ast" => ast}} ->
        adapter =
          if language == :typescript,
            do: Metastatic.Adapters.TypeScript,
            else: Metastatic.Adapters.JavaScript

        case adapter.to_meta(ast) do
          {:ok, meta_ast, metadata} ->
            {:ok, Document.new(meta_ast, language, metadata, content)}

          error ->
            error
        end

      {:ok, %{"ok" => false, "error" => error}} ->
        {:error, format_js_error(error)}

      {:error, reason} ->
        {:error, {:json_decode_error, reason}}
    end
  end

  @doc false
  @spec ensure_js_dependencies(String.t()) :: :ok | {:error, term()}
  def ensure_js_dependencies(parser_dir) when is_binary(parser_dir) do
    local_babel = Path.join([parser_dir, "node_modules", "@babel", "parser"])
    home = System.user_home() || ""

    global_babel =
      Path.join([
        home,
        ".local",
        "share",
        "mise",
        "installs",
        "node",
        "latest",
        "lib",
        "node_modules",
        "@babel",
        "parser"
      ])

    npm_bin = find_executable("npm")

    cond do
      File.exists?(local_babel) or File.exists?(global_babel) ->
        :ok

      npm_bin != nil and File.dir?(parser_dir) ->
        case System.cmd(npm_bin, ["install", "--no-audit", "--no-fund"],
               cd: parser_dir,
               env: subprocess_env(parser_dir),
               stderr_to_stdout: true
             ) do
          {_, 0} -> :ok
          {err, code} -> {:error, {:npm_install_failed, code, err}}
        end

      true ->
        {:error, :npm_unavailable}
    end
  end

  @doc false
  @spec find_executable(String.t()) :: String.t() | nil
  def find_executable(name) when is_binary(name) do
    case System.find_executable(name) do
      path when is_binary(path) ->
        path

      nil ->
        home = System.user_home() || ""

        [
          Path.join([home, ".local", "share", "mise", "shims", name]),
          Path.join([home, ".local", "bin", name]),
          Path.join(["/usr", "local", "bin", name]),
          Path.join(["/usr", "bin", name])
        ]
        |> Enum.find(&(File.exists?(&1) and not File.dir?(&1)))
    end
  end

  @doc false
  @spec subprocess_env(String.t() | nil) :: [{String.t(), String.t()}]
  def subprocess_env(parser_dir \\ nil) do
    home = System.user_home() || ""
    mise_shims = Path.join([home, ".local", "share", "mise", "shims"])
    local_bin = Path.join([home, ".local", "bin"])
    current_path = System.get_env("PATH") || "/usr/local/bin:/usr/bin:/bin"

    augmented_path =
      [mise_shims, local_bin, current_path]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(":")

    local_node_modules = if parser_dir, do: Path.join(parser_dir, "node_modules"), else: nil

    mise_node_modules =
      Path.join([
        home,
        ".local",
        "share",
        "mise",
        "installs",
        "node",
        "latest",
        "lib",
        "node_modules"
      ])

    node_path =
      [local_node_modules, System.get_env("NODE_PATH"), mise_node_modules]
      |> Enum.reject(&(is_nil(&1) or &1 == ""))
      |> Enum.join(":")

    [{"PATH", augmented_path}, {"NODE_PATH", node_path}]
  end

  defp vendored_js_parser_path do
    priv_dir =
      try do
        Application.app_dir(:ragex, "priv")
      rescue
        _ -> "priv"
      end

    candidate = Path.join([priv_dir, "parsers", "javascript", "parser.js"])

    if File.exists?(candidate) do
      candidate
    else
      alt = Path.join([priv_dir, "js_parser", "parser.js"])
      if File.exists?(alt), do: alt, else: nil
    end
  end

  defp format_js_error(%{"msg" => msg, "lineno" => line, "col" => col}) do
    "SyntaxError at line #{line}: #{msg} (#{line}:#{col})"
  end

  defp format_js_error(error), do: inspect(error)
end
