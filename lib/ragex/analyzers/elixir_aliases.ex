defmodule Ragex.Analyzers.ElixirAliases do
  @moduledoc false

  # MetaAST omits the as: binding. Read literal aliases without expanding
  # macros or evaluating project code. Bindings survive only within a block.
  @spec resolve({:ok, map()} | {:error, term()}, String.t(), atom()) ::
          {:ok, map()} | {:error, term()}
  def resolve({:ok, analysis} = original, source, :elixir) do
    with true <- String.contains?(source, "alias"),
         {:ok, ast} <- Code.string_to_quoted(source) do
      targets = walk(ast, %{}, %{})

      calls =
        Enum.map(analysis.calls, fn call ->
          key = {call.line, call.to_module, call.to_function}

          case Map.get(targets, key) do
            nil -> call
            :ambiguous -> call
            resolved -> %{call | to_module: resolved}
          end
        end)

      {:ok, %{analysis | calls: calls}}
    else
      _ -> original
    end
  end

  def resolve(other, _, _), do: other

  defp walk({:__block__, _, forms}, env, acc) do
    {_, result} =
      Enum.reduce(forms, {env, acc}, fn
        {:alias, _, args}, {aliases, found} when is_list(args) ->
          {bind(args, aliases), found}

        form, {aliases, found} ->
          {aliases, walk(form, aliases, found)}
      end)

    result
  end

  defp walk({:quote, _, _}, _, acc), do: acc

  defp walk({{:., _, [{:__aliases__, _, parts}, fun]}, meta, args}, env, acc)
       when is_atom(fun) and is_list(args) do
    acc =
      if literal?(parts) do
        target = expand(parts, env)
        key = {meta[:line], Module.concat(parts), fun}
        Map.update(acc, key, target, fn old -> if old == target, do: old, else: :ambiguous end)
      else
        acc
      end

    walk(args, env, acc)
  end

  defp walk({_, _, args}, env, acc) when is_list(args), do: walk(args, env, acc)
  defp walk({left, right}, env, acc), do: walk(right, env, walk(left, env, acc))
  defp walk(list, env, acc) when is_list(list), do: Enum.reduce(list, acc, &walk(&1, env, &2))
  defp walk(_, _, acc), do: acc

  defp bind([{{:., _, [{:__aliases__, _, prefix}, :{}]}, _, members} | _], env)
       when is_list(members) do
    Enum.reduce(members, env, fn
      {:__aliases__, _, suffix}, current -> bind([{:__aliases__, [], prefix ++ suffix}], current)
      _, current -> current
    end)
  end

  defp bind([{:__aliases__, _, parts} | opts], env) do
    name =
      case opts do
        [kw] when is_list(kw) -> Keyword.get(kw, :as)
        [] -> nil
        _ -> :unsupported
      end

    if literal?(parts) do
      case name do
        nil -> Map.put(env, List.last(parts), expand(parts, env))
        {:__aliases__, _, [short]} when is_atom(short) -> Map.put(env, short, expand(parts, env))
        _ -> env
      end
    else
      env
    end
  end

  defp bind(_, env), do: env
  defp literal?(parts), do: parts != [] and Enum.all?(parts, &is_atom/1)
  defp expand([first | rest], env), do: Module.concat([Map.get(env, first, first) | rest])
end
