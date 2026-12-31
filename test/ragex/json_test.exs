defmodule Ragex.JSONTest do
  use ExUnit.Case, async: true

  alias Ragex.JSON

  test "encodes and decodes nil as JSON null" do
    encoded = JSON.encode!(%{a: nil, b: [nil, true, false, 1, "ok"]})
    assert JSON.decode!(encoded) == %{"a" => nil, "b" => [nil, true, false, 1, "ok"]}
  end

  test "encodes calendar structs as ISO 8601 strings" do
    dt = ~U[2026-12-31 18:00:00Z]
    ndt = ~N[2026-12-31 18:00:00]
    date = ~D[2026-12-31]
    time = ~T[18:00:00]

    encoded = JSON.encode!(%{dt: dt, ndt: ndt, date: date, time: time})

    assert JSON.decode!(encoded) == %{
             "dt" => "2026-12-31T18:00:00Z",
             "ndt" => "2026-12-31T18:00:00",
             "date" => "2026-12-31",
             "time" => "18:00:00"
           }
  end

  test "supports pretty: true" do
    pretty = JSON.encode!(%{a: 1, b: nil}, pretty: true)
    assert String.contains?(pretty, "\n")
    assert JSON.decode!(pretty) == %{"a" => 1, "b" => nil}
  end

  test "supports keys: :atoms and keys: :atoms!" do
    json = ~s({"status": "ok", "nested": {"count": 2, "empty": null}})
    assert JSON.decode!(json, keys: :atoms) == %{status: "ok", nested: %{count: 2, empty: nil}}
    assert JSON.decode!(json, keys: :atoms!) == %{status: "ok", nested: %{count: 2, empty: nil}}
  end

  test "encode/2 and decode/2 return tagged tuples" do
    assert {:ok, encoded} = JSON.encode(%{ok: true})
    assert {:ok, %{"ok" => true}} = JSON.decode(encoded)
    assert {:error, _} = JSON.decode("{invalid")
    assert {:error, _} = JSON.encode({:tuple, :not_json})
  end
end
