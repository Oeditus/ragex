defmodule Ragex.Embeddings.Bumblebee do
  @moduledoc """
  Embedding adapter using Bumblebee with configurable models.

  Supports multiple embedding models from the Registry:
  - all_minilm_l6_v2 (default): 384-dimensional, fast
  - all_mpnet_base_v2: 768-dimensional, high quality
  - codebert_base: 768-dimensional, code-specific
  - paraphrase_multilingual: 384-dimensional, multilingual

  Model is configured via config.exs or RAGEX_EMBEDDING_MODEL environment variable.
  Model weights are downloaded on first use and cached locally.
  """

  @behaviour Ragex.Embeddings.Behaviour

  use GenServer
  require Logger

  alias Ragex.Embeddings.Registry
  @readiness_table :ragex_embedding_readiness
  @unavailable_reason "Embeddings unavailable: the optional ML dependencies (:bumblebee, :nx, :exla) are not available in this build. Add them to your mix.exs dependencies to enable local embeddings."

  defmodule State do
    @moduledoc false
    defstruct [:serving, :host_serving, :tokenizer, :model, :model_info, ready: false]
  end

  @timeout :ragex
           |> Application.compile_env(:timeouts, [])
           |> Keyword.get(:bumblebee, 600_000)

  # Client API

  @doc """
  Returns `true` when the optional ML dependencies (`bumblebee`, `nx`, `exla`)
  are compiled and loadable.

  These are native/NIF-backed dependencies that cannot be loaded from inside
  an escript archive, so callers embedding Ragex as a library should check
  this before relying on embedding/semantic-search features.
  """
  @spec available?() :: boolean()
  def available? do
    Code.ensure_loaded?(Bumblebee) and Code.ensure_loaded?(Nx) and Code.ensure_loaded?(EXLA)
  end

  @doc """
  Returns `true` when EXLA reports at least one CUDA device.

  Does not create a client: requesting an unsupported platform can crash the
  shared `EXLA.Client` GenServer even if the caller catches the exit.
  """
  @spec cuda_available?() :: boolean()
  def cuda_available? do
    if available?() do
      exla_cuda_available?()
    else
      false
    end
  end

  @doc """
  Returns information about the EXLA execution backend and CUDA status.
  """
  @spec backend_info() :: map()
  def backend_info do
    if available?() do
      exla_backend_info()
    else
      %{
        available: false,
        compiler: nil,
        default_client: nil,
        cuda_available: false,
        supported_platforms: %{}
      }
    end
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    if available?() do
      GenServer.start_link(__MODULE__, opts, name: __MODULE__)
    else
      {:error, @unavailable_reason}
    end
  end

  @impl Ragex.Embeddings.Behaviour
  def embed(text) when is_binary(text) do
    if available?() do
      GenServer.call(__MODULE__, {:embed, text}, @timeout)
    else
      {:error, @unavailable_reason}
    end
  catch
    :exit, {:noproc, _} -> {:error, :not_started}
    :exit, {:timeout, _} -> {:error, :timeout}
  end

  @impl Ragex.Embeddings.Behaviour
  def embed_batch(texts) when is_list(texts) do
    if available?() do
      GenServer.call(__MODULE__, {:embed_batch, texts}, @timeout)
    else
      {:error, @unavailable_reason}
    end
  catch
    :exit, {:noproc, _} -> {:error, :not_started}
    :exit, {:timeout, _} -> {:error, :timeout}
  end

  @impl Ragex.Embeddings.Behaviour
  def dimensions do
    if available?() do
      GenServer.call(__MODULE__, :dimensions, @timeout)
    else
      {:error, @unavailable_reason}
    end
  catch
    :exit, {:noproc, _} -> {:error, :not_started}
    :exit, {:timeout, _} -> {:error, :timeout}
  end

  @doc """
  Returns the current model information.
  """
  @spec model_info() :: map() | {:error, term()}
  def model_info do
    if available?() do
      GenServer.call(__MODULE__, :model_info, @timeout)
    else
      {:error, @unavailable_reason}
    end
  catch
    :exit, {:noproc, _} -> {:error, :not_started}
    :exit, {:timeout, _} -> {:error, :timeout}
  end

  @doc """
  Returns true if the model is loaded and ready, without waiting for model
  loading or an in-flight embedding request.
  """
  @spec ready?() :: boolean()
  def ready? do
    :ets.lookup(@readiness_table, :ready) == [{:ready, true}]
  rescue
    ArgumentError -> false
  end

  # Server Callbacks

  @impl true
  def init(_opts) do
    # The server owns this table, so readiness disappears automatically on
    # crashes/restarts. A GenServer.call here would queue behind model loading.
    :ets.new(@readiness_table, [:named_table, :set, :protected, read_concurrency: true])
    :ets.insert(@readiness_table, {:ready, false})
    # Get configured model
    model_id = Application.get_env(:ragex, :embedding_model, Registry.default())

    case Registry.get(model_id) do
      {:ok, model_info} ->
        Logger.info("Initializing Bumblebee with model: #{model_info.name}")
        Logger.info("Model dimensions: #{model_info.dimensions}")

        # Load model asynchronously to avoid blocking supervision tree startup
        send(self(), {:load_model, model_info})

        {:ok, %State{model_info: model_info}}

      {:error, :not_found} ->
        Logger.error("Invalid embedding model configured: #{inspect(model_id)}")
        Logger.info("Falling back to default model: #{Registry.default()}")

        model_info = Registry.get!(Registry.default())
        send(self(), {:load_model, model_info})

        {:ok, %State{model_info: model_info}}
    end
  end

  @impl true
  def handle_call(:ready?, _from, state) do
    {:reply, state.ready, state}
  end

  @impl true
  def handle_call(:dimensions, _from, state) do
    dims = if state.model_info, do: state.model_info.dimensions, else: 0
    {:reply, dims, state}
  end

  @impl true
  def handle_call(:model_info, _from, state) do
    {:reply, state.model_info, state}
  end

  @impl true
  def handle_call({:embed, _text}, _from, %State{ready: false} = state) do
    {:reply, {:error, :model_not_ready}, state}
  end

  @impl true
  def handle_call({:embed, text}, _from, state) do
    result = generate_embedding(text, state)
    {:reply, result, state}
  end

  @impl true
  def handle_call({:embed_batch, _texts}, _from, %State{ready: false} = state) do
    {:reply, {:error, :model_not_ready}, state}
  end

  @impl true
  def handle_call({:embed_batch, []}, _from, state) do
    {:reply, {:ok, []}, state}
  end

  @impl true
  def handle_call({:embed_batch, texts}, _from, state) do
    result = generate_embeddings_batch(texts, state)
    {:reply, result, state}
  end

  if Code.ensure_loaded?(Bumblebee) and Code.ensure_loaded?(Nx) and Code.ensure_loaded?(EXLA) do
    alias Bumblebee.Text.TextEmbedding

    @impl true
    def handle_info({:load_model, model_info}, state) do
      case load_model(model_info) do
        {:ok, serving, tokenizer, model} ->
          :ets.insert(@readiness_table, {:ready, true})
          Logger.info("Bumblebee embedding model loaded successfully")

          new_state = %State{
            serving: serving,
            tokenizer: tokenizer,
            model: model,
            model_info: model_info,
            ready: true
          }

          {:noreply, new_state}

        {:error, reason} ->
          Logger.error("Failed to load Bumblebee model: #{inspect(reason)}")
          # Retry after 5 seconds
          Process.send_after(self(), {:load_model, model_info}, 5000)
          {:noreply, state}
      end
    end

    # Private Functions

    defp exla_cuda_available? do
      match?(
        %{cuda: devices} when is_integer(devices) and devices > 0,
        EXLA.Client.get_supported_platforms()
      )
    rescue
      _ -> false
    catch
      _, _ -> false
    end

    defp exla_backend_info do
      default_client =
        try do
          EXLA.Client.default_name()
        rescue
          _ -> :unknown
        end

      platforms =
        try do
          EXLA.Client.get_supported_platforms()
        rescue
          _ -> %{}
        end

      %{
        available: true,
        compiler: EXLA,
        default_client: default_client,
        cuda_available: Map.has_key?(platforms, :cuda),
        supported_platforms: platforms
      }
    end

    defp load_model(model_info) do
      Logger.info("Loading model from #{model_info.repo}...")

      # Load the tokenizer
      {:ok, tokenizer} = Bumblebee.load_tokenizer({:hf, model_info.repo})

      # Load the model
      low_memory = Application.get_env(:ragex, :low_memory, false)
      model_opts = if low_memory, do: [type: {:f, 16}], else: []
      {:ok, model} = Bumblebee.load_model({:hf, model_info.repo}, model_opts)

      # Create a serving for embeddings
      sequence_length = min(model_info.max_tokens, 512)

      exla_client =
        Application.get_env(:ragex, :exla_client) ||
          System.get_env("RAGEX_EXLA_CLIENT") ||
          System.get_env("EXLA_CLIENT")

      client =
        case exla_client do
          nil -> if cuda_available?(), do: :cuda, else: :host
          client when is_atom(client) -> client
          client -> String.to_atom(to_string(client))
        end

      # Hardware detection cannot tell whether the installed XLA archive supports
      # CUDA. An unsupported request crashes EXLA's shared client server before
      # the execution-time fallback can recover.
      client =
        if client == :cuda and not cuda_available?() do
          Logger.warning(
            "CUDA requested but the installed EXLA backend has no CUDA devices. Using host CPU."
          )

          :host
        else
          client
        end

      defn_options = [compiler: EXLA, client: client]

      try do
        serving = build_serving(model, tokenizer, sequence_length, defn_options)
        {:ok, serving, tokenizer, model}
      rescue
        e ->
          if defn_options[:client] == :cuda do
            Logger.warning(
              "Failed to initialize EXLA with CUDA (#{Exception.message(e)}). Falling back to host CPU..."
            )

            try do
              serving =
                build_serving(model, tokenizer, sequence_length, compiler: EXLA, client: :host)

              {:ok, serving, tokenizer, model}
            rescue
              fallback_err ->
                {:error, Exception.message(fallback_err)}
            end
          else
            {:error, Exception.message(e)}
          end
      end
    rescue
      e ->
        {:error, Exception.message(e)}
    end

    defp build_serving(model, tokenizer, sequence_length, defn_options) do
      TextEmbedding.text_embedding(model, tokenizer,
        output_attribute: :hidden_state,
        output_pool: :mean_pooling,
        embedding_processor: :l2_norm,
        compile: [batch_size: 32, sequence_length: sequence_length],
        defn_options: defn_options
      )
    end

    defp generate_embedding(text, state) do
      # Truncate very long texts to avoid OOM
      sliced_text = String.slice(text, 0, 5000)

      try do
        result = Nx.Serving.run(state.serving, sliced_text)
        {:ok, result.embedding |> Nx.to_flat_list()}
      rescue
        e ->
          fallback_generate_embedding(sliced_text, state, Exception.message(e))
      catch
        :exit, reason ->
          fallback_generate_embedding(sliced_text, state, inspect(reason))
      end
    end

    defp fallback_generate_embedding(sliced_text, state, error_reason) do
      if state.serving && state.model && state.tokenizer do
        Logger.warning(
          "CUDA/EXLA execution error (#{error_reason}). Attempting host CPU fallback..."
        )

        try do
          host_serving =
            state.host_serving ||
              build_serving(
                state.model,
                state.tokenizer,
                min(state.model_info.max_tokens, 512),
                compiler: EXLA,
                client: :host
              )

          result = Nx.Serving.run(host_serving, sliced_text)
          {:ok, result.embedding |> Nx.to_flat_list()}
        rescue
          e -> {:error, "CUDA and host fallback failed: #{Exception.message(e)}"}
        catch
          :exit, reason -> {:error, "CUDA and host fallback failed: #{inspect(reason)}"}
        end
      else
        {:error, error_reason}
      end
    end

    defp generate_embeddings_batch(texts, state) do
      sliced_texts = Enum.map(texts, &String.slice(&1, 0, 5000))

      try do
        results = Nx.Serving.run(state.serving, sliced_texts)

        embeddings =
          results
          |> Enum.map(fn result ->
            result.embedding |> Nx.to_flat_list()
          end)

        {:ok, embeddings}
      rescue
        e ->
          fallback_generate_embeddings_batch(sliced_texts, state, Exception.message(e))
      catch
        :exit, reason ->
          fallback_generate_embeddings_batch(sliced_texts, state, inspect(reason))
      end
    end

    defp fallback_generate_embeddings_batch(sliced_texts, state, error_reason) do
      if state.serving && state.model && state.tokenizer do
        Logger.warning(
          "CUDA/EXLA execution error (#{error_reason}). Attempting host CPU fallback..."
        )

        try do
          host_serving =
            state.host_serving ||
              build_serving(
                state.model,
                state.tokenizer,
                min(state.model_info.max_tokens, 512),
                compiler: EXLA,
                client: :host
              )

          results = Nx.Serving.run(host_serving, sliced_texts)

          embeddings =
            results
            |> Enum.map(fn result ->
              result.embedding |> Nx.to_flat_list()
            end)

          {:ok, embeddings}
        rescue
          e -> {:error, "CUDA and host fallback failed: #{Exception.message(e)}"}
        catch
          :exit, reason -> {:error, "CUDA and host fallback failed: #{inspect(reason)}"}
        end
      else
        {:error, error_reason}
      end
    end
  else
    @impl true
    def handle_info({:load_model, _model_info}, state) do
      Logger.warning(@unavailable_reason)
      {:noreply, state}
    end

    defp exla_cuda_available?, do: available?()

    defp exla_backend_info do
      %{
        available: available?(),
        compiler: EXLA,
        default_client: :unknown,
        cuda_available: available?(),
        supported_platforms: %{}
      }
    end

    defp generate_embedding(_text, _state), do: {:error, @unavailable_reason}
    defp generate_embeddings_batch(_texts, _state), do: {:error, @unavailable_reason}
  end
end
