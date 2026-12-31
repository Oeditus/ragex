defmodule Ragex.Graph.Store do
  @moduledoc """
  Knowledge graph storage dispatcher.

  Manages nodes (modules, functions, types, etc.) and edges (calls, imports, etc.)
  representing relationships in the codebase.

  The actual storage is delegated to the configured backend module
  (see `Ragex.Store.Backend`). The default is ETS; dllb can be selected via:

      config :ragex, :store_backend, :dllb
  """

  use GenServer
  require Logger

  alias Ragex.Analysis.Cache, as: AnalysisCache
  alias Ragex.Dllb.ProjectManager
  alias Ragex.Embeddings.{FileTracker, Persistence}
  alias Ragex.Git.Repo, as: GitRepo
  alias Ragex.Graph.Persistence, as: GraphPersistence
  alias Ragex.Store.Backend

  @nodes_table :ragex_nodes
  @edges_table :ragex_edges
  @embeddings_table :ragex_embeddings

  _timeout =
    :ragex
    |> Application.compile_env(:timeouts, [])
    |> Keyword.get(:store, :infinity)

  @functions_limit Application.compile_env(:ragex, :functions_limit, 1_000)
  @nodes_limit Application.compile_env(:ragex, :nodes_limit, 1_000)
  @embeddings_limit Application.compile_env(:ragex, :embeddings_limit, 1_000)

  # Client API

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Adds a node to the graph.

  Node types: :module, :function, :type, :variable, :file
  """
  @spec add_node(atom(), term(), map()) :: :ok
  def add_node(node_type, node_id, data) do
    GenServer.cast(__MODULE__, {:add_node, node_type, node_id, data})
  end

  @doc """
  Adds multiple nodes to the graph in bulk.
  """
  @spec add_nodes([map()]) :: :ok
  def add_nodes(nodes) when is_list(nodes) do
    GenServer.cast(__MODULE__, {:add_nodes, nodes})
  end

  @doc """
  Retrieves a node by its composite key.

  ## Parameters
  - `node_key` - Tuple of `{node_type, node_id}`

  ## Returns
  - Node data map if found
  - `nil` if not found

  ## Examples

      iex> Store.add_node(:module, MyModule, %{name: MyModule})
      iex> Store.get_node({:module, MyModule})
      %{name: MyModule}

      iex> Store.get_node({:module, NonExistent})
      nil
  """
  @spec get_node({atom(), term()}) :: map() | nil
  def get_node({node_type, node_id}) do
    find_node(node_type, node_id)
  end

  @doc """
  Finds a node by type and id.
  """
  @spec find_node(atom(), term()) :: map() | nil
  def find_node(node_type, node_id) do
    backend().find_node(node_type, node_id)
  end

  @doc """
  Finds a function node by module and name (any arity).
  """
  @spec find_function(term(), atom()) :: map() | nil
  def find_function(module, name) do
    backend().find_function(module, name)
  end

  @doc """
  Retrieves a function node by module, name, and arity.

  Returns the function data or nil if not found.

  ## Parameters
  - `module` - The module containing the function
  - `name` - The function name (atom)
  - `arity` - The function arity (non-negative integer)

  ## Examples

      iex> Store.add_node(:function, {MyModule, :test, 2}, %{name: :test, arity: 2})
      iex> Store.get_function(MyModule, :test, 2)
      %{name: :test, arity: 2}

      iex> Store.get_function(MyModule, :nonexistent, 1)
      nil
  """
  @spec get_function(term(), atom(), non_neg_integer()) :: map() | nil
  def get_function(module, name, arity) do
    find_node(:function, {module, name, arity})
  end

  @doc """
  Retrieves a module node by name.

  Returns the module data or nil if not found.

  ## Examples

      iex> Store.add_node(:module, MyModule, %{name: MyModule, file: "lib/my_module.ex"})
      iex> Store.get_module(MyModule)
      %{name: MyModule, file: "lib/my_module.ex"}

      iex> Store.get_module(NonExistentModule)
      nil
  """
  @spec get_module(term()) :: map() | nil
  def get_module(module) do
    find_node(:module, module)
  end

  @doc """
  Lists all module nodes.

  ## Returns
  List of module maps with keys:
  - `:id` - Module identifier (atom)
  - `:data` - Module data

  ## Examples

      iex> Store.add_node(:module, ModuleA, %{name: ModuleA, file: "lib/a.ex"})
      iex> Store.add_node(:module, ModuleB, %{name: ModuleB, file: "lib/b.ex"})
      iex> Store.list_modules()
      [%{id: ModuleA, data: %{name: ModuleA, file: "lib/a.ex"}}, ...]
  """
  @spec list_modules() :: [%{id: term(), data: map()}]
  def list_modules do
    :module
    |> backend().list_nodes(:infinity)
    |> Enum.map(&%{id: &1.id, data: &1.data})
  end

  @doc """
  Lists function nodes with optional filtering by module.

  ## Parameters
  - `opts` - Keyword list with options:
    - `:module` - Filter by module (optional)
    - `:limit` - Maximum number of functions to return (default: 1000)

  ## Returns
  List of function maps with keys:
  - `:id` - Function identifier tuple `{module, name, arity}`
  - `:data` - Function data

  ## Examples

      iex> Store.add_node(:function, {MyModule, :test, 2}, %{name: :test, arity: 2})
      iex> Store.list_functions()
      [%{id: {MyModule, :test, 2}, data: %{name: :test, arity: 2}}]

      iex> Store.list_functions(module: MyModule, limit: 50)
      [%{id: {MyModule, :test, 2}, data: ...}, ...]
  """
  @spec list_functions(keyword()) :: [%{id: term(), data: map()}]
  def list_functions(opts \\ []) do
    module = Keyword.get(opts, :module)
    limit = Keyword.get(opts, :limit, @functions_limit)

    nodes =
      case module do
        nil ->
          backend().list_nodes(:function, limit)

        mod ->
          :function
          |> backend().list_nodes(:infinity)
          |> Enum.filter(fn
            %{id: {m, _, _}} -> m == mod
            _ -> false
          end)
          |> Enum.take(limit)
      end

    Enum.map(nodes, &%{id: &1.id, data: &1.data})
  end

  @doc """
  Lists nodes with optional filtering by type.
  """
  @spec list_nodes(atom() | nil, non_neg_integer() | :infinity) :: [map()]
  def list_nodes(node_type \\ nil, limit \\ @nodes_limit) do
    backend().list_nodes(node_type, limit)
  end

  @doc """
  Counts nodes of a specific type.
  """
  @spec count_nodes_by_type(atom()) :: non_neg_integer()
  def count_nodes_by_type(node_type) do
    backend().count_nodes_by_type(node_type)
  end

  @doc """
  Adds an edge between two nodes.

  Edge types: :calls, :imports, :defines, :inherits, :implements

  ## Options
  - `:weight` - Edge weight (default: 1.0) for weighted graph algorithms
  - `:metadata` - Additional metadata map
  """
  @spec add_edge(term(), term(), atom(), keyword()) :: :ok
  def add_edge(from_node, to_node, edge_type, opts \\ []) do
    GenServer.cast(__MODULE__, {:add_edge, from_node, to_node, edge_type, opts})
  end

  @doc """
  Adds multiple edges to the graph in bulk.
  """
  @spec add_edges([tuple()]) :: :ok
  def add_edges(edges) when is_list(edges) do
    GenServer.cast(__MODULE__, {:add_edges, edges})
  end

  @doc """
  Builds deduplicated `:calls` edge tuples carrying sorted `call_lines` metadata.
  """
  @spec build_call_edges([map()]) :: [{tuple(), tuple(), :calls, keyword()}]
  defdelegate build_call_edges(calls), to: Ragex.Graph.CallEdges, as: :build

  @doc """
  Gets all outgoing edges from a node of a specific type.
  """
  @spec get_outgoing_edges(term(), atom()) :: [map()]
  def get_outgoing_edges(from_node, edge_type) do
    backend().get_outgoing_edges(from_node, edge_type)
  end

  @doc """
  Gets all incoming edges to a node of a specific type.
  """
  @spec get_incoming_edges(term(), atom()) :: [map()]
  def get_incoming_edges(to_node, edge_type) do
    backend().get_incoming_edges(to_node, edge_type)
  end

  @doc """
  Gets the weight of an edge between two nodes.

  Returns the weight (default: 1.0) if edge exists, nil otherwise.
  """
  @spec get_edge_weight(term(), term(), atom()) :: float() | nil
  def get_edge_weight(from_node, to_node, edge_type) do
    backend().get_edge_weight(from_node, to_node, edge_type)
  end

  @doc """
  Lists all edges with optional filtering by type and limit.

  ## Parameters
  - `opts` - Keyword list with options:
    - `:edge_type` - Filter by edge type (optional)
    - `:limit` - Maximum number of edges to return (default: 1000)

  ## Returns
  List of edge maps with keys:
  - `:from` - Source node
  - `:to` - Target node
  - `:type` - Edge type
  - `:metadata` - Edge metadata including weight

  ## Examples

      iex> Store.list_edges(limit: 100)
      [%{from: node1, to: node2, type: :calls, metadata: %{weight: 1.0}}, ...]

      iex> Store.list_edges(edge_type: :imports)
      [%{from: mod1, to: mod2, type: :imports, metadata: %{weight: 1.0}}, ...]
  """
  @spec list_edges(keyword()) :: [map()]
  def list_edges(opts \\ []) do
    backend().list_edges(opts)
  end

  @doc """
  Removes a node from the graph.

  Also removes all edges connected to this node (both incoming and outgoing)
  and any embedding associated with the node.

  Returns `:ok` if successful, `{:error, :timeout}` on timeout.
  """
  @spec remove_node(atom(), term()) :: :ok
  def remove_node(node_type, node_id) do
    GenServer.cast(__MODULE__, {:remove_node, node_type, node_id})
  end

  @doc """
  Merges additional metadata into an existing node.

  If the node exists, its metadata map is deep-merged with `new_metadata`.
  If the node does not exist, this is a no-op.

  ## Parameters

  - `node_type` -- `:module`, `:function`, etc.
  - `node_id` -- the node identifier
  - `new_metadata` -- map of metadata to merge
  """
  @spec update_node_metadata(atom(), term(), map()) :: :ok
  def update_node_metadata(node_type, node_id, new_metadata) when is_map(new_metadata) do
    GenServer.cast(__MODULE__, {:update_node_metadata, node_type, node_id, new_metadata})
  end

  @doc """
  Clears all data from the graph.
  """
  @spec clear() :: :ok
  def clear do
    GenServer.cast(__MODULE__, :clear)
  end

  @doc """
  Switches the store to a specific project path.

  Clears all current graph data (nodes, edges, embeddings, file tracker),
  then loads the cached graph and embeddings for the given project path.
  This ensures the store contains only data for the target project.

  ## Parameters

  - `project_path` - Absolute path to the project directory

  ## Returns

  - `:ok`
  """
  @spec load_project(String.t()) :: :ok | {:error, term()}
  def load_project(project_path) do
    GenServer.call(__MODULE__, {:load_project, project_path}, :infinity)
  end

  @doc """
  Clears all stored graph data, embeddings, and file tracking for `project_path`
  while keeping the project loaded and ready for a fresh full re-index.
  """
  @spec reset_project(String.t()) :: :ok | {:error, term()}
  def reset_project(project_path) do
    GenServer.call(__MODULE__, {:reset_project, project_path}, :infinity)
  end

  @doc """
  Saves current graph, embeddings, and analysis cache to disk for the given project path.
  """
  @spec save_cache(String.t() | nil) :: :ok
  def save_cache(project_path \\ nil) do
    GenServer.call(__MODULE__, {:save_cache, project_path}, :infinity)
  end

  @doc """
  Stores an embedding vector for a node.
  """
  @spec store_embedding(atom(), term(), [float()], String.t()) :: :ok
  def store_embedding(node_type, node_id, embedding, text) do
    GenServer.cast(__MODULE__, {:store_embedding, node_type, node_id, embedding, text})
  end

  @doc """
  Stores a batch of embedding vectors.
  """
  @spec store_embeddings([tuple()]) :: :ok
  def store_embeddings(embeddings) when is_list(embeddings) do
    GenServer.cast(__MODULE__, {:store_embeddings, embeddings})
  end

  @doc """
  Retrieves the embedding for a node.

  Returns `{embedding, text}` tuple or `nil` if not found.
  """
  @spec get_embedding(atom(), term()) :: {[float()], String.t()} | nil
  def get_embedding(node_type, node_id) do
    backend().get_embedding(node_type, node_id)
  end

  @doc """
  Lists all embeddings with optional type filter.

  Returns list of `{node_type, node_id, embedding, text}` tuples.
  """
  @spec list_embeddings(atom() | nil, non_neg_integer() | :infinity) :: [tuple()]
  def list_embeddings(node_type \\ nil, limit \\ @embeddings_limit) do
    backend().list_embeddings(node_type, limit)
  end

  @doc """
  Returns the number of stored embeddings (vectors) in the active backend.
  """
  @spec count_embeddings() :: non_neg_integer()
  def count_embeddings do
    backend().count_embeddings()
  end

  @doc """
  Synchronous barrier: blocks until all pending casts have been processed.

  Useful in tests to ensure async operations (add_node, add_edge, etc.)
  have been applied to ETS before querying.
  """
  @spec sync(timeout()) :: :ok
  def sync(timeout \\ :infinity) do
    GenServer.call(__MODULE__, :sync, timeout)
  end

  @doc """
  Returns statistics about the graph.
  """
  @spec stats() :: map()
  def stats do
    backend().stats()
  end

  @doc """
  Returns the ETS table reference for embeddings.

  Useful for direct access or persistence operations.
  """
  @spec embeddings_table() :: atom()
  def embeddings_table, do: @embeddings_table

  @doc """
  Triggers database compaction on the underlying store to reclaim free space.
  """
  @spec compact() :: :ok | {:error, term()}
  def compact do
    if Application.get_env(:ragex, :store_backend, :ets) == :dllb do
      opts =
        if ProjectManager.per_project_enabled?() do
          [pool: ProjectManager.active_pool()]
        else
          []
        end

      case Dllb.compact(opts) do
        {:ok, _} ->
          Logger.info("Store compaction succeeded")
          :ok

        {:error, err} ->
          Logger.warning("Store compaction failed: #{inspect(err)}")
          {:error, err}
      end
    else
      :ok
    end
  end

  # Server Callbacks

  @impl true
  def init(_opts) do
    # Create ETS tables
    :ets.new(@nodes_table, [:named_table, :set, :public, read_concurrency: true])
    :ets.new(@edges_table, [:named_table, :bag, :public, read_concurrency: true])
    :ets.new(@embeddings_table, [:named_table, :set, :public, read_concurrency: true])

    # Initialize file tracker for incremental updates
    FileTracker.init()

    # At startup, load CWD-based cache (backward compat for MCP server / interactive use).
    # Agent.Core.analyze_project will call load_project/1 to switch to the correct path.
    #
    # Loading is deferred to `handle_continue/2` rather than performed here so
    # that this GenServer -- and therefore every child started *after* it in
    # the supervision tree, including the MCP socket/stdio servers editors
    # connect to -- registers and becomes available immediately, even when
    # the on-disk graph/embedding cache (or a per-project dllb bootstrap) for
    # a large project would otherwise take a long time to load. The load
    # still happens before any other message this process receives, so
    # observable behavior for callers is unchanged.
    cwd = canonical_project_root(nil)

    {:ok, %{project_path: cwd, cache_loaded: false, loaded_backend: nil},
     {:continue, {:load_initial_cache, cwd}}}
  end

  @impl true
  def handle_continue({:load_initial_cache, project_path}, state) do
    case do_load_project_cache(project_path) do
      :ok ->
        {:noreply, %{state | cache_loaded: true, loaded_backend: backend()}}

      {:error, reason} ->
        Logger.warning("Failed to load initial project cache: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  @impl true
  def handle_call(:sync, _from, state) do
    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:save_cache, target_path}, _from, state) do
    with <<_::utf8, _::binary>> = path <-
           canonical_project_root(target_path || state.project_path) do
      # The embeddings and graph snapshots read the `:ragex_embeddings`,
      # `:ragex_nodes` and `:ragex_edges` ETS tables directly. Those tables are
      # only populated by the ETS backend. When a different backend is active
      # (e.g. `:dllb`, the default in config/config.exs), it owns its own
      # persistence and leaves the ETS tables empty -- snapshotting them would
      # write a 0-entity cache and log misleading "Saved 0 embeddings" /
      # "0 nodes, 0 edges" lines after every re-analysis. Skip the snapshot in
      # that case; the analysis cache is backend-independent and always saved.
      if backend() == Ragex.Store.Backend.ETS do
        Persistence.save(@embeddings_table, path)
        GraphPersistence.save(path)
      else
        Logger.debug(
          "Skipping ETS graph/embedding snapshot (active backend: #{inspect(backend())})"
        )
      end

      AnalysisCache.save(%{}, path)
    end

    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:load_project, project_path}, _from, state) do
    target_root = canonical_project_root(project_path)
    current_root = canonical_project_root(state.project_path)

    if target_root == current_root and state.cache_loaded and
         state.loaded_backend == backend() do
      Logger.info(
        "Store already loaded for project: #{target_root}, preserving graph and file tracker"
      )

      case activate_loaded_project(target_root) do
        :ok ->
          {:reply, :ok, %{state | project_path: target_root}}

        {:error, _reason} = error ->
          {:reply, error, %{state | cache_loaded: false, loaded_backend: nil}}
      end
    else
      # Clear all tables when switching projects or initial empty load
      :ets.delete_all_objects(@nodes_table)
      :ets.delete_all_objects(@edges_table)
      :ets.delete_all_objects(@embeddings_table)
      FileTracker.clear_all()

      # Load caches for the target project path
      case do_load_project_cache(target_root) do
        :ok ->
          {:reply, :ok,
           %{state | project_path: target_root, cache_loaded: true, loaded_backend: backend()}}

        {:error, _reason} = error ->
          {:reply, error, %{state | cache_loaded: false, loaded_backend: nil}}
      end
    end
  end

  @impl true
  def handle_call({:reset_project, project_path}, _from, state) do
    target_root = canonical_project_root(project_path)

    case backend().load_project(target_root) do
      :ok ->
        :ets.delete_all_objects(@nodes_table)
        :ets.delete_all_objects(@edges_table)
        :ets.delete_all_objects(@embeddings_table)
        FileTracker.clear_all()
        backend().clear()

        {:reply, :ok,
         %{state | project_path: target_root, cache_loaded: true, loaded_backend: backend()}}

      {:error, _reason} = error ->
        {:reply, error, %{state | cache_loaded: false, loaded_backend: nil}}
    end
  end

  @impl true
  def handle_cast({:add_node, node_type, node_id, data}, state) do
    backend().store_node(node_type, node_id, data)
    {:noreply, state}
  end

  @impl true
  def handle_cast({:add_nodes, nodes}, state) do
    backend().store_nodes(nodes)
    {:noreply, state}
  end

  @impl true
  def handle_cast({:add_edge, from_node, to_node, edge_type, opts}, state) do
    backend().store_edge(from_node, to_node, edge_type, opts)
    {:noreply, state}
  end

  @impl true
  def handle_cast({:add_edges, edges}, state) do
    backend().store_edges(edges)
    {:noreply, state}
  end

  @impl true
  def handle_cast({:store_embedding, node_type, node_id, embedding, text}, state) do
    backend().store_embedding(node_type, node_id, embedding, text)
    {:noreply, state}
  end

  @impl true
  def handle_cast({:store_embeddings, embeddings}, state) do
    backend().store_embeddings(embeddings)
    {:noreply, state}
  end

  @impl true
  def handle_cast({:remove_node, node_type, node_id}, state) do
    backend().remove_node(node_type, node_id)
    {:noreply, state}
  end

  @impl true
  def handle_cast({:update_node_metadata, node_type, node_id, new_metadata}, state) do
    backend().update_node_metadata(node_type, node_id, new_metadata)
    {:noreply, state}
  end

  @impl true
  def handle_cast(:clear, state) do
    backend().clear()
    {:noreply, %{state | cache_loaded: false, loaded_backend: nil}}
  end

  @impl true
  def terminate(reason, state) do
    # Save to disk on normal shutdown, using the stored project path
    if reason in [:shutdown, :normal] and state.cache_loaded do
      pp = state[:project_path]

      case Persistence.save(@embeddings_table, pp) do
        {:ok, path} ->
          Logger.info("Embeddings saved to #{path}")

        {:error, err} ->
          Logger.error("Failed to save embeddings: #{inspect(err)}")
      end

      case GraphPersistence.save(pp) do
        {:ok, path} ->
          Logger.info("Graph saved to #{path}")

        {:error, err} ->
          Logger.error("Failed to save graph: #{inspect(err)}")
      end
    else
      Logger.debug(
        "Skipping graph cache save (reason: #{inspect(reason)}, loaded: #{state.cache_loaded})"
      )
    end

    # ETS tables are automatically cleaned up
    :ok
  end

  # Loads graph and embedding caches for a given project path (nil = CWD).
  defp do_load_project_cache(project_path) do
    with :ok <- backend().load_project(project_path) do
      restore_project_cache(project_path)
    end
  end

  defp restore_project_cache(project_path) do
    target_path = project_path

    # Hydrate FileTracker state from AnalysisCache if available
    AnalysisCache.load(target_path)

    # For ETS backend, load from disk cache
    if Backend.module() == Ragex.Store.Backend.ETS do
      case Persistence.load(target_path) do
        {:ok, count} ->
          Logger.info("Loaded #{count} cached embeddings")

        {:error, :not_found} ->
          Logger.debug("No embedding cache found")

        {:error, :incompatible} ->
          Logger.warning("Embedding cache incompatible with current model")

        {:error, reason} ->
          Logger.warning("Failed to load embedding cache: #{inspect(reason)}")
      end

      case GraphPersistence.load(target_path) do
        {:ok, %{nodes: n, edges: e}} ->
          Logger.info("Loaded graph from cache: #{n} nodes, #{e} edges")

        {:error, :not_found} ->
          Logger.debug("No graph cache found")

        {:error, reason} ->
          Logger.warning("Failed to load graph cache: #{inspect(reason)}")
      end
    end

    Logger.info("Store backend loaded project #{target_path} (#{Backend.module()})")
    :ok
  end

  defp canonical_project_root(nil), do: canonical_project_root(File.cwd!())
  defp canonical_project_root(""), do: canonical_project_root(File.cwd!())
  defp canonical_project_root(" " <> rest), do: canonical_project_root(rest)

  defp canonical_project_root(path) when is_binary(path) do
    expanded = Path.expand(path)

    case GitRepo.root(expanded) do
      {:ok, root} -> Path.expand(root)
      _ -> expanded
    end
  end

  defp canonical_project_root(other), do: Path.expand(to_string(other))

  # Reactivation is cheap for managed instances and also recreates an instance
  # explicitly stopped since the previous load. Global schemas stay loaded.
  defp activate_loaded_project(project_path) do
    if backend() == Ragex.Store.Backend.Dllb and
         ProjectManager.per_project_enabled?() do
      backend().load_project(project_path)
    else
      :ok
    end
  end

  defp backend, do: Backend.module()
end
