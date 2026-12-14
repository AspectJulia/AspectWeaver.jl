@testset "Per-input query reuse and configuration isolation" begin
    path = "//call[@name='identity']"
    a = Aspect(@PointcutXPath(path), @AdviceBefore(jp -> :(() -> push!(events, :a))))
    b = Aspect(@PointcutXPath(path), @AdviceBefore(jp -> :(() -> push!(events, :b))))
    for preserve in (false, true), count in (1, 3, 0, 2)
        input = Expr(
            :toplevel,
            :(events=Symbol[]),
            [:(identity($i)) for i = 1:count]...,
            :(events)
        )
        original = deepcopy(input)
        records = WeaveDiagnostic[]
        output = weave(
            input,
            [a, b];
            config = AspConfig(preserve_linenumbernodes = preserve),
            diagnostics = records
        )
        @test getproperty.(records, :selected_count) == [count, count]
        @test Core.eval(Module(gensym(:IsolatedQuery)), output) == repeat([:a, :b], count)
        @test input == original
    end
    transform = AspectWeaver.Weaving.weaver([a, b])
    for count in (2, 0, 1)
        input = Expr(
            :toplevel,
            :(events=Symbol[]),
            [:(identity($i)) for i = 1:count]...,
            :(events)
        )
        output =
            AspectWeaver.Weaving.post_weave()(AspectWeaver.Weaving.emit(transform(input)))
        @test Core.eval(Module(gensym(:ReusedTransform)), output) == repeat([:a, :b], count)
    end
    # Empty/no-match paths must still sanitize attributes and preserve statements.
    for aspects in (Aspect[], [Aspect(@PointcutCallFunction(:missing), @AdviceNothing())])
        input = quote
            value = @attr tagged identity(7)
            value
        end
        saved = deepcopy(input)
        @test Core.eval(Module(gensym(:NoMatch)), weave(input, aspects)) == 7
        @test input == saved
    end
end
