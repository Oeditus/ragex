defmodule Ragex.Editor.ValidatorsTest do
  use ExUnit.Case, async: true

  alias Ragex.Editor.Validator
  alias Ragex.Editor.Validators.{Agda, Cure, Erlang, Java, Javascript, Python}
  alias Ragex.Editor.Validators.Elixir, as: ElixirValidator

  describe "Ragex.Editor.Validator" do
    test "detects Elixir files" do
      assert {:ok, :valid} = Validator.validate("defmodule Test, do: :ok", path: "test.ex")
      assert {:ok, :valid} = Validator.validate("defmodule Test, do: :ok", path: "test.exs")
    end

    @tag :cure
    test "detects Cure files" do
      code = """
      mod Math
        fn add(x: Int, y: Int) -> Int =
          x + y
      """

      assert {:ok, :valid} = Validator.validate(code, path: "math.cure")
    end

    test "detects Erlang files" do
      assert {:ok, :valid} = Validator.validate("-module(test).", path: "test.erl")
    end

    @tag :agda
    test "detects Agda files" do
      code = """
      module Test where

      data Bool : Set where
        true  : Bool
        false : Bool
      """

      case System.find_executable("agda") do
        nil ->
          assert {:error, [error]} = Validator.validate(code, path: "Test.agda")
          assert error.severity == :warning

        _ ->
          assert {:ok, :valid} = Validator.validate(code, path: "Test.agda")
      end
    end

    test "detects Python files" do
      # Only run if Python is available
      case System.cmd("python3", ["--version"], stderr_to_stdout: true) do
        {_, 0} ->
          assert {:ok, :valid} = Validator.validate("x = 1", path: "test.py")

        _ ->
          # Python not available, expect warning
          assert {:error, [error]} = Validator.validate("x = 1", path: "test.py")
          assert error.severity == :warning
      end
    end

    test "detects JavaScript files" do
      # Only run if Node is available
      case System.cmd("node", ["--version"], stderr_to_stdout: true) do
        {_, 0} ->
          assert {:ok, :valid} = Validator.validate("const x = 1;", path: "test.js")

        _ ->
          # Node not available, expect warning
          assert {:error, [error]} = Validator.validate("const x = 1;", path: "test.js")
          assert error.severity == :warning
      end
    end

    test "returns :no_validator for unknown file types" do
      assert {:ok, :no_validator} = Validator.validate("content", path: "test.txt")
    end

    test "accepts explicit language option" do
      assert {:ok, :valid} = Validator.validate("defmodule Test, do: :ok", language: :elixir)
    end

    test "accepts explicit validator option" do
      assert {:ok, :valid} =
               Validator.validate("defmodule Test, do: :ok", validator: ElixirValidator)
    end
  end

  describe "Ragex.Editor.Validators.Elixir" do
    test "validates correct Elixir code" do
      code = """
      defmodule Test do
        def hello, do: :world
      end
      """

      assert {:ok, :valid} = ElixirValidator.validate(code)
    end

    test "detects syntax errors" do
      code = """
      defmodule Test do
        def hello do
          # Missing end
      end
      """

      assert {:error, [error]} = ElixirValidator.validate(code)
      assert error.message =~ ~r/(unexpected|missing|end)/i
      assert error.line
    end

    test "detects missing closing parenthesis" do
      code = "IO.puts(\"hello\""

      assert {:error, [error]} = ElixirValidator.validate(code)
      assert error.message =~ ~r/(unexpected|missing|\(|\))/i
    end

    test "can_validate? returns true for .ex and .exs files" do
      assert ElixirValidator.can_validate?("test.ex")
      assert ElixirValidator.can_validate?("test.exs")
      refute ElixirValidator.can_validate?("test.erl")
      refute ElixirValidator.can_validate?("test.py")
    end
  end

  describe "Ragex.Editor.Validators.Erlang" do
    test "validates correct Erlang code" do
      code = """
      -module(test).
      -export([hello/0]).

      hello() -> world.
      """

      assert {:ok, :valid} = Erlang.validate(code)
    end

    test "detects syntax errors" do
      code = """
      -module(test).
      hello() -> world
      """

      # Missing period at end or other syntax issues
      assert {:error, [error]} = Erlang.validate(code)
      assert error.message
    end

    test "detects incomplete forms" do
      code = "-module(test)"

      assert {:error, [error]} = Erlang.validate(code)
      assert error.message
    end

    test "can_validate? returns true for .erl and .hrl files" do
      assert Erlang.can_validate?("test.erl")
      assert Erlang.can_validate?("test.hrl")
      refute Erlang.can_validate?("test.ex")
      refute Erlang.can_validate?("test.py")
    end
  end

  describe "Ragex.Editor.Validators.Python" do
    setup do
      # Check if Python is available
      case System.cmd("python3", ["--version"], stderr_to_stdout: true) do
        {_, 0} -> {:ok, python_available: true}
        _ -> {:ok, python_available: false}
      end
    end

    test "validates correct Python code", %{python_available: available} do
      if available do
        code = """
        def hello():
            return "world"
        """

        assert {:ok, :valid} = Python.validate(code)
      else
        # Skip test if Python not available
        :ok
      end
    end

    test "detects syntax errors", %{python_available: available} do
      if available do
        code = """
        def hello()
            return "world"
        """

        assert {:error, [error]} = Python.validate(code)
        assert error.message =~ ~r/(syntax|expected)/i
        assert error.line
      else
        # Should return warning about Python not found
        assert {:error, [error]} = Python.validate("code")
        assert error.severity == :warning
      end
    end

    test "detects indentation errors", %{python_available: available} do
      if available do
        code = """
        def hello():
        return "world"
        """

        assert {:error, [error]} = Python.validate(code)
        assert error.message =~ ~r/(indent|expected)/i
      else
        :ok
      end
    end

    test "can_validate? returns true for .py files" do
      assert Python.can_validate?("test.py")
      refute Python.can_validate?("test.ex")
      refute Python.can_validate?("test.js")
    end
  end

  describe "Ragex.Editor.Validators.Javascript" do
    setup do
      # Check if Node is available
      case System.cmd("node", ["--version"], stderr_to_stdout: true) do
        {_, 0} -> {:ok, node_available: true}
        _ -> {:ok, node_available: false}
      end
    end

    test "validates correct JavaScript code", %{node_available: available} do
      if available do
        code = """
        function hello() {
          return "world";
        }
        """

        assert {:ok, :valid} = Javascript.validate(code)
      else
        :ok
      end
    end

    test "detects syntax errors", %{node_available: available} do
      if available do
        code = """
        function hello() {
          return "world"
        """

        assert {:error, [error]} = Javascript.validate(code)
        assert error.message
        assert error.line
      else
        # Should return warning about Node not found
        assert {:error, [error]} = Javascript.validate("code")
        assert error.severity == :warning
      end
    end

    test "detects unexpected tokens", %{node_available: available} do
      if available do
        code = "const x = ;"

        assert {:error, [error]} = Javascript.validate(code)
        assert error.message =~ ~r/(unexpected|token)/i
      else
        :ok
      end
    end

    test "can_validate? returns true for JavaScript file extensions" do
      assert Javascript.can_validate?("test.js")
      assert Javascript.can_validate?("test.jsx")
      assert Javascript.can_validate?("test.ts")
      assert Javascript.can_validate?("test.tsx")
      assert Javascript.can_validate?("test.mjs")
      assert Javascript.can_validate?("test.cjs")
      refute Javascript.can_validate?("test.ex")
      refute Javascript.can_validate?("test.py")
    end
  end

  describe "Ragex.Editor.Validators.Cure" do
    @describetag :cure

    test "validates correct Cure code" do
      code = """
      mod Math
        fn add(x: Int, y: Int) -> Int =
          x + y
      """

      assert {:ok, :valid} = Cure.validate(code)
    end

    test "validates existing Cure stdlib files" do
      cure_home = System.get_env("CURE_HOME")

      option_path =
        [
          cure_home && Path.join([cure_home, "lib", "std", "option.cure"]),
          cure_home && Path.join([cure_home, "priv", "std", "option.cure"]),
          Path.expand("../../cure-lang/lib/std/option.cure", File.cwd!()),
          "/opt/Proyectos/Cure/cure/lib/std/option.cure",
          Path.expand("../../Cure/cure/lib/std/option.cure", File.cwd!())
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.find(&File.exists?/1)

      if option_path do
        content = File.read!(option_path)
        assert {:ok, :valid} = Cure.validate(content, path: option_path)
        assert {:ok, :valid} = Validator.validate(content, path: option_path)
      end
    end

    test "detects syntax errors" do
      code = """
      mod Math
        fn add(x, y) = +
      """

      assert {:error, [error | _]} = Cure.validate(code)
      assert error.line == 2
      assert error.message =~ ~r/(unexpected|token)/i
    end

    test "detects unterminated strings" do
      code = "\"unterminated string"

      assert {:error, [error]} = Cure.validate(code)
      assert error.line == 1
      assert error.message =~ ~r/unterminated string/i
    end

    test "can_validate? returns true for .cure files" do
      assert Cure.can_validate?("test.cure")
      assert Cure.can_validate?("/path/to/lib/std/option.cure")
      refute Cure.can_validate?("test.ex")
      refute Cure.can_validate?("test.py")
    end
  end

  describe "Ragex.Editor.Validators.Agda" do
    @describetag :agda

    test "validates correct Agda code" do
      code = """
      module Test where

      data Nat : Set where
        zero : Nat
        suc  : Nat -> Nat
      """

      case System.find_executable("agda") do
        nil ->
          assert {:error, [error]} = Agda.validate(code, path: "Test.agda")
          assert error.severity == :warning

        _ ->
          assert {:ok, :valid} = Agda.validate(code, path: "Test.agda")
      end
    end

    test "validates hierarchical module name matching path" do
      code = """
      module Data.Nat.Base where

      data Nat : Set where
        zero : Nat
      """

      case System.find_executable("agda") do
        nil ->
          :ok

        _ ->
          assert {:ok, :valid} = Agda.validate(code, path: "Data/Nat/Base.agda")
      end
    end

    test "detects syntax errors" do
      code = """
      module Test where

      data Nat : Set where
        syntax error :::
      """

      case System.find_executable("agda") do
        nil ->
          :ok

        _ ->
          assert {:error, [error | _]} = Agda.validate(code, path: "Test.agda")
          assert error.line == 4
          assert error.message =~ ~r/(ParseError|syntax)/i
      end
    end

    test "detects scope errors" do
      code = """
      module TestScope where

      data Nat : Set where
        zero : Nat
        suc  : UnknownType -> Nat
      """

      case System.find_executable("agda") do
        nil ->
          :ok

        _ ->
          assert {:error, [error | _]} = Agda.validate(code, path: "TestScope.agda")
          assert error.message =~ ~r/(NotInScope|UnknownType)/i
      end
    end

    test "validates literate Agda (.lagda)" do
      code = """
      \\begin{code}
      module TestLit where

      data Bool : Set where
        true  : Bool
        false : Bool
      \\end{code}
      """

      case System.find_executable("agda") do
        nil ->
          :ok

        _ ->
          assert {:ok, :valid} = Agda.validate(code, path: "TestLit.lagda")
      end
    end

    test "resolves standard library imports" do
      code = """
      module TestStdlib where

      open import Data.Nat using (ℕ; zero; suc)

      data Foo : Set where
        mkFoo : ℕ -> Foo
      """

      case System.find_executable("agda") do
        nil ->
          :ok

        _ ->
          assert {:ok, :valid} = Agda.validate(code, path: "TestStdlib.agda")
      end
    end

    test "does not report FileNotFound for library modules" do
      code = """
      module TestNoFileNotFound where

      open import Data.Bool using (Bool; true; false)
      """

      case System.find_executable("agda") do
        nil ->
          :ok

        _ ->
          case Agda.validate(code, path: "TestNoFileNotFound.agda") do
            {:ok, :valid} ->
              :ok

            {:error, errors} ->
              refute Enum.any?(errors, &(&1.message =~ "FileNotFound"))
          end
      end
    end

    test "can_validate? returns true for .agda and .lagda files" do
      assert Agda.can_validate?("Test.agda")
      assert Agda.can_validate?("/path/to/Module.lagda")
      refute Agda.can_validate?("test.ex")
      refute Agda.can_validate?("test.cure")
      refute Agda.can_validate?("test.py")
    end
  end

  describe "Ragex.Editor.Validators.Java" do
    test "validates correct Java syntax" do
      code = """
      package de.idigath.service;

      public class Foo {
          public int getAnswer() {
              return 42;
          }
      }
      """

      assert {:ok, :valid} =
               Java.validate(code, path: "src/main/java/de/idigath/service/Foo.java")
    end

    test "fails on syntax errors" do
      bad_code = "public class Foo { invalid syntax !!! }"
      assert {:error, [error]} = Java.validate(bad_code)
      assert error.severity == :error
    end

    test "detects public type and filename mismatch" do
      code = "package de.idigath.service; public class Foo {}"

      assert {:error, [error]} =
               Java.validate(code, path: "src/main/java/de/idigath/service/Bar.java")

      assert error.message =~ "Public class 'Foo' must be declared in a file named 'Foo.java'"
    end

    test "detects package and directory hierarchy mismatch" do
      code = "package de.idigath.service; public class Foo {}"

      assert {:error, [error]} =
               Java.validate(code, path: "src/main/java/com/example/Foo.java")

      assert error.message =~ "Package 'de.idigath.service' does not match file path"
    end

    test "warns on placeholder packages" do
      code = "package com.example; public class Foo {}"

      assert {:error, [error]} =
               Java.validate(code, path: "src/main/java/com/example/Foo.java")

      assert error.severity == :warning
      assert error.message =~ "Placeholder package 'com.example' detected"
    end

    test "can_validate? returns true for .java files" do
      assert Java.can_validate?("Foo.java")
      assert Java.can_validate?("src/main/java/Foo.java")
      refute Java.can_validate?("test.ex")
      refute Java.can_validate?("test.py")
    end
  end
end
