include("catalog.jl")

if ARGS == ["--list"]
    println(join(TestCatalog.GROUPS, "\n"))
else
    length(ARGS) == 1 || throw(
        ArgumentError(
            "Usage: julia --project=. test/run_group.jl <group>\nGroups: " *
            join(TestCatalog.GROUPS, ", ")
        )
    )
    # Validate before loading the package or executing any behavior tests.
    TestCatalog.selected_files(ARGS)

    using AspectWeaver
    using Test
    using Logging

    TestCatalog.run_tests(@__MODULE__, ARGS)
end
