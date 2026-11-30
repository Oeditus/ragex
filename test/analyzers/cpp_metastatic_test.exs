defmodule Ragex.Analyzers.CppMetastaticTest do
  @moduledoc """
  Locks in Ragex's alignment with `metastatic` 0.47's C++ adapter
  (`Metastatic.Adapters.Cpp`).

  Most tests exercise `Cpp.ToMeta`, `Cpp.FromMeta`, `Cpp.unparse/1`,
  `MetaASTExtractor`, and `Refactor.MetaAST` directly on M1 JSON / MetaAST
  documents so they run everywhere even without LLVM/libclang headers
  installed. End-to-end parsing tests run when `Languages.available?(:cpp)`.
  """

  use ExUnit.Case, async: true

  alias Metastatic.{Adapters.Cpp, Builder, Document}
  alias Ragex.Analyzers.MetaASTExtractor
  alias Ragex.Editor.Refactor.MetaAST, as: MetaRefactor
  alias Ragex.Languages

  describe "MetaASTExtractor with C++ MetaAST (Metastatic 0.47)" do
    test "extracts namespaces, classes, structs, methods, and imports" do
      m1_ast = %{
        "kind" => "File",
        "span" => %{"line" => 1, "col" => 1},
        "children" => [
          %{
            "kind" => "IncludeDirective",
            "name" => "vector",
            "system" => true,
            "span" => %{"line" => 1, "col" => 1}
          },
          %{
            "kind" => "UsingDirective",
            "name" => "std",
            "span" => %{"line" => 2, "col" => 1}
          },
          %{
            "kind" => "NamespaceDef",
            "name" => "math",
            "span" => %{"line" => 4, "col" => 1},
            "children" => [
              %{
                "kind" => "ClassDef",
                "name" => "Calculator",
                "span" => %{"line" => 5, "col" => 1},
                "children" => [
                  %{
                    "kind" => "FunctionDef",
                    "name" => "add",
                    "type_node" => %{"kind" => "TypeName", "name" => "int"},
                    "span" => %{"line" => 6, "col" => 5},
                    "children" => [
                      %{
                        "kind" => "Param",
                        "name" => "a",
                        "type_node" => %{"kind" => "TypeName", "name" => "int"}
                      },
                      %{
                        "kind" => "Param",
                        "name" => "b",
                        "type_node" => %{"kind" => "TypeName", "name" => "int"}
                      },
                      %{
                        "kind" => "Block",
                        "children" => [
                          %{
                            "kind" => "ReturnStmt",
                            "children" => [
                              %{
                                "kind" => "BinaryExpr",
                                "op" => "+",
                                "children" => [
                                  %{"kind" => "Identifier", "name" => "a"},
                                  %{"kind" => "Identifier", "name" => "b"}
                                ]
                              }
                            ]
                          }
                        ]
                      }
                    ]
                  }
                ]
              }
            ]
          }
        ]
      }

      assert {:ok, meta_ast, metadata} = Cpp.to_meta(m1_ast)
      doc = Document.new(meta_ast, :cpp, metadata)

      assert {:ok, result} = MetaASTExtractor.extract(doc, "src/calculator.cpp")

      module_names = Enum.map(result.modules, & &1.name)
      assert "math" in module_names
      assert "Calculator" in module_names

      math_mod = Enum.find(result.modules, &(&1.name == "math"))
      assert math_mod.metadata.container_type == :module

      calc_mod = Enum.find(result.modules, &(&1.name == "Calculator"))
      assert calc_mod.metadata.container_type == :class

      assert [func] = result.functions
      assert func.name == :add
      assert func.arity == 2
      assert func.module == "Calculator"
      assert func.metadata.params == ["a", "b"]

      import_sources = Enum.map(result.imports, &{&1.to_module, &1.type})
      assert {"vector", :include} in import_sources
      assert {"std", :use} in import_sources
    end

    test "computes exact arity for C++ method calls with leading :attribute_access" do
      # obj.compute(1, 2) and ptr->compute(3)
      ast =
        {:block, [scope: :module, line: 1],
         [
           {:function_def,
            [
              name: "run",
              params: [],
              visibility: :public,
              arity: 0,
              return_type: "void",
              language: :cpp,
              line: 1
            ],
            [
              {:function_call, [name: "compute", line: 2],
               [
                 {:attribute_access, [attribute: "compute", arrow: false, line: 2],
                  [{:variable, [scope: :local], "obj"}]},
                 {:literal, [subtype: :integer], 1},
                 {:literal, [subtype: :integer], 2}
               ]},
              {:function_call, [name: "compute", line: 3],
               [
                 {:attribute_access, [attribute: "compute", arrow: true, line: 3],
                  [{:variable, [scope: :local], "ptr"}]},
                 {:literal, [subtype: :integer], 3}
               ]}
            ]}
         ]}

      doc = Document.new(ast, :cpp, %{})
      assert {:ok, result} = MetaASTExtractor.extract(doc, "src/run.cpp")

      arities = Enum.map(result.calls, &{&1.to_function, &1.to_arity})
      assert {:compute, 2} in arities
      assert {:compute, 1} in arities
    end

    test "splits C++ :: scope-qualified call targets" do
      ast =
        {:block, [scope: :module, line: 1],
         [
           {:function_def,
            [
              name: "main",
              params: [],
              visibility: :public,
              arity: 0,
              return_type: "int",
              language: :cpp,
              line: 1
            ],
            [
              {:function_call, [name: "math::geometry::distance", line: 2],
               [
                 {:literal, [subtype: :integer], 0},
                 {:literal, [subtype: :integer], 5}
               ]}
            ]}
         ]}

      doc = Document.new(ast, :cpp, %{})
      assert {:ok, result} = MetaASTExtractor.extract(doc, "src/main.cpp")

      assert [call] = result.calls
      assert call.to_module == "math::geometry"
      assert call.to_function == :distance
      assert call.to_arity == 2
    end
  end

  describe "Refactor.MetaAST with C++ round-trip (Cpp.FromMeta)" do
    test "rename_function_doc keeps leading :attribute_access in sync for method calls" do
      ast =
        {:block, [scope: :module],
         [
           {:function_def,
            [
              name: "old_method",
              params: [{:param, [type_name: "int"], "x"}],
              visibility: :public,
              arity: 1,
              return_type: "int",
              language: :cpp
            ],
            [
              {:early_return, [], [{:variable, [scope: :local], "x"}]}
            ]},
           {:function_def,
            [
              name: "caller",
              params: [],
              visibility: :public,
              arity: 0,
              return_type: "void",
              language: :cpp
            ],
            [
              {:function_call, [name: "old_method"],
               [
                 {:attribute_access, [attribute: "old_method", arrow: false],
                  [{:variable, [scope: :local], "obj"}]},
                 {:literal, [subtype: :integer], 42}
               ]},
              {:function_call, [name: "old_method"],
               [
                 {:attribute_access, [attribute: "old_method", arrow: true],
                  [{:variable, [scope: :local], "ptr"}]},
                 {:literal, [subtype: :integer], 7}
               ]},
              {:function_call, [name: "Math::old_method"],
               [
                 {:literal, [subtype: :integer], 9}
               ]}
            ]}
         ]}

      doc = Document.new(ast, :cpp, %{})

      assert {:ok, updated_doc} =
               MetaRefactor.rename_function_doc(doc, "old_method", "new_method", arity: 1)

      assert {:ok, source} = Builder.to_source(updated_doc)
      assert source =~ "int new_method(int x)"
      assert source =~ "obj.new_method(42)"
      assert source =~ "ptr->new_method(7)"
      assert source =~ "Math::new_method(9)"
      refute source =~ "old_method"
    end

    test "rename_module_doc renames C++ class, constructor, destructor, and ::-qualified refs" do
      ast =
        {:block, [scope: :module],
         [
           {:container, [container_type: :class, name: "OldWidget", language: :cpp],
            [
              {:function_def,
               [
                 name: "OldWidget",
                 params: [],
                 visibility: :public,
                 arity: 0,
                 constructor: true,
                 language: :cpp
               ], []},
              {:function_def,
               [
                 name: "~OldWidget",
                 params: [],
                 visibility: :public,
                 arity: 0,
                 language: :cpp
               ], []}
            ]},
           {:function_def,
            [
              name: "use_widget",
              params: [],
              visibility: :public,
              arity: 0,
              return_type: "int",
              language: :cpp
            ],
            [
              {:function_call, [name: "OldWidget::create"], []},
              {:early_return, [], [{:variable, [scope: :local], "OldWidget::DEFAULT"}]}
            ]}
         ]}

      doc = Document.new(ast, :cpp, %{})
      assert {:ok, updated_doc} = MetaRefactor.rename_module_doc(doc, "OldWidget", "NewWidget")
      assert {:ok, source} = Builder.to_source(updated_doc)

      assert source =~ "class NewWidget"
      assert source =~ "NewWidget()"
      assert source =~ "~NewWidget()"
      assert source =~ "NewWidget::create()"
      assert source =~ "NewWidget::DEFAULT"
      refute source =~ "OldWidget"
    end
  end

  describe "live C++ adapter integration (when libclang bridge is available)" do
    @tag :cpp
    test "parses, extracts, and refactors C++ source end-to-end" do
      if Languages.available?(:cpp) do
        source = """
        int add(int a, int b) {
            return a + b;
        }
        int run() {
            return add(1, 2);
        }
        """

        assert {:ok, doc} = Ragex.LanguageSupport.parse_document(source, :cpp)
        assert {:ok, result} = MetaASTExtractor.extract(doc, "demo.cpp")
        assert Enum.any?(result.functions, &(&1.name == :add and &1.arity == 2))

        assert {:ok, renamed} =
                 MetaRefactor.rename_function(source, :cpp, "add", "sum", arity: 2)

        assert renamed =~ "int sum(int a, int b)"
        assert renamed =~ "sum(1, 2)"
      end
    end
  end
end
