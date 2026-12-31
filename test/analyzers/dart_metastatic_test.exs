defmodule Ragex.Analyzers.DartMetastaticTest do
  @moduledoc """
  Locks in Ragex's alignment with `metastatic` 0.48's Dart adapter
  (`Metastatic.Adapters.Dart` and `Metastatic.Adapters.Dart.Flutter`).

  Unit tests exercise `Dart.ToMeta`, `Dart.FromMeta`, `MetaASTExtractor`,
  `DeeperIndexing`, and `Refactor.MetaAST` directly on M1 JSON / MetaAST
  documents so they run everywhere even without the Dart SDK installed.
  End-to-end parsing and round-trip refactoring tests run when
  `Languages.available?(:dart)`.
  """

  use ExUnit.Case, async: true

  alias Metastatic.{Adapters.Dart, Document}
  alias Ragex.Analyzers.{DeeperIndexing, MetaASTExtractor}
  alias Ragex.Editor.Formatter
  alias Ragex.Editor.Refactor.MetaAST, as: MetaRefactor
  alias Ragex.{Languages, LanguageSupport}

  describe "MetaASTExtractor with Dart MetaAST (Metastatic 0.48)" do
    test "derives module name for empty CompilationUnit, extracts directives, classes, Flutter widgets, and calls" do
      m1_ast = %{
        "kind" => "CompilationUnit",
        "name" => "",
        "span" => %{"line" => 1, "col" => 1},
        "children" => [
          %{
            "kind" => "ImportDirective",
            "name" => "dart:math",
            "extra" => %{"prefix" => "math"},
            "span" => %{"line" => 1, "col" => 1}
          },
          %{
            "kind" => "ExportDirective",
            "name" => "src/point.dart",
            "span" => %{"line" => 2, "col" => 1}
          },
          %{
            "kind" => "PartDirective",
            "name" => "geometry.g.dart",
            "span" => %{"line" => 3, "col" => 1}
          },
          %{
            "kind" => "ClassDeclaration",
            "name" => "MyApp",
            "type_node" => %{"kind" => "TypeAnnotation", "name" => "StatelessWidget"},
            "span" => %{"line" => 5, "col" => 1},
            "children" => [
              %{
                "kind" => "MethodDeclaration",
                "name" => "build",
                "span" => %{"line" => 6, "col" => 3},
                "children" => [
                  %{
                    "kind" => "FormalParameter",
                    "name" => "context",
                    "value_type" => "required_positional"
                  },
                  %{"kind" => "BlockFunctionBody", "children" => []}
                ]
              }
            ]
          },
          %{
            "kind" => "FunctionDeclaration",
            "name" => "main",
            "span" => %{"line" => 10, "col" => 1},
            "children" => [
              %{
                "kind" => "BlockFunctionBody",
                "children" => [
                  %{
                    "kind" => "MethodInvocation",
                    "name" => "origin",
                    "extra" => %{"has_target" => true},
                    "span" => %{"line" => 11, "col" => 3},
                    "children" => [
                      %{"kind" => "SimpleIdentifier", "name" => "Point"},
                      %{"kind" => "ArgumentList", "children" => []}
                    ]
                  },
                  %{
                    "kind" => "MethodInvocation",
                    "name" => "dist",
                    "extra" => %{"has_target" => true},
                    "span" => %{"line" => 12, "col" => 3},
                    "children" => [
                      %{"kind" => "SimpleIdentifier", "name" => "p"},
                      %{
                        "kind" => "ArgumentList",
                        "children" => [%{"kind" => "SimpleIdentifier", "name" => "other"}]
                      }
                    ]
                  }
                ]
              }
            ]
          }
        ]
      }

      assert {:ok, meta_ast, metadata} = Dart.to_meta(m1_ast)
      doc = Document.new(meta_ast, :dart, metadata)

      assert {:ok, result} = MetaASTExtractor.extract(doc, "lib/geometry.dart")

      file_mod = Enum.find(result.modules, &(&1.name == "geometry"))
      assert file_mod != nil
      assert file_mod.metadata.container_type == :module

      widget_mod = Enum.find(result.modules, &(&1.name == "MyApp"))
      assert widget_mod != nil
      assert widget_mod.metadata.container_type == :class
      assert widget_mod.metadata.flutter_widget == :stateless_widget

      import_pairs = Enum.map(result.imports, &{&1.to_module, &1.type})
      assert {"dart:math", :import} in import_pairs
      assert {"src/point.dart", :export} in import_pairs
      assert {"geometry.g.dart", :part} in import_pairs

      main_fn = Enum.find(result.functions, &(&1.name == :main))
      assert main_fn.module == "geometry"
      assert main_fn.arity == 0

      origin_call = Enum.find(result.calls, &(&1.to_function == :origin))
      assert origin_call.to_module == "Point"
      assert origin_call.to_arity == 0

      dist_call = Enum.find(result.calls, &(&1.to_function == :dist))
      assert dist_call.to_module == "geometry"
      assert dist_call.to_arity == 1
    end
  end

  describe "DeeperIndexing with Dart" do
    test "extracts Dart strings and comments" do
      source = """
      /// Computes greeting text.
      // Single-line comment
      String greet(String name) {
        /* Block comment */
        final msg = 'Hello world';
        final sql = "SELECT * FROM users";
        final doc = '''Triple quoted string''';
        return msg;
      }
      """

      strings = DeeperIndexing.extract_strings(source, :dart) |> Enum.map(&elem(&1, 1))
      assert "Hello world" in strings
      assert "SELECT * FROM users" in strings
      assert "Triple quoted string" in strings

      comments = DeeperIndexing.extract_comments(source, :dart) |> Enum.map(&elem(&1, 1))
      assert Enum.any?(comments, &String.contains?(&1, "Computes greeting text."))
      assert Enum.any?(comments, &String.contains?(&1, "Block comment"))
    end
  end

  describe "Refactor.MetaAST with Dart MetaAST (no toolchain needed)" do
    test "rename_module_doc updates class, parent, constructor, receiver, and Dart type annotations" do
      type_point =
        {:type_annotation,
         [
           annotation_type: :type,
           name: "Point",
           dart_kind: "TypeAnnotation",
           original_dart: %{"kind" => "TypeAnnotation", "name" => "Point", "source" => "Point"}
         ], []}

      ast =
        {:container, [container_type: :module, name: "", language: :dart],
         [
           {:container, [container_type: :class, name: "Point", parent: nil, language: :dart],
            [
              {:function_def,
               [
                 name: "Point",
                 constructor: true,
                 params: [],
                 arity: 0,
                 visibility: :public,
                 language: :dart
               ], []},
              {:function_def,
               [
                 name: "origin",
                 params: [
                   {:param, [name: "other", kind: :positional, dart_type: type_point], "other"}
                 ],
                 arity: 1,
                 visibility: :private,
                 dart_return_type: type_point,
                 language: :dart
               ],
               [
                 {:function_call, [name: "Point", dart_has_target: false], []},
                 {:function_call,
                  [
                    name: "Point",
                    constructor: true,
                    dart_constructor: {:variable, [scope: :local], "Point"}
                  ], []},
                 {:function_call,
                  [
                    name: "origin",
                    dart_has_target: true,
                    receiver: {:variable, [scope: :local], "Point"}
                  ], []}
               ]}
            ]},
           {:container, [container_type: :class, name: "Child", parent: "Point", language: :dart],
            []}
         ]}

      doc = Document.new(ast, :dart, %{})
      assert {:ok, new_doc} = MetaRefactor.rename_module_doc(doc, "Point", "Vec")

      {:container, _, [vec_class, child_class]} = new_doc.ast
      {:container, vec_meta, [ctor, origin_fn]} = vec_class
      {:container, child_meta, []} = child_class

      assert vec_meta[:name] == "Vec"
      assert child_meta[:parent] == "Vec"

      {:function_def, ctor_meta, _} = ctor
      assert ctor_meta[:name] == "Vec"

      {:function_def, origin_meta, [bare_ctor, const_ctor, static_call]} = origin_fn
      {:type_annotation, ret_meta, _} = origin_meta[:dart_return_type]
      assert ret_meta[:name] == "Vec"
      refute Map.has_key?(ret_meta[:original_dart], "source")

      [{:param, pmeta, "other"}] = origin_meta[:params]
      {:type_annotation, ptype_meta, _} = pmeta[:dart_type]
      assert ptype_meta[:name] == "Vec"

      {:function_call, bare_meta, _} = bare_ctor
      assert bare_meta[:name] == "Vec"

      {:function_call, const_meta, _} = const_ctor
      assert const_meta[:name] == "Vec"
      assert {:variable, _, "Vec"} = const_meta[:dart_constructor]

      {:function_call, static_meta, _} = static_call
      assert {:variable, _, "Vec"} = static_meta[:receiver]

      # Ensure Dart.FromMeta reifies the renamed AST cleanly
      assert {:ok, m1} = Dart.from_meta(new_doc.ast)
      assert m1["kind"] == "CompilationUnit"
    end
  end

  describe "end-to-end Dart toolchain integration (requires Dart SDK)" do
    @tag :dart
    test "parses, extracts, and refactors real Dart and Flutter source" do
      if Languages.available?(:dart) do
        source = """
        import 'dart:math' as math;

        class Point {
          final double x;
          Point(this.x);
          static Point origin() => Point(0.0);
          double dist(Point other) => math.sqrt(x);
        }

        class Child extends Point {
          Child(double x) : super(x);
        }

        class MyApp extends StatelessWidget {
          Widget build(BuildContext context) {
            return Container(child: Text('Hello'));
          }
        }

        void main() {
          final p = Point(1.0);
          final o = Point.origin();
          p.dist(o);
        }
        """

        assert {:ok, doc} = LanguageSupport.parse_document(source, :dart)
        assert {:ok, extracted} = MetaASTExtractor.extract(doc, "lib/sample.dart")

        assert Enum.any?(extracted.modules, &(&1.name == "sample"))
        assert Enum.any?(extracted.modules, &(&1.name == "Point"))

        widget = Enum.find(extracted.modules, &(&1.name == "MyApp"))
        assert widget.metadata.flutter_widget == :stateless_widget

        assert Enum.any?(extracted.imports, &(&1.to_module == "dart:math" and &1.type == :import))

        assert {:ok, renamed_fn} = MetaRefactor.rename_function(source, :dart, "dist", "distance")
        assert renamed_fn =~ "double distance("
        assert renamed_fn =~ "p.distance(o)"

        assert {:ok, renamed_cls} = MetaRefactor.rename_module(source, :dart, "Point", "Vec")
        assert renamed_cls =~ "class Vec {"
        assert renamed_cls =~ "Vec(this.x);"
        assert renamed_cls =~ "static Vec origin() => Vec(0.0);"
        assert renamed_cls =~ "class Child extends Vec {"
        assert renamed_cls =~ "final p = Vec(1.0);"
        assert renamed_cls =~ "final o = Vec.origin();"

        assert Formatter.available?("lib/sample.dart")
      end
    end

    @tag :dart
    test "parses cascaded index expressions without stack overflow (Metastatic 0.48.2)" do
      if Languages.available?(:dart) do
        source = """
        void fill(List<int> xs) {
          xs..[0] = 1..[1] = 2;
        }
        """

        assert {:ok, %Document{language: :dart}} = LanguageSupport.parse_document(source, :dart)
      end
    end
  end
end
