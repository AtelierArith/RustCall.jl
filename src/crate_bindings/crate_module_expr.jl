"""
    _crate_init_prologue(origin::Symbol)

What a generated crate module's `__init__` does before it loads its library, in
order, shared by both emitters: the in-memory module splices these expressions
(`origin = :rust_crate`) and `emit_crate_module_code` prints them
(`:bindings_file`), so a written file cannot drift from `@rust_crate` (#474
review). Only the in-memory check names its origin: a written file is loaded by
every RustCall of its format line, so it makes only calls the oldest of them
accepts — the origin-less one, which the check reads as a written file's
(#531). First the strict
build-environment check against `_BUILD_RECORD` — a precompiled module refuses
to load a library built under another `RUSTFLAGS`, `PYO3_PYTHON`, Cargo
configuration or toolchain (#339, #355) — then the mirror registration, which
must precede the load (#277).
"""
function _crate_init_prologue(origin::Symbol)
    _check_build_env_origin(origin)
    # A written file makes only calls every RustCall of its format line
    # accepts (#531 review): a file written here is loaded by any 0.7.x, and an
    # older one has no `origin` keyword. The origin-less call is the written
    # file's (`_warn_if_build_env_changed(::CrateBuildRecord)` reads it as
    # `:bindings_file`), so only the in-memory module, which is always emitted
    # by the RustCall that loads it, names its origin.
    check = origin === :rust_crate ?
        @_emitted(:(RustCall._warn_if_build_env_changed(_BUILD_RECORD; strict = true,
                                                        origin = :rust_crate))) :
        @_emitted(:(RustCall._warn_if_build_env_changed(_BUILD_RECORD; strict = true)))
    return (check, @_emitted(:(RustCall.register_handle_mirror!(_LIB_NAME, _LIB_GEN))))
end

"""
    emit_crate_module(info::CrateInfo, lib_path::String; module_name::Union{String, Nothing}=nothing) -> Expr

Generate a Julia module expression containing bindings for the crate.

# Arguments
- `info::CrateInfo`: Crate information from scan_crate
- `lib_path::String`: Path to the compiled shared library

# Keyword Arguments
- `module_name::Union{String, Nothing}`: Name for the module (default: crate name with first letter capitalized)

# Returns
- `Expr`: A module expression that can be evaluated
"""
function emit_crate_module(info::CrateInfo, lib_path::String;
                           module_name::Union{String, Nothing}=nothing,
                           build_release::Bool = true,
                           lib_name::Union{String, Nothing} = nothing,
                           preload::Vector{String} = String[],
                           extra_inputs::Vector{String} = String[],
                           python::Bool = false,
                           pin_library::Bool = false,
                           build_options::NamedTuple = crate_build_options(release = build_release),
                           build_record::Union{Nothing, CrateBuildRecord} = nothing,
                           snapshot::Union{Nothing, BuildEnvSnapshot} = nothing)
    # The build's snapshot when a build passes one (#481); a direct call takes
    # its own, once.
    snapshot === nothing && (snapshot = BuildEnvSnapshot())
    # Determine module name
    mod_name = if module_name !== nothing
        Symbol(module_name)
    else
        Symbol(snake_to_pascal(info.name))
    end

    # The crate root's items; items inside modules go into the submodules
    # below (#300). A module name Julia cannot define next to a root binding
    # is refused up front.
    tree = _module_tree(info)
    _check_module_names(tree)
    func_defs, struct_defs, submodules = _crate_wrapper_exprs(tree)

    # The registry name of this crate's library. `@rust_crate` used to keep its
    # handle only in a module-local `Ref`, invisible to `unload_library`,
    # `unload_all_libraries` and every registry the rest of RustCall keeps
    # (#250). It goes through `load_artifact!` now, so the module's `Ref` and
    # the registry hold the same handle and the same liveness flag.
    lib_key = lib_name === nothing ?
        crate_library_name(info; release = build_release, snapshot = snapshot) : lib_name

    # The files an edit to the crate would touch; see
    # `_crate_precompile_dependencies`.
    crate_inputs = _crate_precompile_dependencies(info.path, snapshot)
    # Inputs the caller knows about and the crate directory does not — the PyO3
    # wrapper's interpreter and the libraries it preloads. An interpreter
    # upgraded in place keeps its path, so only its *content* says it changed,
    # and `plan.interpreter_config` is in the wrapper's artifact identity
    # (#339 review).
    for extra in extra_inputs
        (isfile(extra) || isdir(extra)) && push!(crate_inputs, abspath(extra))
    end
    unique!(crate_inputs)
    # Every input of this build — crate, registry name, profile, features,
    # kind, and the environment that is not a file — as one immutable value
    # (#474). The source-text emitter records the same value from the same
    # call.
    # A caller that built the library passes the record it built under
    # (`_record_build_subprocess_env`); otherwise it is taken now.
    build_record = something(build_record,
        crate_build_record(info.path, lib_key; build_options = build_options, python = python,
                           snapshot = snapshot))
    build_record.lib_name == lib_key || throw(ArgumentError(
        "the build record names `$(build_record.lib_name)`, not `$(lib_key)`"))
    @debug "Recording generated crate build" lib_key build_record.toolchain

    # Build the module body as a block. Nothing is imported: every name the
    # body takes from Base, Core or RustCall is a `GlobalRef` (`@_emitted`), so
    # a crate item bound here under such a name — `struct Base`,
    # `fn getfield`, `struct RustCall` — cannot capture it (#528). `Libdl` is
    # reached through RustCall, never imported by the caller's environment
    # (#339).
    module_body = @_emitted quote
        # The constants and `__init__` both emitters write, from one block
        # (#647): format check, library path, build record, preload and pin
        # settings, the generation view, and the load.
        $(_crate_module_header_expr(:rust_crate; lib_path, build_record, preload, pin_library))

        # What makes a package that contains this module re-precompile, and so
        # rebuild the crate, when it should (#339). Outside precompilation
        # these record nothing.
        #
        # The library: removed by `RustCall.clear_cache()`, after which Julia
        # sees the image as stale rather than letting `__init__` open a path
        # that is gone.
        Base.include_dependency(_LIB_PATH)
        # And the crate's own inputs — the very files its artifact identity is
        # computed from. Without them an edit to `src/lib.rs` would leave the
        # image valid: the new build lands at a *different* content-addressed
        # cache path and the old file is still there, unchanged, so nothing
        # Julia tracks would have moved and the package would go on calling the
        # previous build (#339 review).
        const _CRATE_INPUTS = $(Tuple(crate_inputs))
        for _input in _CRATE_INPUTS
            Base.include_dependency(_input)
        end
        # The rest of the identity is environment, not files —
        # `RUSTFLAGS`, `PYO3_PYTHON`, a `PYO3_CONFIG_FILE` pointing elsewhere.
        # Julia cannot invalidate an image on those, so the values are recorded
        # in `_BUILD_RECORD` and `__init__` says when they no longer match
        # (#339 review).

        # The helpers every wrapper resolves its call target through, shared
        # with the written file (#647).
        $(_crate_target_helpers_expr(info))

        $(_function_declarations_expr(tree))
        $func_defs
        $struct_defs
        # One Julia submodule per Rust module: `bindings.a.run()` for
        # `a::run` (#300). Each imports the helpers above from its parent.
        $(submodules...)
    end

    # Return a clean module expression (not wrapped in a block)
    # The module expression format is: Expr(:module, not_baremodule, name, body)
    Expr(:module, true, mod_name, module_body)
end

"""
    _crate_module_header_expr(origin; lib_path, build_record, preload, pin_library) -> Expr

The first statements of a generated crate module, shared by both emitters
(#647): the bindings-format check (#489), `_LIB_PATH`, the build record and
`_LIB_NAME` (#474), `_PRELOAD_LIBRARIES` / `_PIN_LIBRARY`, the generation view
`_LIB_GEN` (#277) and `__init__`, which checks the build environment and
registers the mirror (`_crate_init_prologue`) before loading a private
generation copy of the library (#309).

`origin` is the emitter (`:rust_crate` splices the block, `:bindings_file`
prints it). The two differ only where a written file must: `lib_path` may be an
expression (`joinpath(@__DIR__, ...)`) and `build_record` the record's source
spelling; and a written file declares `_PRELOAD_LIBRARIES` only when there is
something to preload, so it makes no call an older RustCall of its format line
lacks (#531).
"""
function _crate_module_header_expr(origin::Symbol; lib_path, build_record, preload::Vector{String},
                                   pin_library::Bool)
    declare_preload = origin === :rust_crate || !isempty(preload)
    statements = Any[
        @_emitted(:(const _BINDINGS_FORMAT = RustCall.check_bindings_format($(BINDINGS_FORMAT_VERSION)))),
        @_emitted(:(const _LIB_PATH = $lib_path)),
        @_emitted(:(const _BUILD_RECORD = $build_record)),
        @_emitted(:(const _LIB_NAME = _BUILD_RECORD.lib_name)),
    ]
    declare_preload && push!(statements, @_emitted(:(const _PRELOAD_LIBRARIES = $(Tuple(preload)))))
    push!(statements, @_emitted(:(const _PIN_LIBRARY = $pin_library)))
    # Everything this module knows about the image it calls — handle, liveness
    # flag and generation — as one immutable value in a STATE-owned cell,
    # published by the loader in the transaction that swaps the registry entry
    # (#277, #402).
    push!(statements, @_emitted(:(const _LIB_GEN = RustCall.StateView(:crate_generation, @__MODULE__))))
    load = declare_preload ?
        @_emitted(:(RustCall.load_artifact!(RustCall.crate_direct_policy(), rustcall_process_image;
                                            lib_name = _LIB_NAME, preload = _PRELOAD_LIBRARIES))) :
        @_emitted(:(RustCall.load_artifact!(RustCall.crate_direct_policy(), rustcall_process_image;
                                            lib_name = _LIB_NAME)))
    # Register before loading, and do not assign afterwards: the
    # `load_artifact!` transaction publishes the generation, and an assignment
    # after it would overwrite a newer one a concurrent reload had published
    # (#277). A private generation copy, never `_LIB_PATH` itself: an image
    # mapped in place cannot be overwritten on Windows, so the next
    # `cargo build` would fail (#255, #309); copied in `__init__`, which may run
    # in a later session than the one that generated the module (#339).
    push!(statements, @_emitted quote
        function __init__()
            $(_crate_init_prologue(origin)...)
            rustcall_process_image = RustCall.loadable_library_copy(_LIB_PATH)
            _PIN_LIBRARY && RustCall.preload_dependency!(RustCall.crate_direct_policy(),
                                                         rustcall_process_image)
            $load
        end
    end)
    return Expr(:block, statements...)
end

"""
    _crate_target_helpers_expr(info::CrateInfo) -> Expr

The helpers a generated crate module resolves every call target through —
the per-handle symbol memo, `_required_symbol` with the crate's ABI checks,
`_live_handle`, the snapshot shapes, `_call_target` and its siblings,
`_struct_generation`, `_guard_panic` — as one block. `@rust_crate` splices it
and `write_bindings_to_file` prints it, so the two cannot drift (#647).
"""
function _crate_target_helpers_expr(info::CrateInfo)
    # Only the checks this crate needs: an absent one is no statement at all,
    # not a `nothing`, which a written file would print as a bare name.
    abi_checks = Expr[]
    slice_symbols = _slice_arg_symbols(info)
    isempty(slice_symbols) || push!(abi_checks,
        @_emitted(:(name in $slice_symbols && RustCall._require_slice_args_abi(handle, name))))
    optional_owner_symbols = _optional_owner_symbols(info)
    isempty(optional_owner_symbols) || push!(abi_checks,
        @_emitted(:(name in $optional_owner_symbols && RustCall._require_optional_owner_abi(handle, name))))
    owned_return_symbols = _owned_return_symbols(info)
    isempty(owned_return_symbols) || push!(abi_checks,
        @_emitted(:(name in $owned_return_symbols && RustCall._require_owned_return_abi(handle, name))))
    return @_emitted quote
        # Resolved symbols, memoized per **handle**: a reload swaps the image
        # under the same module, and a pointer resolved against the old one
        # would be a call into code that is no longer there. Negative answers
        # are cached too — a crate built by an older RustCall exports no panic
        # channels and must not be probed on every call.
        const _SYMBOLS = RustCall.StateView(:crate_symbols, @__MODULE__)

        # Declared `::Ptr{Cvoid}`, because the memo is a `StateView` and hands
        # back an `Any`. Without the declaration every snapshot below would be a
        # tuple of `Any`, the wrapper's `ccall` argument and its panic channel
        # would both be boxed, and the cached fast path would still allocate.
        function _symbol(handle::Ptr{Cvoid}, name::String)::Ptr{Cvoid}
            # StateView evaluates a cache default outside STATE, then performs
            # compare-and-publish. Symbol resolution precedes every Rust call.
            get!(_SYMBOLS, (handle, name)) do
                ptr = Libdl.dlsym(handle, name; throw_error = false)
                ptr === nothing ? C_NULL : ptr
            end
        end

        function _required_symbol(handle::Ptr{Cvoid}, name::String)::Ptr{Cvoid}
            $(abi_checks...)
            ptr = _symbol(handle, name)
            ptr == C_NULL && error("The Rust library '" * _LIB_NAME *
                                   "' does not export '" * name * "'.")
            ptr
        end

        function _live_handle(gen::RustCall.CrateGeneration)
            gen.handle == C_NULL &&
                error("The Rust library backing this module is not loaded. " *
                      "It was either never initialised, or unloaded with " *
                      "RustCall.unload_library(\"" * _LIB_NAME * "\").")
            gen.handle
        end

        _get_func_ptr(name::String) = _required_symbol(_live_handle(_LIB_GEN[]), name)

        # What each arm below yields, named once so the cached answer and the
        # freshly resolved one cannot disagree about its shape. Each arm is
        # declared to return its shape, and `gen.alive` is asserted, because
        # `_LIB_GEN[]` is an untyped `StateView` read: without both the miss
        # branch widened the result to `Tuple{..., Any}` and every call boxed
        # its pointers — 2 allocations per scalar call (#633).
        const _CALL_TARGET = Tuple{Ptr{Cvoid}, Ptr{Cvoid}, Base.RefValue{Bool}}
        const _STRING_TARGET = Tuple{Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Base.RefValue{Bool}}
        const _VEC_TARGET = Tuple{Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Base.RefValue{Bool}}
        const _CTOR_TARGET = Tuple{Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid},
                                   Base.RefValue{Bool}, Ptr{Cvoid}}
        const _CTOR_RESULT_TARGET = Tuple{Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid},
                                          Base.RefValue{Bool}, Ptr{Cvoid}, Ptr{Cvoid}}
        const _FREE_TARGET = Tuple{Ptr{Cvoid}, Base.RefValue{Bool}, Ptr{Cvoid}}

        # A handle's image must be the image executing this call, not merely
        # the image of the other arguments. Check the captured flag on cache
        # hits too; never read _LIB_GEN again after selecting a target.
        function _check_call_borrows(target, alive_index, borrows)
            for obj in borrows
                obj isa Ptr{Cvoid} && continue
                getfield(obj, :alive) === target[alive_index] ||
                    throw(ArgumentError("borrowed handle and call target belong to different library images; recreate the object after hot reload"))
            end
            return target
        end

        # One snapshot per call: the wrapper and its panic channel, resolved
        # against **one** deref of `_LIB_GEN`. Reading the generation twice
        # could straddle a reload, and the call would then enter the retired
        # image while the channel came from the replacement (#277).
        #
        # `cache` is the call site's own `RustCall.CrateTargetCache` (#253): the
        # snapshot below is kept in it and handed back whole while the artifact
        # epoch and the session token say it is still this process's current
        # answer. Nothing is ever reassembled from pieces — a hit returns the
        # very tuple one `_LIB_GEN` deref produced — so the rule above is
        # unchanged; only the number of times an unchanged answer is recomputed.
        function _call_target(cache::RustCall.CrateTargetCache, symbol::String; borrows = ())::_CALL_TARGET
            hit = RustCall.crate_target_hit(cache, _CALL_TARGET)
            hit === nothing || return _check_call_borrows(hit, 3, borrows)
            # Sampled **before** the snapshot. A state write landing in between
            # leaves this entry stamped with the older epoch, so the next call
            # resolves again; sampling afterwards could stamp a pre-write
            # snapshot as current and keep it forever.
            epoch = RustCall.artifact_epoch()
            gen = _LIB_GEN[]
            handle = _live_handle(gen)
            target = RustCall.publish_crate_target!(cache, epoch,
                (_required_symbol(handle, symbol),
                 _symbol(handle, RustCall.ffi_panic_symbol(symbol)), gen.alive::Base.RefValue{Bool}))
            return _check_call_borrows(target, 3, borrows)
        end

        # The owned-`String` arm, with the function that releases the buffer the
        # wrapper returns. Resolving that release function after the call let a
        # reload land in between, and the buffer was then freed through the
        # replacement's allocator (#277).
        function _call_target(cache::RustCall.CrateTargetCache, symbol::String,
                              free_symbol::String; borrows = ())::_STRING_TARGET
            hit = RustCall.crate_target_hit(cache, _STRING_TARGET)
            hit === nothing || return _check_call_borrows(hit, 4, borrows)
            epoch = RustCall.artifact_epoch()
            gen = _LIB_GEN[]
            handle = _live_handle(gen)
            target = RustCall.publish_crate_target!(cache, epoch,
                (_required_symbol(handle, symbol),
                 _symbol(handle, RustCall.ffi_panic_symbol(symbol)),
                 _required_symbol(handle, free_symbol), gen.alive::Base.RefValue{Bool}))
            return _check_call_borrows(target, 4, borrows)
        end

        # An owned Vec outlives the getter call. Capture its release export and
        # the producing generation's liveness flag with the getter snapshot so
        # reload cannot pair the buffer with another allocator (#303).
        function _vec_target(cache::RustCall.CrateTargetCache, symbol::String,
                             free_symbol::String)::_VEC_TARGET
            hit = RustCall.crate_target_hit(cache, _VEC_TARGET)
            hit === nothing || return hit
            epoch = RustCall.artifact_epoch()
            gen = _LIB_GEN[]
            handle = _live_handle(gen)
            return RustCall.publish_crate_target!(cache, epoch,
                (_required_symbol(handle, symbol),
                 _symbol(handle, RustCall.ffi_panic_symbol(symbol)),
                 _required_symbol(handle, free_symbol),
                 gen.alive::Base.RefValue{Bool}))
        end

        # The constructor arm: the wrapper that *allocates*, its channel, and
        # the destructor and liveness flag the resulting object will carry —
        # all from one deref. Taking the object's half after the call returned
        # would bind a pointer allocated by the retired image to the
        # replacement's destructor (#277).
        function _ctor_target(cache::RustCall.CrateTargetCache, symbol::String,
                              free_symbol::String; borrows = ())::_CTOR_TARGET
            hit = RustCall.crate_target_hit(cache, _CTOR_TARGET)
            hit === nothing || return _check_call_borrows(hit, 4, borrows)
            epoch = RustCall.artifact_epoch()
            gen = _LIB_GEN[]
            handle = _live_handle(gen)
            target = RustCall.publish_crate_target!(cache, epoch,
                (_required_symbol(handle, symbol),
                 _symbol(handle, RustCall.ffi_panic_symbol(symbol)),
                 $(isempty(_owned_return_symbols(info)) ? @_emitted(:(_symbol(handle, free_symbol))) :
                     @_emitted(:(symbol in $(_owned_return_symbols(info)) ? _required_symbol(handle, free_symbol) : _symbol(handle, free_symbol)))),
                 gen.alive::Base.RefValue{Bool},
                 _symbol(handle, RustCall.ffi_panic_symbol(free_symbol))))
            return _check_call_borrows(target, 4, borrows)
        end

        function _ctor_result_target(cache::RustCall.CrateTargetCache, symbol::String,
                                     object_free::String, payload_free::String; borrows = ())::_CTOR_RESULT_TARGET
            hit = RustCall.crate_target_hit(cache, _CTOR_RESULT_TARGET)
            hit === nothing || return _check_call_borrows(hit, 4, borrows)
            epoch = RustCall.artifact_epoch()
            gen = _LIB_GEN[]
            handle = _live_handle(gen)
            # Never read a result aggregate until the producer confirms the
            # same boxed-Ok ABI; older macro releases returned Self by value
            # (from a constructor before 0.5.0, from any other method before
            # 0.6.0, #564).
            _symbol(handle, symbol * "_boxed_result_v1") == C_NULL &&
                error("incompatible boxed Result<Self, E> ABI for $symbol; rebuild the crate with rustcall_julia_macros >= 0.6.0")
            target = RustCall.publish_crate_target!(cache, epoch,
                (_required_symbol(handle, symbol),
                 _symbol(handle, RustCall.ffi_panic_symbol(symbol)),
                 _required_symbol(handle, object_free), gen.alive::Base.RefValue{Bool},
                 _symbol(handle, RustCall.ffi_panic_symbol(object_free)),
                 isempty(payload_free) ? C_NULL : _required_symbol(handle, payload_free)))
            return _check_call_borrows(target, 4, borrows)
        end

        # The per-object half: a struct's destructor and the liveness flag of
        # the image that exports it — one deref, so they are always the same
        # generation. A missing destructor is `C_NULL`, which makes the
        # finalizer a no-op: a leak, not a crash (#249).
        function _struct_generation(cache::RustCall.CrateTargetCache, free_symbol::String)::_FREE_TARGET
            hit = RustCall.crate_target_hit(cache, _FREE_TARGET)
            hit === nothing || return hit
            epoch = RustCall.artifact_epoch()
            gen = _LIB_GEN[]
            # Not published: an unloaded module has no snapshot to keep, and
            # caching this one would survive the load that gives it a handle.
            gen.handle == C_NULL &&
                return (Ptr{Cvoid}(C_NULL), gen.alive::Base.RefValue{Bool}, Ptr{Cvoid}(C_NULL))
            return RustCall.publish_crate_target!(cache, epoch,
                (_symbol(gen.handle, free_symbol),
                 gen.alive::Base.RefValue{Bool},
                 _symbol(gen.handle, RustCall.ffi_panic_symbol(free_symbol))))
        end

        # The channel is resolved by the *caller*, before the wrapper call:
        # it is a thread-local in the image, so nothing may yield between the
        # call and the read, and `_panic_channel` can allocate (#244).
        _guard_panic(value, channel::Ptr{Cvoid}, name::String) =
            RustCall.guard_rust_panic_ptr(value, channel, name)
        # For a call that returned an owned buffer still to be decoded: if the
        # guard raises, the buffer is released through `free_ptr` (#460).
        _guard_panic(value, channel::Ptr{Cvoid}, name::String, free_ptr::Ptr{Cvoid}) =
            RustCall.guard_rust_panic_ptr(value, channel, name, free_ptr)
    end
end

function _function_wrappers_expr(functions)
    exprs = Expr[]

    for func in functions
        # A generic item gets no wrapper (the proc macro refuses it); one the
        # codegen refuses as `unsafe` is still recorded (#491).
        _function_skipped!(func; crate = true) && continue

        wrapper = _generate_crate_function_wrapper(func)
        push!(exprs, wrapper)
    end

    if isempty(exprs)
        return :()
    end

    Expr(:block, exprs...)
end
