# [sources] locates this checkout without writing an absolute Pkg.develop path
# into the tracked benchmark project on its first use.

import Pkg

let active = Base.active_project()
    if active !== nothing && samefile(active, joinpath(@__DIR__, "Project.toml"))
        Pkg.instantiate()
        entry = Base.find_package("RustCall")
        expected = joinpath(@__DIR__, "..", "src", "RustCall.jl")
        entry !== nothing && samefile(entry, expected) ||
            error("The benchmark environment must use this checkout. Run Pkg.resolve() in --project=benchmark.")
    elseif Base.identify_package("BenchmarkTools") === nothing
        # Some other environment is active — most likely the package project,
        # which is where these scripts used to run. `BenchmarkTools` is not a
        # dependency of RustCall any more (#260), so name the command that
        # works before the script's own `using BenchmarkTools` fails with
        # "package not found". A script that needs no BenchmarkTools
        # (`benchmarks_cfg_probe.jl`) keeps running, which is why this warns
        # rather than throws.
        @warn """
              BenchmarkTools is not available in the active environment. The benchmark
              scripts have their own since #260; run them with

                  julia --project=benchmark benchmark/<script>.jl
              """ active_project = active
    end
end
