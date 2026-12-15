# PyO3 crates that carry no RustCall attribute (#275): composition root.
#
# All components are included into RustCall itself, preserving the existing
# API and source-tree safety checks. Keep this order: `PyO3LinkPlan`
# (`pyo3_link_plan.jl`) precedes the wrapper types and signatures that
# reference it (`pyo3_wrapper.jl`). Function bodies may refer to later
# components; no builds or scans run during inclusion.
#
# The components stay beside this file so source-relative paths retain their
# meaning, and the package's source-wide safety checks cover every part.

# Phase 1: scan report, skip reasons, and opaque PyErr constants.
include("pyo3_report.jl")

# Phase 1.5: link-plan types, Cargo feature/cfg probes, and Python link discovery.
include("pyo3_link_plan.jl")

# Phase 2: wrapper crate generation, shaped-project leases, and build orchestration.
include("pyo3_wrapper.jl")
