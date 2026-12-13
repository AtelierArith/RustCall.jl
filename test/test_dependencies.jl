# Test dependency parsing for Phase 3
# Tests for src/build/dependencies.jl

using RustCall
using Test
using TOML

@testset "Dependency Parsing" begin

    @testset "DependencySpec struct" begin
        # Test basic constructor
        dep = RustCall.DependencySpec("ndarray", version="0.15")
        @test dep.name == "ndarray"
        @test dep.version == "0.15"
        @test isempty(dep.features)
        @test isnothing(dep.git)
        @test isnothing(dep.path)

        # Test with features
        dep2 = RustCall.DependencySpec("serde", version="1.0", features=["derive", "std"])
        @test dep2.name == "serde"
        @test dep2.features == ["derive", "std"]

        # Test with git
        dep3 = RustCall.DependencySpec("my_crate", git="https://github.com/user/repo.git")
        @test dep3.git == "https://github.com/user/repo.git"
        @test isnothing(dep3.version)

        # Test with path
        dep4 = RustCall.DependencySpec("local_crate", path="../local_crate")
        @test dep4.path == "../local_crate"
    end

    @testset "extract_cargo_block" begin
        # Test basic cargo block extraction
        code1 = """
        //! ```cargo
        //! [dependencies]
        //! ndarray = "0.15"
        //! ```

        use ndarray::Array1;

        #[no_mangle]
        pub extern "C" fn test() -> i32 { 42 }
        """

        block = RustCall.extract_cargo_block(code1)
        @test !isnothing(block)
        @test occursin("[dependencies]", block)
        @test occursin("ndarray", block)

        # Test with no cargo block
        code2 = """
        #[no_mangle]
        pub extern "C" fn test() -> i32 { 42 }
        """

        block2 = RustCall.extract_cargo_block(code2)
        @test isnothing(block2)

        # Test with multiple dependencies
        code3 = """
        //! ```cargo
        //! [dependencies]
        //! serde = { version = "1.0", features = ["derive"] }
        //! ndarray = "0.15"
        //! tokio = { version = "1.0", features = ["full"] }
        //! ```
        """

        block3 = RustCall.extract_cargo_block(code3)
        @test !isnothing(block3)
        @test occursin("serde", block3)
        @test occursin("ndarray", block3)
        @test occursin("tokio", block3)
    end

    @testset "extract_cargo_deps_line" begin
        # Test single-line format
        code1 = """
        // cargo-deps: ndarray="0.15", serde="1.0"

        #[no_mangle]
        pub extern "C" fn test() -> i32 { 42 }
        """

        line = RustCall.extract_cargo_deps_line(code1)
        @test !isnothing(line)
        @test occursin("ndarray", line)
        @test occursin("serde", line)

        # Test with no cargo-deps line
        code2 = """
        #[no_mangle]
        pub extern "C" fn test() -> i32 { 42 }
        """

        line2 = RustCall.extract_cargo_deps_line(code2)
        @test isnothing(line2)
    end

    @testset "parse_dependencies_from_code - cargo block format" begin
        code = """
        //! ```cargo
        //! [dependencies]
        //! ndarray = "0.15"
        //! serde = { version = "1.0", features = ["derive"] }
        //! ```

        use ndarray::Array1;
        use serde::Serialize;
        """

        deps = RustCall.parse_dependencies_from_code(code)
        @test length(deps) == 2

        # Find ndarray
        ndarray_dep = filter(d -> d.name == "ndarray", deps)
        @test length(ndarray_dep) == 1
        @test ndarray_dep[1].version == "0.15"

        # Find serde
        serde_dep = filter(d -> d.name == "serde", deps)
        @test length(serde_dep) == 1
        @test serde_dep[1].version == "1.0"
        @test "derive" in serde_dep[1].features
    end

    @testset "parse_dependencies_from_code - cargo-deps format" begin
        code = """
        // cargo-deps: ndarray="0.15", serde="1.0"

        #[no_mangle]
        pub extern "C" fn test() -> i32 { 42 }
        """

        deps = RustCall.parse_dependencies_from_code(code)
        @test length(deps) == 2

        dep_names = Set([d.name for d in deps])
        @test "ndarray" in dep_names
        @test "serde" in dep_names
    end

    @testset "parse_dependencies_from_code - complex cargo-deps format" begin
        code = """
        // cargo-deps: ndarray="0.15", serde={version="1.0", features=["derive"]}
        """

        deps = RustCall.parse_dependencies_from_code(code)
        @test length(deps) == 2

        # Find serde with features
        serde_dep = filter(d -> d.name == "serde", deps)
        @test length(serde_dep) == 1
        @test serde_dep[1].version == "1.0"
        @test "derive" in serde_dep[1].features
    end

    @testset "has_dependencies" begin
        # Code with cargo block
        code1 = """
        //! ```cargo
        //! [dependencies]
        //! ndarray = "0.15"
        //! ```
        """
        @test RustCall.has_dependencies(code1)

        # Code with cargo-deps line
        code2 = """
        // cargo-deps: ndarray="0.15"
        """
        @test RustCall.has_dependencies(code2)

        # Code without dependencies
        code3 = """
        #[no_mangle]
        pub extern "C" fn test() -> i32 { 42 }
        """
        @test !RustCall.has_dependencies(code3)
    end

    @testset "merge_dependencies" begin
        deps = [
            RustCall.DependencySpec("serde", version="1.0", features=["derive"]),
            RustCall.DependencySpec("serde", version="1.0", features=["std"]),
            RustCall.DependencySpec("ndarray", version="0.15")
        ]

        merged = RustCall.merge_dependencies(deps)
        @test length(merged) == 2

        # Check serde has merged features
        serde_dep = filter(d -> d.name == "serde", merged)
        @test length(serde_dep) == 1
        @test "derive" in serde_dep[1].features
        @test "std" in serde_dep[1].features
    end

    @testset "remove_dependency_comments" begin
        code = """
        //! ```cargo
        //! [dependencies]
        //! ndarray = "0.15"
        //! ```

        // cargo-deps: serde="1.0"

        use ndarray::Array1;

        #[no_mangle]
        pub extern "C" fn test() -> i32 { 42 }
        """

        clean = RustCall.remove_dependency_comments(code)

        # Should not contain cargo block
        @test !occursin("```cargo", clean)
        @test !occursin("[dependencies]", clean)

        # Should not contain cargo-deps line
        @test !occursin("cargo-deps", clean)

        # Should keep the actual code
        @test occursin("use ndarray::Array1", clean)
        @test occursin("#[no_mangle]", clean)
        @test occursin("pub extern", clean)
    end

    @testset "_count_trailing_backslashes" begin
        @test RustCall._count_trailing_backslashes("") == 0
        @test RustCall._count_trailing_backslashes("hello") == 0
        @test RustCall._count_trailing_backslashes("hello\\") == 1
        @test RustCall._count_trailing_backslashes("hello\\\\") == 2
        @test RustCall._count_trailing_backslashes("hello\\\\\\") == 3
        @test RustCall._count_trailing_backslashes("\\") == 1
        @test RustCall._count_trailing_backslashes("あ\\") == 1
    end

    @testset "split_cargo_deps handles escaped quotes" begin
        # Simple case — no escaping
        result = RustCall.split_cargo_deps("ndarray=\"0.15\", serde=\"1.0\"")
        @test length(result) == 2
        @test result[1] == "ndarray=\"0.15\""
        @test result[2] == "serde=\"1.0\""

        # Double backslash before quote — quote is NOT escaped
        # (the backslash itself is escaped, so the quote is real)
        result2 = RustCall.split_cargo_deps("a={path=\"C:\\\\\"}, b=\"1.0\"")
        @test length(result2) == 2

        # Single backslash before quote — quote IS escaped (stays in string)
        result3 = RustCall.split_cargo_deps("a=\"val\\\"ue\", b=\"1.0\"")
        @test length(result3) == 2
    end

    @testset "Backslash parity determines quote escaping (#128)" begin
        # 0 backslashes → quote is real (even)
        @test iseven(RustCall._count_trailing_backslashes("abc"))
        # 1 backslash → quote is escaped (odd)
        @test isodd(RustCall._count_trailing_backslashes("abc\\"))
        # 2 backslashes → quote is real (even, both backslashes are escaped)
        @test iseven(RustCall._count_trailing_backslashes("abc\\\\"))
        # 3 backslashes → quote is escaped (odd)
        @test isodd(RustCall._count_trailing_backslashes("abc\\\\\\"))

        # End-to-end: triple backslash before quote means quote is escaped
        # (2 backslashes escape each other, 1 escapes the quote)
        result = RustCall.split_cargo_deps("a=\"x\\\\\\\"y\", b=\"1.0\"")
        @test length(result) == 2
    end

    @testset "hyphenated crate names are parsed (#643)" begin
        dep = RustCall.parse_single_cargo_dep("num-traits=\"0.2\"")
        @test dep !== nothing
        @test dep.name == "num-traits"
        @test dep.version == "0.2"

        dep = RustCall.parse_single_cargo_dep(
            "num-traits = {version=\"0.2\", features=[\"std\", \"i128\"]}")
        @test dep !== nothing
        @test dep.name == "num-traits"
        @test dep.version == "0.2"
        @test sort(dep.features) == ["i128", "std"]

        deps = RustCall.parse_dependencies_from_code(
            "// cargo-deps: num-traits=\"0.2\", serde_json=\"1\"\nfn f() {}\n")
        @test sort([d.name for d in deps]) == ["num-traits", "serde_json"]
    end

    @testset "every cargo-deps line and cargo block is parsed; parse and strip agree (#643)" begin
        code = """
        //! ```cargo
        //! [dependencies]
        //! ndarray = "0.15"
        //! ```
        //! ```cargo
        //! [dependencies]
        //! rand = "0.8"
        //! ```
        // cargo-deps: itoa="1.0"
        // cargo-deps: num-traits="0.2", serde={version="1.0", features=["derive"]}

        #[no_mangle]
        pub extern "C" fn two_lines() -> i32 { 1 }
        """
        line = RustCall.extract_cargo_deps_line(code)
        @test line isa AbstractString
        @test occursin("itoa", line) && occursin("num-traits", line)
        @test length(RustCall.extract_cargo_blocks(code)) == 2
        @test RustCall.extract_cargo_block(code) == "[dependencies]\nndarray = \"0.15\""

        deps = RustCall.parse_dependencies_from_code(code)
        @test sort([d.name for d in deps]) == ["itoa", "ndarray", "num-traits", "rand", "serde"]

        # What is parsed is exactly what is stripped: the cleaned source
        # declares nothing more.
        clean = RustCall.remove_dependency_comments(code)
        @test !occursin("cargo-deps", clean)
        @test !occursin("```cargo", clean)
        @test isempty(RustCall.parse_dependencies_from_code(String(clean)))
        @test !RustCall.has_dependencies(String(clean))
        @test occursin("two_lines", clean)
    end
end

@testset "Inline Cargo declarations" begin
    @testset "Constrained sources retain versions and features" begin
        for (key, value) in (("git", "https://example.org/demo.git"), ("path", "../demo"))
            for features in ("", ", features = [\"fast\"]")
                code = "// cargo-deps: demo = { $key = \"$value\", version = \"=1.2.3\"$features }"
                deps = RustCall.parse_dependencies_from_code(code)
                manifest = RustCall.generate_cargo_toml("probe", deps, "2021")
                spec = TOML.parse(manifest)["dependencies"]["demo"]
                @test get(spec, "version", nothing) == "=1.2.3"
                @test spec[key] == value
                @test get(spec, "features", []) == (isempty(features) ? [] : ["fast"])
            end
        end
    end

    @testset "Offline Cargo checks the local version" begin
        mktempdir() do root
            local_dir = joinpath(root, "local")
            mkpath(joinpath(local_dir, "src"))
            write(joinpath(local_dir, "Cargo.toml"), "[package]\nname = \"demo\"\nversion = \"1.0.0\"\n")
            touch(joinpath(local_dir, "src", "lib.rs"))
            for version in ("=1.0.0", "=2.0.0")
                dep = RustCall.DependencySpec("demo", version=version, path=local_dir)
                project = RustCall.create_cargo_project("probe", [dep]; path=joinpath(root, "v" * version))
                manifest = joinpath(project.path, "Cargo.toml")
                cmd = `$(RustCall.cargo()) generate-lockfile --offline --manifest-path $manifest`
                err = IOBuffer()
                @test success(pipeline(cmd; stderr=err)) == (version == "=1.0.0")
                if version == "=2.0.0"
                    @test occursin("demo", String(take!(err)))
                end
            end
        end
    end

    @testset "Only constrained source identities change" begin
        identity_of(; kwargs...) = only(RustCall.artifact_dependency_strings(
            [RustCall.DependencySpec("demo"; kwargs...)]))
        git = "https://example.org/git"
        @test startswith(identity_of(path=joinpath(@__DIR__, "fixtures", "sample_crate"), version="1"),
                         "16:versioned-source,")
        @test identity_of(; git, version="1") != "3:dep,4:demo,1:1,1:0,23:https://example.org/git,0:,"
        @test identity_of(; git) == "3:dep,4:demo,0:,1:0,23:https://example.org/git,0:,"
        @test identity_of(version="1") == "3:dep,4:demo,1:1,1:0,0:,0:,"
    end

    @testset "Quoted fields round trip through both declaration formats" begin
        literal = raw"""// cargo-deps: demo={path='C:\work\},foo'}, other="1" """
        deps = RustCall.parse_dependencies_from_code(literal)
        @test sort([d.name for d in deps]) == ["demo", "other"]
        @test only(filter(d -> d.name == "demo", deps)).path == raw"C:\work\},foo"
        for path in ("C:\\work\\demo", "a\",b}c", "例, {dir}")
            entry = "demo = { path = \"$(RustCall.escape_toml_string(path))\", features = [\"fast\"] }"
            line = "// cargo-deps: $entry, other = \"1\""
            block = "//! ```cargo\n//! [dependencies]\n//! $entry\n//! other = \"1\"\n//! ```"
            for code in (line, block)
                deps = RustCall.parse_dependencies_from_code(code)
                @test sort([d.name for d in deps]) == ["demo", "other"]
                manifest = RustCall.generate_cargo_toml("probe", deps, "2021")
                @test TOML.parse(manifest)["dependencies"]["demo"] ==
                      Dict("path" => path, "features" => ["fast"])
            end
        end
    end

    @testset "Blank directives stay on their own line" begin
        for newline in ("\n", "\r\n")
            blank = "// cargo-deps: \t" * newline
            code = blank * "// cargo-deps: demo=\"1\"" * newline * "fn f() {}"
            @test RustCall.extract_cargo_deps_line(code) == "demo=\"1\""
            @test !RustCall.has_dependencies(blank * "fn f() {}")
            @test RustCall.remove_dependency_comments(code) == "fn f() {}"
            split_marker = "//" * newline * "cargo-deps: demo=\"1\""
            @test !RustCall.has_dependencies(split_marker)
            @test RustCall.remove_dependency_comments(split_marker) == split_marker
        end
    end
end
