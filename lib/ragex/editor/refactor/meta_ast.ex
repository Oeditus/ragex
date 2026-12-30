defmodule Ragex.Editor.Refactor.MetaAST do
  @moduledoc """
  Language-agnostic refactoring operations via Metastatic MetaAST.

  Performs AST-aware rename operations on any language supported by
  Metastatic by traversing and transforming the MetaAST representation,
  then converting back to source code via `Metastatic.Builder.to_source/1`.

  ## Supported Operations

  - `rename_function/4` -- renames a function definition and all call sites
  - `rename_module/3` -- renames a module/class and updates references

  ## Usage

      alias Ragex.Editor.Refactor.MetaAST, as: MetaRefactor

      {:ok, new_source} = MetaRefactor.rename_function(source, :elixir, "old_name", "new_name")
      {:ok, new_source} = MetaRefactor.rename_module(source, :elixir, "OldModule", "NewModule")
  """

  alias Metastatic.{AST, Builder, Document}
  alias Ragex.Cure.Loader, as: CureLoader

  @doc """
  Renames a function definition and all its call sites in source code.

  ## Parameters

  - `source` -- source code string
  - `language` -- language atom
  - `old_name` -- current function name (string)
  - `new_name` -- new function name (string)
  - `opts` -- options
    - `:arity` -- only rename functions with this arity (default: all arities)
    - `:module` -- only rename within this module/container (default: all)

  ## Returns

  - `{:ok, new_source}` on success
  - `{:error, reason}` on failure
  """
  @spec rename_function(String.t(), atom(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def rename_function(source, language, old_name, new_name, opts \\ []) do
    target_arity = Keyword.get(opts, :arity)
    target_module = Keyword.get(opts, :module)

    maybe_load_cure(language)

    with {:ok, doc} <- Builder.from_source(source, language) do
      {new_ast, _acc} =
        AST.traverse(
          doc.ast,
          nil,
          fn node, acc ->
            {rename_fn_pre(node, old_name, new_name, target_arity, target_module), acc}
          end,
          fn node, acc -> {node, acc} end
        )

      new_doc = %{doc | ast: new_ast}
      Builder.to_source(new_doc)
    end
  end

  @doc """
  Renames a module/class and updates all references in source code.

  ## Parameters

  - `source` -- source code string
  - `language` -- language atom
  - `old_name` -- current module name (string, e.g. "MyApp.OldModule")
  - `new_name` -- new module name (string, e.g. "MyApp.NewModule")

  ## Returns

  - `{:ok, new_source}` on success
  - `{:error, reason}` on failure
  """
  @spec rename_module(String.t(), atom(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def rename_module(source, language, old_name, new_name) do
    maybe_load_cure(language)

    with {:ok, doc} <- Builder.from_source(source, language) do
      {new_ast, _acc} =
        AST.traverse(
          doc.ast,
          nil,
          fn node, acc -> {rename_mod_pre(node, old_name, new_name), acc} end,
          fn node, acc -> {node, acc} end
        )

      new_doc = %{doc | ast: new_ast}
      Builder.to_source(new_doc)
    end
  end

  @doc """
  Same as `rename_function/5` but operates on a `Metastatic.Document` directly.

  Returns `{:ok, new_doc}` with the transformed document.
  """
  @spec rename_function_doc(Document.t(), String.t(), String.t(), keyword()) ::
          {:ok, Document.t()}
  def rename_function_doc(%Document{} = doc, old_name, new_name, opts \\ []) do
    target_arity = Keyword.get(opts, :arity)
    target_module = Keyword.get(opts, :module)

    {new_ast, _acc} =
      AST.traverse(
        doc.ast,
        nil,
        fn node, acc ->
          {rename_fn_pre(node, old_name, new_name, target_arity, target_module), acc}
        end,
        fn node, acc -> {node, acc} end
      )

    {:ok, %{doc | ast: new_ast}}
  end

  @doc """
  Same as `rename_module/4` but operates on a `Metastatic.Document` directly.
  """
  @spec rename_module_doc(Document.t(), String.t(), String.t()) :: {:ok, Document.t()}
  def rename_module_doc(%Document{} = doc, old_name, new_name) do
    {new_ast, _acc} =
      AST.traverse(
        doc.ast,
        nil,
        fn node, acc -> {rename_mod_pre(node, old_name, new_name), acc} end,
        fn node, acc -> {node, acc} end
      )

    {:ok, %{doc | ast: new_ast}}
  end

  # Private functions

  # -- Function rename helpers --

  # Rename function_def nodes
  #
  # `:name` is a display string. When the definition has a receiver
  # (`def self.list`, `def Foo.bar`) it is qualified, so only the trailing
  # segment is the function name and the receiver prefix must be preserved.
  defp rename_fn_pre({:function_def, meta, body}, old_name, new_name, target_arity, target_module) do
    name = Keyword.get(meta, :name)
    params = Keyword.get(meta, :params, [])
    arity = length(params)

    meta =
      meta
      |> transform_function_meta(fn node ->
        rename_fn_pre(node, old_name, new_name, target_arity, target_module)
      end)

    if bare_name(name) == old_name and arity_matches?(arity, target_arity) and
         module_matches?(meta, target_module) do
      {:function_def, Keyword.put(meta, :name, requalify(name, new_name)), body}
    else
      {:function_def, meta, body}
    end
  end

  # Rename function_call nodes (bare calls, qualified calls, and method calls)
  #
  # `:name` is a display string only -- since Metastatic 0.44 Ruby carries the
  # receiver of a qualified call in `:receiver`, since Metastatic 0.45
  # JavaScript/TypeScript carries a non-bare callee (such as a `member_access`
  # chain) in `:callee`, and since Metastatic 0.47 C++ represents method calls
  # (`obj.foo(x)` / `ptr->foo(x)`) by prepending `{:attribute_access,
  # [attribute: "foo", ...], [recv]}` ahead of the call arguments (which
  # `Cpp.FromMeta` checks against `:name`).
  # Renaming therefore rewrites the trailing segment of `:name`, updates the
  # property segment of a `member_access` `:callee` or leading C++
  # `:attribute_access` when present, and leaves `:receiver` untouched.
  defp rename_fn_pre(
         {:function_call, meta, args},
         old_name,
         new_name,
         target_arity,
         _target_module
       ) do
    call_name = Keyword.get(meta, :name, "")
    call_arity = call_arity(args, bare_name(call_name))

    if bare_name(call_name) == old_name and arity_matches?(call_arity, target_arity) do
      meta =
        meta
        |> Keyword.put(:name, requalify(call_name, new_name))
        |> maybe_rename_callee_property(old_name, new_name)

      args = maybe_rename_method_attribute(args, old_name, new_name)

      {:function_call, meta, args}
    else
      {:function_call, meta, args}
    end
  end

  # Rename Erlang `-export([foo/1, ...])` entries when renaming a function.
  # Metastatic 0.45 reifies `:import` with `import_type: :export` back into
  # `-export([...]).`, so keeping `:names` in sync preserves valid exports.
  defp rename_fn_pre(
         {:import, meta, children},
         old_name,
         new_name,
         target_arity,
         _target_module
       ) do
    if Keyword.get(meta, :import_type) == :export and is_list(Keyword.get(meta, :names)) do
      names =
        Enum.map(Keyword.get(meta, :names), fn entry ->
          rename_export_entry(entry, old_name, new_name, target_arity)
        end)

      {:import, Keyword.put(meta, :names, names), children}
    else
      {:import, meta, children}
    end
  end

  # Pass through everything else
  defp rename_fn_pre(node, _old, _new, _arity, _module), do: node

  # -- Module rename helpers --

  # Rename container (module/class/struct/namespace) nodes and superclass parents
  defp rename_mod_pre({:container, meta, body}, old_name, new_name) do
    meta =
      if Keyword.get(meta, :name) == old_name do
        Keyword.put(meta, :name, new_name)
      else
        meta
      end

    meta =
      if Keyword.get(meta, :parent) == old_name do
        Keyword.put(meta, :parent, new_name)
      else
        meta
      end

    {:container, meta, body}
  end

  # Rename C++/Dart constructors and destructors when renaming their enclosing
  # class/struct, update Dart return/parameter type annotations, and rewrite
  # Cure metadata subtrees (`:clauses`, `:where`, `:termination_by`, `:decreasing_by`).
  defp rename_mod_pre({:function_def, meta, body}, old_name, new_name) do
    name = Keyword.get(meta, :name)

    meta =
      meta
      |> transform_function_meta(fn node ->
        rename_mod_pre(node, old_name, new_name)
      end)
      |> maybe_rename_dart_type_key(:dart_return_type, old_name, new_name)
      |> maybe_rename_dart_type_key(:dart_type, old_name, new_name)
      |> maybe_rename_param_types(old_name, new_name)

    cond do
      Keyword.get(meta, :constructor) == true and name == old_name ->
        {:function_def, Keyword.put(meta, :name, new_name), body}

      name == "~" <> old_name ->
        {:function_def, Keyword.put(meta, :name, "~" <> new_name), body}

      true ->
        {:function_def, meta, body}
    end
  end

  # Rename import source references (including Cure multi-use `use Prefix.{ModA, ModB}`)
  defp rename_mod_pre({:import, meta, children}, old_name, new_name) do
    source = Keyword.get(meta, :source, "")
    items = Keyword.get(meta, :items)

    cond do
      source == old_name ->
        {:import, Keyword.put(meta, :source, new_name), children}

      is_list(items) and is_binary(source) and String.starts_with?(old_name, source <> ".") and
          String.starts_with?(new_name, source <> ".") ->
        old_item = String.replace_prefix(old_name, source <> ".", "")
        new_item = String.replace_prefix(new_name, source <> ".", "")

        updated_items =
          Enum.map(items, fn
            ^old_item -> new_item
            other -> other
          end)

        {:import, Keyword.put(meta, :items, updated_items), children}

      true ->
        {:import, meta, children}
    end
  end

  # Rename qualified function calls whose receiver or callee names the old
  # module, as well as constructor calls (`new OldClass()`).
  #
  # Ruby carries the receiver in `:receiver` (Metastatic 0.44+), while
  # JavaScript/TypeScript carries a non-bare callee in `:callee` (Metastatic
  # 0.45+); `:name` is only a display rendering. Both metadata keys and `:name`
  # are rewritten so that the reified call and its display string agree.
  defp rename_mod_pre({:function_call, meta, args}, old_name, new_name) do
    call_name = Keyword.get(meta, :name, "")

    meta =
      meta
      |> maybe_rename_receiver_module(old_name, new_name)
      |> maybe_rename_callee_module(old_name, new_name)
      |> maybe_rename_dart_constructor(old_name, new_name)

    cond do
      String.starts_with?(call_name, old_name <> ".") ->
        suffix = String.slice(call_name, String.length(old_name)..-1//1)
        {:function_call, Keyword.put(meta, :name, new_name <> suffix), args}

      String.starts_with?(call_name, old_name <> "::") ->
        suffix = String.slice(call_name, String.length(old_name)..-1//1)
        {:function_call, Keyword.put(meta, :name, new_name <> suffix), args}

      Keyword.get(meta, :constructor) == true and call_name == old_name ->
        {:function_call, Keyword.put(meta, :name, new_name), args}

      Keyword.get(meta, :dart_has_target) == false and call_name == old_name ->
        {:function_call, Keyword.put(meta, :name, new_name), args}

      true ->
        {:function_call, meta, args}
    end
  end

  # Rename Dart declared type annotations (`Point x`, `Point get()`).
  defp rename_mod_pre({:type_annotation, meta, children}, old_name, new_name) do
    rename_type_annotation({:type_annotation, meta, children}, old_name, new_name)
  end

  # Rename Dart type annotations attached to variable declarations/assignments.
  defp rename_mod_pre({:assignment, meta, children}, old_name, new_name) do
    {:assignment, maybe_rename_dart_type_key(meta, :dart_type, old_name, new_name), children}
  end

  # Rename C++ scope-qualified identifiers (`OldNs::VAL`, `OldEnum::Item`) and
  # Dart type annotations on variable declarations.
  defp rename_mod_pre({:variable, meta, name}, old_name, new_name) when is_binary(name) do
    meta = maybe_rename_dart_type_key(meta, :dart_type, old_name, new_name)

    if String.starts_with?(name, old_name <> "::") do
      suffix = String.slice(name, String.length(old_name)..-1//1)
      {:variable, meta, new_name <> suffix}
    else
      {:variable, meta, name}
    end
  end

  # Pass through everything else
  defp rename_mod_pre(node, _old, _new), do: node

  # -- Helpers --

  defp maybe_load_cure(:cure), do: _ = CureLoader.ensure_loaded()
  defp maybe_load_cure(_language), do: :ok

  defp transform_function_meta(meta, pre_fn) do
    meta =
      case Keyword.get(meta, :clauses) do
        clauses when is_list(clauses) ->
          updated = Enum.map(clauses, &transform_clause(&1, pre_fn))
          Keyword.put(meta, :clauses, updated)

        _ ->
          meta
      end

    Enum.reduce([:where, :termination_by, :decreasing_by], meta, fn key, acc ->
      case Keyword.get(acc, key) do
        nil ->
          acc

        ast ->
          Keyword.put(acc, key, traverse_sub_ast(ast, pre_fn))
      end
    end)
  end

  defp transform_clause(clause, pre_fn) when is_map(clause) do
    clause =
      case Map.get(clause, :guard) do
        nil -> clause
        guard -> Map.put(clause, :guard, traverse_sub_ast(guard, pre_fn))
      end

    case Map.get(clause, :body) do
      nil -> clause
      body -> Map.put(clause, :body, traverse_sub_ast(body, pre_fn))
    end
  end

  defp transform_clause(clause, _pre_fn), do: clause

  defp traverse_sub_ast(list, pre_fn) when is_list(list) do
    Enum.map(list, &traverse_sub_ast(&1, pre_fn))
  end

  defp traverse_sub_ast(node, pre_fn) do
    {new_node, _acc} =
      AST.traverse(
        node,
        nil,
        fn n, acc -> {pre_fn.(n), acc} end,
        fn n, acc -> {n, acc} end
      )

    new_node
  end

  defp maybe_rename_receiver_module(meta, old_name, new_name) do
    case Keyword.get(meta, :receiver) do
      {:literal, recv_meta, ^old_name} ->
        Keyword.put(meta, :receiver, {:literal, recv_meta, new_name})

      {:variable, recv_meta, ^old_name} ->
        Keyword.put(meta, :receiver, {:variable, recv_meta, new_name})

      _ ->
        meta
    end
  end

  defp maybe_rename_dart_constructor(meta, old_name, new_name) do
    case Keyword.get(meta, :dart_constructor) do
      {:variable, cmeta, ^old_name} ->
        Keyword.put(meta, :dart_constructor, {:variable, cmeta, new_name})

      {:type_annotation, _tmeta, _children} = type_node ->
        Keyword.put(
          meta,
          :dart_constructor,
          rename_type_annotation(type_node, old_name, new_name)
        )

      _ ->
        meta
    end
  end

  defp maybe_rename_dart_type_key(meta, key, old_name, new_name) do
    case Keyword.get(meta, key) do
      {:type_annotation, _tmeta, _children} = type_node ->
        Keyword.put(meta, key, rename_type_annotation(type_node, old_name, new_name))

      _ ->
        meta
    end
  end

  defp maybe_rename_param_types(meta, old_name, new_name) do
    case Keyword.get(meta, :params) do
      params when is_list(params) ->
        updated =
          Enum.map(params, fn
            {:param, pmeta, pname} ->
              {:param, maybe_rename_dart_type_key(pmeta, :dart_type, old_name, new_name), pname}

            other ->
              other
          end)

        Keyword.put(meta, :params, updated)

      _ ->
        meta
    end
  end

  defp rename_type_annotation({:type_annotation, meta, children}, old_name, new_name) do
    if Keyword.get(meta, :name) == old_name do
      updated_meta =
        meta
        |> Keyword.put(:name, new_name)
        |> Keyword.update(:original_dart, nil, fn
          orig when is_map(orig) -> orig |> Map.put("name", new_name) |> Map.delete("source")
          other -> other
        end)

      {:type_annotation, updated_meta, children}
    else
      {:type_annotation, meta, children}
    end
  end

  defp maybe_rename_callee_property(meta, old_name, new_name) do
    case Keyword.get(meta, :callee) do
      {:function_call, cmeta, [obj, {:variable, vmeta, ^old_name}]} ->
        if Keyword.get(cmeta, :name) == "member_access" and Keyword.get(cmeta, :computed) != true do
          Keyword.put(
            meta,
            :callee,
            {:function_call, cmeta, [obj, {:variable, vmeta, new_name}]}
          )
        else
          meta
        end

      _ ->
        meta
    end
  end

  defp maybe_rename_callee_module(meta, old_name, new_name) do
    case Keyword.get(meta, :callee) do
      nil ->
        meta

      callee ->
        Keyword.put(meta, :callee, rename_callee_root(callee, old_name, new_name))
    end
  end

  defp rename_callee_root({:variable, vmeta, old_name}, old_name, new_name) do
    {:variable, vmeta, new_name}
  end

  defp rename_callee_root({:function_call, cmeta, [obj, prop]}, old_name, new_name) do
    if Keyword.get(cmeta, :name) == "member_access" do
      {:function_call, cmeta, [rename_callee_root(obj, old_name, new_name), prop]}
    else
      {:function_call, cmeta, [obj, prop]}
    end
  end

  defp rename_callee_root(other, _old_name, _new_name), do: other

  defp rename_export_entry(entry, old_name, new_name, target_arity) when is_binary(entry) do
    case String.split(entry, "/", parts: 2) do
      [^old_name, arity_str] ->
        case Integer.parse(arity_str) do
          {arity, ""} ->
            if arity_matches?(arity, target_arity), do: "#{new_name}/#{arity}", else: entry

          _ ->
            entry
        end

      _ ->
        entry
    end
  end

  defp rename_export_entry(entry, _old_name, _new_name, _target_arity), do: entry

  defp call_arity([{:attribute_access, ameta, _} | rest], bare_call_name) when is_list(ameta) do
    if Keyword.get(ameta, :attribute) == bare_call_name do
      length(rest)
    else
      length(rest) + 1
    end
  end

  defp call_arity(args, _bare_call_name), do: length(args)

  defp maybe_rename_method_attribute(
         [{:attribute_access, ameta, receiver} | rest],
         old_name,
         new_name
       )
       when is_list(ameta) do
    if Keyword.get(ameta, :attribute) == old_name do
      [{:attribute_access, Keyword.put(ameta, :attribute, new_name), receiver} | rest]
    else
      [{:attribute_access, ameta, receiver} | rest]
    end
  end

  defp maybe_rename_method_attribute(args, _old_name, _new_name), do: args

  # The trailing segment of a possibly-qualified display name (`Mod.fn` or `Ns::fn`).
  defp bare_name(name) when is_binary(name) do
    cond do
      String.contains?(name, ".") -> name |> String.split(".") |> List.last()
      String.contains?(name, "::") -> name |> String.split("::") |> List.last()
      true -> name
    end
  end

  defp bare_name(name), do: name

  # Replaces the trailing segment of a display name, keeping any qualifier.
  defp requalify(name, new_name) when is_binary(name) do
    cond do
      String.contains?(name, ".") ->
        name |> String.split(".") |> Enum.drop(-1) |> Kernel.++([new_name]) |> Enum.join(".")

      String.contains?(name, "::") ->
        name |> String.split("::") |> Enum.drop(-1) |> Kernel.++([new_name]) |> Enum.join("::")

      true ->
        new_name
    end
  end

  defp requalify(_name, new_name), do: new_name

  defp arity_matches?(_actual, nil), do: true
  defp arity_matches?(actual, target), do: actual == target

  defp module_matches?(_meta, nil), do: true

  defp module_matches?(meta, target_module) do
    Keyword.get(meta, :module) == target_module or
      Keyword.get(meta, :container) == target_module
  end
end
