@testset "Semantic harness" begin
    for fail in (false, true)
        result = compare_fixture(semantic_fixture(; fail))
        @test result.original.observation == (state = 1, events = [:start, :finish])
        @test result.original.exception_type === (fail ? ArgumentError : nothing)
        @test result.original.value === (fail ? nothing : 41)
        @test result.transformed.input_unchanged
    end
    fixture = semantic_fixture()
    mutation = run_fixture(fixture; transform = ex -> (push!(ex.args, 99); ex))
    @test !mutation.input_unchanged
    @test mutation.value == 99 # Explicit expectation for an intentional transformation.
    @test run_fixture(fixture).value == 41 # Fixture itself remains reusable.
    @test_throws ErrorException run_fixture(
        fixture;
        transform = ex -> error("transform failed")
    )
end

"""Collect the results of nested tests without reporting them to the parent test set."""
mutable struct RecordingTestSet <: Test.AbstractTestSet
    description::String
    results::Vector{Any}
end
RecordingTestSet(description; _...) = RecordingTestSet(description, Any[])
Test.record(set::RecordingTestSet, result) = (push!(set.results, result); result)
Test.finish(set::RecordingTestSet) = set

"""Count passing and failing comparisons, propagating any error raised by the helper."""
function fixture_comparison_counts(fixture; kwargs...)
    set = @testset RecordingTestSet "fixture comparison" begin
        compare_fixture(fixture; kwargs...)
    end
    errors = filter(result -> result isa Test.Error, set.results)
    isempty(errors) || error("Fixture comparison raised: ", first(errors))
    (
        passed = count(result -> result isa Test.Pass, set.results),
        failed = count(result -> result isa Test.Fail, set.results)
    )
end

module ForeignFailure
struct Failure31 <: Exception
    code::Int
end
end

@testset "Fixture-defined exception projection" begin
    fixture = (;
        init = quote
            struct Failure31 <: Exception
                code::Int
            end
        end,
        body = :(throw(Failure31(7))),
        observe = :(nothing)
    )
    # Check membership in the run's own module first: comparing `nameof` alone
    # would identify a same-named exception defined elsewhere with the fixture's.
    function failure_projection(outcome)
        err = outcome.exception
        isnothing(err) && return nothing
        err isa getfield(outcome.scope, :Failure31) || return (:foreign, typeof(err))
        (:Failure31, err.code)
    end
    project = (; exception_projection = failure_projection)
    @test fixture_comparison_counts(fixture; project...) == (passed = 5, failed = 0)
    @test fixture_comparison_counts(
        fixture;
        transform = _ -> :(throw(Failure31(8))),
        project...
    ) == (passed = 4, failed = 1)
    foreign = ForeignFailure.Failure31
    @test fixture_comparison_counts(
        fixture;
        transform = _ -> :(throw($foreign(7))),
        project...
    ) == (passed = 4, failed = 1)
    @test fixture_comparison_counts(fixture; transform = _ -> :(nothing), project...) ==
          (passed = 3, failed = 2)
    # Without a projection, Base exceptions keep the type-identity comparison.
    @test fixture_comparison_counts(semantic_fixture(; fail = true)) ==
          (passed = 5, failed = 0)
    @test fixture_comparison_counts(
        semantic_fixture(; fail = true);
        transform = _ -> :(throw(DomainError(1)))
    ).failed >= 1
end

@testset "Public API semantic comparisons" begin
    noop = jp -> :(() -> nothing)
    noop_result = jp -> :(_ -> nothing)
    advices = [
        @AdviceBefore(noop),
        @AdviceAfter(noop),
        @AdviceAfterReturning(noop_result),
        @AdviceAfterThrowing(noop_result)
    ]
    for fail in (false, true), advice in [nothing; advices]
        aspects =
            isnothing(advice) ? Aspect[] :
            [Aspect(@PointcutExecutionFunction(:work), advice)]
        result = compare_fixture(
            semantic_fixture(; fail);
            transform = ex -> public_weave(ex, aspects)
        )
        @test result.transformed.input_unchanged
    end
end
