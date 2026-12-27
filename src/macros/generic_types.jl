# Type information used by the manifest reader and generic registrations.

"""
    TraitBound

A trait bound and its ordered type parameters. Equal bounds can be used
interchangeably as dictionary keys. As with any vector key, keep the
parameters unchanged while the key is in use.

# Fields
- `trait_name::String`: Name of the trait (e.g., "Copy", "Add")
- `type_params::Vector{String}`: Type parameters for the trait (e.g., ["Output = T"] for Add<Output = T>)
"""
struct TraitBound
    trait_name::String
    type_params::Vector{String}
end

function Base.show(io::IO, tb::TraitBound)
    print(io, tb.trait_name)
    if !isempty(tb.type_params)
        print(io, '<')
        join(io, tb.type_params, ", ")
        print(io, '>')
    end
    return nothing
end

function Base.:(==)(a::TraitBound, b::TraitBound)
    a.trait_name == b.trait_name && a.type_params == b.type_params
end

# In-memory Dict keys use the same ordered fields as equality.
Base.hash(tb::TraitBound, h::UInt) = Base.hash((TraitBound, tb.trait_name, tb.type_params), h)

"""
    TypeConstraints

The ordered trait bounds for one type parameter. Keep the bounds and
their parameters unchanged while using this value as a dictionary key.

# Fields
- `bounds::Vector{TraitBound}`: List of trait bounds (e.g., [Copy, Clone, Add<Output = T>])
"""
struct TypeConstraints
    bounds::Vector{TraitBound}
end

TypeConstraints() = TypeConstraints(TraitBound[])

Base.show(io::IO, tc::TypeConstraints) = join(io, tc.bounds, " + ")
Base.isempty(tc::TypeConstraints) = isempty(tc.bounds)
Base.:(==)(a::TypeConstraints, b::TypeConstraints) = a.bounds == b.bounds
Base.hash(tc::TypeConstraints, h::UInt) = Base.hash((TypeConstraints, tc.bounds), h)

struct GenericCargoContext
    dependencies::Tuple
    env::String
    config::String
    lockfile::String
    package_name::String
end

"""
    GenericFunctionInfo

Information about a generic Rust function that needs monomorphization.
"""
struct GenericFunctionInfo
    name::String
    code::String
    type_params::Vector{Symbol}  # e.g., [:T, :U]
    constraints::Dict{Symbol, TypeConstraints}  # e.g., :T => TypeConstraints([Copy, Clone])
    context::String  # Additional code (e.g., struct definitions) needed for compilation
    arg_types::Vector{String}  # Rust argument types as recorded in the manifest (e.g. ["T", "i32"])
    return_type::String  # Rust return type as recorded in the manifest
    path::String  # Qualified name inside `code` (`api::deep::f`); equals `name` at the file root
    compiler::Union{Nothing, RustCompiler}  # compiler the block was expanded for (nothing: default)
    # Non-empty when the function cannot be specialized lazily: the reason,
    # raised as a `RustError` by `monomorphize_function`. Set for generics of a
    # manually registered Cargo manifest whose build context is unavailable.
    # Normal Cargo blocks retain their context and specialize through Cargo.
    blocked::String
    # Non-nothing for generic struct wrappers. All members of one group are
    # specialized into a single cdylib so allocation and destruction share an
    # allocator (#291).
    group::Union{Nothing, Symbol}
    cargo::Union{Nothing, GenericCargoContext}
    # The library whose `rust"""` block registered this generic struct
    # member; empty for a registration made without one (#522). A group is the
    # members of one `group` **and** one owner: two modules' same-named
    # structs share the group symbol and the wrapper names, never the owner.
    # Not part of any artifact identity — the source already is.
    owner::String
end

GenericFunctionInfo(name, code, type_params, constraints, context, arg_types,
                    return_type, path, compiler, blocked, group, cargo) =
    GenericFunctionInfo(name, code, type_params, constraints, context, arg_types,
                        return_type, path, compiler, blocked, group, cargo, "")

GenericFunctionInfo(name, code, type_params, constraints, context, arg_types,
                    return_type, path, compiler, blocked, group) =
    GenericFunctionInfo(name, code, type_params, constraints, context, arg_types,
                        return_type, path, compiler, blocked, group, nothing)

# Keep the public positional constructor used by older tests and extensions.
GenericFunctionInfo(name, code, type_params, constraints, context, arg_types,
                    return_type, path, compiler, blocked) =
    GenericFunctionInfo(name, code, type_params, constraints, context, arg_types,
                        return_type, path, compiler, blocked, nothing)
