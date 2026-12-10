# Cargo project generation for external dependencies
# Phase 3: Auto-generate Cargo projects for rust"" with dependencies

using RustToolChain: cargo

"""
    escape_toml_string(s::AbstractString) -> String

Escape special characters in a string for safe TOML value interpolation.
Prevents TOML injection by escaping backslashes, quotes, and control characters.
"""
function escape_toml_string(s::AbstractString)::String
    s = replace(s, '\\' => "\\\\")
    s = replace(s, '"' => "\\\"")
    s = replace(s, '\n' => "\\n")
    s = replace(s, '\r' => "\\r")
    s = replace(s, '\t' => "\\t")
    return s
end

"""
    CargoProject

Represents a temporary Cargo project for building Rust code with dependencies.

# Fields
- `name::String`: Project/crate name
- `version::String`: Project version (default "0.1.0")
- `dependencies::Vector{DependencySpec}`: List of dependencies
- `edition::String`: Rust edition (default "2021")
- `path::String`: Path to the project directory
"""
struct CargoProject
    name::String
    version::String
    dependencies::Vector{DependencySpec}
    edition::String
    path::String
end

"""
    CARGO_BLOCK_PACKAGE_PREFIX

The prefix of the `[package] name` of every Cargo project RustCall generates
for a `// cargo-deps:` block; see `cargo_block_package`.
"""
const CARGO_BLOCK_PACKAGE_PREFIX = "rustcall_block_"

"""
    cargo_block_package(deps) -> String

The `[package] name` of the Cargo project generated for a `// cargo-deps:`
block declaring `deps`: `CARGO_BLOCK_PACKAGE_PREFIX` followed by a short id of
the dependency set's key (`cargo_lockfile_id`).

It is derived from the *dependency set*, not from the block, because the root
package appears in `Cargo.lock` by name: a lockfile persisted for one set
(`lockfile_path`) must fit every block that declares that set, or it could not
be shared between blocks — or between machines (#256). And it is not one fixed
name, because a fixed name reserves a package identity a user's own crate may
hold: a block depending on a path crate named `rustcall_block` at the same
version could not be resolved at all (Cargo refuses two packages of one
name and version from different sources in a lockfile; #313 review). The
project directory, not the package name, is what keeps concurrent builds apart
(`create_cargo_project` makes a fresh temporary directory each time), and the
built library is copied into the cache under the block's key.
"""
cargo_block_package(deps) =
    CARGO_BLOCK_PACKAGE_PREFIX * artifact_short_id(artifact_key(cargo_lockfile_id(deps)), 12) # short-id: label

"""
    create_cargo_project(name::String, dependencies::Vector{DependencySpec}; kwargs...) -> CargoProject

Create a temporary Cargo project with the specified dependencies.

# Arguments
- `name::String`: Project name (used as crate name)
- `dependencies::Vector{DependencySpec}`: List of dependencies

# Keyword Arguments
- `edition::String`: Rust edition (default: "2021")
- `path::Union{String, Nothing}`: Project path (default: auto-generated temp directory)

# Returns
- `CargoProject`: The created project

# Example
```julia
deps = [DependencySpec("ndarray", version="0.15")]
project = create_cargo_project("my_project", deps)
```
"""
function create_cargo_project(
    name::String,
    dependencies::Vector{DependencySpec};
    edition::String = "2021",
    path::Union{String, Nothing} = nothing
)
    # Create project directory
    if isnothing(path)
        path = mktempdir(prefix="rustcall_cargo_")
    else
        mkpath(path)
    end

    # Create Cargo.toml
    cargo_toml_content = generate_cargo_toml(name, dependencies, edition)
    write(joinpath(path, "Cargo.toml"), cargo_toml_content)

    # Create src directory and empty lib.rs
    src_dir = joinpath(path, "src")
    mkpath(src_dir)
    lib_rs_path = joinpath(src_dir, "lib.rs")
    touch(lib_rs_path)

    CargoProject(name, "0.1.0", dependencies, edition, path)
end

"""
    generate_cargo_toml(name::String, deps::Vector{DependencySpec}, edition::String) -> String

Generate Cargo.toml content for a project.

# Arguments
- `name::String`: Project name
- `deps::Vector{DependencySpec}`: Dependencies
- `edition::String`: Rust edition

# Returns
- `String`: Cargo.toml content
"""
function generate_cargo_toml(name::String, deps::Vector{DependencySpec}, edition::String)
    lines = String[]

    # Package section (escape user-provided strings to prevent TOML injection)
    push!(lines, "[package]")
    push!(lines, "name = \"$(escape_toml_string(name))\"")
    push!(lines, "version = \"0.1.0\"")
    push!(lines, "edition = \"$(escape_toml_string(edition))\"")
    push!(lines, "")

    # Library section - build as cdylib for FFI
    push!(lines, "[lib]")
    push!(lines, "crate-type = [\"cdylib\"]")
    push!(lines, "")

    # Dependencies section
    push!(lines, "[dependencies]")
    for dep in deps
        dep_line = format_dependency_line(dep)
        push!(lines, dep_line)
    end

    # Profile for release builds (faster FFI)
    push!(lines, "")
    push!(lines, "[profile.release]")
    push!(lines, "opt-level = 3")
    push!(lines, "lto = true")
    # The panic strategy is pinned, not inherited (#244). Cargo's release
    # default happens to match today, but `CARGO_PROFILE_RELEASE_PANIC=abort`
    # in the caller's environment would otherwise silently produce a library
    # whose `catch_unwind` boundary can never fire — the same source, a
    # different failure mode, decided by an environment variable.
    panic_line = cargo_profile_panic_line(inline_cargo_policy())
    panic_line === nothing || push!(lines, panic_line)

    join(lines, "\n")
end

"""
    format_dependency_line(dep::DependencySpec) -> String

Format a single dependency for Cargo.toml.

# Examples
```julia
format_dependency_line(DependencySpec("ndarray", version="0.15"))
# => "ndarray = \"0.15\""

format_dependency_line(DependencySpec("serde", version="1.0", features=["derive"]))
# => "serde = { version = \"1.0\", features = [\"derive\"] }"
```
"""
function format_dependency_line(dep::DependencySpec)
    name = escape_toml_string(dep.name)

    # Git dependency
    if !isnothing(dep.git)
        if !isempty(dep.features)
            features_str = join(["\"$(escape_toml_string(f))\"" for f in dep.features], ", ")
            return "$name = { git = \"$(escape_toml_string(dep.git))\", features = [$features_str] }"
        else
            return "$name = { git = \"$(escape_toml_string(dep.git))\" }"
        end
    end

    # Path dependency
    if !isnothing(dep.path)
        if !isempty(dep.features)
            features_str = join(["\"$(escape_toml_string(f))\"" for f in dep.features], ", ")
            return "$name = { path = \"$(escape_toml_string(dep.path))\", features = [$features_str] }"
        else
            return "$name = { path = \"$(escape_toml_string(dep.path))\" }"
        end
    end

    # Version dependency with features
    if !isempty(dep.features)
        features_str = join(["\"$(escape_toml_string(f))\"" for f in dep.features], ", ")
        return "$name = { version = \"$(escape_toml_string(dep.version))\", features = [$features_str] }"
    end

    # Simple version dependency
    if !isnothing(dep.version)
        return "$name = \"$(escape_toml_string(dep.version))\""
    end

    # No version specified (use latest)
    return "$name = \"*\""
end

"""
    write_rust_code_to_project(project::CargoProject, code::String)

Write Rust code to the project's src/lib.rs, removing dependency comments.

# Arguments
- `project::CargoProject`: The Cargo project
- `code::String`: Rust source code (may contain dependency comments)
"""
function write_rust_code_to_project(project::CargoProject, code::String)
    # Remove dependency comments from the code
    clean_code = remove_dependency_comments(code)

    # Write to lib.rs
    lib_rs_path = joinpath(project.path, "src", "lib.rs")
    write(lib_rs_path, clean_code)
end

"""
    remove_dependency_comments(code::String) -> String

Remove dependency specification comments from Rust code.

Removes:
1. `//! ```cargo ... ``` ` blocks
2. `// cargo-deps: ...` lines

# Arguments
- `code::String`: Original Rust code

# Returns
- `String`: Code without dependency comments
"""
function remove_dependency_comments(code::String)
    # Remove //! ```cargo ... ``` blocks
    # This needs to handle multi-line blocks
    lines = split(code, '\n')
    result_lines = String[]
    in_cargo_block = false

    for line in lines
        stripped = strip(line)

        if startswith(stripped, "//!")
            content = strip(stripped[4:end])

            if content == "```cargo" || startswith(content, "```cargo")
                in_cargo_block = true
                continue
            elseif in_cargo_block && content == "```"
                in_cargo_block = false
                continue
            elseif in_cargo_block
                continue
            end
        end

        if !in_cargo_block
            push!(result_lines, line)
        end
    end

    code = join(result_lines, '\n')

    # Remove // cargo-deps: ... lines
    code = replace(code, r"//\s*cargo-deps:.*?(?:\n|$)" => "")

    # Clean up multiple consecutive blank lines
    code = replace(code, r"\n{3,}" => "\n\n")

    strip(code)
end

"""
    cleanup_cargo_project(project::CargoProject)

Remove the temporary Cargo project directory.

# Arguments
- `project::CargoProject`: The project to clean up
"""
function cleanup_cargo_project(project::CargoProject)
    if isdir(project.path)
        rm(project.path, recursive=true, force=true)
    end
end

"""
    get_project_lib_name(project::CargoProject) -> String

Get the library file name for the project (platform-specific): the file Cargo
writes for its `cdylib`, spelled by `_cdylib_filename` — `libmy_project.so`,
`libmy_project.dylib`, and `my_project.dll` with no `lib` prefix on Windows
(#649).
"""
function get_project_lib_name(project::CargoProject)
    # The library target's name: `[lib] name` when the project's manifest sets
    # one, otherwise the package name, with `-` mapped to `_` as Cargo does
    # (`crate_rust_identifier`, #461).
    manifest = joinpath(project.path, "Cargo.toml")
    cargo_toml = isfile(manifest) ? TOML.parsefile(manifest) : Dict{String, Any}()
    crate_name = crate_rust_identifier(project.name, cargo_toml)
    return _cdylib_filename(crate_name)
end
