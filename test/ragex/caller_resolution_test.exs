defmodule Ragex.CallerResolutionTest do
  use ExUnit.Case

  alias Ragex.Analyzers.Metastatic

  defp calls(body) do
    {:ok, result} = Metastatic.analyze(body, Path.expand("example.ex"))
    for c <- result.calls, c.to_function == :charge, do: {c.from_function, c.to_module, c.line}
  end

  test "two modules reuse one alias" do
    assert calls("""
           defmodule One do
             alias A.Fees, as: Price
             def a(n), do: Price.charge(n)
           end
           defmodule Two do
             alias B.Fees, as: Price
             def b(n), do: Price.charge(n)
           end
           """) == [{:a, A.Fees, 3}, {:b, B.Fees, 7}]
  end

  test "grouped aliases and function scope" do
    assert calls("""
           defmodule Demo do
             alias A.{Fees, Data}
             def a(n) do
               alias B.Fees
               Fees.charge(n)
             end
             def b(n), do: Fees.charge(n)
             def c(n), do: C.Fees.charge(n)
           end
           """) == [{:a, B.Fees, 5}, {:b, A.Fees, 7}, {:c, C.Fees, 8}]
  end

  test "short alias, nested receiver, original lines" do
    assert calls("""
           defmodule Demo do
             alias A.B
             def run(n) do
               B.Fees.charge(n)
               B.Fees.charge(n)
             end
           end
           """) == [{:run, A.B.Fees, 4}, {:run, A.B.Fees, 5}]
  end
end

defmodule Ragex.Graph.CallEdgesTest do
  use ExUnit.Case
  alias Ragex.Graph.CallEdges

  test "repeat calls retain sorted unique lines and legacy edges are readable" do
    calls =
      for line <- [8, 7, 8, nil, 0],
          do: %{
            from_module: Cart,
            from_function: :checkout,
            from_arity: 1,
            to_module: Fees,
            to_function: :charge,
            to_arity: 1,
            line: line
          }

    [{from, {:function, Fees, :charge, 1}, :calls, [metadata: metadata]}] = CallEdges.build(calls)
    assert metadata.call_lines == [7, 8]

    assert %{^from => [7, 8]} =
             CallEdges.by_caller([
               %{from: from, metadata: metadata},
               %{from: from, metadata: %{weight: 1.0}}
             ])
  end
end
