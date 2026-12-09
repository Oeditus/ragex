defmodule Ragex.Analyzers.CureMetastaticTest do
  use ExUnit.Case, async: true

  @moduletag :cure

  alias Ragex.Analyzers.{DeeperIndexing, MetaASTExtractor}
  alias Ragex.Cure.Loader, as: CureLoader
  alias Ragex.Editor.Formatter
  alias Ragex.Editor.Refactor.MetaAST, as: MetaRefactor
  alias Ragex.Editor.Validators.Cure, as: CureValidator
  alias Ragex.LanguageSupport

  describe "Cure v0.37-v0.40 MetaAST extraction" do
    test "extracts real line numbers, fenced/line docs, and const metadata" do
      source = """
      ###
      Fenced module doc for Config.
      ###
      mod Config
        ## Maximum allowed items.
        const max_items : Int = 100
        local const secret = 42
        fn get_max() -> Int = max_items()
      """

      {:ok, doc} = LanguageSupport.parse_document(source, :cure, preserve_comments: true)
      {:ok, result} = MetaASTExtractor.extract(doc, "config.cure")

      assert [mod] = result.modules
      assert mod.name == "Config"
      assert mod.line > 0
      assert mod.doc =~ "Fenced module doc for Config."

      by_name = Map.new(result.functions, &{&1.name, &1})

      assert by_name[:max_items].line > 0
      assert by_name[:max_items].doc =~ "Maximum allowed items."
      assert by_name[:max_items].visibility == :public
      assert by_name[:max_items].metadata[:const] == true

      assert by_name[:secret].visibility == :private
      assert by_name[:secret].metadata[:const] == true

      assert by_name[:get_max].line > 0
    end

    test "walks multi-clause Cure functions and extracts calls inside clauses" do
      source = """
      mod Math
        fn fact(n: Int) -> Int
          | 0 -> 1
          | k -> k * fact(k - 1)
      """

      {:ok, doc} = LanguageSupport.parse_document(source, :cure)
      {:ok, result} = MetaASTExtractor.extract(doc, "math.cure")

      assert [%{name: :fact, arity: 1, module: "Math"}] = result.functions

      assert Enum.any?(result.calls, fn call ->
               call.from_function == :fact and call.to_function == :fact and call.to_arity == 1
             end)
    end

    test "expands Cure multi-use imports and preserves public use" do
      source = """
      mod App
        public use Std.Core
        use Std.{Io, String, List}

        fn process(xs: List(Int)) -> List(Int) =
          xs |> Std.List.map(_ + 1) |> Std.List.filter(_ != 0)
      """

      {:ok, doc} = LanguageSupport.parse_document(source, :cure)
      {:ok, result} = MetaASTExtractor.extract(doc, "app.cure")

      imported_modules = Enum.map(result.imports, & &1.to_module)

      assert "Std.Core" in imported_modules
      assert "Std.Io" in imported_modules
      assert "Std.String" in imported_modules
      assert "Std.List" in imported_modules

      assert Enum.any?(result.calls, &(&1.to_module == "Std.List" and &1.to_function == :map))
      assert Enum.any?(result.calls, &(&1.to_module == "Std.List" and &1.to_function == :filter))
    end

    test "validates and parses modern Cure v0.37-v0.40 syntax forms" do
      sources = [
        """
        mod Recursion
          fn countdown(n: Nat) -> Nat =
            match n
              Z() -> Z()
              S(k) -> countdown(k)
          termination_by n
          decreasing_by by omega
        """,
        """
        mod Proofs
          fn p(h: Equivalent(Int, a, b), pair: Sigma(x: Int, Bool)) -> Equivalent(Int, a, b) =
            obtain Pair(x, y) = pair
            conv lhs => rewrite using h
            conv rhs => rewrite backwards using h all
            by assumption
        """,
        """
        mod Ind
          fn thm(n: Nat, acc: Nat) -> Equivalent(Nat, n, n) =
            induction n generalizing [acc]
              case Z => reflexive(Z)
              case S(k) => reflexive(S(k))
        """,
        """
        mod Ergonomics
          @allow(:H001)
          @total true
          fn f({@erased a: Type}, @linear x: a) -> a = x
          fn g(Some(x): Option(Int), %[a, b]: Tuple(Int, Int)) -> Int = x + a + b
          fn h(expected: Int, pair: Tuple(Int, Int)) -> Bool =
            match pair
              %[^expected, y] when y > 0 -> true
              _ -> false
        """
      ]

      for source <- sources do
        assert {:ok, :valid} = CureValidator.validate(source)
        assert {:ok, doc} = LanguageSupport.parse_document(source, :cure)
        assert {:ok, result} = MetaASTExtractor.extract(doc, "modern.cure")
        assert length(result.modules) == 1
      end
    end
  end

  describe "Cure MetaAST refactoring" do
    test "renames functions across single-clause and multi-clause definitions" do
      source = """
      mod Math
        fn fact(n: Int) -> Int
          | 0 -> 1
          | k -> k * fact(k - 1)
      """

      assert {:ok, refactored} = MetaRefactor.rename_function(source, :cure, "fact", "factorial")
      assert refactored =~ "fn factorial("
      assert refactored =~ "factorial("
      refute refactored =~ ~r/\bfact\(/
      assert {:ok, :valid} = CureValidator.validate(refactored)
    end

    test "renames modules including public use and multi-use imports" do
      source = """
      mod OldMod
        public use Std.Core
        use Std.{Io, List}
        fn id(x: Int) -> Int = x
      """

      assert {:ok, refactored} = MetaRefactor.rename_module(source, :cure, "OldMod", "NewMod")
      assert refactored =~ "mod NewMod"
      refute refactored =~ "mod OldMod"
      assert {:ok, :valid} = CureValidator.validate(refactored)
    end
  end

  describe "Cure deeper indexing and formatter" do
    test "extracts fenced ### doc blocks alongside # and ## comments" do
      source = """
      ###
      Fenced module documentation.
      Spans multiple lines.
      ###
      mod Docs
        # Implementation note
        ## Function doc
        fn id(x: Int) -> Int = x
      """

      comments = DeeperIndexing.extract_comments(source, :cure)
      texts = Enum.map(comments, &elem(&1, 1))

      assert Enum.any?(texts, &String.contains?(&1, "Fenced module documentation."))
      assert Enum.any?(texts, &String.contains?(&1, "Spans multiple lines."))
      assert Enum.any?(texts, &String.contains?(&1, "Implementation note"))
      assert Enum.any?(texts, &String.contains?(&1, "Function doc"))
      refute Enum.any?(texts, &(&1 == "###"))
    end

    test "detects Cure formatter via Loader.find_executable/0" do
      if CureLoader.find_executable() != nil do
        assert Formatter.available?("example.cure")
      end
    end
  end
end
