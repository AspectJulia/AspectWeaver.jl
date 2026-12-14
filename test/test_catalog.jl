using Test
if !isdefined(@__MODULE__, :TestCatalog)
    include("catalog.jl")
end

# Every file the full suite must include; validate_catalog checks against it.
const BASELINE_INCLUDES = (
    "helpers.jl",
    "fixtures/semantics.jl",
    "modules.jl",
    "util.jl",
    "style_contracts.jl",
    "pointcuts.jl",
    "semantics.jl",
    "pointcuts_public.jl",
    "pointcut_assignment_types.jl",
    "pointcut_aliases.jl",
    "broadcast_semantics.jl",
    "pointcut_factory.jl",
    "pointcut_conditions.jl",
    "pointcut_algebra.jl",
    "pointcut_codec.jl",
    "pointcut_dynamic.jl",
    "signatures.jl",
    "advices.jl",
    "runtime_around.jl",
    "runtime_conditions.jl",
    "cflow.jl",
    "model_conformance.jl",
    "weaving_selection.jl",
    "select_walk.jl",
    "precedence.jl",
    "registration_lifetime.jl",
    "attributes.jl",
    "call_semantics.jl",
    "scope_bounded_calls.jl",
    "withargs_identity.jl",
    "withargs_layouts.jl",
    "withargs_defaults.jl",
    "withargs_extended.jl",
    "performance_optimizations.jl",
    "startup_weave_optimizations.jl",
    "startup_preprocess_optimizations.jl",
    "post_weave_allocation.jl",
    "xml_startup_optimizations.jl",
    "xml_inference_optimizations.jl",
    "copy_isolation_contract.jl",
    "withargs_execution_layouts.jl",
    "withargs_execution_destructuring.jl",
    "anonymous_execution.jl",
    "function_syntax.jl",
    "execution_syntax_macros.jl",
    "generated_execution.jl",
    "withargs_generators.jl",
    "assignment_identity.jl",
    "definition_advice.jl",
    "withargs_assignment_layouts.jl",
    "assignment_splat_semantics.jl",
    "reference_semantics.jl",
    "withargs_reference_layouts.jl",
    "ast_syntax.jl",
    "control_flow.jl",
    "source_api.jl",
    "configuration.jl",
    "util_walkers.jl",
    "public_weave.jl",
    "root_weave.jl",
    "useasp.jl",
    "introductions.jl",
    "type_introductions.jl",
    "diagnostics.jl",
    "inspection.jl",
    "sample_improvements.jl",
    "sample_syntax.jl",
    "aspect_bundles.jl",
    "suggest_pointcuts.jl",
    "report_data.jl",
    "preview_diff.jl",
    "explain_selection.jl",
    "examples.jl",
    "weave_isolation.jl",
    "monitor_scope.jl",
    "state_models.jl",
    "integration.jl"
)

@testset "Behavior test catalog" begin
    @test TestCatalog.validate_catalog(; expected = BASELINE_INCLUDES) === nothing
    @test TestCatalog.selected_files() == BASELINE_INCLUDES
    behavior = String[]
    for group in TestCatalog.GROUPS
        selected = TestCatalog.selected_files((group,))
        @test selected[1:2] == TestCatalog.SETUP_FILES
        @test length(selected) > 2
        append!(behavior, selected[3:end])
        @test selected[3:end] ==
              Tuple(file for (file, owner) in TestCatalog.TESTS if owner == group)
    end
    @test length(behavior) == length(unique(behavior))
    @test Set(behavior) == Set(BASELINE_INCLUDES[3:end])
    @test_throws ArgumentError TestCatalog.selected_files(())
    @test_throws ArgumentError TestCatalog.selected_files(("unknown",))
    @test_throws ArgumentError TestCatalog.selected_files(("api", "api"))
    @test_throws ArgumentError TestCatalog.validate_catalog(
        (TestCatalog.TESTS..., first(TestCatalog.TESTS));
        expected = BASELINE_INCLUDES
    )
    @test_throws ArgumentError TestCatalog.validate_catalog(
        TestCatalog.TESTS[2:end];
        expected = BASELINE_INCLUDES
    )
    @test_throws ArgumentError TestCatalog.validate_catalog((
        (first(first(TestCatalog.TESTS)), "unknown"),
        TestCatalog.TESTS[2:end]...
    ))
    @test_throws ArgumentError TestCatalog.validate_catalog(
        Tuple(entry for entry in TestCatalog.TESTS if last(entry) != "integration")
    )
    @test_throws ArgumentError TestCatalog.validate_catalog((
        ("helpers.jl", "api"),
        TestCatalog.TESTS...
    ))
    @test_throws ArgumentError TestCatalog.validate_catalog((
        ("missing-test.jl", "api"),
        TestCatalog.TESTS...
    ))
end

@testset "Test directory inventory" begin
    mktempdir() do root
        for file in (BASELINE_INCLUDES..., TestCatalog.INFRASTRUCTURE_FILES...)
            path = joinpath(root, file)
            mkpath(dirname(path))
            touch(path)
        end
        @test TestCatalog.validate_catalog(; root, expected = BASELINE_INCLUDES) === nothing

        # This file is absent from both TESTS and BASELINE_INCLUDES.
        unknown = joinpath(root, "unregistered_behavior.jl")
        write(unknown, "error(\"must never be included\")\n")
        err = try
            TestCatalog.validate_catalog(; root, expected = BASELINE_INCLUDES)
        catch exception
            exception
        end
        @test err isa ArgumentError
        @test occursin(
            "Unregistered test file: unregistered_behavior.jl",
            sprint(showerror, err)
        )
        rm(unknown)

        # Infrastructure exemptions are exact names, not a test_ prefix rule.
        touch(joinpath(root, "test_unregistered.jl"))
        @test_throws ArgumentError TestCatalog.validate_catalog(; root)
        rm(joinpath(root, "test_unregistered.jl"))

        rm(joinpath(root, only(TestCatalog.FIXTURE_FILES)))
        @test_throws ArgumentError TestCatalog.validate_catalog(; root)
    end
end
