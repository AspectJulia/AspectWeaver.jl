module PostWeaveAllocationTests
using AspectWeaver
using Test

# External metadata must be filtered by its abstract extension contract.
struct ExternalMetadata <: AspectWeaver.Weaving.AJNodeType
    payload::Any
end

@testset "post_weave rebuilds private arguments without intermediate collection" begin
    clean = AspectWeaver.Weaving.post_weave()
    leaf = [:shared]
    line = LineNumberNode(73, :post_weave_source)
    metadata = ExternalMetadata(Expr(:call, :must_not_survive))
    shared = Expr(:call, :identity, leaf, metadata)
    opaque = QuoteNode(Expr(:block, metadata, 9))
    input = Expr(
        :block,
        line,
        metadata,
        shared,
        Expr(:quote, shared),
        Expr(:inert, shared),
        opaque,
        shared,
        Expr(:block),
        7
    )
    original_args = copy(input.args)
    original_shared_args = copy(shared.args)
    output = clean(input)
    @test output !== input
    @test output.args !== input.args
    @test output.head === :block
    @test length(output.args) == 8
    @test output.args[1] === line
    @test output.args[2] == Expr(:call, :identity, leaf)
    @test output.args[2] !== shared
    @test output.args[2].args[2] === leaf
    @test output.args[3] == Expr(:quote, Expr(:call, :identity, leaf))
    @test output.args[4] == Expr(:inert, Expr(:call, :identity, leaf))
    @test output.args[5] === opaque
    @test output.args[5].value.args[1] === metadata
    @test output.args[6] !== shared
    @test output.args[6] !== output.args[2]
    @test output.args[7] == Expr(:block)
    @test output.args[8] == 7
    @test all(a === b for (a, b) in zip(input.args, original_args))
    @test all(a === b for (a, b) in zip(shared.args, original_shared_args))
    @test clean(leaf) === leaf
    @test clean(opaque) === opaque
    @test clean(metadata) === metadata # Only child metadata is filtered.
    @test clean(Expr(:block, metadata)) == Expr(:block)
    again = clean(input)
    @test again == output
    @test again !== output
    push!(output.args[2].args, :private_only)
    @test length(shared.args) == length(original_shared_args)
    @test again.args[2] == Expr(:call, :identity, leaf)
end

@testset "public weave keeps cleanup order, source, isolation and hygiene" begin
    generated = Ref(0)
    first_advice = Aspect(
        @PointcutCallFunction(:identity),
        @AdviceBefore(jp -> begin
            generated[] += 1
            :(() -> push!(events, :first))
        end)
    )
    second_advice = Aspect(
        @PointcutCallFunction(:identity),
        @AdviceBefore(jp -> :(() -> push!(events, :second)))
    )
    input = quote
        events = Symbol[]
        function work(x)
            result = 41
            (identity(x), result)
        end
        value = work(7)
        (value, events)
    end
    saved = deepcopy(input)
    for _ = 1:2
        output = weave(
            input,
            [first_advice, second_advice];
            config = AspConfig(preserve_linenumbernodes = true),
            sym_prefix = :cleanup_fixture
        )
        @test Core.eval(Module(gensym(:CleanupPublic)), output) ==
              ((7, 41), [:first, :second])
        @test input == saved
    end
    @test generated[] == 2
    tagged = Expr(
        :block,
        LineNumberNode(31, :cleanup_lines),
        Expr(:call, :identity, 8, ExternalMetadata(:extension))
    )
    for aspects in (Aspect[], [Aspect(@PointcutCallFunction(:missing), @AdviceNothing())])
        diagnostics = WeaveDiagnostic[]
        output = weave(
            tagged,
            aspects;
            diagnostics,
            config = AspConfig(preserve_linenumbernodes = true)
        )
        @test Core.eval(Module(gensym(:CleanupNoMatch)), output) == 8
        @test tagged.args[2].args[end] isa ExternalMetadata
        @test isempty(aspects) || only(diagnostics).selected_count == 0
    end
end

@testset "cleanup retains execution destructuring, exception identity and reentry" begin
    input = quote
        events = Any[]
        problem = ErrorException("cleanup body")
        function work((x, y), bad = false)::Float64
            push!(events, :body)
            bad && throw(problem)
            x+y
        end
        ok = work((2, 3))
        caught = try
            work((2, 3), true)
            nothing
        catch err
            err
        end
        (ok, caught === problem, events)
    end
    saved = deepcopy(input)
    advice =
        @AdviceBeforeWithArgs(jp -> :(info -> push!(events, (:before, info.args[1])))) &
        @AdviceAfterThrowing(jp -> :(err -> push!(events, (:throwing, err === problem)))) &
        @AdviceAfter(jp -> :(() -> push!(events, :after)))
    output = weave(input, [Aspect(@PointcutExecutionFunction(:work), advice)])
    value = Core.eval(Module(gensym(:CleanupExecution)), output)
    @test value[1] === 5.0
    @test value[2]
    @test value[3] == Any[
        (:before, (2, 3)),
        :body,
        :after,
        (:before, (2, 3)),
        :body,
        (:throwing, true),
        :after
    ]
    @test input == saved

    calls = Ref(0)
    reentrant = Aspect(
        @PointcutCallFunction(:identity),
        @AdviceBefore(
            jp -> begin
                calls[] += 1
                @test Core.eval(Module(gensym(:CleanupReentry)), weave(:(identity(4)))) == 4
                :(() -> nothing)
            end
        )
    )
    @test Core.eval(Module(gensym(:CleanupOuter)), weave(:(identity(3)), [reentrant])) == 3
    @test calls[] == 1
end
end
