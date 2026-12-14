@testset "Mutable WithArgs container identity and mutation" begin
    for fail in (false, true)
        fixture = (
            init = quote
                seen = Any[]
                problem = ErrorException("target")
                target(x; k = 3) = $(fail) ? throw(problem) : x+k
            end,
            body = Expr(:block, :(target(2; k = 3))),
            observe = :(copy(seen))
        )
        before = @AdviceBeforeWithArgs(
            :mutable,
            jp -> :((refs, info) -> begin
                push!(seen, (:before, refs, info))
                info.args[1] = 99
                info.kargs[:k] = 99
                push!(refs, (type = :field, value = :mutated))
            end)
        )
        running = @AdviceAfterReturningWithArgs(
            :mutable,
            jp -> :((v, refs, info) -> begin
                push!(seen, (:running, refs, info))
                info.args[1] = 88
            end)
        )
        throwing = @AdviceAfterThrowingWithArgs(
            :mutable,
            jp -> :(
                (e, refs, info) -> begin
                    e === problem || error("exception identity")
                    push!(seen, (:throwing, refs, info))
                    info.args[1] = 77
                    info.kargs[:k] = 77
                    push!(refs, (type = :field, value = :exit_mutated))
                end
            )
        )
        after = @AdviceAfterWithArgs(
            :mutable,
            jp -> :((refs, info) -> push!(seen, (:after, refs, info)))
        )
        result = run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [
                    Aspect(
                        @PointcutCallFunction(:target),
                        before & running & throwing & after
                    ),
                    Aspect(@PointcutCallFunction(:target), before)
                ];
                call_scope = :complete
            )
        )
        @test result.exception === (fail ? Core.eval(result.scope, :problem) : nothing)
        fail || @test result.value == 5
        seen = result.observation
        @test first.(seen) == (
            fail ? [:before, :before, :throwing, :after] :
            [:before, :before, :running, :after]
        )
        for i = 1:2, j = (i+1):length(seen)
            @test seen[i][2] !== seen[j][2]
            @test seen[i][3].args !== seen[j][3].args
            @test seen[i][3].kargs !== seen[j][3].kargs
        end
        if fail
            @test seen[3][2] === seen[4][2]
            @test seen[3][3].args === seen[4][3].args
            @test seen[3][3].kargs === seen[4][3].kargs
            @test seen[4][3].args == [77]
            @test seen[4][3].kargs == Dict(:k=>77)
            @test seen[4][2] == [(type = :field, value = :exit_mutated)]
        else
            @test seen[3][3].args !== seen[4][3].args
            @test seen[3][3].kargs !== seen[4][3].kargs
            @test seen[4][3].args == [2]
            @test seen[4][3].kargs == Dict(:k=>3)
            @test isempty(seen[4][2])
        end
    end
end

@testset "Indexed callee reference containers retain shared identity" begin
    fixture = (
        init = quote
            seen=Any[]
            target(x) = x
            functions=[target]
        end,
        body = Expr(:block, :(functions[1](2))),
        observe = :(copy(seen))
    )
    before=@AdviceBeforeWithArgs(
        :mutable,
        jp->:((refs, info)->begin
            push!(seen, (refs, info))
            push!(refs, (type = :index, value = 99))
            info.args[1]=99
        end)
    )
    after=@AdviceAfterWithArgs(:mutable, jp->:((refs, info)->push!(seen, (refs, info))))
    result=run_fixture(
        fixture;
        transform = ex->public_weave(
            ex,
            [Aspect(@PointcutCallFunction(:functions), before & after)];
            call_scope = :complete
        )
    )
    @test result.exception===nothing
    @test result.value==2
    @test result.observation[1][1]===result.observation[2][1]
    @test result.observation[2][1]==[
        (type = :index, value = 1),
        (type = :index, value = 99)
    ]
    @test result.observation[1][2].args!==result.observation[2][2].args
    @test result.observation[2][2].args==[2]
end

@testset "AfterReturning WithArgs receives the layer entry values" begin
    for kind in (:execution, :call),
        layout in (:typed, :mutable),
        exit in (false, true),
        guarded in (false, true)

        execution = kind == :execution
        fixture = (
            init = quote
                seen = Any[]
                x = 1
                k = 3
            end,
            body = quote
                target(x; k = 3) = x + k
                target(x; k)
            end,
            observe = :(copy(seen))
        )
        before = @AdviceBefore(jp -> :(() -> (x = 2; k = 7)))
        returning = AspectWeaver.Advices(
            after_returning = AspectWeaver.Weaving.AdviceWithArgs(
                execution ?
                jp -> :(
                    (value, info) -> begin
                        push!(seen, (:ret, value, info.args[1], info))
                        $(layout == :mutable) && (info.args[1] = 88)
                    end
                ) :
                jp -> :(
                    (value, refs, info) -> begin
                        push!(seen, (:ret, value, info.args[1], info))
                        $(layout == :mutable) && (info.args[1] = 88)
                    end
                ),
                layout
            )
        )
        after = AspectWeaver.Advices(
            after = AspectWeaver.Weaving.AdviceWithArgs(
                execution ? jp -> :(info -> push!(seen, (:after, info))) :
                jp -> :((refs, info) -> push!(seen, (:after, info))),
                layout
            )
        )
        pointcut =
            execution ? @PointcutExecutionFunction(:target) : @PointcutCallFunction(:target)
        guarded && (pointcut = pointcut & RuntimeArgs(:Int))
        advice = exit ? before & returning & after : before & returning
        result = run_fixture(
            fixture;
            transform = ex ->
                public_weave(ex, [Aspect(pointcut, advice)]; call_scope = :complete)
        )
        @test result.exception === nothing
        @test result.value == (execution ? 9 : 4)
        seen = result.observation
        @test first.(seen) == (exit ? [:ret, :after] : [:ret])
        @test seen[1][2] == result.value
        for (i, event) in enumerate(seen)
            info = last(event)
            i == 1 && @test event[3] == 1
            expected = layout == :mutable && i == 1 ? 88 : 1
            @test info.args == (layout == :typed ? (1,) : Any[expected])
            @test layout == :typed ? info.kargs === (k = 3,) : info.kargs == Dict(:k => 3)
        end
        if exit && layout == :mutable
            @test last(seen[1]).args !== last(seen[2]).args
            @test last(seen[1]).kargs !== last(seen[2]).kargs
        end
    end
end
