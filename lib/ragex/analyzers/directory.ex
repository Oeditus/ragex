defmodule Ragex.Analyzers.Directory do
  @moduledoc """
  Analyzes entire directories recursively, detecting and analyzing files
  based on their extensions.

  This module provides batch analysis capabilities for entire projects.
  """

  alias Ragex.Analyzers.Metastatic, as: MetastaticAnalyzer
  alias Ragex.CLI.Progress
  alias Ragex.Cure.Loader, as: CureLoader
  alias Ragex.Embeddings.{Bumblebee, FileTracker, Helper}
  alias Ragex.Graph.Store
  alias Ragex.Languages
  alias Ragex.LanguageSupport
  alias Ragex.MCP.Server

  require Logger

  @doc """
  Analyzes all supported files in a directory recursively.

  Returns a summary of analyzed files and any errors encountered.

  ## Options

  - `:max_depth` - Maximum directory depth (default: 10)
  - `:exclude_patterns` - Patterns to exclude (default: common build dirs)
  - `:incremental` - Enable incremental updates (default: true)
  - `:force_refresh` - Force full refresh even if unchanged (default: false)
  - `:notify` - Send MCP progress notifications (default: true)
  - `:timeout` - Per-file analysis timeout in ms (default: 300_000 = 5 min)
  - `:max_concurrency` - Max parallel file analyses (default: 4)
  - `:generate_embeddings` - Generate embeddings when the model is ready (default: true)
  - `:load_project` - Switch the store to `path` as the active project,
    clearing previously loaded graph data first (default: true). Pass
    `false` when batch-analyzing several independent directories that
    should accumulate into the same graph instead of replacing each other
    (e.g. `:auto_analyze_dirs`).
  """
  @spec analyze_directory(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def analyze_directory(path, opts \\ []) do
    with :ok <- load_project(path, opts) do
      do_analyze_directory(path, opts)
    end
  end

  @doc """
  Lists supported source files without analyzing them or accessing the graph.

  In Git repositories, includes tracked files and non-ignored untracked files.
  Git handles nested ignore files, negated patterns and repository-local/global
  exclusions. Deleted tracked files are omitted. Outside Git repositories, or
  when Git is unavailable, falls back to recursive filesystem discovery.

  Supports `:max_depth` (default: 10) and `:exclude_patterns`, in addition to the
  standard build/dependency directory exclusions. Returns absolute paths.
  """
  @spec discover_files(String.t(), keyword()) :: [String.t()]
  def discover_files(path, opts \\ []) do
    path = Path.expand(path)
    max_depth = Keyword.get(opts, :max_depth, 10)
    patterns = Enum.uniq(default_exclude_patterns() ++ Keyword.get(opts, :exclude_patterns, []))

    case git_source_files(path) do
      {:ok, paths} ->
        paths
        |> Enum.uniq()
        |> Enum.filter(fn relative_path ->
          full_path = Path.join(path, relative_path)

          length(Path.split(relative_path)) - 1 <= max_depth and
            supported_file?(full_path) and
            not should_exclude?(full_path, patterns, path) and File.regular?(full_path)
        end)
        |> Enum.map(&Path.join(path, &1))

      :error ->
        patterns = Enum.uniq(patterns ++ load_gitignore_patterns(path))
        find_files_recursive(path, 0, max_depth, patterns, [], path)
    end
  end

  @doc """
  Analyzes multiple files and stores results in the graph.

  ## Options

  - `:incremental` - Skip unchanged files (default: true)
  - `:force_refresh` - Force analysis even if unchanged (default: false)
  - `:notify` - Send MCP progress notifications (default: true)
  - `:timeout` - Per-file analysis timeout in ms (default: 300_000 = 5 min)
  - `:max_concurrency` - Max parallel file analyses (default: 4)
  - `:generate_embeddings` - Generate embeddings when the model is ready (default: true)
  - `:persist` - Save successful analysis to the active project cache (default: true)
  """
  @spec analyze_files([String.t()], keyword()) :: {:ok, map()}
  def analyze_files(file_paths, opts \\ []) when is_list(file_paths) do
    incremental = Keyword.get(opts, :incremental, true)
    force_refresh = Keyword.get(opts, :force_refresh, false)
    notify = Keyword.get(opts, :notify, true)
    timeout = Keyword.get(opts, :timeout, 300_000)
    max_concurrency = Keyword.get(opts, :max_concurrency, 4)

    # Filter out unsupported file types (e.g. markdown docs, binary assets)
    file_paths = Enum.filter(file_paths, &supported_file?/1)

    # Filter files based on incremental mode
    {files_to_analyze, skipped_files} =
      if incremental and not force_refresh do
        filter_changed_files(file_paths)
      else
        {file_paths, []}
      end

    # Skip files whose language has neither an available Metastatic parser
    # toolchain nor a native fallback analyzer (checked once per language).
    {files_to_analyze, unavailable_files} = filter_analyzable_files(files_to_analyze)
    skipped_files = skipped_files ++ unavailable_files

    if notify do
      notify_progress("analysis_start", %{
        total: length(file_paths),
        to_analyze: length(files_to_analyze),
        skipped: length(skipped_files)
      })
    end

    total_to_analyze = length(files_to_analyze)
    t0 = System.monotonic_time(:millisecond)
    generate_embeddings = Keyword.get(opts, :generate_embeddings, true)

    Logger.info("Analyzing #{total_to_analyze} files (concurrency=#{max_concurrency})")

    results =
      Task.Supervisor.async_stream_nolink(
        Ragex.TaskSupervisor,
        files_to_analyze,
        fn file -> analyze_and_store_file(file, generate_embeddings: generate_embeddings) end,
        max_concurrency: max_concurrency,
        timeout: timeout,
        on_timeout: :kill_task
      )
      |> Stream.with_index(1)
      |> Enum.map(fn
        {{:ok, {:ok, result}}, index} ->
          elapsed = div(System.monotonic_time(:millisecond) - t0, 1000)
          basename = Path.basename(result.file)

          Progress.bar(index, total_to_analyze,
            label: "#{basename} (#{elapsed}s)",
            width: 30
          )

          if notify do
            notify_progress("analysis_file", %{
              current: index,
              total: total_to_analyze,
              file: result.file,
              status: result.status
            })
          end

          {:ok, result}

        {{:ok, {:error, {file, reason}}}, index} ->
          elapsed = div(System.monotonic_time(:millisecond) - t0, 1000)
          basename = Path.basename(file)
          short_reason = reason |> inspect() |> String.slice(0, 60)

          Progress.bar(index, total_to_analyze,
            label: "FAIL #{basename} (#{elapsed}s)",
            width: 30
          )

          Logger.warning("[#{index}/#{total_to_analyze}] #{basename}: #{short_reason}")
          {:error, {file, reason}}

        {{:exit, reason}, index} ->
          elapsed = div(System.monotonic_time(:millisecond) - t0, 1000)
          file = Enum.at(files_to_analyze, index - 1, "unknown")
          basename = Path.basename(file)
          label = if reason == :timeout, do: "TIMEOUT", else: "CRASH"

          Progress.bar(index, total_to_analyze,
            label: "#{label} #{basename} (#{elapsed}s)",
            width: 30
          )

          Logger.warning(
            "[#{index}/#{total_to_analyze}] #{label} #{basename}: #{inspect(reason)}"
          )

          {:error, {file, {:task_exit, reason}}}
      end)

    success_count = Enum.count(results, &match?({:ok, _}, &1))
    error_count = Enum.count(results, &match?({:error, _}, &1))
    skipped_count = length(skipped_files)

    errors =
      results
      |> Enum.filter(&match?({:error, _}, &1))
      |> Enum.map(fn
        {:error, {file, reason}} -> %{file: file, reason: reason}
        {:error, reason} -> %{file: "unknown", reason: reason}
      end)

    if notify do
      notify_progress("analysis_complete", %{
        total: length(file_paths),
        analyzed: length(files_to_analyze),
        success: success_count,
        errors: error_count
      })
    end

    if success_count > 0 and Keyword.get(opts, :persist, true) do
      Store.save_cache()
    else
      Store.sync()
    end

    {:ok,
     %{
       total: length(file_paths),
       analyzed: length(files_to_analyze),
       skipped: skipped_count,
       success: success_count,
       errors: error_count,
       error_details: errors,
       graph_stats: Store.stats()
     }}
  end

  # Private functions

  defp load_project(path, opts) do
    if Keyword.get(opts, :load_project, true), do: Store.load_project(path), else: :ok
  end

  defp do_analyze_directory(path, opts) do
    incremental = Keyword.get(opts, :incremental, true)
    force_refresh = Keyword.get(opts, :force_refresh, false)
    notify = Keyword.get(opts, :notify, true)
    timeout = Keyword.get(opts, :timeout, 300_000)
    max_concurrency = Keyword.get(opts, :max_concurrency, 4)
    watch = Keyword.get(opts, :watch, true)
    generate_embeddings = Keyword.get(opts, :generate_embeddings, true)

    if watch and File.dir?(path) do
      Ragex.Watcher.watch_directory(path)
    end

    {result, scip_updated?} =
      case File.stat(path) do
        {:ok, %File.Stat{type: :directory}} ->
          if force_refresh and Keyword.get(opts, :load_project, true) do
            Store.reset_project(path)
          end

          if notify do
            notify_progress("analysis_scanning", %{stage: "scanning_directory", path: path})
          end

          scip_updated? =
            if Application.get_env(:ragex, :enable_auto_scip, true) do
              if notify do
                notify_progress("analysis_scip", %{stage: "scip_indexing", path: path})
              end

              auto_index_scip(path, generate_embeddings and Bumblebee.ready?())
            else
              false
            end

          files = discover_files(path, opts)

          result =
            analyze_files(files,
              incremental: incremental,
              force_refresh: force_refresh,
              notify: notify,
              timeout: timeout,
              max_concurrency: max_concurrency,
              generate_embeddings: generate_embeddings,
              persist: false
            )

          {result, scip_updated?}

        {:ok, %File.Stat{type: :regular}} ->
          result =
            analyze_files([path],
              incremental: incremental,
              force_refresh: force_refresh,
              notify: notify,
              timeout: timeout,
              max_concurrency: max_concurrency,
              generate_embeddings: generate_embeddings,
              persist: false
            )

          {result, false}

        {:error, reason} ->
          {{:error, {:file_error, reason}}, false}
      end

    case result do
      {:ok, %{success: success}} when success > 0 or scip_updated? ->
        Store.save_cache(path)
        result

      _ ->
        result
    end
  end

  defp git_source_files(path) do
    with git when is_binary(git) <- System.find_executable("git"),
         {output, 0} <-
           System.cmd(
             git,
             [
               "-C",
               path,
               "ls-files",
               "--cached",
               "--others",
               "--exclude-standard",
               "-z",
               "--",
               "."
             ],
             stderr_to_stdout: true
           ) do
      {:ok, String.split(output, <<0>>, trim: true)}
    else
      _ -> :error
    end
  rescue
    ErlangError -> :error
  end

  # credo:disable-for-next-line
  defp find_files_recursive(_path, depth, max_depth, _exclude, acc, _root)
       when depth > max_depth do
    acc
  end

  # credo:disable-for-next-line
  defp find_files_recursive(path, depth, max_depth, exclude_patterns, acc, root_path) do
    if should_exclude?(path, exclude_patterns, root_path) do
      acc
    else
      case File.ls(path) do
        {:ok, entries} ->
          Enum.reduce(entries, acc, fn entry, acc_inner ->
            full_path = Path.join(path, entry)

            cond do
              should_exclude?(full_path, exclude_patterns, root_path) ->
                acc_inner

              File.dir?(full_path) ->
                find_files_recursive(
                  full_path,
                  depth + 1,
                  max_depth,
                  exclude_patterns,
                  acc_inner,
                  root_path
                )

              supported_file?(full_path) ->
                [full_path | acc_inner]

              true ->
                acc_inner
            end
          end)

        {:error, _reason} ->
          acc
      end
    end
  end

  defp should_exclude?(path, patterns, root_path) do
    basename = Path.basename(path)

    cond do
      exclusion_checker(basename, patterns) ->
        true

      is_binary(root_path) and root_path != path ->
        rel_path = Path.relative_to(path, root_path)
        parts = Path.split(rel_path)

        Enum.any?(parts, &exclusion_checker(&1, patterns)) or
          Enum.any?(patterns, fn pattern ->
            if String.contains?(pattern, "*") or String.contains?(pattern, "?") do
              matches_glob?(basename, pattern) or matches_glob?(rel_path, pattern)
            else
              false
            end
          end)

      true ->
        false
    end
  end

  defp matches_glob?(string, pattern) do
    regex_str =
      "^" <>
        (pattern
         |> Regex.escape()
         |> String.replace("\\*", ".*")
         |> String.replace("\\?", ".")) <> "$"

    case Regex.compile(regex_str) do
      {:ok, regex} -> Regex.match?(regex, string)
      _ -> false
    end
  end

  # credo:disable-for-next-line
  defp exclusion_checker(basename, patterns, else_clause \\ fn -> false end) do
    cond do
      basename in patterns -> true
      match?(<<".", non_dot::utf8, _::utf8, _::binary>> when non_dot != ?., basename) -> true
      true -> else_clause.()
    end
  end

  # Documentation languages (Markdown) are parseable but define no callable
  # entities, so they are not "source" for the purposes of directory analysis.
  # They remain reachable through `Ragex.LanguageSupport.find_source_files/2`,
  # which includes them unless `include_documentation: false` is passed.
  defp supported_file?(path) do
    Path.extname(path) in LanguageSupport.supported_extensions() and
      not LanguageSupport.documentation_file?(path)
  end

  defp filter_changed_files(file_paths) do
    file_paths
    |> Enum.split_with(fn file_path ->
      case FileTracker.has_changed?(file_path) do
        # New file, needs analysis
        {:new, _} -> true
        # Changed file, needs re-analysis
        {:changed, _} -> true
        # Deleted file, skip
        {:deleted, _} -> false
        # Unchanged, skip
        {:unchanged, _} -> false
      end
    end)
  end

  defp filter_analyzable_files([]), do: {[], []}

  defp filter_analyzable_files(file_paths) do
    availability =
      file_paths
      |> Enum.map(&LanguageSupport.detect_language/1)
      |> Enum.uniq()
      |> Map.new(fn lang -> {lang, language_analyzable?(lang)} end)

    {analyzable, unavailable} =
      Enum.split_with(file_paths, fn path ->
        Map.get(availability, LanguageSupport.detect_language(path), false)
      end)

    if unavailable != [] do
      unavailable
      |> Enum.group_by(&LanguageSupport.detect_language/1)
      |> Enum.each(fn {lang, files} ->
        Logger.info(
          "Skipping #{length(files)} #{inspect(lang)} file(s): parser toolchain unavailable"
        )
      end)
    end

    {analyzable, unavailable}
  end

  defp language_analyzable?(language) do
    cond do
      Languages.native_analyzer(language) != nil ->
        true

      language == :cure ->
        Languages.available?(:cure) or CureLoader.find_executable() != nil

      true ->
        Languages.available?(language)
    end
  end

  defp analyze_and_store_file(file_path, opts) do
    case analyze_file(file_path) do
      {:ok, analysis} ->
        store_analysis(analysis)

        if Keyword.get(opts, :generate_embeddings, true) and Bumblebee.ready?() do
          # Avoid per-entity database lookups when embeddings cannot be generated.
          entity_pairs = build_entity_pairs(analysis)
          stale = FileTracker.stale_entities_for_file(file_path, entity_pairs)

          embed_opts =
            if MapSet.size(stale) == length(entity_pairs) do
              []
            else
              [only: stale]
            end

          case Helper.generate_and_store_embeddings(analysis, embed_opts) do
            :ok ->
              # Persist the new hashes so unchanged functions are skipped next time
              FileTracker.record_entity_hashes(file_path, entity_pairs)

            {:error, _reason} ->
              :ok
          end
        end

        FileTracker.track_file(file_path, analysis)
        {:ok, %{file: file_path, status: :success}}

      {:error, reason} ->
        {:error, {file_path, reason}}
    end
  rescue
    e ->
      Logger.warning("Error analyzing #{file_path}: #{Exception.message(e)}")
      {:error, {file_path, {:exception, e}}}
  catch
    kind, reason ->
      Logger.warning("Caught #{kind} analyzing #{file_path}: #{inspect(reason)}")
      {:error, {file_path, {kind, reason}}}
  end

  # Build {entity_id, body_text} pairs for all modules and functions so we can
  # hash their bodies and detect per-function changes between analysis runs.
  defp build_entity_pairs(%{modules: modules, functions: functions}) do
    module_pairs =
      Enum.map(modules, fn mod ->
        {mod.name, mod[:source] || mod[:doc] || inspect(mod.name)}
      end)

    function_pairs =
      Enum.map(functions, fn func ->
        id = {func.module, func.name, func.arity}
        body = func[:source] || func[:body] || func[:doc] || inspect(id)
        {id, body}
      end)

    module_pairs ++ function_pairs
  end

  defp analyze_file(file_path) do
    case File.read(file_path) do
      {:ok, content} ->
        content = sanitize_utf8(content)
        MetastaticAnalyzer.analyze(content, file_path)

      {:error, reason} ->
        {:error, {:file_read_error, reason}}
    end
  end

  # Ensures the binary is valid UTF-8. Files saved with legacy encodings
  # (e.g. Latin-1) contain bytes that are invalid UTF-8 and cause
  # `Code.string_to_quoted/2` to raise `UnicodeConversionError`.
  # We replace invalid byte sequences with the Unicode replacement character
  # (U+FFFD) so the parser can proceed without crashing.
  defp sanitize_utf8(binary) when is_binary(binary) do
    if String.valid?(binary) do
      binary
    else
      Logger.debug("Sanitizing non-UTF-8 content (replacing invalid bytes)")

      binary
      |> :unicode.characters_to_binary(:utf8)
      |> case do
        result when is_binary(result) ->
          result

        {:error, good, _rest} ->
          # Partial conversion succeeded up to `good`; fall back to byte-by-byte
          sanitize_utf8_bytes(binary, good)

        {:incomplete, good, _rest} ->
          sanitize_utf8_bytes(binary, good)
      end
    end
  end

  defp sanitize_utf8_bytes(<<>>, acc), do: acc

  defp sanitize_utf8_bytes(<<c::utf8, rest::binary>>, acc) do
    sanitize_utf8_bytes(rest, <<acc::binary, c::utf8>>)
  end

  defp sanitize_utf8_bytes(<<_byte, rest::binary>>, acc) do
    # Replace invalid byte with U+FFFD REPLACEMENT CHARACTER
    sanitize_utf8_bytes(rest, <<acc::binary, 0xEF, 0xBF, 0xBD>>)
  end

  defp store_analysis(%{modules: modules, functions: functions, calls: calls, imports: imports}) do
    # Prepare node items
    module_nodes = Enum.map(modules, fn module -> {:module, module.name, module} end)

    function_nodes =
      Enum.map(functions, fn func ->
        {:function, {func.module, func.name, func.arity}, func}
      end)

    Store.add_nodes(module_nodes ++ function_nodes)

    # Prepare edge items
    define_edges =
      Enum.map(functions, fn func ->
        {
          {:module, func.module},
          {:function, func.module, func.name, func.arity},
          :defines,
          []
        }
      end)

    call_edges =
      Enum.map(calls, fn call ->
        to_module = call.to_module || call.from_module

        {
          {:function, call.from_module, call.from_function, call.from_arity},
          {:function, to_module, call.to_function, call.to_arity},
          :calls,
          []
        }
      end)

    import_edges =
      Enum.map(imports, fn import ->
        {
          {:module, import.from_module},
          {:module, import.to_module},
          :imports,
          []
        }
      end)

    Store.add_edges(define_edges ++ call_edges ++ import_edges)
  end

  defp default_exclude_patterns do
    [
      "node_modules",
      ".git",
      ".hg",
      ".svn",
      "_build",
      "deps",
      "vendor",
      "third_party",
      "bower_components",
      "target",
      "dist",
      "build",
      "out",
      ".deps",
      ".libs",
      ".venv",
      "venv",
      "env",
      ".env",
      "coverage",
      ".elixir_ls",
      "__pycache__",
      ".pytest_cache",
      ".mypy_cache",
      ".bundle",
      "vendor/bundle",
      "tmp",
      ".ragex"
    ]
  end

  defp load_gitignore_patterns(project_path) do
    gitignore_path = Path.join(project_path, ".gitignore")

    if File.exists?(gitignore_path) do
      try do
        gitignore_path
        |> File.read!()
        |> String.split("\n")
        |> Enum.map(&String.trim/1)
        |> Enum.reject(fn line -> line == "" or String.starts_with?(line, "#") end)
        |> Enum.map(fn line ->
          line
          |> String.trim_leading("/")
          |> String.trim_trailing("/")
        end)
      rescue
        _ -> []
      end
    else
      []
    end
  end

  defp notify_progress(event, params) do
    # Send notification via MCP server if available
    if Process.whereis(Ragex.MCP.Server) do
      Server.send_notification("analyzer/progress", %{
        event: event,
        params: params,
        timestamp: DateTime.utc_now() |> DateTime.to_iso8601()
      })
    end
  end

  defp auto_index_scip(project_dir, generate_embeddings) do
    alias Ragex.Analyzers.SCIP.{Adapter, Indexer, Parser}

    {:ok, results} = Indexer.index_all(project_dir)

    Enum.reduce(results, false, fn
      {lang, {:ok, json}}, updated? ->
        Logger.info("SCIP: Auto-indexing of #{lang} succeeded, ingesting...")

        case Parser.parse(json, project_dir) do
          {:ok, analysis} ->
            Adapter.ingest(analysis, generate_embeddings: generate_embeddings)
            true

          {:error, err} ->
            Logger.warning("SCIP: Auto-parse failed for #{lang}: #{inspect(err)}")
            updated?
        end

      {lang, {:error, reason}}, updated? ->
        Logger.debug("SCIP: Auto-indexing skipped/failed for #{lang}: #{inspect(reason)}")
        updated?
    end)
  end
end
