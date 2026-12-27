# Reading Cargo's machine-readable output and RustCall's cache metadata.
#
# `cargo metadata` and `cargo build --message-format=json` write JSON.
# The PyO3 link plan and wrapper use fields from those documents. The cache
# writes its own string-valued metadata with `_json_write_string` (#646).
#
# Keep this small reader dependency-free. Duplicate object keys keep the last
# value. Strings must decode to valid Unicode scalar values. Number tokens
# follow RFC 8259 section 6 and use Int when possible, otherwise Float64.

"""
    JSONParseError

Raised when `parse_json` is handed text that is not valid JSON, with the byte
position where reading stopped.
"""
struct JSONParseError <: Exception
    msg::String
    position::Int
end

Base.showerror(io::IO, e::JSONParseError) =
    print(io, "JSONParseError: ", e.msg, " at byte ", e.position)

"""
    parse_json(text::AbstractString) -> Any

Parse one JSON document into `Dict{String, Any}` / `Vector{Any}` / `String` /
`Float64` / `Int` / `Bool` / `nothing`.

Used for Cargo's machine-readable output and RustCall's cache metadata.
Malformed input or an unpaired surrogate raises `JSONParseError` with a
one-based byte position.
"""
function parse_json(text::AbstractString)
    s = String(text)
    i = _json_skip_ws(s, firstindex(s))
    value, i = _json_value(s, i)
    i = _json_skip_ws(s, i)
    i > ncodeunits(s) || throw(JSONParseError("trailing characters", i))
    return value
end

_json_skip_ws(s::String, i::Int) = begin
    n = ncodeunits(s)
    while i <= n && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r')
        i = nextind(s, i)
    end
    i
end

function _json_expect(s::String, i::Int, c::Char)
    (i <= ncodeunits(s) && s[i] == c) || throw(JSONParseError("expected '$(c)'", i))
    return nextind(s, i)
end

function _json_value(s::String, i::Int)
    i = _json_skip_ws(s, i)
    i <= ncodeunits(s) || throw(JSONParseError("unexpected end of input", i))
    c = s[i]
    c == '{' && return _json_object(s, i)
    c == '[' && return _json_array(s, i)
    c == '"' && return _json_string(s, i)
    if c == 't'
        startswith(SubString(s, i), "true") || throw(JSONParseError("invalid literal", i))
        return (true, i + 4)
    elseif c == 'f'
        startswith(SubString(s, i), "false") || throw(JSONParseError("invalid literal", i))
        return (false, i + 5)
    elseif c == 'n'
        startswith(SubString(s, i), "null") || throw(JSONParseError("invalid literal", i))
        return (nothing, i + 4)
    end
    return _json_number(s, i)
end

function _json_object(s::String, i::Int)
    i = _json_expect(s, i, '{')
    out = Dict{String, Any}()
    i = _json_skip_ws(s, i)
    if i <= ncodeunits(s) && s[i] == '}'
        return (out, nextind(s, i))
    end
    while true
        i = _json_skip_ws(s, i)
        key, i = _json_string(s, i)
        i = _json_skip_ws(s, i)
        i = _json_expect(s, i, ':')
        value, i = _json_value(s, i)
        out[key] = value
        i = _json_skip_ws(s, i)
        i <= ncodeunits(s) || throw(JSONParseError("unterminated object", i))
        if s[i] == ','
            i = nextind(s, i)
        elseif s[i] == '}'
            return (out, nextind(s, i))
        else
            throw(JSONParseError("expected ',' or '}'", i))
        end
    end
end

function _json_array(s::String, i::Int)
    i = _json_expect(s, i, '[')
    out = Any[]
    i = _json_skip_ws(s, i)
    if i <= ncodeunits(s) && s[i] == ']'
        return (out, nextind(s, i))
    end
    while true
        value, i = _json_value(s, i)
        push!(out, value)
        i = _json_skip_ws(s, i)
        i <= ncodeunits(s) || throw(JSONParseError("unterminated array", i))
        if s[i] == ','
            i = nextind(s, i)
        elseif s[i] == ']'
            return (out, nextind(s, i))
        else
            throw(JSONParseError("expected ',' or ']'", i))
        end
    end
end

function _json_string(s::String, i::Int)
    i = _json_expect(s, i, '"')
    io = IOBuffer()
    n = ncodeunits(s)
    while true
        i <= n || throw(JSONParseError("unterminated string", i))
        c = s[i]
        if c == '"'
            return (String(take!(io)), nextind(s, i))
        elseif c == '\\'
            i = nextind(s, i)
            i <= n || throw(JSONParseError("unterminated escape", i))
            e = s[i]
            if e == 'u'
                cp, i = _json_unicode_escape(s, nextind(s, i))
                print(io, cp)
                continue
            end
            escaped = if e in ('"', '\\', '/')
                e
            elseif e == 'n'
                '\n'
            elseif e == 't'
                '\t'
            elseif e == 'r'
                '\r'
            elseif e == 'b'
                '\b'
            elseif e == 'f'
                '\f'
            else
                throw(JSONParseError("invalid escape", i))
            end
            print(io, escaped)
            i = nextind(s, i)
        else
            isvalid(c) || throw(JSONParseError("invalid UTF-8", i))
            c < ' ' && throw(JSONParseError("unescaped control character", i))
            print(io, c)
            i = nextind(s, i)
        end
    end
end

# Consume four ASCII hex digits. Each successful step advances one byte,
# so even a multibyte character at the next position gets a JSONParseError.
function _json_hex_unit(s::String, i::Int)
    value = 0
    for j in i:(i + 3)
        j <= ncodeunits(s) || throw(JSONParseError("truncated \\u escape", j))
        c = s[j]
        digit = if '0' <= c <= '9'
            c - '0'
        elseif 'a' <= c <= 'f'
            c - 'a' + 10
        elseif 'A' <= c <= 'F'
            c - 'A' + 10
        else
            throw(JSONParseError("expected a hexadecimal digit", j))
        end
        value = 16 * value + digit
    end
    return value
end

# `\uXXXX` encodes one UTF-16 unit. Supplementary characters require a pair.
function _json_unicode_escape(s::String, i::Int)
    hi = _json_hex_unit(s, i)
    if 0xD800 <= hi <= 0xDBFF
        j = i + 4
        (j + 1 <= ncodeunits(s) && s[j] == '\\' && s[j + 1] == 'u') ||
            throw(JSONParseError("missing low surrogate", j))
        lo = _json_hex_unit(s, j + 2)
        0xDC00 <= lo <= 0xDFFF || throw(JSONParseError("invalid low surrogate", j + 2))
        cp = 0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00)
        return (Char(cp), j + 6)
    elseif 0xDC00 <= hi <= 0xDFFF
        throw(JSONParseError("unexpected low surrogate", i))
    end
    return (Char(hi), i + 4)
end

function _json_digits(s::String, i::Int)
    start = i
    while i <= ncodeunits(s) && '0' <= s[i] <= '9'
        i += 1
    end
    i > start || throw(JSONParseError("expected a digit", start))
    return i
end

function _json_number(s::String, i::Int)
    n = ncodeunits(s)
    start = i
    s[i] == '-' && (i += 1)
    if i <= n && s[i] == '0'
        i += 1
        i <= n && '0' <= s[i] <= '9' && throw(JSONParseError("leading zero", i))
    else
        i = _json_digits(s, i)
    end
    if i <= n && s[i] == '.'
        i = _json_digits(s, i + 1)
    end
    if i <= n && s[i] in ('e', 'E')
        i += 1
        i <= n && s[i] in ('+', '-') && (i += 1)
        i = _json_digits(s, i)
    end
    text = SubString(s, start, prevind(s, i))
    value = tryparse(Int, text)
    value === nothing && (value = tryparse(Float64, text))
    value === nothing && throw(JSONParseError("invalid number '$(text)'", start))
    return (value, i)
end

"""
    _json_write_string(io::IO, s::AbstractString)

Write `s` to `io` as one JSON string literal, quotes included: `"` and `\\`
are backslash-escaped and every control character below U+0020 is written as
`\\uXXXX` (`\\n`, `\\t`, `\\r` by name), so `parse_json` reads back exactly `s`.
The writer for the cache metadata files (`src/artifacts/cache.jl`, #646).
"""
function _json_write_string(io::IO, s::AbstractString)
    isvalid(s) || throw(ArgumentError("JSON strings must contain valid Unicode"))
    print(io, '"')
    for c in s
        if c == '"'
            print(io, "\\\"")
        elseif c == '\\'
            print(io, "\\\\")
        elseif c == '\n'
            print(io, "\\n")
        elseif c == '\t'
            print(io, "\\t")
        elseif c == '\r'
            print(io, "\\r")
        elseif c < ' '
            print(io, "\\u", string(UInt32(c); base = 16, pad = 4))
        else
            print(io, c)
        end
    end
    print(io, '"')
    return nothing
end
