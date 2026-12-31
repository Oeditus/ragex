defmodule Ragex.Graph.CallEdges do
  @moduledoc false

  # One edge per caller/callee pair. Keep all distinct source lines on that edge.
  @spec build([map()]) :: [{tuple(), tuple(), :calls, keyword()}]
  def build(calls) do
    calls
    |> Enum.group_by(
      fn c ->
        {{:function, c.from_module, c.from_function, c.from_arity},
         {:function, c.to_module || c.from_module, c.to_function, c.to_arity}}
      end,
      &Map.get(&1, :line)
    )
    |> Enum.map(fn {{from, to}, lines} ->
      lines = lines |> Enum.filter(&(is_integer(&1) and &1 > 0)) |> Enum.uniq() |> Enum.sort()
      {from, to, :calls, [metadata: %{call_lines: lines}]}
    end)
  end

  @spec by_caller([map()]) :: %{optional(term()) => [pos_integer()]}
  def by_caller(edges) do
    Enum.reduce(edges, %{}, fn
      %{from: id, metadata: %{call_lines: lines}}, acc when is_list(lines) ->
        Map.update(acc, id, lines, &(lines ++ &1))

      _, acc ->
        acc
    end)
  end
end
