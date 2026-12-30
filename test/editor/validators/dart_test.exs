defmodule Ragex.Editor.Validators.DartTest do
  use ExUnit.Case, async: true

  alias Ragex.Editor.Validators.Dart, as: DartValidator

  @dart_available System.find_executable("dart") != nil

  describe "can_validate?/1" do
    test "accepts .dart files" do
      assert DartValidator.can_validate?("lib/main.dart")
      assert DartValidator.can_validate?("widget.dart")
    end

    test "rejects non-Dart extensions" do
      refute DartValidator.can_validate?("lib.ex")
      refute DartValidator.can_validate?("main.cpp")
      refute DartValidator.can_validate?("main.rs")
      refute DartValidator.can_validate?("README.md")
    end

    test "rejects non-binary input" do
      refute DartValidator.can_validate?(nil)
      refute DartValidator.can_validate?(:dart)
    end
  end

  describe "validate/2" do
    @tag :dart
    test "accepts valid Dart" do
      if @dart_available do
        source = """
        int add(int a, int b) {
          return a + b;
        }
        """

        assert {:ok, :valid} = DartValidator.validate(source)
      end
    end

    @tag :dart
    test "rejects a syntax error with line and column" do
      if @dart_available do
        assert {:error, [error | _]} = DartValidator.validate("int broken( { return 1; }")
        assert error.severity == :error
        assert is_integer(error.line)
        assert is_integer(error.column)
      end
    end

    @tag :dart
    test "rejects a type error" do
      if @dart_available do
        assert {:error, [error | _]} =
                 DartValidator.validate("int f() { int x = 'bad'; return x; }")

        assert error.severity == :error
        assert error.line == 1
      end
    end

    @tag :dart
    test "does not fail on analyzer warnings or info lints" do
      if @dart_available do
        # Unused local variable is a warning, not an error.
        assert {:ok, :valid} = DartValidator.validate("void f() { final unused = 42; }")
      end
    end
  end

  describe "parse_diagnostics/2 (no toolchain needed)" do
    test "returns valid for empty output with exit code 0" do
      assert {:ok, :valid} = DartValidator.parse_diagnostics("", 0)
    end

    test "extracts machine-format ERROR diagnostics" do
      output = """
      ERROR|SYNTACTIC_ERROR|MISSING_IDENTIFIER|/tmp/test.dart|2|3|6|Expected an identifier.
      ERROR|SYNTACTIC_ERROR|EXPECTED_TOKEN|/tmp/test.dart|2|3|6|Expected to find '}'.
      """

      assert {:error, [err1, err2]} = DartValidator.parse_diagnostics(output, 3)
      assert err1.line == 2
      assert err1.column == 3
      assert err1.message == "Expected an identifier."
      assert err1.severity == :error
      assert err2.message == "Expected to find '}'."
    end

    test "ignores WARNING and INFO records even when exit code is non-zero" do
      output = """
      WARNING|STATIC_WARNING|UNUSED_LOCAL_VARIABLE|/tmp/test.dart|1|18|6|The value of the local variable 'unused' isn't used.
      INFO|LINT|PREFER_CONST_CONSTRUCTORS|/tmp/test.dart|3|10|4|Prefer const with constant constructors.
      """

      assert {:ok, :valid} = DartValidator.parse_diagnostics(output, 2)
    end

    test "filters out warnings when errors are also present" do
      output = """
      WARNING|STATIC_WARNING|UNUSED_LOCAL_VARIABLE|/tmp/test.dart|1|5|1|Unused variable.
      ERROR|COMPILE_TIME_ERROR|INVALID_ASSIGNMENT|/tmp/test.dart|2|10|5|A value of type 'String' can't be assigned to a variable of type 'int'.
      """

      assert {:error, [error]} = DartValidator.parse_diagnostics(output, 3)
      assert error.line == 2
      assert error.column == 10
      assert error.severity == :error
    end

    test "falls back to raw output when exit code is non-zero and no machine record matched" do
      assert {:error, [error]} = DartValidator.parse_diagnostics("analyzer crashed", 1)
      assert error.message == "analyzer crashed"
      assert error.severity == :error
    end
  end
end
