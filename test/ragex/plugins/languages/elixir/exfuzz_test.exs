defmodule Ragex.Plugins.Languages.Elixir.ExfuzzTest do
  use ExUnit.Case, async: true

  alias Ragex.Plugins.Languages.Elixir.Exfuzz

  describe "tool_schema/0" do
    test "advertises exfuzz_analyze with path required" do
      schema = Exfuzz.tool_schema()

      assert schema.name == "exfuzz_analyze"
      assert schema.destruction_level == :none
      assert schema.inputSchema.required == ["path"]
      assert schema.inputSchema.properties.path.default == "."
    end

    test "warns that a run is bounded and absence of a crash proves nothing" do
      description = Exfuzz.tool_schema().description

      assert description =~ "bounded: true"
      assert description =~ "absence of evidence"
    end

    test "documents the platform requirements ExFuzz imposes" do
      description = Exfuzz.tool_schema().description

      assert description =~ "OTP 26+"
      assert description =~ "LibAFL"
    end

    test "exposes the bounding options that keep a run affordable" do
      properties = Exfuzz.tool_schema().inputSchema.properties

      for key <- [:timeout, :max_inputs, :targets] do
        assert Map.has_key?(properties, key), "expected #{key} to be documented"
      end

      assert properties.timeout.default == 60_000
    end
  end

  describe "run/1 argument validation" do
    test "rejects a call with no path" do
      assert {:error, msg} = Exfuzz.run(%{})
      assert msg =~ "requires a \"path\" argument"
    end

    test "rejects a non-binary path" do
      assert {:error, msg} = Exfuzz.run(%{"path" => 123})
      assert msg =~ "requires a \"path\" argument"
    end

    test "reports a missing mix.exs instead of shelling out" do
      dir = tmp_dir!("not_a_mix_project")

      assert {:error, msg} = Exfuzz.run(%{"path" => dir})
      assert msg =~ "no mix.exs"
      assert msg =~ dir
    end
  end

  describe "run/1 against a project without ExFuzz" do
    # The realistic failure: a Mix project that does not depend on ExFuzz. `mix
    # fuzz` exits 1 with `The task "fuzz" could not be found`. The bridge must
    # surface that as an actionable error rather than reporting a clean run.
    @tag :external
    @tag timeout: 120_000
    test "surfaces the missing task as an actionable error" do
      dir = tmp_dir!("mix_project_without_exfuzz")

      File.write!(Path.join(dir, "mix.exs"), """
      defmodule NoExFuzz.MixProject do
        use Mix.Project

        def project, do: [app: :no_ex_fuzz, version: "0.1.0", elixir: "~> 1.15"]
      end
      """)

      case Exfuzz.run(%{"path" => dir}) do
        {:error, msg} when is_binary(msg) ->
          assert msg =~ "ExFuzz is not available"
          assert msg =~ "mix.exs"

        # A machine with ex_fuzz installed as a global archive would actually
        # run it; either way it must not claim a crash it did not find.
        {:ok, report} ->
          assert report.crashed == false

        {:error, other} ->
          flunk("unexpected error shape: #{inspect(other)}")
      end
    end
  end

  describe "available?/1" do
    test "returns a boolean" do
      assert is_boolean(Exfuzz.available?())
      assert is_boolean(Exfuzz.available?("."))
    end
  end

  describe "CLI argument mapping" do
    # `mix fuzz` takes targets as positional arguments after the task name, not
    # as a flag. `cli_args/1` is exercised as a `@doc false` seam so the
    # positional/flag split is pinned here rather than discovered in a run.
    test "forwards only the options the caller actually set" do
      assert Exfuzz.cli_args(%{}) == []

      assert Exfuzz.cli_args(%{"max_inputs" => 100}) == ["--max-inputs", "100"]
    end

    test "omits options left at nil rather than passing an empty value" do
      refute "--max-inputs" in Exfuzz.cli_args(%{"max_inputs" => nil})
    end

    test "appends targets as positional arguments, not as a flag" do
      args = Exfuzz.cli_args(%{"targets" => "test/jason_test.exs:6"})

      assert args == ["test/jason_test.exs:6"]
      refute "--targets" in args
    end

    test "splits comma-separated targets and trims them" do
      args = Exfuzz.cli_args(%{"targets" => " test/a_test.exs:6 , test/b_test.exs:2 "})

      assert args == ["test/a_test.exs:6", "test/b_test.exs:2"]
    end

    test "an empty targets string adds nothing" do
      assert Exfuzz.cli_args(%{"targets" => ""}) == []
    end

    test "targets and flags combine without disturbing each other" do
      args = Exfuzz.cli_args(%{"max_inputs" => 10, "targets" => "test/a_test.exs:6"})

      assert args == ["--max-inputs", "10", "test/a_test.exs:6"]
    end
  end

  # The output-reading stage is pure, so it is exercised through the `parse/1`
  # `@doc false` seam (the same way Muex pins `cli_args/1`). These fixtures
  # mirror the ExUnit failure shape `mix fuzz` prints when an input crashes the
  # code under test.
  describe "parse/1 against real ExUnit output" do
    @crashing_output """
    1) test Jason never crashes (JasonTest)
       test/jason_test.exs:6
       Assertion with == failed
       code:  assert Jason.decode!(Jason.encode!(term)) == term
       left:  %{}
       right: %{"a" => 1}

    Finished in 1.2 seconds
    """

    test "a failing fuzz test is read as a crash with its location" do
      report = Exfuzz.parse(@crashing_output)

      assert report.crashed
      assert [crash] = report.crashes
      assert crash.test == "test Jason never crashes"
      assert crash.module == "JasonTest"
      assert crash.location == "test/jason_test.exs:6"
      assert crash.source == :exfuzz
    end

    test "a clean run reports no crash" do
      report = Exfuzz.parse("Finished in 0.8 seconds\n0 failures\n")

      refute report.crashed
      assert report.crashes == []
    end

    test "seed corpus paths written by ExFuzz are reported" do
      report = Exfuzz.parse("saved input to test/fixtures/fuzz/jason_test/crash_1\n")

      assert report.corpus_files == ["test/fixtures/fuzz/jason_test/crash_1"]
    end

    test "several crashes are all reported, not just the first" do
      output = """
      1) test a (ATest)
         test/a_test.exs:4

      2) test b (BTest)
         test/b_test.exs:9
      """

      report = Exfuzz.parse(output)

      assert length(report.crashes) == 2
      assert Enum.map(report.crashes, & &1.module) == ["ATest", "BTest"]
    end

    test "a crash word alone does not invent a crash entry" do
      # `crashed` is a coarse flag; `crashes` is the enumerable list. A run
      # whose output mentions a crash without an ExUnit failure header must not
      # fabricate a crash with a made-up location.
      report = Exfuzz.parse("the fuzzer found a crash but printed no header\n")

      assert report.crashed
      assert report.crashes == []
    end

    test "raw output is truncated rather than passed through unbounded" do
      report = Exfuzz.parse(String.duplicate("x", 10_000))

      assert String.length(report.raw_tail) < 2_100
      assert String.ends_with?(report.raw_tail, "...")
    end
  end

  defp tmp_dir!(name) do
    dir =
      Path.join(System.tmp_dir!(), "ragex_exfuzz_#{name}_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end
end
