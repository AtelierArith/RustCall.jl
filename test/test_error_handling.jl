# Tests for enhanced error handling

using RustCall
using Test

@testset "Error Handling Enhancements" begin
    @testset "Locations ignore message text and overflowing lines" begin
        huge = repeat("9", 30)
        stderr = """
        error: bad:2:3
        error: see file.rs:3:4
         --> C:\\my project\\例.rs:8:4
          8 | bad:1:2
         ::: other.rs:$huge:1
        other.rs:5:1
        """
        @test RustCall._extract_error_line_numbers(stderr) == [5, 8]
        e = RustCall.CompilationError("failed", stderr, "source", "rustc")
        @test occursin("bad:2:3", sprint(showerror, e))
    end

    @testset "Compilation failure message without stderr" begin
        render(msg) = sprint(showerror, RustCall.CompilationError(msg, "", "", "rustc"))
        @test occursin("compiler unavailable", render("compiler unavailable"))
        @test occursin("Failed to compile Rust code", render(""))
    end

    @testset "Diagnostic counts exclude rustc summaries" begin
        stderr = """
        error: custom
        error[E0308]: mismatched types
        error[E0425]: cannot find value
        warning: unused variable
        error: aborting due to 3 previous errors; 1 warning emitted
        warning: 1 warning emitted
        """
        formatted = RustCall.format_rustc_error(stderr)
        @test occursin("❌ error[E0308]", formatted)
        @test endswith(formatted, "Summary: 3 errors found, 1 warning")
        @test occursin("aborting due to", formatted)
    end

    @testset "Compiler preserves stderr and counts errors sharing one line" begin
        source = """compile_error!("bad:999999999999999999999999:2"); compile_error!("second");"""
        e = try
            RustCall.compile_rust_to_shared_lib(source)
        catch err
            err
        end
        @test e isa RustCall.CompilationError
        if e isa RustCall.CompilationError
            @test occursin("error: bad:999999999999999999999999:2", e.raw_stderr)
            @test occursin("error: second", sprint(showerror, e))
            @test e.line_number == 1
            @test get(e.context, "error_count", nothing) == 2
        end
    end

    @testset "format_rustc_error improvements" begin
        # Test error highlighting
        stderr = """
        error: expected `;`, found `}`
          --> test.rs:2:5
           |
        1 | fn test() {
        2 | }
           |  ^ expected `;`

        error: aborting due to previous error
        """

        formatted = RustCall.format_rustc_error(stderr)
        @test occursin("❌", formatted)
        @test occursin("error:", formatted)
        @test occursin("expected", formatted)

        # Test warning highlighting
        stderr_warning = """
        warning: unused variable `x`
          --> test.rs:1:9
           |
        1 | fn test() { let x = 42; }
           |         ^
        """

        formatted_warning = RustCall.format_rustc_error(stderr_warning)
        @test occursin("⚠️", formatted_warning)
        @test occursin("warning:", formatted_warning)
    end

    @testset "Error line number extraction" begin
        stderr = """
        error: expected `;`, found `}`
          --> test.rs:2:5
           |
        1 | fn test() {
        2 | }
           |  ^
        """

        line_numbers = RustCall._extract_error_line_numbers(stderr)
        @test 2 in line_numbers
    end

    @testset "Suggestion extraction" begin
        stderr = """
        error: expected `;`, found `}`
          --> test.rs:2:5
           |
        1 | fn test() {
        2 | }
           |  ^ expected `;`

        help: add `;` here
        """

        suggestions = RustCall._extract_suggestions(stderr)
        @test !isempty(suggestions)
        # Check if suggestions contain help message or semicolon-related suggestion
        @test any(s -> occursin("semicolon", lowercase(s)) || occursin("add", lowercase(s)) || occursin(";", s), suggestions)
    end

    @testset "Auto-suggestion for common errors" begin
        # Test missing semicolon
        stderr = "error: expected `;`, found `}`"
        source = "fn test() { let x = 42 }"
        suggestions = RustCall.suggest_fix_for_error(stderr, source)
        @test !isempty(suggestions)
        @test any(s -> occursin("semicolon", lowercase(s)), suggestions)

        # Test mismatched braces
        stderr_brace = "error: expected `}`, found `EOF`"
        source_brace = "fn test() { let x = { 42"
        suggestions_brace = RustCall.suggest_fix_for_error(stderr_brace, source_brace)
        @test !isempty(suggestions_brace)
        @test any(s -> occursin("brace", lowercase(s)), suggestions_brace)

        stderr_string_brace = "error: unclosed delimiter"
        source_string_brace = "fn foo() { let s = \"{\"; }"
        suggestions_string_brace = RustCall.suggest_fix_for_error(stderr_string_brace, source_string_brace)
        @test !any(s -> occursin("more opening brace", lowercase(s)), suggestions_string_brace)

        # Test missing #[no_mangle]
        stderr_ffi = "error: cannot find function `test`"
        source_ffi = "pub extern \"C\" fn test() -> i32 { 42 }"
        suggestions_ffi = RustCall.suggest_fix_for_error(stderr_ffi, source_ffi)
        @test any(s -> occursin("no_mangle", lowercase(s)), suggestions_ffi)
    end

    @testset "CompilationError display" begin
        if RustCall.check_rustc_available()
            # Test that CompilationError shows formatted output
            invalid_code = """
            #[no_mangle]
            pub extern "C" fn test() -> i32 {
                let x = {
                    42
                // Missing closing brace
            }
            """

            compiler = RustCall.RustCompiler(debug_mode=false)
            @test_throws RustCall.CompilationError RustCall.compile_rust_to_shared_lib(invalid_code; compiler=compiler)
        else
            @test_skip "rustc not available, skipping CompilationError display test"
        end
    end

    @testset "Debug mode information" begin
        if RustCall.check_rustc_available()
            # Test that debug mode keeps files and provides info
            valid_code = """
            #[no_mangle]
            pub extern "C" fn test() -> i32 { 42 }
            """

            debug_dir = mktempdir()
            compiler = RustCall.RustCompiler(debug_mode=true, debug_dir=debug_dir)

            try
                lib_path = RustCall.compile_rust_to_shared_lib(valid_code; compiler=compiler)
                @test isfile(lib_path)

                # Check that debug directory exists and has files
                @test isdir(debug_dir)
            finally
                # Cleanup
                rm(debug_dir, recursive=true, force=true)
            end
        else
            @test_skip "rustc not available, skipping debug mode test"
        end
    end

    @testset "RuntimeError display" begin
        error = RustCall.RuntimeError("Function failed", "test_func", "at test.rs:1:5")
        error_str = sprint(showerror, error)

        @test occursin("RuntimeError", error_str)
        @test occursin("test_func", error_str)
        @test occursin("Function failed", error_str)
        @test occursin("Stack trace", error_str)
    end

    @testset "Error message formatting edge cases" begin
        # Test empty stderr
        formatted = RustCall.format_rustc_error("")
        @test isempty(formatted) || isempty(strip(formatted))

        # Test stderr with only warnings
        stderr_warning_only = """
        warning: unused variable `x`
        """
        formatted = RustCall.format_rustc_error(stderr_warning_only)
        @test occursin("warning", formatted)

        # Test multiple errors
        stderr_multiple = """
        error: first error
        error: second error
        """
        formatted = RustCall.format_rustc_error(stderr_multiple)
        @test occursin("Summary", formatted) || count("error:", lowercase(formatted)) >= 2
    end
end
