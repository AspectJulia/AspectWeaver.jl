using AspectWeaver
using Logging
using Test

include("catalog.jl")
include("test_catalog.jl")

# Pkg.test always runs the entire suite; selection belongs to run_group.jl.
TestCatalog.run_tests(@__MODULE__)
