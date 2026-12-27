using Test
using RustCall

# A call site keeps the `CallTarget` it resolved and reuses it while the artifact
# epoch says no state write has happened since (#253). That is the whole reason
# `@rust` went from ~9.9 µs to ~12 ns and stopped serialising on `REGISTRY_LOCK`
# — and it is only sound while the invalidation is airtight, because a snapshot
# reused across a reload is a call into a retired image with the replacement's
# channel, which is the #277 bug class.
#
# So these tests are about exactly two things: that the epoch moves whenever the
# state does, and that a moved epoch is what the fast path checks.

@testset "cached dispatch (#253)" begin
    @testset "every state write moves the epoch" begin
        # Not "the writes we remembered to annotate": the bump lives in
        # `_state_mutate_storage!`, the one helper every state-container write
        # already passes through, so a registry added later cannot forget it.
        before = RustCall.artifact_epoch()
        view = RustCall._state_view(:dispatch_cache_probe, Dict{String, Int}())
        try
            view["a"] = 1
            after_write = RustCall.artifact_epoch()
            @test after_write > before
            delete!(view, "a")
            @test RustCall.artifact_epoch() > after_write
        finally
            lock(RustCall.REGISTRY_LOCK) do
                delete!(RustCall.STATE.value.values, :dispatch_cache_probe)
            end
        end
    end

    @testset "a hit is dropped as soon as the epoch moves" begin
        cache = RustCall.CallTargetCache()
        @test RustCall.cached_target_hit(cache) === nothing
        # Publish a fabricated entry: this testset is about the epoch check, and
        # it must hold whatever the snapshot happens to be.
        target = RustCall.CallTarget(Ptr{Cvoid}(1), Ptr{Cvoid}(2), C_NULL, Ref(true),
                                     Ptr{Cvoid}(3), "lib", nothing, nothing, 0, C_NULL)
        RustCall.publish_call_target!(cache, RustCall.artifact_epoch(), target)
        @test RustCall.cached_target_hit(cache) === target
        Threads.atomic_add!(RustCall.ARTIFACT_EPOCH, 1)
        @test RustCall.cached_target_hit(cache) === nothing
    end

    @testset "an epoch sampled after resolving would be wrong" begin
        # The ordering rule, asserted rather than only commented: a snapshot
        # stamped with an epoch taken *after* a concurrent write would look
        # current forever. `_refresh_call_target!` samples before resolving, so
        # the stale stamp loses the race instead of winning it.
        source = read(joinpath(dirname(@__DIR__), "src", "macros", "ruststr.jl"), String)
        body = source[findfirst("function _refresh_call_target!", source)[1]:end]
        body = body[1:findfirst("\nend", body)[1]]
        @test findfirst("artifact_epoch()", body)[1] <
              findfirst("resolve_call_target(", body)[1]
    end

    if !RustCall.check_rustc_available()
        @info "Skipping the cached-dispatch call tests: no Rust toolchain"
        @test_skip "needs rustc"
    else
        rust"""
        #[julia]
        pub fn dispatch_cache_value() -> i32 { 1 }
        """

        @testset "Julia type assertions in Rust comparisons" begin
            expected = Int32(1)
            @test (@rust dispatch_cache_value() == expected::Int32)
            values = [expected]
            @test (@rust dispatch_cache_value() == values[1]::eltype(values))
            @test (@rust dispatch_cache_value() == expected::Core.typeof(expected))
            @test (@rust dispatch_cache_value() == (expected + Int32(0))::typeof(expected))
            @test (@rust dispatch_cache_value() ≉ 2)
            @test (@rust 0 < dispatch_cache_value()::Int32 <= expected::Int32)
            @test_throws TypeError (@rust dispatch_cache_value() == expected::Float64)
        end

        # One call site, fixed for the rest of this file: its cache object is
        # created when the macro expands and never again, which is what makes
        # the reload below a test of invalidation rather than of redefinition.
        @noinline call_site() = @rust dispatch_cache_value()::Int32

        @testset "a warm call site re-resolves once the epoch moves" begin
            @test call_site() == 1
            # Warm, then invalidated by an unrelated state write — the same
            # thing a reload does to it, without needing a second block
            # exporting the same name, which one module may not have (#300).
            view = RustCall._state_view(:dispatch_cache_reresolve, Dict{String, Int}())
            try
                view["x"] = 1
            finally
                lock(RustCall.REGISTRY_LOCK) do
                    delete!(RustCall.STATE.value.values, :dispatch_cache_reresolve)
                end
            end
            # The call site has to go all the way back through
            # `module_symbol_library` + `resolve_call_target` here, and still
            # answer correctly.
            @test call_site() == 1
            @test call_site() == 1
        end

        # The adversarial end-to-end version of the above — a reload loop racing
        # tasks that call, panic, allocate and drop — is
        # `test_hot_reload_transaction.jl`, which runs against this same path and
        # is where a stale snapshot would actually show up as a wrong answer.

        @testset "unloading a library moves the epoch" begin
            # The property the whole scheme rests on, pinned against the one
            # event that would actually hurt: a snapshot kept across an unload
            # is a pointer into an image the registry no longer names. The bump
            # is not written at the unload site — it comes from the state writes
            # the unload performs — so this asserts the consequence rather than
            # the mechanism, and keeps holding if the mechanism is rewritten.
            rust"""
            #[julia]
            pub fn dispatch_cache_unload() -> i32 { 7 }
            """
            name = RustCall.get_current_library()
            before = RustCall.artifact_epoch()
            RustCall.unload_library(name)
            @test RustCall.artifact_epoch() > before
        end

        @testset "an entry from another process is never a hit" begin
            # A `CallTargetCache` is spliced into the body of the wrapper it
            # belongs to, so a package that calls a generated wrapper from a
            # precompile workload serialises it — pointers and all — into its
            # `.ji`. The epoch cannot tell: it starts at the same value in every
            # process, so a deserialised one can equal a live one. Only the
            # session token can, and it does so by identity rather than by luck
            # (#390 review).
            cache = RustCall.CallTargetCache()
            target = RustCall.CallTarget(Ptr{Cvoid}(1), Ptr{Cvoid}(2), C_NULL, Ref(true),
                                         Ptr{Cvoid}(3), "lib", nothing, nothing, 0, C_NULL)
            RustCall.publish_call_target!(cache, RustCall.artifact_epoch(), target)
            @test RustCall.cached_target_hit(cache) === target
            # Exactly what loading into a fresh process does: a new token, while
            # the epoch is left alone so that it *would* have matched.
            previous = RustCall.session_token()
            epoch_then = RustCall.artifact_epoch()
            try
                @eval RustCall SESSION_TOKEN = SessionToken()
                @test RustCall.session_token() !== previous
                @test RustCall.artifact_epoch() === epoch_then
                @test RustCall.cached_target_hit(cache) === nothing
            finally
                @eval RustCall SESSION_TOKEN = $previous
            end
            @test RustCall.cached_target_hit(cache) === target
        end

        @testset "the fast path takes no lock" begin
            # #253's second acceptance criterion, as a property rather than a
            # timing: a warmed call site must complete while another task holds
            # `REGISTRY_LOCK`. Before the cache it could not — every call took
            # that lock on the way to the snapshot, which is why four threads
            # ran slower than one.
            #
            # Warmed *twice*, deliberately. The first resolution of a symbol
            # publishes its pointer into the image's own cache, and that
            # publication is itself a state write, so it bumps the epoch and
            # leaves the entry it just produced stale. The second call finds the
            # pointer already there, writes nothing, and its entry sticks. One
            # extra resolution per call site, once.
            call_site()
            call_site()
            held = Channel{Nothing}(1)
            release = Channel{Nothing}(1)
            holder = Threads.@spawn lock(RustCall.REGISTRY_LOCK) do
                put!(held, nothing)
                take!(release)
            end
            take!(held)
            result = Threads.@spawn call_site()
            finished = timedwait(() -> istaskdone(result), 20.0)
            # Released before anything waits on `result`: if the call did take
            # the lock, `fetch` would block until the holder let go, and the
            # holder is waiting for this.
            put!(release, nothing)
            wait(holder)
            @test finished === :ok
            @test fetch(result) == 1
        end

        @testset "a generated wrapper inlines the cache hit" begin
            # `cached_call_target` is a keyword-argument function returning an
            # 80-byte `CallTarget`. Left out of line, every call of a generated
            # wrapper called its keyword body and copied the record back through
            # a return slot: 2 ns of a 9 ns call whose `ccall` is 4 ns
            # (measured, `benchmark/benchmarks_dispatch.jl`). The hit — an atomic
            # load and two comparisons — must be in the wrapper's own body, and
            # only the miss (`_refresh_call_target!`) may be a call.
            typed = code_typed(dispatch_cache_value, Tuple{})
            @test length(typed) == 1
            called = String[]
            for stmt in typed[1][1].code
                stmt isa Expr || continue
                if stmt.head === :invoke
                    callee = stmt.args[1]
                    callee isa Core.CodeInstance && (callee = callee.def)
                    callee isa Core.MethodInstance && callee.def isa Method &&
                        push!(called, String(callee.def.name))
                elseif stmt.head === :call && stmt.args[1] isa GlobalRef
                    push!(called, String(stmt.args[1].name))
                end
            end
            @test !any(name -> occursin("cached_call_target", name), called)
            @test "_refresh_call_target!" in called
        end

        @testset "a generic is still found on its first call in a fresh process" begin
            # `_resolve_lib` replays a precompiled caller's recorded blocks, and
            # those blocks are what register the module's generic functions. It
            # used to run before the call by construction — the macro put it in
            # the argument list. Moving library resolution onto the call site's
            # slow path (#253) put it *after* the generic check, so in a fresh
            # process every generic looked like a plain symbol that no library
            # exports, and an unannotated `@rust` on one failed on first call
            # instead of monomorphizing (#390 review).
            root = mktempdir()
            pkg_name = "DispatchCacheGeneric"
            pkg_uuid = "b1d54f26-0a83-4c71-9e52-7d38a0c6b415"
            pkgdir_ = joinpath(root, pkg_name)
            mkpath(joinpath(pkgdir_, "src"))
            write(joinpath(pkgdir_, "Project.toml"), """
            name = "$pkg_name"
            uuid = "$pkg_uuid"
            version = "0.1.0"

            [deps]
            RustCall = "$(Base.PkgId(RustCall).uuid)"
            """)
            write(joinpath(pkgdir_, "src", "$pkg_name.jl"), """
            module $pkg_name
            using RustCall
            rust\"\"\"
            #[julia]
            pub fn dispatch_cache_generic<T: std::fmt::Display>(x: T) -> String {
                format!("<{x}>")
            }
            \"\"\"
            # `@rust` without an annotation, inside the package, so the call site
            # belongs to the precompiled module.
            call_it(x) = @rust dispatch_cache_generic(x)
            end
            """)
            project = pkgdir(RustCall)
            sep = Sys.iswindows() ? ";" : ":"
            cache_dir = joinpath(root, "rustcall-cache")
            function in_child(script::AbstractString)
                withenv("JULIA_LOAD_PATH" => join((project, root, "@stdlib"), sep),
                        "RUSTCALL_CACHE_DIR" => cache_dir,
                        "RUSTCALL_SUPPRESS_HELPERS_WARNING" => "1") do
                    readchomp(pipeline(`$(Base.julia_cmd()) --startup-file=no -e $script`;
                                       stderr = stderr))
                end
            end
            try
                # Precompile first, so the second session is the fresh process
                # that loads a `.ji` and has an empty generic registry.
                in_child("using $pkg_name")
                @test in_child("using $pkg_name; print($pkg_name.call_it(Int32(7)))") ==
                      "<7>"
            finally
                rm(root; force = true, recursive = true)
            end
        end

        @testset "restoring a module is not a symbol resolution" begin
            # The other half of the same ordering. `_resolve_lib` must sit
            # *outside* the fallback `try`: a block that fails to compile or load
            # is not "this name is a generic", and catching it there let an
            # earlier block's generic of the same name swallow the real error and
            # leave the module half restored (#390 review).
            #
            # Asserted on the source because the failure needs a package whose
            # *second* recorded block fails to load in a fresh process, which
            # cannot be staged without making the test depend on how a build is
            # made to fail.
            source = read(joinpath(dirname(@__DIR__), "src", "macros", "rustmacro.jl"), String)
            # Comments only: the prose below explains this ordering and names
            # both `try` and `_resolve_lib`, so searching the raw text would
            # measure the comment rather than the code.
            code_of(name) = begin
                body = source[findfirst("function $(name)", source)[1]:end]
                body = body[1:findfirst("\nend", body)[1]]
                join((line for line in split(body, '\n')
                      if !startswith(strip(line), "#")), '\n')
            end
            # Both call sites go through the one resolver (#520), which
            # restores the module before it resolves or asks about generics,
            # and has no `try` for a restore failure to hide in.
            for entry in ("_rust_call_typed_uncached", "_rust_call_dynamic_cached")
                @test occursin("resolve_rust_call(", code_of(entry))
            end
            resolver = code_of("resolve_rust_call")
            restore = findfirst("_resolve_lib(", resolver)[1]
            @test restore < findfirst("resolve_call_target(", resolver)[1]
            @test restore < findfirst("_own_definition_snapshot(", resolver)[1]
            @test restore < findfirst("GENERIC_FUNCTION_REGISTRY", resolver)[1]
            @test !occursin("try", resolver)
        end

        @testset "a call site whose annotation varies is checked every time" begin
            # `::T` is an expression, not a literal, so this is *one* call site —
            # one spliced cache — asked for a different type on each call. An
            # entry validated for `Int32` handed to the `Float64` call would read
            # an `i32` return slot as a `Float64`: undefined behaviour, and
            # exactly what `_check_return_annotation` exists to refuse (#245).
            # The declared type is therefore part of what makes an entry a hit
            # (#390 review).
            @noinline varying(::Type{T}) where {T} = @rust dispatch_cache_value()::T
            @test varying(Int32) == 1
            @test_throws RustCall.RustError varying(Float64)
            # Both orders: the warm entry must not be a way past the check, and
            # the rejected one must not have displaced the good entry either.
            @test varying(Int32) == 1
            @test_throws RustCall.RustError varying(Float64)
        end

        @testset "a wrapper called during precompilation still calls correctly" begin
            # The end-to-end form of the test above, and the scenario that makes
            # it matter: a package whose module body *calls* a generated wrapper
            # is precompiled with that call's cache entry — native pointers and
            # all — written into its `.ji` file.
            #
            # What makes this a test rather than a coincidence is the third
            # line of the child script. A fresh process would normally be at a
            # different epoch, and the entry would be rejected for the wrong
            # reason; putting the counter back where it stood when the entry was
            # written removes that accident, so the only thing that can reject it
            # is the session token. Before the token, this printed garbage or
            # crashed the child.
            root = mktempdir()
            pkg_name = "DispatchCachePrecomp"
            # Hard-coded, like the other precompilation tests: `UUIDs` is not a
            # test dependency, and a fixed id is fine for a package that is
            # created, loaded and deleted inside one testset.
            pkg_uuid = "4e6b2c18-9d07-4a35-8f21-6c3d9b5e7a02"
            pkgdir_ = joinpath(root, pkg_name)
            mkpath(joinpath(pkgdir_, "src"))
            write(joinpath(pkgdir_, "Project.toml"), """
            name = "$pkg_name"
            uuid = "$pkg_uuid"
            version = "0.1.0"

            [deps]
            RustCall = "$(Base.PkgId(RustCall).uuid)"
            """)
            write(joinpath(pkgdir_, "src", "$pkg_name.jl"), """
            module $pkg_name
            using RustCall
            rust\"\"\"
            #[julia]
            pub fn dispatch_cache_precomp(a: i32) -> i32 { a + 1 }
            \"\"\"
            # Called here, while the package is being precompiled: this is what
            # populates the wrapper's cache and serialises it.
            const AT_PRECOMPILE = dispatch_cache_precomp(Int32(41))
            const EPOCH_AT_PRECOMPILE = RustCall.artifact_epoch()
            end
            """)
            project = pkgdir(RustCall)
            sep = Sys.iswindows() ? ";" : ":"
            cache_dir = joinpath(root, "rustcall-cache")
            function in_child(script::AbstractString)
                withenv("JULIA_LOAD_PATH" => join((project, root, "@stdlib"), sep),
                        "RUSTCALL_CACHE_DIR" => cache_dir,
                        "RUSTCALL_SUPPRESS_HELPERS_WARNING" => "1") do
                    readchomp(pipeline(`$(Base.julia_cmd()) --startup-file=no -e $script`;
                                       stderr = stderr))
                end
            end
            try
                @test in_child("using $pkg_name; print($pkg_name.AT_PRECOMPILE)") == "42"
                out = in_child("""
                    using RustCall, $pkg_name
                    RustCall.ARTIFACT_EPOCH[] = $pkg_name.EPOCH_AT_PRECOMPILE
                    print($pkg_name.dispatch_cache_precomp(Int32(41)))
                    """)
                @test out == "42"
            finally
                rm(root; force = true, recursive = true)
            end
        end

        @testset "a return annotation is still checked after a cache hit" begin
            # The check moved to publication time (both its inputs are fixed for
            # the life of an entry), so the thing to prove is that a rejected
            # snapshot leaves no reusable entry behind: the second call must
            # raise exactly as the first did, not sail through on a hit.
            @noinline bad_site() = @rust dispatch_cache_value()::Float64
            @test_throws RustCall.RustError bad_site()
            @test_throws RustCall.RustError bad_site()
            # And the honest call site is unaffected.
            @test call_site() == 1
        end
    end
end

# ---------------------------------------------------------------------------
# The `@rust_crate` path (#253)
# ---------------------------------------------------------------------------
#
# Same scheme, a different carrier. A generated `@rust_crate` module is also
# emitted as *source text* by `write_bindings_to_file`, and an object has no
# source spelling, so its call sites cannot be handed a spliced cache the way
# `@rust` and the `#[julia]` wrappers are. Each declares a `const` cache of its
# own instead, and the target helpers take it as their first argument.
#
# What has to hold is exactly what holds for `CallTargetCache`: a kept snapshot
# is one whole `_LIB_GEN` deref, it is dropped the moment the artifact epoch
# moves, and it never validates in another process.

# The plain arm's tuple shape, as the generated module names it.
const CRATE_SHAPE = Tuple{Ptr{Cvoid}, Ptr{Cvoid}}

@testset "cached @rust_crate dispatch (#253)" begin
    @testset "a crate entry is dropped when the epoch moves" begin
        cache = RustCall.CrateTargetCache()
        @test RustCall.crate_target_hit(cache, CRATE_SHAPE) === nothing
        # Fabricated: this testset is about the checks, and they must hold
        # whatever the snapshot happens to be.
        target = (Ptr{Cvoid}(1), Ptr{Cvoid}(2))
        RustCall.publish_crate_target!(cache, RustCall.artifact_epoch(), target)
        @test RustCall.crate_target_hit(cache, CRATE_SHAPE) === target
        Threads.atomic_add!(RustCall.ARTIFACT_EPOCH, 1)
        @test RustCall.crate_target_hit(cache, CRATE_SHAPE) === nothing
    end

    @testset "a crate entry from another process is never a hit" begin
        # A generated crate module is routinely precompiled into a package, and
        # a wrapper called from a precompile workload would otherwise serialise
        # a populated cache — raw pointers included — into the `.ji`. The epoch
        # cannot tell one process from another; the session token can.
        cache = RustCall.CrateTargetCache()
        target = (Ptr{Cvoid}(1), Ptr{Cvoid}(2))
        RustCall.publish_crate_target!(cache, RustCall.artifact_epoch(), target)
        @test RustCall.crate_target_hit(cache, CRATE_SHAPE) === target
        previous = RustCall.session_token()
        epoch_then = RustCall.artifact_epoch()
        try
            @eval RustCall SESSION_TOKEN = SessionToken()
            @test RustCall.artifact_epoch() === epoch_then
            @test RustCall.crate_target_hit(cache, CRATE_SHAPE) === nothing
        finally
            @eval RustCall SESSION_TOKEN = $previous
        end
        @test RustCall.crate_target_hit(cache, CRATE_SHAPE) === target
    end

    @testset "publishing a generation moves the epoch" begin
        # A generated module's generation mirror is the one piece of state a
        # kept crate snapshot was taken from that is written with a plain `Ref`
        # store rather than through `_state_mutate_storage!` — so the choke
        # point that bumps the epoch for every other write does not see it.
        #
        # Today every caller changes a registry row in the same transaction and
        # the epoch moves for that reason; the two mirror helpers say it
        # themselves so that a kept snapshot does not depend on that staying
        # true. Called directly here, with no other write in the transaction, so
        # this fails if the bump is removed rather than passing on a neighbour's.
        name = "dispatch_cache_mirror_probe"
        cell = RustCall.CrateGenerationCell()
        RustCall.register_handle_mirror!(name, cell)
        try
            alive = Ref(true)
            before = RustCall.artifact_epoch()
            lock(RustCall.REGISTRY_LOCK) do
                RustCall._update_handle_mirrors!(name, Ptr{Cvoid}(1), alive, 7)
            end
            @test cell[].handle === Ptr{Cvoid}(1)
            @test cell[].alive === alive
            @test RustCall.artifact_epoch() > before

            # ...and the same for the half of an unload that empties it.
            before = RustCall.artifact_epoch()
            lock(RustCall.REGISTRY_LOCK) do
                RustCall._retire_handle_mirrors!(name)
            end
            @test cell[].handle == C_NULL
            @test RustCall.artifact_epoch() > before
        finally
            lock(RustCall.REGISTRY_LOCK) do
                delete!(RustCall.HANDLE_MIRRORS, name)
            end
        end
    end

    if !RustCall.check_rustc_available()
        @info "Skipping the @rust_crate cache tests: no Rust toolchain"
        @test_skip "needs rustc"
    else
        crate_fixture = joinpath(@__DIR__, "fixtures", "sample_crate")

        @testset "every generated call site is given a cache" begin
            # The guard against a forgotten emitter: a target helper called with
            # a bare symbol would resolve through `_LIB_GEN` on every call
            # again, silently, and only a benchmark would notice. Both emitters
            # are checked, because they are two implementations of one module.
            info = RustCall.scan_crate(crate_fixture)
            ast = string(RustCall.emit_crate_module(info, "/tmp/libdispatch_cache.so"))
            code = RustCall.emit_crate_module_code(info, "/tmp/libdispatch_cache.so")
            for text in (ast, code)
                for helper in ("_call_target", "_vec_target", "_ctor_target",
                               "_struct_generation")
                    # `helper("sym"` — the pre-#253 spelling.
                    @test !occursin("$helper(\"", text)
                end
                used = Set(m.match for m in eachmatch(r"var\"#TC#[A-Za-z0-9_#]+\"", text))
                declared = Set(m.captures[1]
                               for m in eachmatch(r"const (var\"#TC#[A-Za-z0-9_#]+\") = (?:rustcall′)?RustCall\.CrateTargetCache\(\)", text))
                @test !isempty(used)
                @test isempty(setdiff(used, declared))
                # A `#` cannot occur in a Rust identifier, so no name the crate
                # contributes can ever be one of these; the pre-review spelling
                # could be, and `_TC_fn_rustcall_foo` is a legal Rust item name.
                @test !occursin("_TC_", text)
            end
        end

        @testset "a crate item named like a cache does not collide" begin
            # A generated module binds whatever the crate exports, so a cache
            # named `_TC_fn_rustcall_foo` collided with a crate exporting a Rust
            # function of exactly that name: the module then redefined a `const`
            # or defined methods on a `CrateTargetCache`, and failed to load
            # (#253 review). `#` makes the two namespaces disjoint.
            sig(name, symbol) = RustCall.RustFunctionSignature(
                name, String[], String[], "i32", false, String[];
                symbol = symbol, ffi_name = name)
            info = RustCall.CrateInfo(
                "collide_tc", "/tmp/collide_tc", "0.1.0", RustCall.DependencySpec[],
                RustCall.RustFunctionSignature[
                    sig("foo", "rustcall_foo"),
                    # Exactly the name `foo`'s cache used to take.
                    sig("_TC_fn_rustcall_foo", "rustcall__TC_fn_rustcall_foo"),
                ],
                RustCall.RustStructInfo[], String[])
            code = RustCall.emit_crate_module_code(info, "/tmp/libcollide_tc.so")
            ast = string(RustCall.emit_crate_module(info, "/tmp/libcollide_tc.so"))
            for text in (code, ast)
                # The user's item keeps its own name...
                @test occursin("function _TC_fn_rustcall_foo(", text)
                # ...and `foo`'s cache is not it.
                # (Through the file's alias, #528.)
                @test occursin(r"const var\"#TC#fn#rustcall_foo\" = (rustcall′)?RustCall\.CrateTargetCache\(\)", text)
            end
            # The file emitter's output still parses — before this it declared
            # one binding twice.
            @test Meta.parse(code) isa Expr
            # `_check_module_names` has nothing to say about it: the collision
            # is gone by construction, not diagnosed.
            @test RustCall._check_module_names(RustCall._module_tree(info)) === nothing
        end

        @testset "a crate call site drops its snapshot when the image is replaced" begin
            # The property the whole scheme rests on, on the path that can
            # actually reach a retired image: the module's `_LIB_GEN` record is
            # what a kept snapshot was taken from, so an unload — the first half
            # of a hot reload — has to make the next call resolve again. Without
            # the invalidation this call would go on using the pointer it
            # cached, into an image the registry no longer names.
            scope = Module(gensym(:DispatchCacheCrate))
            Core.eval(scope, :(using RustCall))
            bindings = RustCall.load_crate_bindings(crate_fixture;
                submodule_name = "DispatchCacheCrate", target_module = scope)
            mod = getfield(bindings, :module_ref)
            name = RustCall._module_binding(mod, :_LIB_NAME)
            add = RustCall._module_binding(mod, :add)
            try
                @test Base.invokelatest(add, Int32(2), Int32(3)) == 5
                @test Base.invokelatest(add, Int32(2), Int32(3)) == 5
                RustCall.unload_library(name)
                @test RustCall._module_binding(mod, :_LIB_GEN)[].handle == C_NULL
                @test_throws Exception Base.invokelatest(add, Int32(2), Int32(3))
                # ...and the other direction: the entry that says "not loaded"
                # must not stick either, or a reload would never be seen.
                Base.invokelatest(RustCall._module_binding(mod, :__init__))
                @test RustCall._module_binding(mod, :_LIB_GEN)[].handle != C_NULL
                @test Base.invokelatest(add, Int32(2), Int32(3)) == 5
            finally
                RustCall.unload_library(name; close = true)
                RustCall.close_retired_handles!(RustCall.retired_handles(name))
            end
        end

        @testset "a warm crate call site takes no lock" begin
            # #253's second acceptance criterion on this path, as a property
            # rather than a timing. Before the cache every call derefed
            # `_LIB_GEN` — a `StateView`, so `REGISTRY_LOCK` — and then took it
            # twice more for the two memoized symbol lookups.
            scope = Module(gensym(:DispatchCacheCrateLock))
            Core.eval(scope, :(using RustCall))
            bindings = RustCall.load_crate_bindings(crate_fixture;
                submodule_name = "DispatchCacheCrateLock", target_module = scope)
            mod = getfield(bindings, :module_ref)
            name = RustCall._module_binding(mod, :_LIB_NAME)
            add = RustCall._module_binding(mod, :add)
            try
                # Warmed until it settles: the first resolution of a symbol
                # publishes its pointer into the module's own memo, and that
                # publication is a state write, so it leaves the entry it just
                # produced stale. Three calls is one more than it takes.
                for _ in 1:3
                    Base.invokelatest(add, Int32(2), Int32(3))
                end
                held = Channel{Nothing}(1)
                release = Channel{Nothing}(1)
                holder = Threads.@spawn lock(RustCall.REGISTRY_LOCK) do
                    put!(held, nothing)
                    take!(release)
                end
                take!(held)
                result = Threads.@spawn Base.invokelatest(add, Int32(2), Int32(3))
                finished = timedwait(() -> istaskdone(result), 20.0)
                # Released before anything waits on `result`: if the call did
                # take the lock, `fetch` would block until the holder let go,
                # and the holder is waiting for this.
                put!(release, nothing)
                wait(holder)
                @test finished === :ok
                @test fetch(result) == 5
            finally
                RustCall.unload_library(name; close = true)
                RustCall.close_retired_handles!(RustCall.retired_handles(name))
            end
        end

        @testset "a warm crate call is type-stable and allocation-free (#632, #633, #634)" begin
            # `_call_target` and its siblings used to be inferred with an
            # `Any` field (the miss branch read `gen.alive` off an untyped
            # `StateView` deref), so destructuring the snapshot boxed both
            # pointers: 2 allocations on every scalar call (#633). A
            # `Result`-returning call also ran the whole runtime by-value check
            # although its `CResult_*` is an `FFIByValue` (#632). Measured
            # through a `submodule=` module, the path the performance guide
            # recommends for hot calls (#634).
            check_module(mod) = begin
                cache = RustCall.CrateTargetCache
                for (helper, args, shape) in (
                        (:_call_target, (cache, String), :_CALL_TARGET),
                        (:_call_target, (cache, String, String), :_STRING_TARGET),
                        (:_vec_target, (cache, String, String), :_VEC_TARGET),
                        (:_ctor_target, (cache, String, String), :_CTOR_TARGET),
                        (:_ctor_result_target, (cache, String, String, String),
                         :_CTOR_RESULT_TARGET),
                        (:_struct_generation, (cache, String), :_FREE_TARGET))
                    f = RustCall._module_binding(mod, helper)
                    T = RustCall._module_binding(mod, shape)
                    @test Base.invokelatest(Base.return_types, f, args) == Any[T]
                end
            end

            scope = Module(gensym(:DispatchCacheAlloc))
            Core.eval(scope, :(using RustCall))
            bindings = RustCall.load_crate_bindings(crate_fixture;
                submodule_name = "DispatchCacheAlloc", target_module = scope)
            mod = getfield(bindings, :module_ref)
            name = RustCall._module_binding(mod, :_LIB_NAME)
            try
                check_module(mod)
                # Defined in the module's own world, so the calls below are
                # static, exactly as in a package that `using`s the module.
                Core.eval(scope, quote
                    const C = DispatchCacheAlloc.Counter(Int32(1))
                    probe_add() = DispatchCacheAlloc.add(Int32(2), Int32(3))
                    probe_get() = DispatchCacheAlloc.get(C)
                    probe_increment() = DispatchCacheAlloc.increment(C)
                    probe_divide() = DispatchCacheAlloc.safe_divide(10.0, 2.0)
                    function allocated(f)
                        for _ in 1:3
                            f()
                        end
                        return @allocated f()
                    end
                end)
                allocated = RustCall._module_binding(scope, :allocated)
                for probe in (:probe_add, :probe_get, :probe_increment, :probe_divide)
                    f = RustCall._module_binding(scope, probe)
                    @test Base.invokelatest(allocated, f) == 0
                end
                @test Base.invokelatest(RustCall._module_binding(scope, :probe_add)) == 5
                ok = Base.invokelatest(RustCall._module_binding(scope, :probe_divide))
                @test RustCall.unwrap(ok) == 5.0
            finally
                RustCall.unload_library(name; close = true)
                RustCall.close_retired_handles!(RustCall.retired_handles(name))
            end

            # The written-source emitter is the other implementation of the
            # same module and must give the same types.
            mktempdir() do dir
                written_name = "DispatchCacheWritten"
                output = joinpath(dir, "bindings.jl")
                RustCall.write_bindings_to_file(crate_fixture, output;
                                                output_module_name = written_name)
                host = Module(:DispatchCacheWrittenHost)
                Base.include(host, output)
                written = Base.invokelatest(getfield, host, Symbol(written_name))
                written_lib = Base.invokelatest(getfield, written, :_LIB_NAME)
                try
                    check_module(written)
                finally
                    RustCall.unload_library(written_lib; close = true)
                    RustCall.close_retired_handles!(RustCall.retired_handles(written_lib))
                end
            end
        end
    end
end
