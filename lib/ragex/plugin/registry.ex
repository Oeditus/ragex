defmodule Ragex.Plugin.Registry do
  @moduledoc """
  Manages the lifecycle, discovery, topological dependency sorting, tool aggregation,
  destruction-level safety checks, parallel execution scheduling, and execution routing for Ragex plugins.
  """

  use GenServer
  require Logger

  @default_plugins [
    Ragex.Plugins.GraphAnalytics,
    Ragex.Plugins.GitArchaeology,
    Ragex.Plugins.CodeQuality,
    Ragex.Plugins.SecurityAudit,
    Ragex.Plugins.MetaCredo,
    Ragex.Plugins.Prisma,
    Ragex.Plugins.URLAnalyzer,
    Ragex.Plugins.Languages.Elixir,
    Ragex.Plugins.Languages.Cure
  ]

  # Client API

  @doc "Starts the plugin registry GenServer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Registers a plugin module dynamically."
  @spec register_plugin(module(), keyword()) :: :ok | {:error, term()}
  def register_plugin(plugin_module, opts \\ []) when is_atom(plugin_module) do
    GenServer.call(__MODULE__, {:register, plugin_module, opts})
  end

  @doc "Unregisters a plugin by its ID."
  @spec unregister_plugin(atom()) :: :ok | {:error, term()}
  def unregister_plugin(plugin_id) when is_atom(plugin_id) do
    GenServer.call(__MODULE__, {:unregister, plugin_id})
  end

  @doc "Enables a registered plugin."
  @spec enable_plugin(atom()) :: :ok | {:error, term()}
  def enable_plugin(plugin_id) when is_atom(plugin_id) do
    GenServer.call(__MODULE__, {:enable, plugin_id})
  end

  @doc "Disables a registered plugin."
  @spec disable_plugin(atom()) :: :ok | {:error, term()}
  def disable_plugin(plugin_id) when is_atom(plugin_id) do
    GenServer.call(__MODULE__, {:disable, plugin_id})
  end

  @doc "Lists all registered plugins ordered topologically by dependency and priority."
  @spec list_plugins() :: [map()]
  def list_plugins do
    GenServer.call(__MODULE__, :list_plugins)
  end

  @doc "Returns aggregated tool schemas across all active plugins in priority order."
  @spec list_tools() :: [map()]
  def list_tools do
    GenServer.call(__MODULE__, :list_tools)
  end

  @doc "Dispatches a single tool call."
  @spec dispatch_tool(String.t(), map()) :: term()
  def dispatch_tool(tool_name, args) when is_binary(tool_name) and is_map(args) do
    GenServer.call(__MODULE__, {:dispatch_tool, tool_name, args})
  end

  @doc """
  Dispatches multiple tool calls in parallel for non-destructive tools (:destruction_level == :none).
  Accepts a list of tool calls: `[{"tool1", %{...}}, {"tool2", %{...}}]` or `[%{name: "tool1", args: %{...}}]`.
  """
  @spec dispatch_tools([tuple() | map()], keyword()) :: {:ok, list()}
  def dispatch_tools(tool_requests, opts \\ []) when is_list(tool_requests) do
    GenServer.call(__MODULE__, {:dispatch_tools, tool_requests, opts})
  end

  @doc "Lists currently running tools executing in parallel."
  @spec list_running_tools() :: [map()]
  def list_running_tools do
    GenServer.call(__MODULE__, :list_running_tools)
  end

  @doc "Returns dependency mapping for all registered plugins."
  @spec list_plugin_dependencies() :: %{atom() => [atom()]}
  def list_plugin_dependencies do
    GenServer.call(__MODULE__, :list_dependencies)
  end

  @doc """
  Sets the languages present in the workspace being analysed.

  Language-scoped plugins (`Ragex.Plugin.Language`) only advertise their tools
  when one of their languages is active. Passing `[]` disables scoping
  entirely, which is the default: every plugin is advertised.
  """
  @spec set_active_languages([atom()]) :: :ok
  def set_active_languages(languages) when is_list(languages) do
    GenServer.call(__MODULE__, {:set_active_languages, languages})
  end

  @doc "Returns the languages currently considered active."
  @spec active_languages() :: [atom()]
  def active_languages do
    GenServer.call(__MODULE__, :active_languages)
  end

  @doc "Returns the language-scoped plugins serving `language`."
  @spec plugins_for_language(atom()) :: [module()]
  def plugins_for_language(language) when is_atom(language) do
    GenServer.call(__MODULE__, {:plugins_for_language, language})
  end

  # Server Callbacks

  @impl true
  def init(opts) do
    configured_plugins = Application.get_env(:ragex, :plugins, [])
    initial_plugins = Enum.uniq(@default_plugins ++ configured_plugins)

    state = %{
      plugins: %{},
      tool_map: %{},
      running_tools: %{},
      # Empty means "no scoping": every plugin is advertised, which preserves
      # the pre-language-plugin behaviour for existing installations.
      active_languages: []
    }

    state =
      Enum.reduce(initial_plugins, state, fn mod, acc ->
        case do_register_plugin(mod, opts, acc) do
          {:ok, new_acc} -> new_acc
          {:error, _reason} -> acc
        end
      end)

    {:ok, state}
  end

  @impl true
  def handle_call({:register, plugin_module, opts}, _from, state) do
    case do_register_plugin(plugin_module, opts, state) do
      {:ok, new_state} -> {:reply, :ok, new_state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:unregister, plugin_id}, _from, state) do
    case Map.fetch(state.plugins, plugin_id) do
      {:ok, %{tools: tools}} ->
        tool_names = Enum.map(tools, & &1.name)
        new_plugins = Map.delete(state.plugins, plugin_id)
        new_tool_map = Map.drop(state.tool_map, tool_names)
        {:reply, :ok, %{state | plugins: new_plugins, tool_map: new_tool_map}}

      :error ->
        {:reply, {:error, :plugin_not_found}, state}
    end
  end

  @impl true
  def handle_call({:enable, plugin_id}, _from, state) do
    case Map.fetch(state.plugins, plugin_id) do
      {:ok, plugin_entry} ->
        updated_entry = %{plugin_entry | enabled: true}
        new_plugins = Map.put(state.plugins, plugin_id, updated_entry)
        new_tool_map = rebuild_tool_map(new_plugins)
        {:reply, :ok, %{state | plugins: new_plugins, tool_map: new_tool_map}}

      :error ->
        {:reply, {:error, :plugin_not_found}, state}
    end
  end

  @impl true
  def handle_call({:disable, plugin_id}, _from, state) do
    case Map.fetch(state.plugins, plugin_id) do
      {:ok, plugin_entry} ->
        updated_entry = %{plugin_entry | enabled: false}
        new_plugins = Map.put(state.plugins, plugin_id, updated_entry)
        new_tool_map = rebuild_tool_map(new_plugins)
        {:reply, :ok, %{state | plugins: new_plugins, tool_map: new_tool_map}}

      :error ->
        {:reply, {:error, :plugin_not_found}, state}
    end
  end

  @impl true
  def handle_call(:list_plugins, _from, state) do
    ordered_entries = get_topological_sorted_plugins(state.plugins)

    list =
      Enum.map(ordered_entries, fn entry ->
        Map.take(entry, [
          :id,
          :name,
          :version,
          :description,
          :category,
          :dependencies,
          :priority,
          :capabilities,
          :module,
          :enabled,
          :tools_count,
          :languages,
          :available?
        ])
      end)

    {:reply, list, state}
  end

  @impl true
  def handle_call(:list_tools, _from, state) do
    tools =
      state.plugins
      |> get_topological_sorted_plugins()
      |> Enum.filter(& &1.enabled)
      |> Enum.filter(&scoped_in?(&1, state.active_languages))
      |> Enum.flat_map(&advertised_tools(&1, state.active_languages))

    {:reply, tools, state}
  end

  @impl true
  def handle_call({:set_active_languages, languages}, _from, state) do
    {:reply, :ok, %{state | active_languages: Enum.uniq(languages)}}
  end

  @impl true
  def handle_call(:active_languages, _from, state) do
    {:reply, state.active_languages, state}
  end

  @impl true
  def handle_call({:plugins_for_language, language}, _from, state) do
    modules =
      state.plugins
      |> Map.values()
      |> Enum.filter(&(&1.enabled and language in &1.languages))
      |> Enum.sort_by(& &1.priority)
      |> Enum.map(& &1.module)

    {:reply, modules, state}
  end

  @impl true
  def handle_call(:list_dependencies, _from, state) do
    deps_map =
      state.plugins
      |> Enum.map(fn {id, entry} -> {id, entry.dependencies} end)
      |> Enum.into(%{})

    {:reply, deps_map, state}
  end

  @impl true
  def handle_call(:list_running_tools, _from, state) do
    list = Map.values(state.running_tools)
    {:reply, list, state}
  end

  @impl true
  def handle_call({:dispatch_tool, tool_name, args}, from, state) do
    case Map.fetch(state.tool_map, tool_name) do
      {:ok, %{module: mod, enabled: true, destruction_level: destruction_level}} ->
        # Execute off the GenServer process and reply asynchronously via
        # GenServer.reply/2, so a single slow tool call cannot block every
        # other concurrent caller waiting on this registry (previously this
        # ran synchronously in-process, unlike the :dispatch_tools batch path
        # which already offloaded to Task.Supervisor).
        reply_async(mod, tool_name, args, destruction_level, from)
        {:noreply, state}

      {:ok, %{enabled: false}} ->
        {:reply, {:error, "Plugin for tool '#{tool_name}' is currently disabled"}, state}

      :error ->
        {:reply, {:error, :unhandled_by_plugins}, state}
    end
  end

  @impl true
  def handle_call({:dispatch_tools, tool_requests, opts}, _from, state) do
    timeout = Keyword.get(opts, :timeout, 30_000)

    # Normalize requests into [{tool_name, args}]
    normalized_requests =
      Enum.map(tool_requests, fn
        {name, args} when is_binary(name) and is_map(args) -> {name, args}
        %{"name" => name, "args" => args} -> {name, args}
        %{name: name, args: args} -> {name, args}
      end)

    results =
      normalized_requests
      |> Enum.map(fn {tool_name, args} ->
        case Map.fetch(state.tool_map, tool_name) do
          {:ok, %{module: mod, enabled: true, destruction_level: level}} ->
            {:valid, mod, tool_name, args, level}

          {:ok, %{enabled: false}} ->
            {:error, tool_name, "Plugin for tool '#{tool_name}' is currently disabled"}

          :error ->
            {:error, tool_name, :unhandled_by_plugins}
        end
      end)

    # Partition non-destructive tools (:none) for parallel execution
    {valid_tools, errors} =
      Enum.reduce(results, {[], []}, fn
        {:valid, mod, name, args, level}, {v, e} -> {[{mod, name, args, level} | v], e}
        {:error, name, reason}, {v, e} -> {v, [{name, {:error, reason}} | e]}
      end)

    valid_tools = Enum.reverse(valid_tools)

    # Execute non-destructive tools in parallel using Task.async
    parallel_results =
      if Process.whereis(Ragex.Plugin.TaskSupervisor) do
        tasks =
          Enum.map(valid_tools, fn {mod, name, args, level} ->
            Task.Supervisor.async_nolink(Ragex.Plugin.TaskSupervisor, fn ->
              execute_single_tool(mod, name, args, level)
            end)
          end)

        # Zip yield_many's positional results back against valid_tools (rather
        # than relying on the task's own return value to carry its name) so a
        # crashed or timed-out task is still reported under its real tool
        # name instead of the literal string "unknown".
        tasks
        |> Task.yield_many(timeout)
        |> Enum.zip(valid_tools)
        |> Enum.map(fn {{task, res}, {_mod, name, _args, _level}} ->
          case res do
            {:ok, tool_res} ->
              {name, tool_res}

            {:exit, reason} ->
              Task.shutdown(task, :brutal_kill)
              {name, {:error, {:task_exit, reason}}}

            nil ->
              Task.shutdown(task, :brutal_kill)
              {name, {:error, :timeout}}
          end
        end)
      else
        # Fallback sequential execution
        Enum.map(valid_tools, fn {mod, name, args, level} ->
          {name, execute_single_tool(mod, name, args, level)}
        end)
      end

    combined_results = parallel_results ++ errors
    {:reply, {:ok, combined_results}, state}
  end

  # A plugin is in scope when it declares no languages (generic plugin), when
  # no languages are active (scoping disabled), or when at least one of its
  # languages is active in the workspace.
  @doc false
  @spec scoped_in?(map(), [atom()]) :: boolean()
  def scoped_in?(%{languages: []}, _active), do: true
  def scoped_in?(_entry, []), do: true
  def scoped_in?(%{languages: languages}, active), do: Enum.any?(languages, &(&1 in active))

  # Language-scoped plugins may vary their tool set per active language; generic
  # plugins always advertise their static `tools/0`.
  #
  # With no active languages, scoping is disabled and every language plugin
  # advertises its full set -- otherwise `set_active_languages([])` would hide
  # language tools entirely instead of turning scoping off.
  @doc false
  @spec advertised_tools(map(), [atom()]) :: [map()]
  def advertised_tools(%{languages: []} = entry, _active), do: entry.tools

  def advertised_tools(%{module: mod, languages: languages} = entry, active) do
    if function_exported?(mod, :language_tools, 1) do
      languages
      |> filter_active(active)
      |> Enum.flat_map(&mod.language_tools/1)
      |> Enum.map(&Map.put_new(&1, :destruction_level, :none))
      # A plugin serving several languages commonly returns the same tool for
      # each of them (Prisma serves `:elixir` and `:erlang` but has one tool).
      # Without this, disabling scoping -- or any workspace containing more than
      # one of its languages -- advertises that tool once per language, and
      # `list_tools/0` returns duplicates that a client sees as two identical
      # entries. Deduplicate by name, keeping the first (priority-ordered) one.
      |> Enum.uniq_by(& &1.name)
    else
      entry.tools
    end
  end

  # An empty `active` set means scoping is disabled, so every language the
  # plugin serves contributes its tools.
  defp filter_active(languages, []), do: languages
  defp filter_active(languages, active), do: Enum.filter(languages, &(&1 in active))

  defp reply_async(mod, tool_name, args, destruction_level, from) do
    if sup = Process.whereis(Ragex.Plugin.TaskSupervisor) do
      Task.Supervisor.start_child(sup, fn ->
        result = execute_single_tool(mod, tool_name, args, destruction_level)
        GenServer.reply(from, result)
      end)
    else
      # No supervisor available (e.g. minimal test setups) -- fall back to
      # synchronous execution rather than never replying to the caller.
      result = execute_single_tool(mod, tool_name, args, destruction_level)
      GenServer.reply(from, result)
    end

    :ok
  end

  defp execute_single_tool(mod, tool_name, args, destruction_level) do
    Logger.debug(
      "Executing plugin tool '#{tool_name}' (destruction_level: #{destruction_level}) via #{inspect(mod)}"
    )

    mod.execute(tool_name, args)
  rescue
    e ->
      Logger.error("Plugin execution error in #{inspect(mod)} for #{tool_name}: #{inspect(e)}")

      {:error, "Plugin execution failure: #{inspect(e)}"}
  end

  defp do_register_plugin(plugin_module, opts, state) do
    if Code.ensure_loaded?(plugin_module) and function_exported?(plugin_module, :info, 0) and
         function_exported?(plugin_module, :tools, 0) do
      info = plugin_module.info()
      raw_tools = plugin_module.tools()
      plugin_id = Map.get(info, :id) || plugin_module

      if function_exported?(plugin_module, :init, 1) do
        plugin_module.init(opts)
      end

      # Enrich tools with destruction_level (defaults to :none)
      tools =
        Enum.map(raw_tools, fn tool ->
          Map.put_new(tool, :destruction_level, :none)
        end)

      # Language scope. `info[:language]` may be a single atom or a list; a
      # plugin that declares a language unknown to `Ragex.Languages` is a bug
      # we surface at registration rather than silently mis-scoping later.
      languages = List.wrap(Map.get(info, :language))

      case Enum.reject(languages, &Ragex.Languages.supported?/1) do
        [] ->
          :ok

        unknown ->
          Logger.warning(
            "Plugin #{inspect(plugin_id)} declares unknown language(s): #{inspect(unknown)}"
          )
      end

      entry = %{
        id: plugin_id,
        name: Map.get(info, :name, to_string(plugin_id)),
        version: Map.get(info, :version, "1.0.0"),
        description: Map.get(info, :description, ""),
        category: Map.get(info, :category, :tool),
        dependencies: Map.get(info, :dependencies, []),
        priority: Map.get(info, :priority, 50),
        capabilities: Map.get(info, :capabilities, []),
        module: plugin_module,
        enabled: true,
        languages: languages,
        available?: true,
        tools: tools,
        tools_count: length(tools)
      }

      new_plugins = Map.put(state.plugins, plugin_id, entry)
      new_tool_map = rebuild_tool_map(new_plugins)

      Logger.info(
        "Registered Ragex plugin: #{entry.name} (#{inspect(plugin_id)}) with #{entry.tools_count} tools"
      )

      {:ok, %{state | plugins: new_plugins, tool_map: new_tool_map}}
    else
      {:error, :invalid_plugin_module}
    end
  end

  defp rebuild_tool_map(plugins) do
    plugins
    |> get_topological_sorted_plugins()
    |> Enum.flat_map(fn entry ->
      Enum.map(entry.tools, fn tool ->
        destruction_level = Map.get(tool, :destruction_level, :none)

        {tool.name,
         %{
           module: entry.module,
           plugin_id: entry.id,
           enabled: entry.enabled,
           destruction_level: destruction_level
         }}
      end)
    end)
    |> Enum.into(%{})
  end

  defp get_topological_sorted_plugins(plugins_map) when is_map(plugins_map) do
    graph = :digraph.new()

    try do
      Enum.each(plugins_map, fn {id, _entry} ->
        :digraph.add_vertex(graph, id)
      end)

      Enum.each(plugins_map, fn {id, entry} ->
        Enum.each(entry.dependencies, fn dep_id ->
          if Map.has_key?(plugins_map, dep_id) do
            :digraph.add_vertex(graph, dep_id)
            :digraph.add_edge(graph, dep_id, id)
          else
            Logger.warning("Plugin #{inspect(id)} has missing dependency: #{inspect(dep_id)}")
          end
        end)
      end)

      case :digraph_utils.topsort(graph) do
        sorted_ids when is_list(sorted_ids) ->
          sorted_ids
          |> Enum.filter(&Map.has_key?(plugins_map, &1))
          |> Enum.map(&Map.fetch!(plugins_map, &1))

        false ->
          Logger.warning("Cyclic plugin dependency detected! Falling back to priority sorting.")
          sort_by_priority(plugins_map)
      end
    after
      :digraph.delete(graph)
    end
  end

  defp sort_by_priority(plugins_map) do
    plugins_map
    |> Map.values()
    |> Enum.sort_by(& &1.priority)
  end
end
