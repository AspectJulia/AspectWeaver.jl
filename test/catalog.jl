module TestCatalog

const GROUPS = (
    "api",
    "selection",
    "call-execution",
    "ref-assignment",
    "registration-state",
    "docs-examples",
    "tools",
    "performance",
    "integration"
)
const FIXTURE_FILES = ("fixtures/semantics.jl",)
const SETUP_FILES = ("helpers.jl", FIXTURE_FILES...)
# Only these exact entry points support the test infrastructure.
const INFRASTRUCTURE_FILES =
    ("catalog.jl", "test_catalog.jl", "run_group.jl", "run_parallel.jl", "runtests.jl")

# Keep this sequence in the original runtests.jl order. Group selection filters
# it without reordering, and every fresh process loads SETUP_FILES first.
const TESTS = (
    ("modules.jl", "api"),
    ("util.jl", "api"),
    ("style_contracts.jl", "api"),
    ("pointcuts.jl", "selection"),
    ("semantics.jl", "call-execution"),
    ("pointcuts_public.jl", "selection"),
    ("pointcut_assignment_types.jl", "selection"),
    ("pointcut_aliases.jl", "selection"),
    ("broadcast_semantics.jl", "call-execution"),
    ("pointcut_factory.jl", "selection"),
    ("pointcut_conditions.jl", "selection"),
    ("pointcut_algebra.jl", "selection"),
    ("pointcut_codec.jl", "selection"),
    ("pointcut_dynamic.jl", "selection"),
    ("signatures.jl", "api"),
    ("advices.jl", "api"),
    ("runtime_around.jl", "call-execution"),
    ("runtime_conditions.jl", "call-execution"),
    ("cflow.jl", "call-execution"),
    ("model_conformance.jl", "call-execution"),
    ("weaving_selection.jl", "selection"),
    ("select_walk.jl", "selection"),
    ("precedence.jl", "registration-state"),
    ("registration_lifetime.jl", "registration-state"),
    ("attributes.jl", "call-execution"),
    ("call_semantics.jl", "call-execution"),
    ("scope_bounded_calls.jl", "call-execution"),
    ("withargs_identity.jl", "call-execution"),
    ("withargs_layouts.jl", "call-execution"),
    ("withargs_defaults.jl", "call-execution"),
    ("withargs_extended.jl", "call-execution"),
    ("performance_optimizations.jl", "performance"),
    ("startup_weave_optimizations.jl", "performance"),
    ("startup_preprocess_optimizations.jl", "performance"),
    ("post_weave_allocation.jl", "performance"),
    ("xml_startup_optimizations.jl", "performance"),
    ("xml_inference_optimizations.jl", "performance"),
    ("copy_isolation_contract.jl", "performance"),
    ("withargs_execution_layouts.jl", "call-execution"),
    ("withargs_execution_destructuring.jl", "call-execution"),
    ("anonymous_execution.jl", "call-execution"),
    ("function_syntax.jl", "call-execution"),
    ("execution_syntax_macros.jl", "call-execution"),
    ("generated_execution.jl", "call-execution"),
    ("withargs_generators.jl", "call-execution"),
    ("assignment_identity.jl", "ref-assignment"),
    ("definition_advice.jl", "ref-assignment"),
    ("withargs_assignment_layouts.jl", "ref-assignment"),
    ("assignment_splat_semantics.jl", "ref-assignment"),
    ("reference_semantics.jl", "ref-assignment"),
    ("withargs_reference_layouts.jl", "ref-assignment"),
    ("ast_syntax.jl", "api"),
    ("control_flow.jl", "call-execution"),
    ("source_api.jl", "registration-state"),
    ("configuration.jl", "registration-state"),
    ("util_walkers.jl", "api"),
    ("public_weave.jl", "registration-state"),
    ("root_weave.jl", "registration-state"),
    ("useasp.jl", "registration-state"),
    ("introductions.jl", "registration-state"),
    ("type_introductions.jl", "registration-state"),
    ("diagnostics.jl", "tools"),
    ("inspection.jl", "tools"),
    ("sample_improvements.jl", "docs-examples"),
    ("sample_syntax.jl", "docs-examples"),
    ("aspect_bundles.jl", "registration-state"),
    ("suggest_pointcuts.jl", "tools"),
    ("report_data.jl", "tools"),
    ("preview_diff.jl", "tools"),
    ("explain_selection.jl", "tools"),
    ("examples.jl", "docs-examples"),
    ("weave_isolation.jl", "registration-state"),
    ("monitor_scope.jl", "registration-state"),
    ("state_models.jl", "registration-state"),
    ("integration.jl", "integration")
)

function validate_catalog(tests = TESTS; expected = nothing, root = @__DIR__)
    files = first.(tests)
    length(files) == length(unique(files)) || throw(ArgumentError("Duplicate test file"))
    isempty(intersect(Set(files), Set(SETUP_FILES))) ||
        throw(ArgumentError("Setup file listed as behavior test"))
    all(entry -> last(entry) in GROUPS, tests) || throw(ArgumentError("Unknown test group"))
    all(group -> any(entry -> last(entry) == group, tests), GROUPS) ||
        throw(ArgumentError("Empty or omitted test group"))
    all(file -> isfile(joinpath(root, file)), (SETUP_FILES..., files...)) ||
        throw(ArgumentError("Missing test file"))
    inventory = Set(
        file for
        file in readdir(root) if endswith(file, ".jl") && isfile(joinpath(root, file))
    )
    union!(inventory, FIXTURE_FILES)
    registered = Set((SETUP_FILES..., files..., INFRASTRUCTURE_FILES...))
    unregistered = setdiff(inventory, registered)
    isempty(unregistered) || throw(
        ArgumentError(
            "Unregistered test file: " * join(sort!(collect(unregistered)), ", ")
        )
    )
    if !isnothing(expected)
        (SETUP_FILES..., files...) == expected ||
            throw(ArgumentError("Catalog differs from the baseline include sequence"))
    end
    nothing
end

function selected_files(groups = GROUPS)
    isempty(groups) && throw(ArgumentError("Select at least one test group"))
    length(groups) == length(unique(groups)) ||
        throw(ArgumentError("Duplicate group selection"))
    all(group -> group in GROUPS, groups) || throw(ArgumentError("Unknown group selection"))
    validate_catalog()
    (SETUP_FILES..., (file for (file, group) in TESTS if group in groups)...)
end

function run_tests(scope::Module, groups = GROUPS)
    for file in selected_files(groups)
        Base.include(scope, joinpath(@__DIR__, file))
    end
    nothing
end

end # module TestCatalog
