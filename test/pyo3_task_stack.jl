# Construct on a Julia task and dispatch methods with omitted arguments.
# CPython 3.14 used to defer destruction of the argument containers, which
# kept their reference to self alive indefinitely (#542, #548).
function check_task_stack_drop(M)
    # Run the calls on a fresh stack and record the assertions in the
    # caller's testset, including on Julia 1.12.
    result, incremented, label = fetch(@async begin
        created = M.InheritedCounter()
        created.is_ok || return (created, nothing, nothing)
        obj = created.value
        (created, M.increment(obj), M.defaulted_label(obj))
    end)
    @test result.is_ok
    result.is_ok || return
    @test incremented == 74
    @test label.is_ok && label.value == "74:37"
    counter = result.value
    before = M.dropped_inherited()
    fetch(@async finalize(counter))
    @test timedwait(() -> M.dropped_inherited() == before + 1, 1; pollint = 0.01) == :ok
    finalize(counter)
    @test M.dropped_inherited() == before + 1
end
