@testset "WithArgs defaults and explicit compatibility layouts" begin
    generator = jp -> :((args...) -> nothing)
    @test AspectWeaver.Weaving.AdviceWithArgs(generator).layout === :typed
    @test AspectWeaver.Weaving.AdviceWithArgs(generator, :mutable).layout === :mutable
    for make in (g -> @AdviceBeforeWithArgs(g), g -> @AdviceAfterReturningWithArgs(g))
        typed = make(generator)
        @test_logs Aspect(@PointcutAssignment(:x), typed)
        field = typed.before === nothing ? :after_returning : :before
        mutable = AspectWeaver.Advices(;
            field => AspectWeaver.Weaving.AdviceWithArgs(generator, :mutable)
        )
        @test_logs (:warn, r"with the :mutable layout") Aspect(
            @PointcutAssignment(:x),
            mutable
        )
    end
end

@testset "Default typed assignment and reference frames" begin
    for reference in (false, true)
        fixture = (
            init = :(a=[2]; events=Any[]),
            body = Expr(:block, reference ? :(a[1]) : :(a[1]=3)),
            observe = :(copy(events))
        )
        generator = jp -> :((args...) -> push!(events, args[1]))
        # Exercise the omitted direct constructor through real woven code.
        advice =
            AspectWeaver.Advices(before = AspectWeaver.Weaving.AdviceWithArgs(generator))
        pc = reference ? @PointcutXPath("//ref") : @PointcutAssignmentArray(:a)
        result =
            run_fixture(fixture; transform = ex -> public_weave(ex, [Aspect(pc, advice)]))
        @test result.exception === nothing
        @test result.value == (reference ? 2 : 3)
        @test result.observation == [((type = :index, value = 1),)]
    end
end
