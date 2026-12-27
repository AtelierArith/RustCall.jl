# The minimal JSON reader (`src/build/json.jl`) that reads Cargo's
# machine-readable output (`cargo metadata`, `--message-format=json`). Its
# tests lived with `@irust`'s type probe, its first user, until #538.
using Test
using RustCall

@testset "parse_json" begin
    @test RustCall.parse_json("{\"a\": [1, 2.5, true, null], \"b\": \"x\\ny\"}") ==
          Dict{String, Any}("a" => Any[1, 2.5, true, nothing], "b" => "x\ny")
    @test RustCall.parse_json("\"\\u00e9\\u0041\"") == "éA"
    @test RustCall.parse_json("[]") == Any[]
    @test RustCall.parse_json("{}") == Dict{String, Any}()
    @test RustCall.parse_json("  -12  ") === -12
    @test RustCall.parse_json("1e3") === 1000.0
    # Duplicate keys keep the last value.
    @test RustCall.parse_json("{\"k\": 1, \"k\": 2}") == Dict{String, Any}("k" => 2)
    @test_throws RustCall.JSONParseError RustCall.parse_json("{\"a\": }")
    @test_throws RustCall.JSONParseError RustCall.parse_json("[1, 2")
    @test_throws RustCall.JSONParseError RustCall.parse_json("[1] 2")
end

@testset "Cargo JSON numbers" begin
    @test RustCall.parse_json("[-0, 10, 0.75, -0.5e+3, 1E-2]") ==
          Any[0, 10, 0.75, -500.0, 0.01]
    @test RustCall.parse_json("1.0") === 1.0
    @test RustCall.parse_json(string(typemax(Int))) === typemax(Int)
    @test RustCall.parse_json(string(big(typemax(Int)) + 1)) isa Float64
    for number in ("+1", "01", "-01", ".5", "-.5", "1.", "0.e3", "1e", "1e+", "1E-", "--1")
        @test_throws RustCall.JSONParseError RustCall.parse_json("[$number]")
    end
end

@testset "JSON strings and byte positions" begin
    @test RustCall.parse_json("\"\\\"\\\\\\/\\b\\f\\n\\r\\t\"") == "\"\\/\b\f\n\r\t"
    @test RustCall.parse_json("\"\\uD83e\\uDD80\"") == "🦀"
    @test RustCall.parse_json("\"\\uD7FF\\ue000\"") == "\ud7ff\ue000"
    @test RustCall.parse_json("\"\\uDBFF\\uDFFF\"") == string(Char(0x10ffff))
    @test_throws RustCall.JSONParseError RustCall.parse_json("\"\xff\"")
    @test_throws RustCall.JSONParseError RustCall.parse_json("\"\\u123")
    @test_throws RustCall.JSONParseError RustCall.parse_json("\"\\ud800\\u00é0\"")
    for c in Char(0):Char(31)
        @test_throws RustCall.JSONParseError RustCall.parse_json("\"$(c)\"")
    end
    # Every failed read has the parser's error type, including a multibyte
    # character where one of four ASCII hex digits was expected.
    for escape in ("\\x", "\\0", "\\u", "\\u123", "\\u+123", "\\u 123",
                   "\\u1é34", "\\u12界0", "\\ud800", "\\udfff", "\\uD800\\u0041")
        @test_throws RustCall.JSONParseError RustCall.parse_json("\"$escape\"")
    end
    for input in ("[\"東京\", \"\\q\"]", "{\"日本語\": \"\\u01q4\"}")
        err = try
            RustCall.parse_json(input)
        catch e
            e
        end
        @test err isa RustCall.JSONParseError
        if err isa RustCall.JSONParseError
            @test err.position == findfirst('q', input)
        end
    end
end

@testset "Cache strings round-trip through the Cargo JSON reader" begin
    for value in ("", "a\"b/c\\d", "荷物🦀", join(Char(0):Char(31)))
        json = sprint(RustCall._json_write_string, value)
        @test RustCall.parse_json(json) == value
    end
    # A Julia String can contain bytes that cannot be represented as JSON.
    io = IOBuffer()
    @test_throws ArgumentError RustCall._json_write_string(io, String(UInt8[0x61, 0xff]))
    @test position(io) == 0
end

@testset "Cargo build script environment values" begin
    message = """{"reason":"build-script-executed","package_id":"pkg","env":[["LABEL","\\ud83e\\udd80"]]}"""
    context = RustCall._cargo_probe_context("  $message\n", "pkg", "crate")
    @test context.build_env["LABEL"] == "🦀"

    invalid = replace(message, "\\ud83e\\udd80" => "\\q")
    @test_throws RustCall.JSONParseError RustCall._cargo_probe_context(invalid, "pkg", "crate")
end
