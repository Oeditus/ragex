defmodule Ragex.Editor.Validators.CppTest do
  use ExUnit.Case, async: true

  alias Ragex.Editor.Validators.Cpp, as: CppValidator

  @compiler_available Enum.any?(["clang++", "g++", "c++"], &(System.find_executable(&1) != nil))

  describe "can_validate?/1" do
    test "accepts all C++ source and header extensions" do
      for ext <- [".cpp", ".cxx", ".cc", ".hpp", ".hxx", ".ipp", ".hh", ".h"] do
        assert CppValidator.can_validate?("src/sample#{ext}"),
               "expected #{ext} to be accepted"
      end
    end

    test "rejects non-C++ extensions" do
      refute CppValidator.can_validate?("main.c")
      refute CppValidator.can_validate?("lib.ex")
      refute CppValidator.can_validate?("main.rs")
      refute CppValidator.can_validate?("README.md")
    end

    test "rejects non-binary input" do
      refute CppValidator.can_validate?(nil)
      refute CppValidator.can_validate?(:cpp)
    end
  end

  describe "validate/2" do
    @tag :cpp
    test "accepts valid C++" do
      if @compiler_available do
        source = """
        namespace math {
        int add(int a, int b) {
            return a + b;
        }
        }
        """

        assert {:ok, :valid} = CppValidator.validate(source)
      end
    end

    @tag :cpp
    test "rejects a syntax error with line and column" do
      if @compiler_available do
        assert {:error, [error | _]} = CppValidator.validate("int broken( { return 1; }")
        assert error.severity == :error
        assert is_integer(error.line)
      end
    end

    @tag :cpp
    test "rejects a type error" do
      if @compiler_available do
        assert {:error, [error | _]} =
                 CppValidator.validate(~s|int f() { int x = "bad"; return x; }|)

        assert error.severity == :error
        assert error.line == 1
      end
    end

    @tag :cpp
    test "does not fail on compiler warnings" do
      if @compiler_available do
        # Unused variable is a warning, not an error.
        assert {:ok, :valid} = CppValidator.validate("void f() { int unused = 42; }")
      end
    end
  end

  describe "parse_diagnostics/2 (no toolchain needed)" do
    test "returns valid for empty output with exit code 0" do
      assert {:ok, :valid} = CppValidator.parse_diagnostics("", 0)
    end

    test "extracts GCC/Clang line:col errors" do
      output = """
      /tmp/test.cpp:3:12: error: expected ';' before '}' token
          3 |     return 1
            |             ^
            |             ;
      """

      assert {:error, [error]} = CppValidator.parse_diagnostics(output, 1)
      assert error.line == 3
      assert error.column == 12
      assert error.message == "expected ';' before '}' token"
      assert error.severity == :error
    end

    test "extracts fatal errors" do
      output = "/tmp/test.cpp:1:10: fatal error: missing.hpp: No such file or directory\n"

      assert {:error, [error]} = CppValidator.parse_diagnostics(output, 1)
      assert error.line == 1
      assert error.column == 10
      assert error.message == "missing.hpp: No such file or directory"
    end

    test "handles errors without a column number" do
      output = "/tmp/test.cpp:7: error: stray '#' in program\n"

      assert {:error, [error]} = CppValidator.parse_diagnostics(output, 1)
      assert error.line == 7
      assert error.column == nil
      assert error.message == "stray '#' in program"
    end

    test "ignores warning and note lines" do
      output = """
      /tmp/test.cpp:2:9: warning: unused variable 'x' [-Wunused-variable]
      /tmp/test.cpp:4:5: note: declared here
      """

      assert {:ok, :valid} = CppValidator.parse_diagnostics(output, 0)
    end

    test "falls back to raw output when exit code is non-zero and no error line matched" do
      assert {:error, [error]} = CppValidator.parse_diagnostics("compiler crashed", 1)
      assert error.message == "compiler crashed"
      assert error.severity == :error
    end
  end
end
