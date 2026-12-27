# Run the parent callback while a child holds an advisory lock. Return
# nothing only for an explicit, successful "nolock" response. Some lets the
# callback return any value, including nothing, without losing that distinction.
function with_lease_holder(f, script)
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(dirname(@__DIR__)) -e $script`
    # The do-block closes only the child's input first, then checks its output
    # and exit status. Closing both ends after readline can interrupt a pending
    # flush(stdout) in Julia 1.12 even when we already received "ready".
    return open(cmd, "r+") do holder
        message = readline(holder)
        message == "nolock" && return nothing
        message == "ready" || error("Unexpected lease holder response: $(repr(message))")
        return Some(f(holder))
    end
end
