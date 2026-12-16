# PyO3 crates

The wrapper crate RustCall builds around a PyO3 extension module so that its
`#[pyfunction]`s and `#[pymethods]` can be called from Julia, the link plan
that finds the Python runtime, the skip reasons a scan reports, and the Python
host that binds a crate as the extension it already is. See
[PyO3 Crates](../pyo3.md) for the user-facing guide.

## PyO3 wrapper crates (`src/pyo3/pyo3.jl`)

`src/pyo3/pyo3.jl` includes the components below into the `RustCall` module.

```@autodocs
Modules = [RustCall]
Pages = [joinpath("src", "pyo3", file) for file in (
    "pyo3_report.jl", "pyo3_link_plan.jl", "pyo3_wrapper.jl",
)]
```

## The Python host path (`src/pyo3/pyo3_host.jl`)

```@autodocs
Modules = [RustCall]
Pages = [joinpath("src", "pyo3", "pyo3_host.jl")]
```
