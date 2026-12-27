# Phase 2 of #275: a crate written for PyO3, carrying no RustCall attribute at
# all, is bound by generating a wrapper crate that depends on it, building that,
# and loading the result.
#
# Two fixtures, because there are two link plans and only one of them can run
# everywhere:
#
#   * `test/fixtures/sample_crate_pyo3_optional` — pyo3 is optional and only the
#     `#[pyfunction]` *markers* are behind a feature, so the wrapper builds with
#     pyo3 out of the graph entirely (`:python_free`). No Python is needed, so
#     this is the fixture CI exercises on every platform.
#   * `test/fixtures/sample_crate_pyo3_only` — pyo3 is a mandatory dependency, which
#     is the common shape; the wrapper cdylib hard-links libpython
#     (`:link_libpython`) and only builds and loads where an interpreter's
#     library directory can be found. That testset skips itself otherwise.
#
# The class, the accessors, the `PyResult` method and the drop counter live in
# the second fixture: pyo3's inner attributes (`new`, `getter`, `setter`,
# `pyo3(get, set)`) cannot be put behind `cfg_attr`, so a `#[pyclass]` cannot
# exist in a crate whose pyo3 dependency is optional.
using RustCall
using Test

include(joinpath(@__DIR__, "pyo3_wrapper_helpers.jl"))

const PYO3_OPTIONAL_CRATE = joinpath(@__DIR__, "fixtures", "sample_crate_pyo3_optional")
const PYO3_ONLY_CRATE = joinpath(@__DIR__, "fixtures", "sample_crate_pyo3_only")
const PYO3_MIXED_CRATE = joinpath(@__DIR__, "fixtures", "sample_crate_pyo3_mixed")

# `_link_libpython_wrapper` skips only when the link plan or an actual linkable
# Python library is unavailable. Once that prerequisite exists, wrapper
# generation, Cargo, loading, calling, and destructing are hard assertions.
@testset "PyO3 wrapper crate (#275 Phase 2)" begin

    @testset "where a task-stack call is expected to release its objects (#548)" begin
        for windows in (false, true)
            @test _task_stack_fit_applies(nothing; windows)
            @test _task_stack_fit_applies(v"3.9.6"; windows)
            @test _task_stack_fit_applies(v"3.13.5"; windows)
        end
        @test !_task_stack_fit_applies(v"3.14.0"; windows = false)
        @test _task_stack_fit_applies(v"3.14.1"; windows = false)
        @test _task_stack_fit_applies(v"3.15.0"; windows = false)
        @test !_task_stack_fit_applies(v"3.14.1"; windows = true)
        @test !_task_stack_fit_applies(v"3.15.0"; windows = true)
    end

    @testset "deep recursion on a task raises RecursionError, not a fault (#546)" begin
        mktempdir() do root
            mkpath(joinpath(root, "src"))
            manifest = replace(read(joinpath(PYO3_ONLY_CRATE, "Cargo.toml"), String),
                               "sample_crate_pyo3_only" => "deep_recursion_546")
            write(joinpath(root, "Cargo.toml"), manifest)
            # `repr` of a deeply nested list recurses in C. CPython stops it
            # at the stack limit the wrapper set for the task; with the limit
            # on Julia's guard region it faulted instead (a `StackOverflowError`
            # through foreign frames). The PyO3 default sends the call through
            # the dispatcher, the path that attaches to Python and fits the
            # stack; a plain `#[pyfunction]` is called without an interpreter.
            write(joinpath(root, "src", "lib.rs"), raw"""
                use pyo3::prelude::*;
                use pyo3::types::PyList;
                #[pyfunction(signature = (depth = 3))]
                pub fn nested_repr(depth: usize) -> PyResult<usize> {
                    Python::attach(|py| {
                        let mut value = PyList::empty(py).into_any();
                        for _ in 0..depth {
                            value = PyList::new(py, [value])?.into_any();
                        }
                        Ok(value.repr()?.to_str()?.len())
                    })
                }
                """)
            wrapper = _link_libpython_wrapper(root)
            if wrapper === nothing
                @test_skip "no linkable Python here"
            else
                # A child process: a regression is a crash.
                script = """
                    using RustCall
                    bindings = @rust_crate $(repr(root))
                    f = Base.invokelatest(getproperty, bindings, :nested_repr)
                    shallow = fetch(@async Base.invokelatest(f, UInt(3)))
                    deep = fetch(@async Base.invokelatest(f, UInt(1_000_000)))
                    println("shallow=", RustCall.is_ok(shallow) ? RustCall.unwrap(shallow) : "err")
                    println("deep=", RustCall.is_ok(deep) ? "ok" : "err")
                    """
                project = dirname(@__DIR__)
                proc = run(pipeline(ignorestatus(`$(Base.julia_cmd()) --startup-file=no --project=$project -e $script`);
                                    stdout = (out = IOBuffer()), stderr = (err = IOBuffer())))
                text = String(take!(out))
                @test success(proc)
                @test occursin("shallow=8", text)
                @test occursin("deep=err", text)
                success(proc) || @info "child output" text String(take!(err))
            end
        end
    end

    @testset "a symbol-excluded function releases its Julia surface name (#303)" begin
        mktempdir() do dir
            mkpath(joinpath(dir, "src"))
            manifest = replace(read(joinpath(PYO3_ONLY_CRATE, "Cargo.toml"), String),
                               "sample_crate_pyo3_only" => "surface_owner_303")
            write(joinpath(dir, "Cargo.toml"), manifest)
            write(joinpath(dir, "src", "lib.rs"), """
                #![allow(non_snake_case)]
                use pyo3::prelude::*;
                #[pyfunction] pub fn foo() -> i32 { 1 }
                #[pyfunction] pub fn FOO() -> i32 { 2 }
                #[pyclass] pub struct C;
                #[pymethods] impl C {
                    #[staticmethod] pub fn FOO() -> i32 { 3 }
                }
                #[pyclass] pub struct D;
                #[pymethods] impl D {
                    #[staticmethod] pub fn FOO() -> i32 { 4 }
                }
                """)
            wrapper = _link_libpython_wrapper(dir)
            if wrapper === nothing
                @test_skip "no linkable Python here"
            else
                @test all(f -> f.name != "FOO", wrapper.info.julia_functions)
                c = only(filter(s -> s.name == "C", wrapper.info.julia_structs))
                @test any(m -> m.name == "FOO", c.methods)
                bindings = @rust_crate dir
                module_ = getfield(bindings, :module_ref)
                try
                    foo = Base.invokelatest(getfield, module_, :foo)
                    FOO = Base.invokelatest(getfield, module_, :FOO)
                    @test Base.invokelatest(foo) == 1
                    @test Base.invokelatest(FOO) == 3
                finally
                    RustCall.unload_library(Base.invokelatest(getfield, module_, :_LIB_NAME); close = true)
                end
            end
        end
    end

    @testset "the opaque PyErr message is one contract, written down twice" begin
        # `rustcall_julia_core::wrap::PYERR_MESSAGE` and `RustCall.PYO3_OPAQUE_ERROR`
        # describe the same value; the Rust side documents it and the Julia side
        # raises it, so they must not drift.
        rust = read(joinpath(@__DIR__, "..", "deps", "rustcall_julia_core", "src", "wrap.rs"), String)
        @test occursin(RustCall.PYO3_OPAQUE_ERROR, rust)
        @test RustCall.PYO3_ERROR_CODE == Int32(1)
        @test occursin("pub const PYERR_CODE: i32 = 1;", rust)
    end

    @testset "a linkable Python does not hide wrapper build failures (#336)" begin
        plan = RustCall.pyo3_link_plan(PYO3_ONLY_CRATE)
        if plan.mode !== :link_libpython || !_linkable_python_library(plan.rpath)
            @test_skip "no linkable Python here"
        else
            @test_throws ErrorException _link_libpython_wrapper(
                PYO3_ONLY_CRATE;
                build_wrapper = (_crate; kwargs...) -> error("forced wrapper failure"))
        end
    end

    @testset "a missing Python library skips before invoking the wrapper builder (#336)" begin
        mktempdir() do dir
            withenv("RUSTCALL_PYTHON_LIBDIR" => dir,
                    "PYO3_PYTHON" => joinpath(dir, "missing-python")) do
                invoked = Ref(false)
                result = @test_logs (:info, "skipping the :link_libpython wrapper testset") _link_libpython_wrapper(
                    PYO3_ONLY_CRATE;
                    build_wrapper = (_crate; kwargs...) -> (invoked[] = true))
                @test result === nothing
                @test !invoked[]
                @test !_linkable_python_library(dir)
            end
        end
    end

    @testset "filtered defaults keep Python-owned lifetime policy (#371)" begin
        mktempdir() do dir
            mkpath(joinpath(dir, "src"))
            manifest = replace(read(joinpath(PYO3_ONLY_CRATE, "Cargo.toml"), String),
                               "sample_crate_pyo3_only" => "filtered_owned_371")
            write(joinpath(dir, "Cargo.toml"), manifest)
            write(joinpath(dir, "src", "lib.rs"), """
                use pyo3::prelude::*;
                use pyo3::types::PyAny;
                use std::sync::atomic::{AtomicI32, Ordering};

                static DROPPED: AtomicI32 = AtomicI32::new(0);

                #[pyclass]
                pub struct FilteredOwned;

                impl Drop for FilteredOwned {
                    fn drop(&mut self) { DROPPED.fetch_add(1, Ordering::SeqCst); }
                }

                #[pymethods]
                impl FilteredOwned {
                    #[new]
                    pub fn new() -> Self { Self }

                    #[pyo3(signature = (value = None))]
                    pub fn filtered(&self, value: Option<Py<PyAny>>) { let _ = value; }
                }

                #[pyfunction]
                pub fn dropped_filtered() -> i32 { DROPPED.load(Ordering::SeqCst) }
                """)

            wrapper = _link_libpython_wrapper(dir)
            if wrapper === nothing
                @test_skip "no linkable Python here"
            else
                owned = only(s for s in wrapper.info.julia_structs if s.name == "FilteredOwned")
                @test owned.python_owned_handle
                @test RustCall._python_owned_handle(owned)
                @test all(m -> m.name != "filtered", owned.methods)

                bindings = @rust_crate dir
                M = getfield(bindings, :module_ref)
                unloaded = false
                try
                    @test Base.invokelatest(getfield, M, :_PIN_LIBRARY)
                    call_target = Base.invokelatest(getfield, M, :_call_target)
                    # A cache of this probe's own: every call site of a
                    # generated module now carries one (#253).
                    dropped_ptr, _ = Base.invokelatest(call_target,
                        RustCall.CrateTargetCache(), "rustcall_dropped_filtered")
                    before = ccall(dropped_ptr, Int32, ())
                    object = Base.invokelatest(Base.invokelatest(getfield, M, :FilteredOwned))
                    @test object.alive[]

                    RustCall.unload_library(Base.invokelatest(getfield, M, :_LIB_NAME); close = true)
                    unloaded = true
                    # Python-owned objects carry a process-lifetime flag, not
                    # the logical generation's flag that unload just cleared.
                    @test object.alive[]
                    finalize(object)
                    for _ in 1:100
                        ccall(dropped_ptr, Int32, ()) == before + 1 && break
                        sleep(0.01)
                    end
                    @test ccall(dropped_ptr, Int32, ()) == before + 1
                finally
                    unloaded || RustCall.unload_library(
                        Base.invokelatest(getfield, M, :_LIB_NAME); close = true)
                end
            end
        end
    end

    @testset "generation: what the wrapper exports, and what it refuses" begin
        if !RustCall.check_rustc_available()
            @test_skip "rustc is not available"
        else
            info = RustCall.scan_crate(PYO3_OPTIONAL_CRATE)
            @test RustCall.crate_needs_pyo3_wrapper(info)

            cargo_toml = RustCall.parse_cargo_toml(joinpath(PYO3_OPTIONAL_CRATE, "Cargo.toml"))
            sources = sort(RustCall.find_rust_sources(PYO3_OPTIONAL_CRATE))
            lib_root, tree_files = RustCall._crate_scan_inputs(PYO3_OPTIONAL_CRATE, cargo_toml, sources)
            source = RustCall.wrap_crate(tree_files; crate_name = info.name, cfg = :lenient,
                                         crate_root = lib_root, skip_unparsable = true)

            # The generated file calls the *item* through the dependency's path
            # and exports the #279 symbol scheme.
            @test occursin("sample_crate_pyo3_optional::add", source.lib_rs)
            @test occursin("pub extern \"C\" fn rustcall_add", source.lib_rs)
            @test occursin("rustcall_add_take_panic", source.lib_rs)

            functions, structs, skipped, exports = RustCall._pyo3_wrapper_items(source.manifest)
            names = Set(f.name for f in functions)
            @test exports == 5
            @test names == Set(["add", "shout", "greeting", "boom", "echo"])
            # A `&str` returned by a function that takes a string may point
            # into the owned value the wrapper built from the argument, so it
            # leaves as an owned copy; a `&str` with nothing to borrow from is
            # still a view (#307 review).
            abi = Dict(RustCall._mstr(f, "name") => RustCall._mstr(f, "return_abi")
                       for f in RustCall._mvec(source.manifest, "functions"))
            @test abi["echo"] == "string"
            @test abi["greeting"] == "str"
            @test all(f -> f.exported && isempty(f.skip_reason), functions)
            @test isempty(structs)

            reasons = Dict(item.name => item.skip_reason for item in skipped)
            @test reasons["private_add"] == "not_public"
            # Generated from a **lenient** scan here, which is what an
            # unresolved plan falls back to: the item is behind a `#[cfg]` whose
            # predicate the scan could not decide, so calling it cannot be
            # justified. With a resolved plan it is decided instead — see
            # "a resolved plan decides `#[cfg]`, it does not refuse it".
            @test reasons["only_with_python"] == "cfg_undecided:feature = \"python\""
            @test startswith(reasons["sample_crate_pyo3_optional"], "pymodule")
        end
    end

    @testset "the optional crate, with its feature on" begin
        selected_plan = RustCall.pyo3_link_plan(
            PYO3_OPTIONAL_CRATE; features = ["python"], default_features = false)
        # The resolved pyo3 now carries its source as well as its version, so the
        # generated alias can name the same package rather than a registry copy
        # that happens to share the version (#370).
        resolved = RustCall._resolved_pyo3_dependency(PYO3_OPTIONAL_CRATE, selected_plan)
        @test resolved.version == "0.29.2"
        @test startswith(resolved.source, "registry+")
        @test occursin("pyo3-0.29.2", resolved.dir)
        # Everything the `#[cfg_attr]`-marked crate exposes, called through the
        # wrapper. Its plan is `:link_libpython` once the feature is on, so this
        # skips where a wrapper cannot be linked.
        wrapper = _link_libpython_wrapper(PYO3_OPTIONAL_CRATE;
                                          features = ["python"], default_features = false)
        if wrapper === nothing
            @test_skip "no linkable Python here: the feature-on wrapper cannot be built"
        else
            M = @rust_crate PYO3_OPTIONAL_CRATE features=["python"] default_features=false
            @test M.add(Int32(2), Int32(3)) == 5
            @test M.shout("hello") == "HELLO!"
            @test M.greeting() == "hello from a pyo3-optional crate"
            # `&str` in, `&str` out: an owned copy, so the result never points
            # into the argument the wrapper built and dropped (#307 review).
            @test M.echo("héllo") == "héllo"
            @test M.echo("") == ""
            @test M.boom(Int32(4)) == 8

            # The panic boundary is the one `#[julia]` uses, because the wrapper
            # came out of the same generator.
            err = try
                M.boom(Int32(-1))
                nothing
            catch e
                e
            end
            @test err isa RustCall.RustPanicError
            @test occursin("boom: n must not be negative", err.message)
        end
    end

    @testset "write_bindings_to_file emits the same bindings" begin
        wrapper = _link_libpython_wrapper(PYO3_OPTIONAL_CRATE;
                                          features = ["python"], default_features = false)
        if wrapper === nothing
            @test_skip "no linkable Python here: the feature-on wrapper cannot be built"
        else
            mktempdir() do dir
                out = joinpath(dir, "OptionalBindings.jl")
                RustCall.write_bindings_to_file(PYO3_OPTIONAL_CRATE, out;
                                                output_module_name = "PyO3OptionalBindings",
                                                features = ["python"],
                                                default_features = false)
                code = read(out, String)
                @test occursin("function add(a, b)", code)
                @test occursin("rustcall_add", code)
                @test occursin("greeting_RustCallBorrowedString", code) ||
                      occursin("_call_rust_borrowed_string_ptr", code)
                # The generated file is a module definition; evaluating it
                # creates methods in a newer world than this one, so every call
                # into it goes through `invokelatest` (as the other emitted
                # bindings tests do).
                mod = Module(:PyO3OptionalBindingsHost)
                Base.include(mod, out)
                bound = Base.invokelatest(getfield, mod, :PyO3OptionalBindings)
                add = Base.invokelatest(getfield, bound, :add)
                shout = Base.invokelatest(getfield, bound, :shout)
                echo = Base.invokelatest(getfield, bound, :echo)
                @test Base.invokelatest(add, Int32(4), Int32(5)) == 9
                @test Base.invokelatest(shout, "x") == "X!"
                @test Base.invokelatest(echo, "copied") == "copied"
            end
        end
    end

    @testset ":link_libpython — a class, its accessors and PyResult" begin
        wrapper = _link_libpython_wrapper(PYO3_ONLY_CRATE)
        if wrapper === nothing
            @test_skip "no linkable Python here: a :link_libpython wrapper cannot be built"
        else
            @test wrapper.plan.mode === :link_libpython
            @test isfile(wrapper.lib_path)
            # The wrapper exports the whole class, not only the free functions.
            @test any(st -> st.name == "Point", wrapper.info.julia_structs)

            M = @rust_crate PYO3_ONLY_CRATE

            @testset "PyO3 rejects Rust-generic classes and annotated trait impls (#303)" begin
                cases = [
                    ("#[pyclass] pub struct Invalid<T> { value: T }",
                     "#[pyclass] cannot have generic parameters"),
                    ("""
                     #[pyclass] pub struct Invalid {}
                     trait Value { fn value(&self) -> i32; }
                     #[pymethods] impl Value for Invalid {
                         fn value(&self) -> i32 { 1 }
                     }
                     """, "#[pymethods] cannot be used on trait impl blocks"),
                ]
                mktempdir() do dir
                    mkpath(joinpath(dir, "src"))
                    write(joinpath(dir, "Cargo.toml"), """
                        [package]
                        name = "invalid_pyo3_shape"
                        version = "0.1.0"
                        edition = "2021"
                        [dependencies]
                        pyo3 = { version = "0.29", default-features = false, features = ["macros"] }
                        """)
                    for (source, diagnostic) in cases
                        write(joinpath(dir, "src", "lib.rs"), "use pyo3::prelude::*;\n" * source)
                        cmd = `$(RustCall.cargo()) check --offline --manifest-path $(joinpath(dir, "Cargo.toml"))`
                        cmd = addenv(cmd, "CARGO_TARGET_DIR" => joinpath(dir, "target"))
                        mktemp() do _, output
                            result = run(pipeline(ignorestatus(cmd), stdout = output, stderr = output))
                            seekstart(output)
                            diagnostics = read(output, String)
                            @test !success(result)
                            @test occursin(diagnostic, diagnostics)
                        end
                    end
                end
            end

            # Free functions, including the string ABI.
            @test M.add(Int32(2), Int32(3)) == 5
            @test M.shout("hello") == "HELLO!"
            # Omission runs PyO3's original dispatcher, so the private Rust
            # helper is evaluated in the target module rather than copied into
            # the generated wrapper crate.
            @test M.defaulted() == 37
            @test M.defaulted(Int32(9)) == 9
            default_result = M.defaulted_result()
            explicit_result = M.defaulted_result(Int32(9))
            @test default_result.is_ok && default_result.value == "defaulted:37"
            @test explicit_result.is_ok && explicit_result.value == "defaulted:9"

            @testset "Python-owned inheritance and defaulted mutation (#303)" begin
                inherited_result = Base.invokelatest(M.InheritedCounter)
                @test inherited_result.is_ok
                inherited = inherited_result.value
                @test Base.invokelatest(getproperty, inherited, :value) == 37
                @test collect(Base.invokelatest(getproperty, inherited, :samples)) == Int32[37, 11]
                Base.invokelatest(setproperty!, inherited, :samples, Int32[1, 2, 3])
                @test collect(Base.invokelatest(getproperty, inherited, :samples)) == Int32[1, 2, 3]
                @test M.increment(inherited) == 74
                @test M.increment(inherited, Int32(5)) == 79
                @test M.doubled(inherited) == 158
                M.set_doubled(inherited, Int32(200))
                @test Base.invokelatest(getproperty, inherited, :value) == 100
                default_label = M.defaulted_label(inherited)
                explicit_label = M.defaulted_label(inherited, Int32(5))
                @test default_label.is_ok && default_label.value == "100:37"
                @test explicit_label.is_ok && explicit_label.value == "100:5"
                # A borrowed `&str` return on a Python-owned class: extracted as
                # an owned `String` inside the attachment and released through
                # this method's own buffer. Before #370 the crate did not
                # compile at all, so reaching this line is half the assertion.
                @test M.borrowed_label(inherited) == "inherited"
                # A getter with no backing field surfaces as a function here, the
                # same way `doubled` above does.
                @test M.borrowed_tag(inherited) == "tag"
                Base.invokelatest(setproperty!, inherited, :value, Int32(90))
                @test Base.invokelatest(getproperty, inherited, :value) == 90

                before = M.dropped_inherited()
                finalize(inherited)
                # The finalizer only atomically retires its preallocated node;
                # a pinned background safe point attaches to Python and drops
                # the object. It must happen exactly once.
                for _ in 1:100
                    M.dropped_inherited() == before + 1 && break
                    sleep(0.01)
                end
                @test M.dropped_inherited() == before + 1
                finalize(inherited)
                sleep(0.05)
                @test M.dropped_inherited() == before + 1

                # The same on a task's stack, explicitly, whatever task the
                # test itself runs on (#542): CPython 3.14 judged every task
                # stack to be at its limit and deferred the deallocation of the
                # dispatcher's argument containers forever, so `self` never
                # dropped. `increment()` and `defaulted_label()` go through
                # PyO3's dispatcher, which builds those containers.
                on_task = fetch(@async begin
                    counter = Base.invokelatest(M.InheritedCounter).value
                    M.increment(counter)
                    M.defaulted_label(counter)
                    counter
                end)
                before = M.dropped_inherited()
                fetch(@async finalize(on_task))
                for _ in 1:100
                    M.dropped_inherited() == before + 1 && break
                    sleep(0.01)
                end
                # CPython 3.14.0, and Windows with 3.14+, have no fit: the
                # known gap is reported, not passed (#548).
                if _task_stack_fit_applies(_linked_python_version())
                    @test M.dropped_inherited() == before + 1
                else
                    @test_broken M.dropped_inherited() == before + 1
                end
            end

            # `PyResult<T>` -> `RustResult{T, String}`; the error is opaque and
            # never rendered from the `PyErr`.
            ok = M.parse("42")
            @test ok isa RustCall.RustResult{Int32, String}
            @test ok.is_ok && ok.value == 42
            bad = M.parse("not a number")
            @test !bad.is_ok
            @test bad.value == RustCall.PYO3_OPAQUE_ERROR

            rendered = M.render(true)
            @test rendered isa RustCall.RustResult{String, String}
            @test rendered.is_ok && rendered.value == "rendered"^1024
            render_error = M.render(false)
            @test !render_error.is_ok
            @test render_error.value == RustCall.PYO3_OPAQUE_ERROR

            # The generated struct type is defined in a newer world than this
            # testset, so its constructor and property access go through
            # `invokelatest`; the function proxies of `CrateBindings` already do.
            call = Base.invokelatest

            # `#[new]` is the constructor, `#[staticmethod]` a plain function.
            p = call(M.Point, 3.0, 4.0)
            @test M.norm(p) == 5.0
            @test M.norm(M.origin()) == 0.0

            # `#[getter]` and `#[setter]` are ordinary methods from the C side.
            @test M.sum(p) == 7.0
            M.set_both(p, 2.0)
            @test M.norm(p) == sqrt(8.0)

            # `#[pyo3(get, set)]` becomes property access; `#[pyo3(get)]` is
            # read-only in Python but the wrapper still only emits the getter.
            call(setproperty!, p, :x, 6.0)
            @test call(getproperty, p, :x) == 6.0
            @test call(getproperty, p, :y) == 2.0

            # `#[pyo3(set)]` alone is a setter with no getter (#307 review):
            # the write reaches Rust — `scaled_norm` reads the field — and the
            # read is refused as a missing field rather than served through a
            # symbol the manifest never listed.
            call(setproperty!, p, :scale, 3.0)
            @test M.scaled_norm(p) ≈ 3 * M.norm(p)
            @test_throws ErrorException call(getproperty, p, :scale)
            @test :scale in call(propertynames, p)
            # The value is converted to the field's type before the call: an
            # `Int` written to an `f64` field arrives as `2.0`, not as an
            # integer register Rust reads as a float (#307 review). Both the
            # property and the helper convert; a value that does not fit raises.
            call(setproperty!, p, :scale, 2)
            @test M.scaled_norm(p) ≈ 2 * M.norm(p)
            Base.invokelatest(M.set_scale!, p, 5)
            @test M.scaled_norm(p) ≈ 5 * M.norm(p)
            @test_throws InexactError call(setproperty!, p, :x, 1.5im)

            # A `String`-returning method comes back through the per-method
            # owned buffer.
            @test M.label(p) == "(6, 2)"

            # A `PyResult` *method*, both ways.
            good = M.scaled(p, 2.0)
            @test good.is_ok && good.value ≈ 2 * M.norm(p)
            @test !M.scaled(p, Inf).is_ok
            @test M.scaled(p, Inf).value == RustCall.PYO3_OPAQUE_ERROR

            labelled = M.try_label(p, true)
            @test labelled isa RustCall.RustResult{String, String}
            @test labelled.is_ok && labelled.value == "(6, 2)"^512
            @test !M.try_label(p, false).is_ok

            before_shift = M.dropped_points()
            shifted = M.shifted(p, 1.5)
            @test shifted isa RustCall.RustResult{typeof(p), String}
            @test shifted.is_ok
            @test M.norm(shifted.value) ≈ hypot(7.5, 3.5)
            finalize(shifted.value)
            @test M.dropped_points() == before_shift + 1
            finalize(shifted.value)
            @test M.dropped_points() == before_shift + 1
            failed_shift = M.shifted(p, Inf)
            @test !failed_shift.is_ok
            @test failed_shift.value == RustCall.PYO3_OPAQUE_ERROR

            before_fallible = M.dropped_fallible()
            made = call(M.Fallible, Int32(7))
            @test made isa RustCall.RustResult{M.Fallible, String}
            @test made.is_ok && M.fallible_value(made.value) == 7
            finalize(made.value)
            @test M.dropped_fallible() == before_fallible + 1
            rejected = call(M.Fallible, Int32(-1))
            @test !rejected.is_ok
            @test rejected.value == RustCall.PYO3_OPAQUE_ERROR

            # A panic in a wrapped item is catchable, not fatal.
            @test_throws RustCall.RustPanicError M.boom(Int32(-1))

            # The generated `Point_free` really runs the Rust destructor: the
            # crate counts its drops.
            @testset "class layout options, Python generic aliases and an inherent trait bridge (#303)" begin
                before = M.dropped_points()
                let doomed = call(M.Point, 1.0, 1.0)
                    @test M.norm(doomed) ≈ sqrt(2.0)
                    @test call(getproperty, doomed, :x) == 1.0
                    call(setproperty!, doomed, :x, 2.0)
                    @test M.norm(doomed) ≈ sqrt(5.0)
                    finalize(doomed)
                    @test M.dropped_points() == before + 1
                    finalize(doomed)
                end
                @test M.dropped_points() == before + 1
            end
        end
    end

    @testset ":link_libpython — the plan is refused rather than mis-built" begin
        # An `extension-module` crate cannot be wrapped at all on Unix; the
        # refusal happens before anything is generated.
        plan = RustCall.PyO3LinkPlan(:unlinkable, String[], "", "test")
        @test_throws RustCall.RustError RustCall.pyo3_link_rustflags(plan)

        # `:link_libpython` with no interpreter directory is refused too, with a
        # message that says what to set.
        blind = RustCall.PyO3LinkPlan(:link_libpython, String[], "", "test")
        err = try
            RustCall.pyo3_link_rustflags(blind)
            nothing
        catch e
            e
        end
        @test err isa RustCall.RustError
        @test occursin("RUSTCALL_PYTHON_LIBDIR", sprint(showerror, err))
    end

    @testset "generated `PyResult` mirrors carry the by-value assertion (#245)" begin
        # Since #295 an aggregate return has to carry a layout assertion or
        # `call_rust_function` refuses it. The `CResult_<owner>` mirror this path
        # generates is RustCall's own `#[repr(C)]` type — the wrapper crate
        # builds it with the same `generate_c_result_type` the `#[julia]` path
        # uses — so it subtypes `FFIByValue` exactly as that path's mirrors do.
        # Without it every wrapped `PyResult` call raised at its first
        # invocation, which is what CI caught on #307.
        if !RustCall.check_rustc_available()
            @test_skip "rustc is not available"
        else
            info = RustCall.scan_crate(PYO3_ONLY_CRATE)
            cargo_toml = RustCall.parse_cargo_toml(joinpath(PYO3_ONLY_CRATE, "Cargo.toml"))
            sources = sort(RustCall.find_rust_sources(PYO3_ONLY_CRATE))
            lib_root, tree_files = RustCall._crate_scan_inputs(PYO3_ONLY_CRATE, cargo_toml, sources)
            source = RustCall.wrap_crate(tree_files; crate_name = info.name, cfg = :lenient,
                                         crate_root = lib_root, skip_unparsable = true)
            # The Rust side really does declare it `#[repr(C)]`, which is what
            # the Julia-side assertion claims.
            @test occursin("#[repr(C)]", source.lib_rs)
            @test occursin("pub struct CResult_parse", source.lib_rs)
            @test occursin("pub struct CResult_render", source.lib_rs)
            @test occursin("pub struct CResult_Point_try_label", source.lib_rs)
            @test occursin("pub struct CResult_Point_shifted", source.lib_rs)
            @test occursin("pub struct CResult_Fallible_new", source.lib_rs)
            @test occursin("Result::Ok(Box::into_raw(Box::new(rustcall_ok)))", source.lib_rs)

            functions, structs, _, _ = RustCall._pyo3_wrapper_items(source.manifest)
            wrapped = RustCall.CrateInfo(info.name, info.path, info.version, info.dependencies,
                                         functions, structs, info.source_files,
                                         info.pyo3_functions, info.pyo3_structs)
            # Both emitters, since they are separate code paths.
            code = RustCall.emit_crate_module_code(wrapped, "/nonexistent/lib.so";
                                                   lib_name = "rust_crate_byvalue_probe")
            @test occursin("struct CResult_parse <: rustcall′RustCall.FFIByValue", code)
            @test occursin("struct CResult_Point_scaled <: rustcall′RustCall.FFIByValue", code)
            @test occursin("struct CResult_render <: rustcall′RustCall.FFIByValue", code)
            @test occursin("ok_value::rustcall′RustCall.CRustString", code)
            @test occursin("struct CResult_Point_shifted <: rustcall′RustCall.FFIByValue", code)
            @test occursin("ok_value::rustcall′Base.Ptr{rustcall′Base.Cvoid}", code)
            @test occursin("_ctor_target(var\"#TC#m#rustcall_Point_shifted\", \"rustcall_Point_shifted\"", code)
            @test occursin("function Fallible(value)", code)
            @test occursin("_ctor_target(var\"#TC#m#rustcall_Fallible_new\", \"rustcall_Fallible_new\"", code)

            expr = RustCall.emit_crate_module(wrapped, "/nonexistent/lib.so";
                                              lib_name = "rust_crate_byvalue_probe")
            text = string(expr)
            @test occursin("CResult_parse <: RustCall.FFIByValue", text)
            @test occursin("CResult_Point_scaled <: RustCall.FFIByValue", text)
            @test occursin("CResult_render <: RustCall.FFIByValue", text)
            @test occursin("CResult_Point_try_label <: RustCall.FFIByValue", text)
            @test occursin("CResult_Point_shifted <: RustCall.FFIByValue", text)
            @test occursin("CResult_Fallible_new <: RustCall.FFIByValue", text)
            @test occursin("_ctor_target", text)

            # The `PyResult` emitters are two more call-site emitters, so they
            # carry the same obligation: no target helper is ever reached with a
            # bare symbol, it always gets the call site's snapshot cache (#253).
            for rendered in (code, text), helper in ("_call_target", "_vec_target",
                                                     "_ctor_target", "_struct_generation")
                @test !occursin("$helper(\"", rendered)
            end
        end
    end

    @testset "a setter-only field is a property with no read, in both emitters (#307 review)" begin
        # The manifest's two accessor columns are independent; the emitters
        # must not key the setter on the getter, nor invent a getter symbol.
        info = RustCall.RustStructInfo("Knob", String[], RustCall.RustMethod[], "",
                                       [("level", "f64"), ("gain", "f64")], true,
                                       Dict{String, Bool}("JuliaStruct" => true);
                                       field_abis = Dict("level" => "", "gain" => ""),
                                       field_getters = Dict("level" => "rustcall_Knob_get_level"),
                                       field_setters = Dict("level" => "rustcall_Knob_set_level",
                                                            "gain" => "rustcall_Knob_set_gain"))
        @test RustCall.field_is_writable(info, "gain")
        @test !RustCall.field_is_accessible(info, "gain")

        # Source text (`write_bindings_to_file`).
        code = RustCall._emit_struct_code(info)
        @test occursin("rustcall_Knob_set_gain", code)
        @test occursin("rustcall_Knob_get_level", code)
        @test !occursin("Knob_get_gain", code)
        @test occursin("(:level, :gain)", code)

        # In memory (`@rust_crate`).
        text = string(RustCall._generate_property_accessors(info))
        @test occursin("rustcall_Knob_set_gain", text)
        @test !occursin("Knob_get_gain", text)
        accessor = string(RustCall._generate_crate_field_accessor(info, "gain", "f64"))
        @test occursin("set_gain!", accessor)
        @test !occursin("get_gain", accessor)
        # Both helpers check the object is live before touching its pointer,
        # as `getproperty` / `setproperty!` do: after `finalize(obj)` the
        # pointer is `C_NULL`, and handing it to Rust is a crash where the
        # others raise (#307 review).
        @test occursin("_check_not_freed(rustcall′self, \"Knob\")", accessor)
        both = string(RustCall._generate_crate_field_accessor(info, "level", "f64"))
        @test count("_check_not_freed(rustcall′self, \"Knob\")", both) == 2
        @test occursin("get_level", both) && occursin("set_level!", both)
        # Every setter converts the value to the field's type before the
        # call, in all three emitters, so the `ccall` signature is the field's
        # slot and not the runtime type of what was passed (#307 review).
        # (Base through a `GlobalRef` or the file's alias, #528.)
        @test occursin("Base.convert(Base.Float64, rustcall′value)", accessor)
        @test occursin("Base.convert(Base.Float64, rustcall′value)", text)
        @test occursin("rustcall′Base.convert(rustcall′Base.Float64, rustcall′value)", code)
        @test !occursin("getfield(self, :ptr), value)", code)
    end

    @testset "artifact identity separates wrapper builds from plain ones" begin
        if !RustCall.check_rustc_available()
            @test_skip "rustc is not available"
        else
            info = RustCall.scan_crate(PYO3_OPTIONAL_CRATE)
            plain = RustCall.compute_crate_hash(info)
            wrapper = RustCall.compute_crate_hash(info; kind = "pyo3-wrapper")
            featured = RustCall.compute_crate_hash(info; kind = "pyo3-wrapper",
                                                   features = ["python"],
                                                   default_features = false)
            # The build inherits the ambient environment, so it is part of the
            # artifact: a wrapper built under different `RUSTFLAGS` is a
            # different binary and must not answer the first one's lookup
            # (#282's allowlist, via `artifact_build_env`).
            env = RustCall.compute_crate_hash(info; kind = "pyo3-wrapper",
                                              build_env = RustCall.artifact_build_env())
            flagged = withenv("RUSTFLAGS" => "-C target-cpu=native") do
                RustCall.compute_crate_hash(info; kind = "pyo3-wrapper",
                                            build_env = RustCall.artifact_build_env())
            end
            @test env != flagged
            @test flagged != wrapper
            # `env` may equal `wrapper` when nothing in the #282 allowlist is
            # set, which is the point: an empty environment is not a different
            # build. What must never collide is a *different* environment.
            @test length(Set([plain, wrapper, featured, flagged])) == 4
            # The interpreter a `:link_libpython` build pins `PYO3_PYTHON` to
            # is decided by the plan and folded into the key *before* the
            # lookup, so two interpreters sharing one library directory are two
            # wrappers, not one cache hit (#307 review, #278).
            one = RustCall.PyO3LinkPlan(:link_libpython, String[], @__DIR__, "test";
                                        interpreter = "/opt/one/bin/python3")
            two = RustCall.PyO3LinkPlan(:link_libpython, String[], @__DIR__, "test";
                                        interpreter = "/opt/two/bin/python3")
            flags = RustCall.pyo3_link_rustflags(one)
            @test flags == RustCall.pyo3_link_rustflags(two)
            key_one = RustCall.compute_crate_hash(info; kind = "pyo3-wrapper",
                                                  build_env = RustCall._pyo3_wrapper_build_env(one, flags))
            key_two = RustCall.compute_crate_hash(info; kind = "pyo3-wrapper",
                                                  build_env = RustCall._pyo3_wrapper_build_env(two, flags))
            @test key_one != key_two
            # ... and *what* the interpreter is, not only where: the same path
            # after an in-place upgrade reports a different configuration and
            # is a different wrapper (#307 review).
            upgraded = RustCall.PyO3LinkPlan(:link_libpython, String[], @__DIR__, "test";
                                             interpreter = "/opt/one/bin/python3",
                                             interpreter_config = "CPython|3.13.0|cpython-313-darwin|libpython3.13.dylib|/opt/one/lib|True")
            key_upgraded = RustCall.compute_crate_hash(info; kind = "pyo3-wrapper",
                                                       build_env = RustCall._pyo3_wrapper_build_env(upgraded, flags))
            @test key_upgraded != key_one
            # A `:python_free` build consults no interpreter, so its key
            # carries none: the same plan with or without one is one artifact.
            free = RustCall.PyO3LinkPlan(:python_free, String[], "", "test";
                                         interpreter = "/opt/one/bin/python3")
            @test !any(p -> startswith(p.first, "rustcall-pyo3-python"),
                       RustCall._pyo3_wrapper_build_env(free, String[]))
            # `PYO3_CONFIG_FILE` names a file whose contents decide the
            # configuration: the key carries the contents, so rewriting the
            # file — same path — is a different wrapper (#307 review).
            mktempdir() do dir
                cfg = joinpath(dir, "pyo3-config.txt")
                write(cfg, "implementation=CPython\nversion=3.12\n")
                k_312 = withenv("PYO3_CONFIG_FILE" => cfg) do
                    RustCall.compute_crate_hash(info; kind = "pyo3-wrapper",
                                                build_env = RustCall._pyo3_wrapper_build_env(one, flags))
                end
                write(cfg, "implementation=CPython\nversion=3.13\n")
                k_313 = withenv("PYO3_CONFIG_FILE" => cfg) do
                    RustCall.compute_crate_hash(info; kind = "pyo3-wrapper",
                                                build_env = RustCall._pyo3_wrapper_build_env(one, flags))
                end
                @test k_312 != k_313
                @test k_312 != key_one
            end
            # And the registry name follows the key, so two feature sets of one
            # crate do not clobber each other's entry.
            @test RustCall.crate_library_name(info; kind = "pyo3-wrapper") !=
                  RustCall.crate_library_name(info; kind = "pyo3-wrapper",
                                              features = ["python"])
        end
    end

    @testset "a mixed crate keeps its `#[julia]` items (#307 review)" begin
        # `#[julia]` is additive since #279 and exports `rustcall_<name>` from
        # the *target* crate; the wrapper crate generates entry points for the
        # PyO3 items and links the rest. Binding only the PyO3 origins dropped
        # every `#[julia]` function and struct of such a crate from the module.
        if !RustCall.check_rustc_available()
            @test_skip "rustc is not available"
        else
            info = RustCall.scan_crate(PYO3_MIXED_CRATE)
            @test !isempty(info.julia_functions)
            @test RustCall.crate_needs_pyo3_wrapper(info)

            wrapper = _link_libpython_wrapper(PYO3_MIXED_CRATE)
            if wrapper === nothing
                @test_skip "the mixed crate's wrapper (:link_libpython) cannot be built here"
            else
                names = Set(f.name for f in wrapper.info.julia_functions)
                # Both origins, in one module.
                @test "julia_double" in names        # #[julia]
                @test "julia_shout" in names         # #[julia], string ABI
                @test "shared_add" in names          # both marks; #[julia] owns it
                @test "py_triple" in names           # #[pyfunction]
                @test any(st -> st.name == "Tally", wrapper.info.julia_structs)

                M = @rust_crate PYO3_MIXED_CRATE
                @test M.julia_double(Int32(21)) == 42
                @test M.julia_shout("hey") == "HEY!"
                @test M.shared_add(Int32(2), Int32(3)) == 5
                @test M.py_triple(Int32(4)) == 12
                tally = Base.invokelatest(M.Tally, Int64(7))
                @test M.doubled(tally) == 14
                @test Base.invokelatest(getproperty, tally, :count) == 7
            end
        end
    end

    @testset "the Rust path uses `[lib] name`, not the package name (#307 review)" begin
        # Rust code refers to a dependency by its **library target** name, which
        # `[lib] name` renames. Emitting `sample_crate_pyo3_mixed::add` for a
        # crate whose library is `mixed_pyo3_sample` is an unresolved-crate
        # error in code the user never wrote.
        cargo_toml = RustCall.parse_cargo_toml(joinpath(PYO3_MIXED_CRATE, "Cargo.toml"))
        @test RustCall.crate_rust_identifier("sample_crate_pyo3_mixed", cargo_toml) ==
              "mixed_pyo3_sample"
        # No `[lib] name`: the package name, with Cargo's `-` -> `_`.
        @test RustCall.crate_rust_identifier("a-b", Dict{String, Any}()) == "a_b"
        @test RustCall.crate_rust_identifier("a-b", Dict{String, Any}(
            "lib" => Dict{String, Any}("crate-type" => ["rlib"]))) == "a_b"

        if RustCall.check_rustc_available()
            info = RustCall.scan_crate(PYO3_MIXED_CRATE)
            sources = sort(RustCall.find_rust_sources(PYO3_MIXED_CRATE))
            lib_root, tree_files = RustCall._crate_scan_inputs(PYO3_MIXED_CRATE, cargo_toml,
                                                               sources)
            source = RustCall.wrap_crate(tree_files;
                crate_name = RustCall.crate_rust_identifier(info.name, cargo_toml),
                cfg = :lenient, crate_root = lib_root, skip_unparsable = true)
            @test occursin("mixed_pyo3_sample::py_triple", source.lib_rs)
            @test !occursin("sample_crate_pyo3_mixed::", source.lib_rs)
        end
    end

    @testset "a resolved plan decides `#[cfg]`, it does not refuse it (#307 review)" begin
        # Forcing lenient evaluation refused every feature-gated item as
        # `cfg_undecided` — including one the caller had *explicitly* asked for
        # by naming its feature. When Cargo resolved the configuration the scan
        # runs under it, so the item is decided.
        if !RustCall.check_rustc_available()
            @test_skip "rustc is not available"
        else
            info = RustCall.scan_crate(PYO3_OPTIONAL_CRATE)
            plan = RustCall.pyo3_link_plan(PYO3_OPTIONAL_CRATE;
                                           features = ["python"], default_features = false)
            if !plan.resolved
                @test_skip "Cargo could not resolve the crate"
            else
                @test !isempty(plan.cfg_text)
                wrapper = _link_libpython_wrapper(PYO3_OPTIONAL_CRATE;
                                                  features = ["python"],
                                                  default_features = false)
                if wrapper === nothing
                    @test_skip "the feature-gated wrapper (:link_libpython) cannot be built here"
                else
                    names = Set(f.name for f in wrapper.info.julia_functions)
                    # `#[cfg(feature = "python")] pub fn only_with_python` exists
                    # in this build, so it is wrapped rather than refused.
                    @test "only_with_python" in names
                    @test !any(x -> startswith(x.skip_reason, "cfg_undecided"), wrapper.skipped)
                end
            end
        end
    end

    @testset "a build that exposes nothing to PyO3 falls back to the plain path" begin
        # With the feature off, every `#[cfg_attr(feature = "python", ...)]`
        # marker is gone, so this build has no Python API and nothing for a
        # wrapper crate to export. Building an empty cdylib for it would be
        # worse than not building one.
        if !RustCall.check_rustc_available()
            @test_skip "rustc is not available"
        else
            info = RustCall.scan_crate(PYO3_OPTIONAL_CRATE)
            plan = RustCall.pyo3_link_plan(PYO3_OPTIONAL_CRATE)
            if !plan.resolved
                @test_skip "Cargo could not resolve the crate"
            else
                @test plan.mode === :python_free
                @test RustCall.build_pyo3_wrapper(info) === nothing
            end
            # The feature set the caller asked for travels with the plain
            # build too, and is in its identity: a `--no-default-features`
            # build is not the default build and must not answer its lookup
            # (#307 review).
            plain = RustCall.compute_crate_hash(info)
            selected = RustCall.compute_crate_hash(info; features = ["python"],
                                                   default_features = false)
            @test plain != selected
            @test RustCall.crate_library_name(info) !=
                  RustCall.crate_library_name(info; features = ["python"],
                                              default_features = false)
            @test RustCall._cargo_build_args(true, ["python"], false) ==
                  ["build", "--release", "--no-default-features", "--features", "python"]
            @test RustCall._cargo_build_args(false, String[], true) == ["build"]
            # ... and the generated `_julia_wrapper` crate names it in its
            # dependency entry, the only place a dependency's features can be
            # switched.
            opts = RustCall.CrateBindingOptions(features = ["python", "extra"],
                                                default_features = false)
            toml = RustCall.generate_wrapper_cargo_toml(info, opts)
            @test occursin("default-features = false", toml)
            @test occursin("features = [\"python\", \"extra\"]", toml)
            @test !occursin("default-features",
                            RustCall.generate_wrapper_cargo_toml(info, RustCall.CrateBindingOptions()))
        end
    end

    @testset "a wrapper is built in the target's Cargo context (#307 review)" begin
        # Cargo gives a root three things it does not give a dependency:
        # `.cargo/config.toml` discovery, the lockfile, and `[patch]`. A
        # wrapper written to an unrelated temporary directory had none of
        # them, so a crate that builds on its own could resolve differently or
        # fail as the wrapper's dependency.
        if !RustCall.check_rustc_available()
            @test_skip "rustc is not available"
        else
            mktempdir() do dir
                mkpath(joinpath(dir, "src"))
                mkpath(joinpath(dir, ".cargo"))
                write(joinpath(dir, "Cargo.toml"), """
                [package]
                name = "configured_crate"
                version = "0.1.0"
                edition = "2021"
                [lib]
                crate-type = ["rlib"]
                [features]
                default = []
                python = ["dep:pyo3"]
                [dependencies]
                pyo3 = { version = "0.29", optional = true, default-features = false, features = ["macros"] }
                """)
                # The project directory sits under RustCall's cache, never in
                # the crate (#486); Cargo runs on it from the crate, so the
                # config is discovered, and the crate's lockfile is the
                # project's starting point.
                write(joinpath(dir, "Cargo.lock"), "# a marker, not a real lockfile\n")
                project, lease = RustCall._wrapper_shaped_project(dir, "rustcall-pyo3-test")
                @test startswith(project, joinpath(RustCall.crate_target_directory(dir, :pyo3_wrapper),
                                                   "rustcall-pyo3-test"))
                @test !isdir(joinpath(dir, "target"))
                @test isdir(joinpath(project, "src"))
                @test read(joinpath(project, "Cargo.lock"), String) ==
                      read(joinpath(dir, "Cargo.lock"), String)
                RustCall._remove_shaped_project(project, lease)
                rm(joinpath(dir, "Cargo.lock"))
                # `[patch]` is honoured only in the root manifest: it is carried
                # over, paths made absolute; a crate without one adds nothing.
                # (A crate that is never built, since its patch names nothing.)
                mktempdir() do pdir
                    write(joinpath(pdir, "Cargo.toml"), """
                    [package]
                    name = "patched"
                    version = "0.1.0"
                    [patch.crates-io]
                    foo = { path = "vendor/foo" }
                    """)
                    patched = RustCall._root_patch_toml(pdir)
                    @test occursin("[patch.crates-io", patched)
                    @test occursin("vendor", patched)
                    @test !occursin("path = \"vendor/foo\"", patched)
                    write(joinpath(pdir, "Cargo.toml"), """
                    [package]
                    name = "replaced"
                    version = "0.1.0"
                    [replace]
                    "foo:1.0.0" = { path = "vendor/foo" }
                    """)
                    replaced = RustCall._root_patch_toml(pdir)
                    @test occursin("[replace", replaced)
                    @test occursin("foo:1.0.0", replaced)
                    @test !occursin("path = \"vendor/foo\"", replaced)
                end
                @test RustCall._root_patch_toml(dir) == ""
                # Both generated manifests are Cargo roots of their own, so a
                # wrapper under a workspace member's `target/` is not taken for
                # a member of that workspace.
                @test occursin(r"^\[workspace\]$"m,
                               RustCall.generate_pyo3_wrapper_cargo_toml(
                                   RustCall.scan_crate(PYO3_OPTIONAL_CRATE),
                                   RustCall.PyO3LinkPlan(:python_free, String[], "", "test")))
                @test occursin(r"^\[workspace\]$"m,
                               RustCall._probe_cargo_toml("configured_crate", dir, String[], true))

                # End to end: an item that exists only because the crate's
                # `.cargo/config.toml` was discovered — its `[env]` reaches the
                # build script, which emits the cfg — is decided by the probe
                # and compiled by the wrapper, because both run in the crate's
                # context. (`[build] rustflags` would not do as the marker: a
                # `:link_libpython` build's own `RUSTFLAGS` shadows it, which
                # is Cargo's precedence and a separate matter.)
                write(joinpath(dir, ".cargo", "config.toml"), """
                [env]
                RUSTCALL_CONFIG_MARKER = "1"
                """)
                write(joinpath(dir, "build.rs"), """
                fn main() {
                    println!("cargo::rustc-check-cfg=cfg(rustcall_from_config)");
                    if std::env::var_os("RUSTCALL_CONFIG_MARKER").is_some() {
                        println!("cargo::rustc-cfg=rustcall_from_config");
                    }
                }
                """)
                write(joinpath(dir, "src", "lib.rs"), """
                #[cfg_attr(feature = "python", pyo3::pyfunction)]
                pub fn add(a: i32, b: i32) -> i32 { a + b }

                #[cfg(rustcall_from_config)]
                #[cfg_attr(feature = "python", pyo3::pyfunction)]
                pub fn from_config() -> i32 { 42 }
                """)
                info = RustCall.scan_crate(dir)
                # With the feature off the markers are gone under a resolved
                # scan, so nothing is wrapped (the documented fallback) — but
                # the probe, run in the crate's context, already sees the cfg.
                plan = RustCall.pyo3_link_plan(dir)
                if !plan.resolved
                    @test_skip "Cargo could not resolve the crate"
                else
                    @test plan.mode === :python_free
                    @test occursin(r"^rustcall_from_config$"m, plan.cfg_text)
                    @test RustCall.build_pyo3_wrapper(info; cache_enabled = false) === nothing
                end
                # With the feature on the wrapper is built — where a Python can
                # be linked — and exports the config-gated item.
                plan_on = RustCall.pyo3_link_plan(dir; features = ["python"],
                                                  default_features = false)
                if !plan_on.resolved
                    @test_skip "Cargo could not resolve the crate"
                else
                    @test occursin(r"^rustcall_from_config$"m, plan_on.cfg_text)
                    wrapper = _link_libpython_wrapper(dir;
                                                      features = ["python"],
                                                      default_features = false,
                                                      cache_enabled = false)
                    if wrapper === nothing
                        @test_skip "no linkable Python here: the configured crate's wrapper cannot be built"
                    else
                        @test "from_config" in Set(f.name for f in wrapper.info.julia_functions)
                        @test isfile(wrapper.lib_path)
                    end
                end
            end
        end
    end

    @testset "scan_report names the wrapper's exports" begin
        if !RustCall.check_rustc_available()
            @test_skip "rustc is not available"
        else
            io = IOBuffer()
            report = RustCall.scan_report(PYO3_ONLY_CRATE; io = io)
            text = String(take!(io))
            @test occursin("Wrapper crate exports:", text)
            @test occursin("rustcall_add", text)
            @test report.wrapped !== nothing
            @test Set(item.name for item in report.wrapped) ⊇
                  Set(["add", "shout", "parse", "Point", "new", "norm"])

            # With the feature on, the optional crate's gated item is reported
            # as an export rather than as undecidable.
            io = IOBuffer()
            report = RustCall.scan_report(PYO3_OPTIONAL_CRATE; io = io,
                                          features = ["python"], default_features = false)
            if report.plan.resolved
                @test "only_with_python" in Set(item.name for item in report.wrapped)
            end

            # Phase-1-only reporting still works and says nothing was generated.
            io = IOBuffer()
            report = RustCall.scan_report(PYO3_ONLY_CRATE; io = io, generate = false)
            @test report.wrapped === nothing
            @test occursin("Wrapper crate: not generated", String(take!(io)))
        end
    end

    @testset "a crate with no wrappable PyO3 item takes the pre-#275 path" begin
        # `sample_crate` carries `#[julia]` attributes and no PyO3 ones, so
        # nothing here changes how it is bound.
        info = RustCall.scan_crate(joinpath(@__DIR__, "fixtures", "sample_crate"))
        @test !RustCall.crate_needs_pyo3_wrapper(info)
    end
end
